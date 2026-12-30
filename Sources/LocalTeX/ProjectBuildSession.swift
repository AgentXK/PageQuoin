import AppKit
import PDFKit

@MainActor
final class ProjectBuildSession {
    enum Phase {
        case ready
        case building
        case stopping
        case stopped
        case complete
        case outdated
        case failed
    }

    struct Preview {
        let data: Data
        let document: PDFDocument
        let syncTeX: SyncTeXMap?
    }

    private static let sessions = NSMapTable<NSString, ProjectBuildSession>(keyOptions: .strongMemory,
                                                                           valueOptions: .weakMemory)
    private static let mainKey = "ProjectMainDocuments"
    private static let autoKey = "AutomaticBuildTargets"
    private static let pausedTeXKey = "PausedTeXpressoTargets"
    private let workspaces = NSHashTable<WorkspaceController>.weakObjects()
    private weak var untitledDocument: TeXDocument?
    private let root: URL?
    let target: URL?
    let isTypst: Bool
    var engineName: String { isTypst ? "Typst" : "Tectonic" }
    var isTypstLive: Bool { isTypst && automatic }
    private var watchesSources: Bool { isTypstLive || liveTeX != nil }
    private(set) var liveTeX: TeXpressoPreview?
    private(set) var liveTeXFailure: String?
    private var liveUpdate: Task<Void, Never>?
    private var rescanRequested = false

    private var compileTask: Task<Void, Never>?
    private var automaticTask: Task<Void, Never>?
    private var watcher: TypstWatcher?
    private var compileAgain = false
    private var revision = 0
    private var sharedPreviewVersion: BuildArtifactStore.SharedPreview?
    private(set) var phase = Phase.ready
    private(set) var preview: Preview?
    private(set) var log = "No build log yet."
    private(set) var exportedPDF: URL?
    private(set) var pdfExportWarning: String?
    private(set) var diagnostics: [BuildDiagnostic] = []
    private(set) var automatic = false
    var isBuilding: Bool { phase == .building || phase == .stopping }

    private init(root: URL?, target: URL?, untitledDocument: TeXDocument? = nil) {
        self.root = root
        self.target = target
        isTypst = target.map { ProjectFileKind.detect(for: $0) == .typst } ?? (untitledDocument?.kind == .typst)
        automatic = isTypst
        if let target {
            automatic = UserDefaults.standard.dictionary(forKey: Self.autoKey)?[target.path] as? Bool ?? isTypst
        } else {
            self.untitledDocument = untitledDocument
        }
    }

    deinit {
        liveUpdate?.cancel()
        automaticTask?.cancel()
        compileTask?.cancel()
        watcher?.stop()
    }

    static func shared(root: URL?, target: URL) -> ProjectBuildSession {
        let root = root.map(normalized)
        let target = normalized(target)
        let key = "\(root?.path ?? "")\u{0}\(target.path)" as NSString
        if let existing = sessions.object(forKey: key) { return existing }
        let session = ProjectBuildSession(root: root, target: target)
        sessions.setObject(session, forKey: key)
        session.refreshSharedPreview()
        return session
    }

    static func untitled(document: TeXDocument) -> ProjectBuildSession {
        ProjectBuildSession(root: nil, target: nil, untitledDocument: document)
    }

    static func normalized(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    static func contains(_ file: URL, in root: URL) -> Bool {
        let components = root.pathComponents
        return file.pathComponents.count > components.count && file.pathComponents.starts(with: components)
    }

    static func mainFile(in folder: URL?, for source: URL? = nil) -> URL? {
        guard let folder else { return nil }
        return selectedMainFile(in: folder) ?? automaticMainFile(in: folder, for: source)
    }

    static func selectedMainFile(in folder: URL) -> URL? {
        let root = normalized(folder)
        let shared = SharedProjectStore()
        if let selection = shared.mainSelection(for: root) {
            return selection.selectedMain.flatMap { buildSource(root.appendingPathComponent($0), in: root) }
        }
        guard shared.usesDefaultDirectory,
              let saved = UserDefaults.standard.dictionary(forKey: mainKey)?[root.path] as? String,
              let file = buildSource(URL(fileURLWithPath: saved), in: root) else { return nil }
        try? shared.saveMain(file, in: root, ifMissing: true)
        return file
    }

    static func automaticMainFile(in folder: URL, for source: URL? = nil) -> URL? {
        let root = normalized(folder)
        let kind = source.flatMap(ProjectFileKind.detect(for:))
        if kind == .typst {
            return buildSource(root.appendingPathComponent("main.typ"), in: root)
                ?? source.flatMap { buildSource($0, in: root) }
        }
        if let main = buildSource(root.appendingPathComponent("main.tex"), in: root) { return main }
        let files = topLevelBuildSources(in: root)
        if let main = files.first(where: { ProjectFileKind.detect(for: $0) == .latex && declaresDocumentClass($0) }) {
            return main
        }
        guard kind != .latex else { return nil }
        let typstFiles = files.filter { ProjectFileKind.detect(for: $0) == .typst }
        return typstFiles.first { $0.lastPathComponent.lowercased() == "main.typ" }
            ?? (typstFiles.count == 1 ? typstFiles.first : nil)
    }

    static func topLevelBuildSources(in folder: URL) -> [URL] {
        let root = normalized(folder)
        let files = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                                                 options: .skipsHiddenFiles)
        let sources = Set((files ?? []).compactMap { buildSource($0, in: root) })
        return sources.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    @discardableResult
    static func setMainFile(_ file: URL?, in folder: URL) -> Bool {
        let root = normalized(folder)
        let selected = file.flatMap { buildSource($0, in: root) }
        guard file == nil || selected != nil else { return false }
        let shared = SharedProjectStore()
        do { try shared.saveMain(selected, in: root) }
        catch { return false }
        guard shared.usesDefaultDirectory else { return true }
        var settings = UserDefaults.standard.dictionary(forKey: mainKey) ?? [:]
        settings[root.path] = selected?.path
        UserDefaults.standard.set(settings, forKey: mainKey)
        return true
    }

    private static func buildSource(_ url: URL, in root: URL) -> URL? {
        guard let kind = ProjectFileKind.detect(for: url), kind.isBuildSource else { return nil }
        let file = normalized(url)
        guard contains(file, in: root), ProjectFileKind.detect(for: file) == kind,
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return file
    }

    private static func declaresDocumentClass(_ file: URL) -> Bool {
        guard let input = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? input.close() }
        // The declaration normally appears at the top. Bound I/O when auto-detecting large projects.
        guard let data = try? input.read(upToCount: 64 * 1024) else { return false }
        let source = ProjectTextEncoding.decode(data)?.text ?? String(decoding: data, as: UTF8.self)
        var scanner = TeXScanner(source)
        while let command = scanner.nextCommand() {
            if command == "documentclass" { return true }
            if command == "begin" {
                scanner.skipTrivia()
                if let range = scanner.readGroup(), scanner.source.substring(with: range) == "document" { return false }
            }
        }
        return false
    }

    static func openSources(in folder: URL, editedOnly: Bool = false) -> [URL: String] {
        let root = normalized(folder)
        var sources: [URL: String] = [:]
        for case let document as TeXDocument in NSDocumentController.shared.documents {
            guard document.kind.isEditable, !editedOnly || document.isDocumentEdited,
                  let location = document.fileURL else { continue }
            let file = normalized(location)
            if contains(file, in: root) { sources[file] = document.source }
        }
        return sources
    }

    static func sourceDidChange(in document: TeXDocument?, primary: ProjectBuildSession?, liveOnly: Bool = false) {
        if !liveOnly || primary?.watchesSources == true { primary?.sourceDidChange() }
        guard let url = document?.fileURL, let sessions = sessions.objectEnumerator() else { return }
        let file = normalized(url)
        for case let session as ProjectBuildSession in sessions.allObjects {
            if liveOnly && !session.watchesSources { continue }
            if let kind = document?.kind, kind.isBuildSource, session.isTypst != (kind == .typst) { continue }
            if session !== primary, let root = session.root, contains(file, in: root) {
                session.sourceDidChange()
            }
        }
    }

    static func sourcesDidChange(in folder: URL) {
        let root = normalized(folder)
        for case let session as ProjectBuildSession in sessions.objectEnumerator()?.allObjects ?? [] {
            if session.root == root { session.sourceDidChange() }
        }
    }

    func attach(_ workspace: WorkspaceController) {
        let first = workspaces.allObjects.isEmpty
        workspaces.add(workspace)
        if first, !isTypst, !automatic, let target, TeXpressoPreview.findEngine() != nil,
           UserDefaults.standard.stringArray(forKey: Self.pausedTeXKey)?.contains(target.path) != true {
            startTeXpresso()
        }
        workspace.buildDidChange(self)
        if isTypstLive && watcher == nil { updateWatch() }
    }

    func detach(_ workspace: WorkspaceController) {
        workspaces.remove(workspace)
        if workspaces.allObjects.isEmpty {
            stopWatch()
            stopTeXpresso()
        }
    }

    func refreshSharedPreview() {
        guard watcher == nil, !isBuilding, let target,
              let saved = BuildArtifactStore.shared.sharedPreview(target: target),
              saved != sharedPreviewVersion,
              let data = try? Data(contentsOf: saved.url, options: .mappedIfSafe),
              data.starts(with: "%PDF-".utf8) else { return }
        if data == preview?.data {
            sharedPreviewVersion = saved
            return
        }
        guard let document = PDFDocument(data: data), document.pageCount > 0 else { return }
        sharedPreviewVersion = saved
        preview = Preview(data: data, document: document, syncTeX: nil)
        publish()
    }

    func keepPreview(from previous: ProjectBuildSession) {
        guard phase == .ready, let published = previous.preview else { return }
        preview = Preview(data: published.data, document: published.document, syncTeX: nil)
        log = "The source file moved. Compile again to update the preview."
        phase = .outdated
        publish()
    }

    private func sourceDidChange() {
        revision += 1
        if liveTeX != nil { scheduleTeXpresso() }
        if phase == .complete && !isTypstLive {
            phase = .outdated
            publish()
        }
        if automatic { scheduleBuild() }
    }

    func toggleAutomatic() {
        if liveTeX != nil { setTeXpresso(false) }
        liveTeXFailure = nil
        setAutomatic(!automatic)
        publish()
    }

    private func setAutomatic(_ enabled: Bool) {
        automatic = enabled
        if let target {
            var settings = UserDefaults.standard.dictionary(forKey: Self.autoKey) ?? [:]
            if automatic == isTypst { settings.removeValue(forKey: target.path) }
            else { settings[target.path] = automatic }
            UserDefaults.standard.set(settings, forKey: Self.autoKey)
        }
        if isTypstLive {
            updateWatch(force: true)
        } else if automatic {
            scheduleBuild()
        } else {
            stopWatch()
            automaticTask?.cancel()
            automaticTask = nil
            compileAgain = false
        }
    }

    private func scheduleBuild() {
        automaticTask?.cancel()
        compileAgain = false
        // Typst handles compilation and coalescing itself. This short pause only
        // batches writes to its private input files.
        let delay = isTypst ? 60 : 1100
        automaticTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delay))
            guard !Task.isCancelled, let self else { return }
            automaticTask = nil
            if isTypstLive { updateWatch() }
            else if compileTask == nil { compile() }
            else { compileAgain = true }
        }
    }

    func restartTypstPreview() {
        guard isTypstLive else { return }
        stopWatch()
        updateWatch()
    }

    func refreshWatchFiles() {
        if isTypstLive && watcher != nil { scheduleBuild() }
        if liveTeX != nil { scheduleTeXpresso(rescan: true) }
    }

    func toggleTeXpresso() {
        setTeXpresso(liveTeX == nil)
        publish()
    }

    private func setTeXpresso(_ enabled: Bool) {
        guard !isTypst, let target else { return }
        let defaults = UserDefaults.standard
        var paused = Set(defaults.stringArray(forKey: Self.pausedTeXKey) ?? [])
        if !enabled {
            paused.insert(target.path)
            stopTeXpresso()
        } else {
            paused.remove(target.path)
            if automatic { setAutomatic(false) }
            startTeXpresso()
        }
        defaults.set(Array(paused), forKey: Self.pausedTeXKey)
    }

    func restartTeXpresso() {
        guard liveTeX != nil || liveTeXFailure != nil else { return }
        stopTeXpresso()
        startTeXpresso()
        publish()
    }

    private func startTeXpresso() {
        guard let target, !isTypst, !automatic, liveTeX == nil else { return }
        liveTeXFailure = nil
        guard let executable = TeXpressoPreview.findEngine() else {
            liveTeXFailure = "Install the TeXpresso runtime or use Build → Choose TeXpresso…"
            return
        }
        let selected = UserDefaults.standard.string(forKey: AppDelegate.enginePathKey).map { URL(fileURLWithPath: $0) }
        guard let tectonic = selected ?? TectonicCompiler.findEngine(),
              FileManager.default.isExecutableFile(atPath: tectonic.path) else {
            liveTeXFailure = "TeXpresso needs Tectonic. Use Build → Choose Tectonic…"
            return
        }
        let live = TeXpressoPreview(target: target)
        liveTeX = live
        live.onFailure = { [weak self, weak live] reason in
            guard let self, liveTeX === live else { return }
            stopTeXpresso()
            liveTeXFailure = reason
            publish()
        }
        live.start(executable: executable, tectonic: tectonic,
                   sources: Self.openSources(in: root ?? target.deletingLastPathComponent()), projectRoot: root)
        if compileTask != nil { live.bibliography?.beginExport() }
    }

    private func stopTeXpresso() {
        liveUpdate?.cancel()
        liveUpdate = nil
        rescanRequested = false
        liveTeX?.stop()
        liveTeX = nil
    }

    private func scheduleTeXpresso(rescan: Bool = false) {
        rescanRequested = rescanRequested || rescan
        liveUpdate?.cancel()
        liveUpdate = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(65))
            guard !Task.isCancelled, let self, let target, let liveTeX else { return }
            liveTeX.update(Self.openSources(in: root ?? target.deletingLastPathComponent()), rescan: rescanRequested)
            rescanRequested = false
        }
    }

    private func stopWatch() {
        guard let watcher else { return }
        self.watcher = nil
        watcher.stop()
        if phase == .building { phase = .stopped }
    }

    private func updateWatch(force: Bool = false) {
        guard isTypstLive, !workspaces.allObjects.isEmpty else { return }
        if compileTask != nil {
            compileAgain = true
            return
        }
        if watcher == nil {
            let engine = UserDefaults.standard.string(forKey: AppDelegate.typstPathKey)
                .map { URL(fileURLWithPath: $0) }
            watcher = TypstWatcher(target: target, projectRoot: root, engineURL: engine) { [weak self] sender, event, version in
                guard let self, watcher === sender else { return }
                switch event {
                case let .preview(result):
                    guard version == revision else { return }
                    finish(result, revision: version)
                case let .problems(report, issues):
                    guard version == revision else { return }
                    phase = .failed
                    log = report
                    diagnostics = issues
                    publish()
                case let .stopped(error):
                    stopWatch()
                    fail(error)
                }
            }
            phase = .building
            log = "Starting Typst live preview…"
            publish()
        }
        // An editor change can precede NSDocument's change count for the undo group.
        let buffers = root.map { Self.openSources(in: $0) } ?? [:]
        let source = target.flatMap { buffers[$0] } ?? untitledDocument?.source
        watcher?.update(source: source, buffers: buffers, revision: revision, force: force)
    }

    func stopCompilation() {
        if watcher != nil {
            toggleAutomatic()
            return
        }
        guard phase == .building, let compileTask else { return }
        automaticTask?.cancel()
        automaticTask = nil
        compileAgain = false
        phase = .stopping
        log = "Stopping \(engineName)…"
        compileTask.cancel()
        publish()
    }

    func compile() {
        guard compileTask == nil else { return }
        if isTypstLive {
            updateWatch(force: true)
            return
        }
        automaticTask?.cancel()
        automaticTask = nil
        compileAgain = false

        let target = target
        let root = root
        let unsavedSources = root.map { Self.openSources(in: $0, editedOnly: !isTypst && liveTeX == nil) } ?? [:]
        let source = NSDocumentController.shared.documents
            .compactMap { $0 as? TeXDocument }
            .first { $0.fileURL.map(Self.normalized) == target && target != nil }?.source ?? untitledDocument?.source
        let untitledTypst = isTypst && target == nil
        let engine = UserDefaults.standard.string(forKey: isTypst ? AppDelegate.typstPathKey : AppDelegate.enginePathKey)
            .map { URL(fileURLWithPath: $0) }
        let startRevision = revision
        liveTeX?.bibliography?.beginExport()
        phase = .building
        diagnostics = []
        exportedPDF = nil
        pdfExportWarning = nil
        log = "Running \(engineName)…"
        compileTask = Task { [weak self] in
            do {
                let buffer: String
                if let source {
                    buffer = source
                } else if let target {
                    buffer = try await Task.detached {
                        guard let decoded = ProjectTextEncoding.decode(try Data(contentsOf: target)) else {
                            throw CocoaError(.fileReadInapplicableStringEncoding)
                        }
                        return decoded.text
                    }.value
                } else {
                    throw CocoaError(.fileNoSuchFile)
                }
                try Task.checkCancellation()
                let result = try await TectonicCompiler.compile(source: buffer, fileURL: target, engineURL: engine,
                                                               projectRoot: root, unsavedSources: unsavedSources,
                                                               untitledTypst: untitledTypst)
                try Task.checkCancellation()
                self?.finish(result, revision: startRevision)
            } catch {
                if Task.isCancelled || error is CancellationError { self?.finishStoppedBuild() }
                else { self?.fail(error) }
            }
        }
        publish()
    }

    private func finishStoppedBuild() {
        phase = .stopped
        log = "Compilation stopped."
        finishBuild()
    }

    private func finish(_ result: CompilationResult, revision builtRevision: Int) {
        pdfExportWarning = result.pdfExportWarning
        diagnostics = result.diagnostics
        // Watch can report the same PDF more than once, e.g. after saving a buffer.
        if !isTypstLive || preview?.data != result.pdfData {
            guard let document = PDFDocument(data: result.pdfData), document.pageCount > 0 else {
                phase = .failed
                let message = "Could not open the PDF generated by \(engineName)."
                diagnostics.insert(BuildDiagnostic(severity: .error, message: message), at: 0)
                log = message + "\n\n" + result.log
                finishBuild()
                return
            }
            preview = Preview(data: result.pdfData, document: document, syncTeX: result.syncTeX)
        }
        exportedPDF = result.exportedPDF
        log = result.log.isEmpty ? "Build succeeded." : result.log
        if let exportedPDF { log += "\n\nSaved PDF to \(exportedPDF.path)." }
        if let pdfExportWarning { log += "\n\n\(pdfExportWarning)" }
        phase = builtRevision == revision ? .complete : .outdated
        finishBuild(currentResult: builtRevision == revision ? result : nil)
    }

    private func fail(_ error: Error) {
        let failure = error as? CompilationError
        let detail = failure?.log ?? ""
        diagnostics = failure?.diagnostics ?? []
        if !diagnostics.contains(where: { $0.severity == .error }) {
            diagnostics.insert(BuildDiagnostic(severity: .error, message: error.localizedDescription), at: 0)
        }
        log = detail.isEmpty ? error.localizedDescription : "\(error.localizedDescription)\n\n\(detail)"
        phase = .failed
        finishBuild()
    }

    private func finishBuild(currentResult: CompilationResult? = nil) {
        compileTask = nil
        liveTeX?.bibliography?.endExport(currentResult)
        publish()
        if compileAgain && automatic {
            compileAgain = false
            compile()
        }
    }

    private func publish() {
        for workspace in workspaces.allObjects { workspace.buildDidChange(self) }
    }

}
