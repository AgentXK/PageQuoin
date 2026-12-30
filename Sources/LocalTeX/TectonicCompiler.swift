import CoreGraphics
import Darwin
import Foundation

struct CompilationResult: Sendable {
    let pdfData: Data
    let log: String
    let diagnostics: [BuildDiagnostic]
    let syncTeX: SyncTeXMap?
    let exportedPDF: URL?
    let pdfExportWarning: String?
    let bibliography: String?
}

enum CompilationError: LocalizedError {
    case engineNotFound(String)
    case invalidEngine(String, URL)
    case failed(String, status: Int32, log: String, diagnostics: [BuildDiagnostic])
    case missingPDF(String, log: String, diagnostics: [BuildDiagnostic])

    var errorDescription: String? {
        switch self {
        case let .engineNotFound(name):
            "\(name) was not found. Install it with brew install \(name.lowercased()) or choose its executable from the Build menu."
        case let .invalidEngine(name, url):
            "Could not run the selected \(name) executable at \(url.path)."
        case let .failed(name, status, _, _):
            "\(name) failed with exit code \(status)."
        case let .missingPDF(name, _, _):
            "\(name) finished without generating a PDF. Check that the document contains typeset material."
        }
    }

    var log: String? {
        switch self {
        case let .failed(_, _, log, _), let .missingPDF(_, log, _): log
        default: nil
        }
    }

    var diagnostics: [BuildDiagnostic] {
        switch self {
        case let .failed(_, _, _, diagnostics), let .missingPDF(_, _, diagnostics): diagnostics
        default: []
        }
    }
}

struct TectonicCompiler {
    static func siblingPDFURL(for target: URL) -> URL? {
        guard target.isFileURL, ["tex", "ltx", "typ"].contains(target.pathExtension.lowercased()) else { return nil }
        return target.deletingPathExtension().appendingPathExtension("pdf")
    }

    static func buildArtifactDirectory(in projectRoot: URL) -> URL? {
        BuildArtifactStore.shared.existingDirectory(in: projectRoot)
    }

    static func hasBuildArtifacts(in projectRoot: URL) -> Bool {
        buildArtifactDirectory(in: projectRoot) != nil
    }

    static func cleanBuildArtifacts(in projectRoot: URL) throws {
        try BuildArtifactStore.shared.clear(in: projectRoot)
    }

    static func findEngine(typst: Bool = false) -> URL? {
        let environment = ProcessInfo.processInfo.environment
        let executable = typst ? "typst" : "tectonic"
        if let path = environment[typst ? "TYPST_PATH" : "TECTONIC_PATH"], !path.isEmpty {
            let override = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            if isExecutable(override) { return override }
        }

        let home = FileManager.default.homeDirectoryForCurrentUser
        let pathDirectories = (environment["PATH"] ?? "")
            .split(separator: ":")
            .map { URL(fileURLWithPath: String($0), isDirectory: true) }
        let installDirectories = [
            URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true),
            URL(fileURLWithPath: "/usr/local/bin", isDirectory: true),
            URL(fileURLWithPath: "/opt/local/bin", isDirectory: true),
            home.appendingPathComponent(".cargo/bin", isDirectory: true),
            home.appendingPathComponent(".local/bin", isDirectory: true),
            home.appendingPathComponent("bin", isDirectory: true),
        ]
        return (pathDirectories + installDirectories)
            .map { $0.appendingPathComponent(executable, isDirectory: false) }
            .first(where: isExecutable)
    }

    static func compile(
        source: String, fileURL: URL?, engineURL: URL?,
        projectRoot: URL? = nil, unsavedSources: [URL: String] = [:], untitledTypst: Bool = false
    ) async throws -> CompilationResult {
        let typst = fileURL.map { $0.pathExtension.lowercased() == "typ" } ?? untitledTypst
        return try await perform { run in
            let export = fileURL.flatMap(siblingPDFURL(for:)).map { destination in
                Result { try SiblingPDFExport(destination: destination) }
            }
            return try withSnapshot(source: source, fileURL: fileURL, engineURL: engineURL,
                                    projectRoot: projectRoot, unsavedSources: unsavedSources,
                                    mode: typst ? .typst : .latex, run: run) { output in
                try output.document(typst: typst, fileURL: fileURL, projectRoot: projectRoot, export: export, run: run)
            }
        }
    }

    /// A single TeX pass runs BibTeX on the current project, including unsaved files.
    /// The temporary XDV never reaches the project. TeXpresso handles subsequent layout.
    static func bibliography(source: String, target: URL, root: URL, sources: [URL: String], engine: URL) async throws -> String? {
        try await perform { run in
            try withSnapshot(source: source, fileURL: target, engineURL: engine, projectRoot: root,
                             unsavedSources: sources, mode: .bibliography, run: run) { $0.bibliography }
        }
    }

    private static func perform<T: Sendable>(_ operation: @escaping @Sendable (CompilationRun) throws -> T) async throws -> T {
        let run = CompilationRun()
        let result: T = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try operation(run) })
                }
            }
        } onCancel: {
            run.cancel()
        }
        try Task.checkCancellation()
        return result
    }

    static func isExecutable(_ url: URL) -> Bool {
        FileManager.default.isExecutableFile(atPath: url.path)
            && (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private enum Mode { case latex, typst, bibliography }

    private static func withSnapshot<T>(
        source: String, fileURL: URL?, engineURL: URL?,
        projectRoot: URL?, unsavedSources: [URL: String], mode: Mode, run: CompilationRun,
        consume: (BuildOutput) throws -> T
    ) throws -> T {
        let typst = mode == .typst
        try run.checkCancellation()
        let name = typst ? "Typst" : "Tectonic"
        guard let engine = engineURL ?? findEngine(typst: typst) else { throw CompilationError.engineNotFound(name) }
        guard isExecutable(engine) else { throw CompilationError.invalidEngine(name, engine) }

        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("LocalTeX-\(UUID())", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }

        let resultDirectory = directory.appendingPathComponent("output", isDirectory: true)
        try files.createDirectory(at: resultDirectory, withIntermediateDirectories: false)
        let pdfURL = resultDirectory.appendingPathComponent("texput.pdf")
        let logURL = resultDirectory.appendingPathComponent("compiler-output.log")
        try Data().write(to: logURL)
        let output = try FileHandle(forWritingTo: logURL)
        defer { try? output.close() }

        let stagedProject = directory.appendingPathComponent("project", isDirectory: true)
        let overlay = ProjectOverlay(source: source, fileURL: fileURL, root: projectRoot,
                                     unsavedSources: unsavedSources, preserveNestedInput: typst)
        let workingDirectory = try overlay?.stage(at: stagedProject, run: run)
            ?? fileURL?.deletingLastPathComponent() ?? directory

        let process = Process()
        process.executableURL = engine
        if typst {
            // Typst resolves stdin at the project root. Pass a real path for a nested
            // main file so both sibling imports and root-relative assets resolve.
            let root = overlay == nil ? workingDirectory : stagedProject
            let path = overlay.map { root.appendingPathComponent($0.mainPath.joined(separator: "/")).path } ?? "-"
            process.currentDirectoryURL = root
            process.arguments = ["compile", "--root", root.path, "--diagnostic-format", "short", path, pdfURL.path]
        } else {
            process.currentDirectoryURL = workingDirectory
            let options = mode == .bibliography ? ["--outfmt", "xdv", "--reruns", "0"] : ["--synctex"]
            process.arguments = ["--untrusted", "--color", "never", "--keep-intermediates", "--keep-logs"]
                + options + ["--outdir", resultDirectory.path, "-"]
        }
        var input: FileHandle?
        if !typst || overlay == nil {
            let snapshot = directory.appendingPathComponent("source")
            try Data(source.utf8).write(to: snapshot)
            input = try FileHandle(forReadingFrom: snapshot)
        }
        defer { try? input?.close() }
        process.standardInput = input ?? FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        try run.start(process)
        try run.waitForExit(process)

        let engineLog = String(decoding: try Data(contentsOf: logURL), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let log = overlay?.originalPaths(in: engineLog, stagedAt: stagedProject) ?? engineLog
        let diagnostics: [BuildDiagnostic]
        if typst {
            diagnostics = TypstDiagnostics(target: fileURL, root: overlay?.root ?? workingDirectory).parse(output: log)
        } else {
            let transcript = readLog("texput.log", from: resultDirectory)
            diagnostics = TectonicDiagnostics(target: fileURL, projectRoot: projectRoot).parse(
                output: log, transcript: overlay?.originalPaths(in: transcript, stagedAt: stagedProject) ?? transcript,
                bibliographyLog: readLog("texput.blg", from: resultDirectory)
            )
        }
        guard process.terminationStatus == 0 else {
            throw CompilationError.failed(name, status: process.terminationStatus, log: log, diagnostics: diagnostics)
        }
        return try consume(BuildOutput(resultDirectory: resultDirectory, workingDirectory: workingDirectory,
                                       stagedProject: stagedProject, overlay: overlay, log: log, diagnostics: diagnostics))
    }

    private struct BuildOutput {
        let resultDirectory: URL
        let workingDirectory: URL
        let stagedProject: URL
        let overlay: ProjectOverlay?
        let log: String
        let diagnostics: [BuildDiagnostic]

        var bibliography: String? {
            let file = resultDirectory.appendingPathComponent("texput.bbl")
            guard let data = try? Data(contentsOf: file) else { return nil }
            return ProjectTextEncoding.decode(data)?.text
        }

        func document(typst: Bool, fileURL: URL?, projectRoot: URL?,
                      export: Result<SiblingPDFExport, Error>?, run: CompilationRun) throws -> CompilationResult {
            let name = typst ? "Typst" : "Tectonic"
            let pdfURL = resultDirectory.appendingPathComponent("texput.pdf")
            guard let pdf = try? Data(contentsOf: pdfURL), pdf.starts(with: "%PDF-".utf8),
                  let document = CGPDFDocument(pdfURL as CFURL), document.numberOfPages > 0 else {
                throw CompilationError.missingPDF(name, log: log, diagnostics: diagnostics)
            }
            let syncTeX = typst ? nil : ["texput.synctex.gz", "texput.synctex"].lazy
                .compactMap { try? Data(contentsOf: resultDirectory.appendingPathComponent($0), options: .mappedIfSafe) }
                .first.flatMap {
                    SyncTeXMap(data: $0, mainFile: fileURL, workingDirectory: workingDirectory,
                               stagedProjectRoot: overlay == nil ? nil : stagedProject,
                               originalProjectRoot: overlay?.root ?? projectRoot)
                }
            return try TectonicCompiler.result(pdf: pdf, log: log, diagnostics: diagnostics, syncTeX: syncTeX,
                                               export: export, run: run, bibliography: typst ? nil : bibliography)
        }
    }

    static func result(pdf: Data, log: String, diagnostics: [BuildDiagnostic], syncTeX: SyncTeXMap?,
                       export: Result<SiblingPDFExport, Error>?, run: CompilationRun,
                       bibliography: String? = nil) throws -> CompilationResult {
        var diagnostics = diagnostics
        var exportedPDF: URL?
        var pdfExportWarning: String?
        if let export {
            do {
                let destination = try export.get()
                try destination.publish(pdf, run: run)
                exportedPDF = destination.url
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let warning = "Could not save the PDF beside the main document. \(error.localizedDescription)"
                pdfExportWarning = warning
                diagnostics.append(BuildDiagnostic(severity: .warning, message: warning))
            }
        }
        return CompilationResult(pdfData: pdf, log: log, diagnostics: diagnostics, syncTeX: syncTeX,
                                 exportedPDF: exportedPDF, pdfExportWarning: pdfExportWarning, bibliography: bibliography)
    }

    private static func readLog(_ name: String, from directory: URL) -> String {
        let url = directory.appendingPathComponent(name)
        guard let reader = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? reader.close() }
        let data = (try? reader.read(upToCount: 8 * 1024 * 1024)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

final class SiblingPDFExport {
    let url: URL
    private let folder: URL
    private let descriptor: Int32

    init(destination: URL) throws {
        url = destination
        folder = destination.deletingLastPathComponent()
        let descriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Self.posixError() }
        self.descriptor = descriptor
    }

    deinit {
        _ = close(descriptor)
    }

    func publish(_ pdf: Data, run: CompilationRun) throws {
        try run.checkCancellation()
        try requireOriginalFolder()
        let staged = ".pagequoin-pdf-\(UUID())"
        let output = openat(descriptor, staged, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o666))
        guard output >= 0 else { throw Self.posixError() }
        defer { _ = unlinkat(descriptor, staged, 0) }
        let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        try handle.write(contentsOf: pdf)
        try handle.close()

        try run.commit {
            try requireOriginalFolder()
            let name = url.lastPathComponent
            var destination = stat()
            if fstatat(descriptor, name, &destination, AT_SYMLINK_NOFOLLOW) == 0 {
                guard destination.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
                    throw CocoaError(.fileWriteFileExists, userInfo: [
                        NSLocalizedDescriptionKey: "The output path “\(name)” is occupied by a non-regular file."
                    ])
                }
                guard renameat(descriptor, staged, descriptor, name) == 0 else { throw Self.posixError() }
            } else {
                guard errno == ENOENT else { throw Self.posixError() }
                guard renameatx_np(descriptor, staged, descriptor, name, UInt32(RENAME_EXCL)) == 0 else {
                    throw Self.posixError()
                }
            }
        }
    }

    private func requireOriginalFolder() throws {
        // The descriptor keeps operations in the original folder if its path moves.
        var original = stat()
        var current = stat()
        guard fstat(descriptor, &original) == 0 else { throw Self.posixError() }
        guard lstat(folder.path, &current) == 0,
              original.st_dev == current.st_dev, original.st_ino == current.st_ino else {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedDescriptionKey: "The main document folder changed during compilation."
            ])
        }
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}

private func projectPath(_ file: URL, in root: URL) -> [String]? {
    guard file.isFileURL else { return nil }
    let path = file.resolvingSymlinksInPath().standardizedFileURL.pathComponents
    let base = root.pathComponents
    guard path.count > base.count, path.starts(with: base) else { return nil }
    return Array(path.dropFirst(base.count))
}

// A watch process needs stable paths. Only the folders containing open buffers
// are materialized; the other entries point at the original project on disk.
final class TypstWatchProject {
    let root: URL
    let input: URL
    private let originalRoot: URL?
    private let mainPath: [String]
    private var previous: [[String]: String] = [:]
    private var directoryDates: [[String]: Date] = [:]
    private let files = FileManager.default

    init(directory: URL, target: URL?, projectRoot: URL?) {
        root = directory.appendingPathComponent("project", isDirectory: true)
        if let target {
            let file = target.resolvingSymlinksInPath().standardizedFileURL
            let folder = (projectRoot ?? file.deletingLastPathComponent()).resolvingSymlinksInPath().standardizedFileURL
            if let path = projectPath(file, in: folder) {
                originalRoot = folder
                mainPath = path
            } else {
                originalRoot = file.deletingLastPathComponent()
                mainPath = [file.lastPathComponent]
            }
        } else {
            originalRoot = nil
            mainPath = ["Untitled.typ"]
        }
        input = root.appendingPathComponent(mainPath.joined(separator: "/"), isDirectory: false)
    }

    func update(source: String, buffers: [URL: String], run: CompilationRun, force: Bool = false) throws {
        try run.checkCancellation()
        var sources = [mainPath: source]
        if let originalRoot {
            for (file, text) in buffers {
                if let path = projectPath(file, in: originalRoot), path != mainPath { sources[path] = text }
            }
        }
        var directories: Set<[String]> = [[]]
        for path in sources.keys {
            for depth in 1..<path.count { directories.insert(Array(path.prefix(depth))) }
        }

        let changedPaths = sources.keys != previous.keys
        var changed = changedPaths
        var dates: [[String]: Date] = [:]
        // Publishing the sibling PDF must not trigger another watch cycle.
        let output = mainPath.dropLast() + [input.deletingPathExtension().appendingPathExtension("pdf").lastPathComponent]
        // Never descend through a link from a previous editor state. Convert each
        // parent into a real directory before handling its children.
        for path in directories.sorted(by: { $0.count < $1.count }) {
            try run.checkCancellation()
            let staged = location(path, in: root)
            let kind = itemType(staged)
            if kind != .typeDirectory {
                if kind != nil { try files.removeItem(at: staged) }
                try files.createDirectory(at: staged, withIntermediateDirectories: false)
            }
            guard let originalRoot else { continue }
            let folder = location(path, in: originalRoot)
            // URL.resourceValues can cache an old timestamp for the lifetime of a watch.
            let date = (try? files.attributesOfItem(atPath: folder.path)[.modificationDate]) as? Date
            dates[path] = date
            if !changedPaths, kind == .typeDirectory, let date, date == directoryDates[path] { continue }
            let disk = try date == nil ? [] : Set(files.contentsOfDirectory(atPath: folder.path))
            let entries = try Set(files.contentsOfDirectory(atPath: staged.path))
            for name in disk.union(entries) {
                try run.checkCancellation()
                let child = path + [name]
                if directories.contains(child) || sources[child] != nil { continue }
                let link = staged.appendingPathComponent(name, isDirectory: false)
                let mirror = disk.contains(name) && !child.elementsEqual(output)
                    && !(path.isEmpty && name == BuildArtifactStore.folderName)
                if entries.contains(name) {
                    if mirror && itemType(link) == .typeSymbolicLink { continue }
                    try files.removeItem(at: link)
                    changed = true
                }
                if mirror {
                    try files.createSymbolicLink(at: link, withDestinationURL: folder.appendingPathComponent(name))
                    changed = true
                }
            }
        }
        // Publish the main buffer last. Touch it when only a dependency changed
        // so watch also sees newly introduced or previously missing inputs.
        for (path, text) in sources where path != mainPath {
            try run.checkCancellation()
            if try write(text, at: path) { changed = true }
        }
        try run.checkCancellation()
        if try !write(source, at: mainPath), changed || force {
            guard utimensat(AT_FDCWD, input.path, nil, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        previous = sources
        directoryDates = dates
    }

    func originalPaths(in log: String) -> String {
        guard let originalRoot else {
            return log.replacingOccurrences(of: input.path, with: "<stdin>")
                .replacingOccurrences(of: "Untitled.typ:", with: "<stdin>:")
        }
        return log.replacingOccurrences(of: root.resolvingSymlinksInPath().path, with: originalRoot.path)
            .replacingOccurrences(of: root.path, with: originalRoot.path)
    }

    private func location(_ path: [String], in base: URL) -> URL {
        path.isEmpty ? base : base.appendingPathComponent(path.joined(separator: "/"), isDirectory: false)
    }

    private func itemType(_ url: URL) -> FileAttributeType? {
        (try? files.attributesOfItem(atPath: url.path)[.type]) as? FileAttributeType
    }

    private func write(_ text: String, at path: [String]) throws -> Bool {
        let url = location(path, in: root)
        let kind = itemType(url)
        if kind == .typeRegular, previous[path]?.utf8.elementsEqual(text.utf8) == true { return false }
        if kind != nil && kind != .typeRegular { try files.removeItem(at: url) }
        try Data(text.utf8).write(to: url, options: .atomic)
        return true
    }
}

private struct ProjectOverlay {
    let root: URL
    let mainPath: [String]
    let sources: [[String]: String]

    init?(source: String, fileURL: URL?, root: URL?, unsavedSources: [URL: String], preserveNestedInput: Bool) {
        guard !unsavedSources.isEmpty || preserveNestedInput, let fileURL else { return nil }
        let root = (root ?? fileURL.deletingLastPathComponent()).resolvingSymlinksInPath().standardizedFileURL
        guard let mainPath = projectPath(fileURL, in: root) else { return nil }
        var sources: [[String]: String] = [:]
        for (url, buffer) in unsavedSources {
            if let path = projectPath(url, in: root), path != mainPath {
                sources[path] = buffer
            }
        }
        guard !sources.isEmpty || (preserveNestedInput && mainPath.count > 1) else { return nil }
        sources[mainPath] = source
        self.root = root
        self.mainPath = mainPath
        self.sources = sources
    }

    func stage(at destination: URL, run: CompilationRun) throws -> URL {
        let files = FileManager.default
        var directories: Set<[String]> = [[]]
        for path in sources.keys {
            for depth in 1..<path.count {
                directories.insert(Array(path.prefix(depth)))
            }
        }

        // Write the buffers before making links so writes never follow a link
        // back into the user's project, even on a case-insensitive volume.
        for path in directories {
            try run.checkCancellation()
            let staged = url(in: destination, path: path, isDirectory: true)
            try files.createDirectory(at: staged, withIntermediateDirectories: true)
        }
        for (path, source) in sources {
            try run.checkCancellation()
            try Data(source.utf8).write(to: url(in: destination, path: path, isDirectory: false), options: .withoutOverwriting)
        }

        // Paths that are not materialized stay accessible through links.
        for path in directories {
            try run.checkCancellation()
            let staged = url(in: destination, path: path, isDirectory: true)
            let original = url(in: root, path: path, isDirectory: true)
            let entries = try files.contentsOfDirectory(at: original, includingPropertiesForKeys: nil)
            for entry in entries {
                if path.isEmpty && entry.lastPathComponent == BuildArtifactStore.folderName { continue }
                try run.checkCancellation()
                let link = staged.appendingPathComponent(entry.lastPathComponent)
                do {
                    try files.createSymbolicLink(at: link, withDestinationURL: entry)
                } catch let error as CocoaError where error.code == .fileWriteFileExists {
                    // This path is already represented by a buffer or a staged directory.
                }
            }
        }
        return url(in: destination, path: Array(mainPath.dropLast()), isDirectory: true)
    }

    func originalPaths(in log: String, stagedAt destination: URL) -> String {
        log.replacingOccurrences(of: destination.resolvingSymlinksInPath().path, with: root.path)
            .replacingOccurrences(of: destination.path, with: root.path)
    }

    private func url(in base: URL, path: [String], isDirectory: Bool) -> URL {
        guard !path.isEmpty else { return base }
        return base.appendingPathComponent(path.joined(separator: "/"), isDirectory: isDirectory)
    }
}

// Cancellation shares the lock with launch so a cancellation cannot miss a running child.
final class CompilationRun: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func checkCancellation() throws {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { throw CancellationError() }
    }

    func start(_ process: Process) throws {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { throw CancellationError() }
        try process.run()
        self.process = process
    }

    func waitForExit(_ process: Process) throws {
        process.waitUntilExit()
        lock.lock()
        defer { lock.unlock() }
        self.process = nil
        if cancelled { throw CancellationError() }
    }

    func commit(_ operation: () throws -> Void) throws {
        try lock.withLock {
            if cancelled { throw CancellationError() }
            try operation()
        }
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        if let process, process.isRunning { process.terminate() }
    }
}
