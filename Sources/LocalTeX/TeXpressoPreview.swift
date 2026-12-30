import AppKit

/// One headless TeXpresso process and its viewport follow a main document across tabs.
@MainActor
final class TeXpressoPreview {
    static let pathKey = "TeXpressoExecutable"

    static func findEngine() -> URL? {
        let override = UserDefaults.standard.string(forKey: pathKey)
            ?? ProcessInfo.processInfo.environment["TEXPRESSO_PATH"]
        let executable = override.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/PageQuoin/TeXpresso/2.0.3/bin/texpresso")
        return FileManager.default.isExecutableFile(atPath: executable.path) ? executable : nil
    }

    // The upstream SDL viewer cannot supply embedded frames. Check before opening a project.
    nonisolated static func supportsPreview(_ executable: URL) -> Bool {
        let probe = Process()
        let output = Pipe()
        probe.executableURL = executable
        probe.arguments = ["-capabilities"]
        probe.standardInput = FileHandle.nullDevice
        probe.standardOutput = output
        probe.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        probe.terminationHandler = { _ in done.signal() }
        do { try probe.run() } catch { return false }
        guard done.wait(timeout: .now() + 5) == .success else {
            if probe.isRunning { probe.terminate() }
            return false
        }
        guard probe.terminationStatus == 0,
              let data = try? output.fileHandleForReading.readToEnd(),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return info["previewProtocol"] as? Int == 1 && info["parentWatch"] as? Bool == true
            && (info["codecs"] as? [String])?.contains("png") == true
            && (info["packageProviders"] as? [String])?.contains("tectonic") == true
    }

    let view = TeXpressoView(frame: .zero)
    var onChange: (() -> Void)?
    var onFailure: ((String) -> Void)?
    var onInverse: ((URL, Int) -> Void)?
    private(set) var pageCount = 0
    private(set) var complete = false
    private(set) var hasFrame = false
    private var previewWarning: String?
    private var bibliographyWarning: String?
    var warning: String? { previewWarning ?? bibliographyWarning }
    private let target: URL
    private let bibliographyFile: URL
    private let bibliographyPath: String
    private(set) var bibliography: LiveBibliography?
    private(set) var bibliographyText: String?
    private var process: TeXpressoProcess?
    private var startup: Task<Void, Never>?
    private var buffers: [URL: String] = [:]
    private var sequence = 0
    private var revision: Int?
    private var serial = 0
    private var pending: [(page: Int, width: Int)] = []
    private var active: (id: Int, page: Int, width: Int)?
    private var currentFrames = Set<Int>()
    private var forward: (file: URL, line: Int)?
    private var awaitingInverse = false
    private var lastError: String?

    init(target: URL) {
        self.target = target
        bibliographyFile = target.deletingPathExtension().appendingPathExtension("bbl")
        // A virtual .bbl may not exist on disk. Resolve its parent so TeXpresso
        // sees the same physical path as its working directory, even via /tmp.
        bibliographyPath = URL(fileURLWithPath: SharedProjectStore.canonicalPath(target.deletingLastPathComponent()))
            .appendingPathComponent(bibliographyFile.lastPathComponent).path
        view.onPageRequest = { [weak self] page, width in
            guard let self else { return }
            pending.removeAll { $0.page == page }
            if active?.page != page || active?.width != width { pending.append((page, width)) }
            requestNext()
        }
        view.onInverse = { [weak self] page, point in
            guard let self, let revision, currentFrames.contains(page) else { return }
            awaitingInverse = true
            process?.send([["preview-inverse", revision, sequence, page, point.x, point.y]])
        }
    }

    func start(executable: URL, tectonic: URL, sources: [URL: String], projectRoot: URL? = nil) {
        buffers = sources
        let references = LiveBibliography(target: target, root: projectRoot ?? target.deletingLastPathComponent(),
                                          engine: tectonic)
        bibliography = references
        references.onUpdate = { [weak self] text in self?.setBibliography(text) }
        references.onFailure = { [weak self] in
            self?.bibliographyWarning = "Bibliography update failed. Press ⌘R for diagnostics."
            self?.onChange?()
        }
        references.update(sources)
        startup = Task { [weak self] in
            let supported = await Task.detached { Self.supportsPreview(executable) }.value
            guard !Task.isCancelled, let self else { return }
            guard supported else {
                onFailure?("Choose a headless TeXpresso build with preview protocol 1 in Build → Choose TeXpresso…")
                return
            }
            let engine = TeXpressoProcess(executable: executable, tectonic: tectonic, target: target,
                onMessage: { [weak self] sender, message, body in
                    guard let self, process === sender else { return }
                    receive(message, body: body)
                }, onExit: { [weak self] sender, reason in
                    guard let self, process === sender else { return }
                    onFailure?(reason)
                })
            do {
                try engine.start()
                process = engine
                synchronize(reset: true)
            } catch {
                onFailure?(error.localizedDescription)
            }
        }
    }

    func stop() {
        startup?.cancel()
        bibliography = nil
        process?.stop()
        process = nil
        view.removeFromSuperview()
    }

    func update(_ sources: [URL: String], rescan: Bool) {
        let previous = buffers
        buffers = sources
        bibliography?.update(sources)
        guard process != nil else { return }
        synchronize(previous: previous, rescan: rescan)
    }

    private func setBibliography(_ text: String?) {
        let wasWarning = bibliographyWarning != nil
        bibliographyWarning = nil
        if wasWarning { onChange?() }
        guard text != bibliographyText else { return }
        bibliographyText = text
        guard process != nil else { return }
        // Re-opening a VFS entry replaces it without exposing a stale disk copy.
        // A project that no longer uses a database can use its own .bbl again.
        let replacement = text ?? buffers[bibliographyFile]
        let command: [Any] = replacement.map { ["open", bibliographyPath, $0] } ?? ["close", bibliographyPath]
        sendChanges([command, ["rerun-once"]])
    }

    private func synchronize(previous: [URL: String] = [:], rescan: Bool = false, reset: Bool = false) {
        var commands: [[Any]] = []
        if reset { commands.append(["rerun", true]) }
        if reset, let bibliographyText { commands.append(["open", bibliographyPath, bibliographyText]) }
        for file in previous.keys where buffers[file] == nil {
            if file == bibliographyFile && bibliographyText != nil { continue }
            commands.append(["close", SharedProjectStore.canonicalPath(file)])
        }
        for (file, text) in buffers {
            if file == bibliographyFile && bibliographyText != nil { continue }
            if let before = previous[file] {
                if let edit = Self.delta(from: before, to: text) {
                    commands.append(["change", SharedProjectStore.canonicalPath(file), edit.offset, edit.length, edit.text])
                }
            } else {
                commands.append(["open", SharedProjectStore.canonicalPath(file), text])
            }
        }
        if rescan { commands.append(["rescan"]) }
        guard !commands.isEmpty else { return }
        sendChanges(commands)
    }

    private func sendChanges(_ changes: [[Any]]) {
        // Older revisions may still be in the output pipe when an edit is sent.
        sequence += 1
        invalidate()
        lastError = nil
        process?.send(changes + [["preview-barrier", sequence]])
    }

    /// TeXpresso counts UTF-8 bytes. Keep splice boundaries on Unicode scalars.
    nonisolated static func delta(from old: String, to new: String) -> (offset: Int, length: Int, text: String)? {
        var before = old, after = new
        return before.withUTF8 { a in
            after.withUTF8 { b in
                let limit = min(a.count, b.count)
                var start = 0
                while start < limit && a[start] == b[start] { start += 1 }
                if start == a.count && start == b.count { return nil }
                while start > 0 && start < b.count && b[start] & 0xc0 == 0x80 { start -= 1 }
                var suffix = 0
                while suffix < limit - start && a[a.count - suffix - 1] == b[b.count - suffix - 1] { suffix += 1 }
                while suffix > 0 && b[b.count - suffix] & 0xc0 == 0x80 { suffix -= 1 }
                let text = String(decoding: b[start..<(b.count - suffix)], as: UTF8.self)
                return (start, a.count - start - suffix, text)
            }
        }
    }

    func show(file: URL, line: Int) {
        forward = (file, line)
        sendForwardIfReady()
    }

    private func sendForwardIfReady() {
        guard let forward, revision != nil, !currentFrames.isEmpty else { return }
        self.forward = nil
        process?.send([["synctex-forward", SharedProjectStore.canonicalPath(forward.file), forward.line]])
    }

    private func invalidate() {
        revision = nil
        active = nil
        pending.removeAll()
        currentFrames.removeAll()
        awaitingInverse = false
    }

    private func requestNext() {
        // The engine only retains one pending foreground request at a time.
        guard let revision, active == nil else { return }
        while !pending.isEmpty {
            let (page, width) = pending.removeFirst()
            guard view.wantsPage(page), !complete || page < pageCount else { continue }
            serial += 1
            active = (serial, page, width)
            process?.send([["preview-render", serial, page, width, revision, sequence]])
            return
        }
    }

    private func receive(_ message: [Any], body: Data?) {
        guard let name = message.first as? String else { return }
        switch name {
        case "reset-sync":
            synchronize(reset: true)
        case "append":
            if message.count >= 3, message[1] as? String == "out", let text = message.last as? String,
               let error = text.split(separator: "\n").first(where: { $0.hasPrefix("! ") }) {
                lastError = String(error.dropFirst(2).prefix(200))
            }
        case "preview-invalidated":
            if message.count >= 3, message[2] as? Int == sequence { invalidate() }
        case "preview-state":
            guard message.count >= 5, message[2] as? Int == sequence, let version = message[1] as? Int,
                  let count = message[3] as? Int, count >= 0, let finished = message[4] as? Bool else { return }
            let changed = version != revision
            if changed {
                invalidate()
                revision = version
            }
            pageCount = count
            complete = finished
            if !finished || count > 0 { view.updateCount(count, complete: finished) }
            if changed { view.invalidatePages() }
            if finished && count == 0 { previewWarning = lastError ?? "No pages produced. Press ⌘R for diagnostics." }
            onChange?()
        case "preview-image":
            guard message.count >= 2, let info = message[1] as? [String: Any], let active,
                  info["requestId"] as? Int == active.id, info["revision"] as? Int == revision,
                  info["sequence"] as? Int == sequence, info["page"] as? Int == active.page else { return }
            self.active = nil
            defer { requestNext() }
            guard let body, let image = NSImage(data: body),
                  let bounds = info["bounds"] as? [Double], bounds.count == 4,
                  bounds[2] > bounds[0], bounds[3] > bounds[1] else {
                previewWarning = "Could not display the TeXpresso page."
                onChange?()
                return
            }
            currentFrames.insert(active.page)
            view.display(image, page: active.page, bounds: CGRect(x: bounds[0], y: bounds[1],
                         width: bounds[2] - bounds[0], height: bounds[3] - bounds[1]))
            hasFrame = true
            previewWarning = lastError
            sendForwardIfReady()
            onChange?()
        case "preview-retry", "preview-error":
            guard let active, message.count >= 2, message[1] as? Int == active.id else { return }
            self.active = nil
            if name == "preview-retry" {
                view.invalidatePages()
            } else if !complete || active.page < pageCount {
                previewWarning = lastError ?? "Preview unavailable. Press ⌘R for diagnostics."
                onChange?()
            }
            requestNext()
        case "preview-stopped":
            guard message.count >= 4, message[1] as? Int == revision, message[2] as? Int == sequence,
                  let available = message[3] as? Int else { return }
            pageCount = max(0, available)
            complete = true
            previewWarning = lastError ?? "Preview stopped. Correct the source or press ⌘R for diagnostics."
            if pageCount > 0 { view.updateCount(pageCount, complete: true) }
            onChange?()
        case "preview-forward":
            guard message.count >= 6, message[1] as? Int == revision, message[2] as? Int == sequence,
                  let page = message[3] as? Int, page >= 0, let x = message[4] as? Double,
                  let y = message[5] as? Double else { return }
            view.go(to: page, point: CGPoint(x: x, y: y))
        case "synctex":
            guard awaitingInverse, message.count >= 3, let path = message[1] as? String,
                  let line = message[2] as? Int, line > 0 else { return }
            awaitingInverse = false
            let file = URL(fileURLWithPath: path, relativeTo: target.deletingLastPathComponent()).absoluteURL
            onInverse?(ProjectBuildSession.normalized(file), line)
        default: break
        }
    }
}
