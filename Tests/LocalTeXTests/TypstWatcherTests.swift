import Foundation
import Testing
@testable import LocalTeX

struct TypstWatcherTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PAGEQUOIN_TEST_TYPST"] == "1"))
    @MainActor func openingOnlyPreviewsUntilBuildOrEdit() async throws {
        let engine = try #require(TectonicCompiler.findEngine(typst: true))
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let main = root.appendingPathComponent("main.typ")
        let pdf = root.appendingPathComponent("main.pdf")
        let source = "= First edition"
        try source.write(to: main, atomically: true, encoding: .utf8)
        let original = Data("Existing export".utf8)
        try original.write(to: pdf)

        var preview: CompilationResult?
        var failure: String?
        let watcher = TypstWatcher(target: main, projectRoot: root, engineURL: engine) { _, event, _ in
            switch event {
            case .preview(let result): preview = result
            case .problems(let report, _): failure = report
            case .stopped(let error): failure = error.localizedDescription
            }
        }
        defer { watcher.stop() }
        func update(_ text: String, revision: Int, force: Bool = false) async throws -> CompilationResult {
            preview = nil
            watcher.update(source: text, buffers: [:], revision: revision, force: force)
            let deadline = ContinuousClock.now + .seconds(10)
            while preview == nil && failure == nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            try #require(failure == nil)
            return try #require(preview)
        }

        let initial = try await update(source, revision: 0)
        #expect(initial.pdfData.starts(with: "%PDF-".utf8))
        #expect(initial.exportedPDF == nil)
        #expect(try Data(contentsOf: pdf) == original)
        let manual = try await update(source, revision: 0, force: true)
        #expect(manual.exportedPDF != nil)
        #expect(try Data(contentsOf: pdf) == manual.pdfData)
        let edited = try await update("= Second edition", revision: 1)
        #expect(edited.pdfData != manual.pdfData)
        #expect(try Data(contentsOf: pdf) == edited.pdfData)
    }
}
