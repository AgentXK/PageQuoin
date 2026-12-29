import Darwin
import Foundation

/// A single headless TeXpresso session. Start, send and stop on the main thread.
final class TeXpressoProcess: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    private let writer = DispatchQueue(label: "PageQuoin.TeXpresso.stdin", qos: .userInitiated)
    private let tectonic: URL
    private let onMessage: @MainActor (TeXpressoProcess, [Any], Data?) -> Void
    private let onExit: @MainActor (TeXpressoProcess, String) -> Void
    private var stopped = false
    private var aliasDirectory: URL?
    private var diagnostic: String?

    init(executable: URL, tectonic: URL, target: URL,
         onMessage: @escaping @MainActor (TeXpressoProcess, [Any], Data?) -> Void,
         onExit: @escaping @MainActor (TeXpressoProcess, String) -> Void) {
        self.tectonic = tectonic
        self.onMessage = onMessage
        self.onExit = onExit
        process.executableURL = executable
        process.currentDirectoryURL = target.deletingLastPathComponent()
        process.arguments = ["-headless", "-json", "-watch-parent", "-tectonic", target.path]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
    }

    func start() throws {
        var environment = ProcessInfo.processInfo.environment
        var paths = [tectonic.deletingLastPathComponent().path,
                     process.executableURL!.deletingLastPathComponent().path,
                     "/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin", "/bin"]
        // The package provider always invokes "tectonic", including for a custom engine.
        if tectonic.lastPathComponent != "tectonic" {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PageQuoin-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            aliasDirectory = directory
            try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("tectonic"),
                                                       withDestinationURL: tectonic)
            paths.insert(directory.path, at: 0)
        }
        paths += (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        environment["PATH"] = paths.joined(separator: ":")
        process.environment = environment
        // Make a broken pipe a local write error without changing app-wide SIGPIPE handling.
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try process.run()

        // Drain both pipes before reporting an exit, including the final complete frames.
        let readers = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: readers) { [weak self, output, process] in
            do {
                try Self.readFrames(output.fileHandleForReading) { frames in
                    // Deliver a pipe read as one batch and bound images awaiting the UI.
                    DispatchQueue.main.sync {
                        guard let self else { return }
                        for (message, data) in frames {
                            guard !self.stopped else { return }
                            self.onMessage(self, message, data)
                        }
                    }
                }
            } catch {
                DispatchQueue.main.async { [weak self] in self?.finish("Invalid TeXpresso preview stream.") }
            }
            process.waitUntilExit()
        }
        DispatchQueue.global(qos: .utility).async(group: readers) { [weak self, errors] in
            var tail = Data()
            while true {
                let chunk = autoreleasepool { errors.fileHandleForReading.availableData }
                if chunk.isEmpty { break }
                tail.append(chunk)
                if tail.count > 8192 { tail = Data(tail.suffix(8192)) }
            }
            // Debug logging may echo source buffers. Only surface explicit diagnostics.
            self?.diagnostic = String(decoding: tail, as: UTF8.self).split(whereSeparator: \.isNewline)
                .last { $0.hasPrefix("[error]") || $0.hasPrefix("[fatal]") }.map(String.init)
        }
        readers.notify(queue: .main) { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated {
                self.finish(self.diagnostic ?? "TeXpresso exited (status \(self.process.terminationStatus)).")
            }
        }
    }

    func send(_ commands: [[Any]]) {
        guard !stopped, !commands.isEmpty else { return }
        writer.async { [weak self, input] in
            do {
                for command in commands {
                    var data = try JSONSerialization.data(withJSONObject: command, options: .withoutEscapingSlashes)
                    data.append(0x0a)
                    try input.fileHandleForWriting.write(contentsOf: data)
                }
            } catch {
                DispatchQueue.main.async { [weak self] in self?.finish("Could not send commands to TeXpresso.") }
            }
        }
    }

    @MainActor private func finish(_ reason: String) {
        guard !stopped else { return }
        stop()
        onExit(self, reason)
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        // -watch-parent handles SIGTERM and releases the isolated compiler group.
        if process.isRunning { process.terminate() }
        writer.async { [input] in try? input.fileHandleForWriting.close() }
        if let aliasDirectory { try? FileManager.default.removeItem(at: aliasDirectory) }
    }

    deinit { stop() }

    /// A JSON header ends at LF. The exact image byte count follows with no delimiter.
    private static func readFrames(_ handle: FileHandle, emit: ([([Any], Data?)]) -> Void) throws {
        var buffer = Data()
        var header: [Any]?
        var length = 0
        while true {
            let chunk = autoreleasepool { handle.availableData }
            if chunk.isEmpty { break }
            var frames: [([Any], Data?)] = []
            var bytes = chunk[...]
            while !bytes.isEmpty {
                if let image = header {
                    let count = min(bytes.count, length - buffer.count)
                    buffer.append(bytes.prefix(count))
                    bytes = bytes.dropFirst(count)
                    if buffer.count == length {
                        frames.append((image, buffer))
                        header = nil
                        buffer = Data()
                    }
                    continue
                }
                let end = bytes.firstIndex(of: 0x0a) ?? bytes.endIndex
                buffer.append(bytes[..<end])
                guard buffer.count <= 2 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
                if end == bytes.endIndex { break }
                bytes = bytes[(end + 1)...]
                let object = try autoreleasepool { try JSONSerialization.jsonObject(with: buffer) }
                guard let message = object as? [Any],
                      let name = message.first as? String else { throw CocoaError(.fileReadCorruptFile) }
                buffer = Data()
                if name == "preview-image" {
                    guard message.count == 2, let fields = message[1] as? [String: Any],
                          let size = fields["byteLength"] as? Int, (0...16 * 1024 * 1024).contains(size)
                    else { throw CocoaError(.fileReadCorruptFile) }
                    if size == 0 { frames.append((message, Data())) }
                    else { header = message; length = size }
                } else if name != "lookup-file" {
                    frames.append((message, nil))
                }
            }
            if !frames.isEmpty { emit(frames) }
        }
        if header != nil || !buffer.isEmpty { throw CocoaError(.fileReadCorruptFile) }
    }
}
