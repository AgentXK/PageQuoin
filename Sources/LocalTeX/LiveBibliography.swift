import Foundation

/// Compare only the commands and resources that can affect the bibliography.
/// Tectonic still interprets the original document and its style.
struct BibliographyInputs: Equatable, Sendable {
    private(set) var hasDatabase = false
    private var commands: [String] = []
    private var resources: [URL: String] = [:]

    init(target: URL, root: URL, source: String, buffers: [URL: String]) {
        var visited = Set<URL>()
        let directory = target.deletingLastPathComponent()
        func visit(_ file: URL, _ text: String, depth: Int) {
            guard depth < 48, visited.count < 512, visited.insert(file).inserted else { return }
            var scanner = TeXScanner(text)
            while let command = scanner.nextCommand() {
                if Task.isCancelled { return }
                if command == "verb" || command == "lstinline" {
                    scanner.skipInlineVerbatim(allowsOptions: command == "lstinline")
                    continue
                }
                if command == "begin" || command == "end" {
                    scanner.skipTrivia()
                    guard let range = scanner.readGroup() else { continue }
                    let environment = scanner.source.substring(with: range)
                    if command == "end" && environment == "document" { break }
                    if command == "begin", TeXScanner.verbatimEnvironments.contains(environment) {
                        scanner.skipVerbatimEnvironment(environment)
                    }
                    continue
                }
                if command == "input" || command == "include" {
                    guard let path = scanner.readPath(allowsUngrouped: command == "input") else { continue }
                    commands.append(command + "{" + path + "}")
                    let raw = URL(fileURLWithPath: path, relativeTo: directory).absoluteURL
                    let child = (raw.pathExtension.isEmpty ? raw.appendingPathExtension("tex") : raw)
                        .standardizedFileURL.resolvingSymlinksInPath()
                    guard child.pathComponents.starts(with: root.pathComponents), !visited.contains(child),
                          let content = buffers[child] ?? Self.read(child) else { continue }
                    visit(child, content, depth: depth + 1)
                    continue
                }
                let database = command == "bibliography" || command == "addbibresource"
                guard database || command == "bibliographystyle" || command == "includeonly"
                        || command.lowercased().contains("cite") else { continue }
                scanner.skipTrivia()
                _ = scanner.consume(TeXScanner.star)
                scanner.skipTrivia()
                while scanner.readGroup(optional: true) != nil { scanner.skipTrivia() }
                guard let range = scanner.readGroup() else { continue }
                if database { hasDatabase = true }
                commands.append(command + "{" + scanner.source.substring(with: range) + "}")
            }
        }
        visit(target, source, depth: 0)
        for (file, text) in buffers.sorted(by: { $0.key.path < $1.key.path }) {
            switch file.pathExtension.lowercased() {
            case "bib", "bst": resources[file] = text
            case "tex", "ltx": visit(file, text, depth: 0)
            default: break
            }
        }
    }

    static func read(_ file: URL) -> String? {
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= 32 * 1024 * 1024,
              let data = try? Data(contentsOf: file) else { return nil }
        return ProjectTextEncoding.decode(data)?.text
    }
}

/// Keeps the live bibliography separate from PDF builds. Edits coalesce before
/// scanning, and superseded snapshots can never replace a newer result.
@MainActor
final class LiveBibliography {
    private let target: URL
    private let root: URL
    private let engine: URL
    private var buffers: [URL: String] = [:]
    private var applied: BibliographyInputs?
    private var refresh: Task<Void, Never>?
    private var watcher: ProjectFileWatcher?
    private var exporting = false
    private var changedDuringExport = false
    var onUpdate: ((String?) -> Void)?
    var onFailure: (() -> Void)?

    init(target: URL, root: URL, engine: URL) {
        self.target = target
        self.root = root
        self.engine = engine
        watcher = ProjectFileWatcher(root: root, extensions: ["bib", "bst"]) { [weak self] in
            guard let self else { return }
            applied = nil
            schedule()
        }
    }

    deinit { refresh?.cancel() }

    func update(_ sources: [URL: String]) {
        buffers = sources
        schedule()
    }

    func beginExport() {
        refresh?.cancel()
        exporting = true
        changedDuringExport = false
    }

    func endExport(_ result: CompilationResult?) {
        exporting = false
        if let result, !changedDuringExport {
            onUpdate?(result.bibliography)
            schedule(recordOnly: true)
        } else {
            schedule()
        }
    }

    private func schedule(recordOnly: Bool = false) {
        if exporting {
            changedDuringExport = true
            return
        }
        refresh?.cancel()
        refresh = Task { [weak self, target, root, buffers, engine, applied] in
            if !recordOnly { try? await Task.sleep(for: .milliseconds(450)) }
            guard !Task.isCancelled else { return }
            let scan = Task.detached(priority: .utility) { () -> (String, BibliographyInputs)? in
                guard let source = buffers[target] ?? BibliographyInputs.read(target) else { return nil }
                return (source, BibliographyInputs(target: target, root: root, source: source, buffers: buffers))
            }
            let snapshot = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
            guard let (source, inputs) = snapshot, !Task.isCancelled else { return }
            if recordOnly || !inputs.hasDatabase {
                self?.applied = inputs
                if !recordOnly && applied?.hasDatabase != false { self?.onUpdate?(nil) }
                return
            }
            guard inputs != applied else { return }
            do {
                let text = try await TectonicCompiler.bibliography(source: source, target: target, root: root,
                                                                  sources: buffers, engine: engine)
                guard !Task.isCancelled else { return }
                self?.applied = inputs
                self?.onUpdate?(text)
            } catch {
                guard !Task.isCancelled else { return }
                self?.applied = nil
                self?.onFailure?()
            }
        }
    }
}
