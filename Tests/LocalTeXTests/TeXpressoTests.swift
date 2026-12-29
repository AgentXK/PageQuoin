import AppKit
import Testing
@testable import LocalTeX

struct TeXpressoTests {
    @Test func byteEditsPreserveUnicode() throws {
        let samples = ["", "a", "x\r\ny", "x\ny", "é", "e\u{301}", "章节一", "章节二", "🌙✨", "🌟✨", "🌙✨。"]
        for before in samples {
            for after in samples {
                let edit = TeXpressoPreview.delta(from: before, to: after)
                if before.utf8.elementsEqual(after.utf8) {
                    #expect(edit == nil)
                    continue
                }
                let change = try #require(edit)
                var data = Data(before.utf8)
                data.replaceSubrange(change.offset..<(change.offset + change.length), with: change.text.utf8)
                #expect(data == Data(after.utf8))
            }
        }
    }

    @Test @MainActor func visiblePagesOnly() {
        _ = NSApplication.shared
        let view = TeXpressoView(frame: CGRect(x: 0, y: 0, width: 530, height: 420))
        var requested = Set<Int>()
        view.onPageRequest = { page, _ in requested.insert(page) }
        view.layoutSubtreeIfNeeded()
        view.updateCount(600, complete: true)
        #expect(requested == [0])
        view.go(to: 299)
        #expect(view.currentPage == 299)
        let position = view.contentView.bounds.origin
        requested.removeAll()
        view.updateCount(0, complete: false)
        view.invalidatePages()
        #expect(requested == [299])
        #expect(view.contentView.bounds.origin == position)
        view.updateCount(1, complete: true)
        #expect(view.currentPage == 0)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PAGEQUOIN_TEST_TEXPRESSO"] == "1"))
    @MainActor func headlessPreviewUpdatesWithoutSaving() async throws {
        _ = NSApplication.shared
        let executable = try #require(TeXpressoPreview.findEngine())
        let tectonic = try #require(TectonicCompiler.findEngine())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TeXpresso 测试 \(UUID())")
        let file = directory.appendingPathComponent("main.tex")
        let child = directory.appendingPathComponent("parts/child.tex")
        try FileManager.default.createDirectory(at: child.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = "\\documentclass{article}\n\\begin{document}\n\\input{parts/child.tex}\n\\end{document}\n"
        let original = "First page.\n"
        try source.write(to: file, atomically: true, encoding: .utf8)
        try original.write(to: child, atomically: true, encoding: .utf8)

        let live = TeXpressoPreview(target: file)
        defer { live.stop() }
        live.view.frame = CGRect(x: 0, y: 0, width: 480, height: 720)
        live.view.layoutSubtreeIfNeeded()
        var failure: String?
        live.onFailure = { failure = $0 }
        func waitForPageCount(_ count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(30)
            while (!live.hasFrame || live.pageCount != count || !live.complete) && failure == nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            try #require(failure == nil)
            try #require(live.hasFrame && live.complete && live.pageCount == count)
        }
        live.start(executable: executable, tectonic: tectonic, sources: [file: source, child: original])
        try await waitForPageCount(1)
        live.update([file: source, child: "First page.\\newpage Second page.\n"], rescan: false)
        try await waitForPageCount(2)
        #expect(try String(contentsOf: child, encoding: .utf8) == original)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)) == ["main.tex", "parts"])
    }
}
