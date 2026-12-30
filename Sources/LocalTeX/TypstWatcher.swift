import AppKit
import CoreGraphics

/// One long-lived Typst process per live build target. Disk and process events
/// share a serial queue so a new snapshot cannot interleave with PDF publication.
final class TypstWatcher: @unchecked Sendable {
    enum Event {
        case preview(CompilationResult)
        case problems(String, [BuildDiagnostic])
        case stopped(Error)
    }

    private let queue = DispatchQueue(label: "PageQuoin.TypstWatch", qos: .userInitiated)
    private let run = CompilationRun()
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("PageQuoin-Typst-\(UUID())", isDirectory: true)
    private let project: TypstWatchProject
    private let projectRoot: URL?
    private let target: URL?
    private let engineURL: URL?
    private let notify: @MainActor (TypstWatcher, Event, Int) -> Void
    private var terminationObserver: NSObjectProtocol?
    private var process: Process?
    private var export: Result<SiblingPDFExport, Error>?
    private var pipe: Pipe?
    private var pendingReport: DispatchWorkItem?
    private var output = Data()
    private var revision = 0
    private var renderingRevision = 0
    private var initialPreviewOnly = true
    private var pdfURL: URL { directory.appendingPathComponent("output.pdf") }

    init(target: URL?, projectRoot: URL?, engineURL: URL?,
         notify: @escaping @MainActor (TypstWatcher, Event, Int) -> Void) {
        self.target = target
        self.projectRoot = projectRoot
        self.engineURL = engineURL
        self.notify = notify
        project = TypstWatchProject(directory: directory, target: target, projectRoot: projectRoot)
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.stop() }
    }

    deinit {
        if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
    }

    func update(source: String?, buffers: [URL: String], revision: Int, force: Bool) {
        queue.async { [self] in
            do {
                try run.checkCancellation()
                let newRevision = self.revision != revision
                self.revision = revision
                if force || newRevision { initialPreviewOnly = false }
                let main: String
                if let source {
                    main = source
                } else if let target, let decoded = ProjectTextEncoding.decode(try Data(contentsOf: target)) {
                    main = decoded.text
                } else {
                    throw CocoaError(.fileReadInapplicableStringEncoding)
                }
                if process == nil {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                            attributes: [.posixPermissions: 0o700])
                }
                // An edit followed by Undo can return to the same bytes while
                // the report for the previous revision is still in flight.
                try project.update(source: main, buffers: buffers, run: run, force: force || newRevision)
                if process == nil {
                    try launch()
                }
            } catch is CancellationError {
                return
            } catch {
                send(.stopped(error))
            }
        }
    }

    private func launch() throws {
        guard let engine = engineURL ?? TectonicCompiler.findEngine(typst: true) else {
            throw CompilationError.engineNotFound("Typst")
        }
        guard TectonicCompiler.isExecutable(engine) else { throw CompilationError.invalidEngine("Typst", engine) }
        export = target.flatMap(TectonicCompiler.siblingPDFURL(for:)).map { url in
            Result { try SiblingPDFExport(destination: url) }
        }
        let process = Process()
        process.executableURL = engine
        process.currentDirectoryURL = project.root
        process.arguments = ["watch", "--root", project.root.path, "--diagnostic-format", "short",
                             project.input.path, pdfURL.path]
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        self.pipe = pipe
        process.standardOutput = pipe
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            self?.queue.async { [weak self] in self?.receive(data) }
        }
        process.terminationHandler = { [weak self] process in
            self?.queue.async { [weak self] in
                guard let self, self.process === process else { return }
                let log = project.originalPaths(in: String(decoding: output, as: UTF8.self))
                send(.stopped(CompilationError.failed("Typst watch", status: process.terminationStatus,
                                                      log: log, diagnostics: [])))
            }
        }
        try run.start(process)
        self.process = process
    }

    private func receive(_ data: Data) {
        guard process != nil else { return }
        output.append(data)
        if output.count > 512 * 1024 { output.removeFirst(output.count - 512 * 1024) }
        // The status and short diagnostics can arrive in separate pipe reads.
        pendingReport?.cancel()
        let report = DispatchWorkItem { [weak self] in self?.readReport() }
        pendingReport = report
        queue.asyncAfter(deadline: .now() + .milliseconds(25), execute: report)
    }

    private func readReport() {
        let text = String(decoding: output, as: UTF8.self)
        let lines = text.split(whereSeparator: \.isNewline)
        guard let status = lines.lastIndex(where: { $0.hasPrefix("[") && $0.contains("] compil") }) else { return }
        let line = lines[status]
        if line.contains("] compiling") {
            renderingRevision = revision
            output.removeAll(keepingCapacity: true)
            return
        }
        if lines[..<status].contains(where: { $0.hasPrefix("[") && $0.contains("] compiling") }) {
            renderingRevision = revision
        }
        output.removeAll(keepingCapacity: true)
        guard renderingRevision == revision else { return }
        // Opening a project needs a live frame, not a new sibling PDF. Later
        // watch reports can also come from an included file changing on disk.
        let destination = initialPreviewOnly ? nil : export
        initialPreviewOnly = false
        let log = project.originalPaths(in: lines[status...].joined(separator: "\n"))
        let root = projectRoot ?? target?.deletingLastPathComponent() ?? project.root
        let diagnostics = TypstDiagnostics(target: target, root: root).parse(output: log)
        if line.contains("error") || diagnostics.contains(where: { $0.severity == .error }) {
            send(.problems(log, diagnostics))
            return
        }
        do {
            let data = try Data(contentsOf: pdfURL)
            guard let provider = CGDataProvider(data: data as CFData),
                  let pdf = CGPDFDocument(provider), pdf.numberOfPages > 0 else {
                throw CompilationError.missingPDF("Typst", log: log, diagnostics: diagnostics)
            }
            let result = try TectonicCompiler.result(pdf: data, log: log, diagnostics: diagnostics,
                                                     syncTeX: nil, export: destination, run: run)
            send(.preview(result))
        } catch is CancellationError {
            return
        } catch {
            send(.problems(error.localizedDescription, [.init(severity: .error, message: error.localizedDescription)]))
        }
    }

    private func send(_ event: Event) {
        DispatchQueue.main.async { [weak self, revision] in
            guard let self else { return }
            notify(self, event, revision)
        }
    }

    func stop() {
        run.cancel()
        queue.sync {
            pendingReport?.cancel()
            pipe?.fileHandleForReading.readabilityHandler = nil
            pipe = nil
            process?.terminationHandler = nil
            process = nil
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
