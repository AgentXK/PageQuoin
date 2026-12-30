import AppKit
import Testing
@testable import LocalTeX

struct EditorNavigationTests {
    @Test func historyTracksActualJumpsAndReopens() throws {
        let files = FileManager.default
        let root = ProjectHistory.normalized(files.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let paper = root.appendingPathComponent("paper.tex")
        let bib = root.appendingPathComponent("source.bib")
        for file in [paper, bib] { try Data().write(to: file) }
        let first = SourceNavigation.Location(file: paper, position: .init(caretOffset: 1, scrollY: 0,
            caretWasVisible: true, upstreamAffinity: nil))
        let second = SourceNavigation.Location(file: paper, position: .init(caretOffset: 203, scrollY: 124,
            caretWasVisible: true, upstreamAffinity: nil), selectionLength: 9)
        let citation = SourceNavigation.Location(file: bib, position: nil)
        var history = SourceNavigation()
        history.rememberJump(from: first, to: first)
        #expect(!history.canGo(.back))
        history.rememberJump(from: first, to: second)
        history.rememberJump(from: second, to: citation)
        let previous = history.begin(.back, from: citation, in: root)
        #expect(previous == second)
        #expect(!history.canGo(.back))
        history.finish(.back, from: citation, succeeded: true)
        let next = history.begin(.forward, from: second, in: root)
        #expect(next == citation)
        history.finish(.forward, from: second, succeeded: true)
        _ = history.begin(.back, from: citation, in: root)
        history.finish(.back, from: citation, succeeded: true)
        history.rememberJump(from: second, to: first)
        #expect(!history.canGo(.forward))
        history.rememberClosed(second)
        history.rememberClosed(citation)
        try files.removeItem(at: bib)
        let reopened = history.begin(.reopen, from: nil, in: root)
        #expect(reopened == second)
        history.finish(.reopen, from: nil, succeeded: true)
        #expect(!history.canGo(.reopen))
    }

    @Test @MainActor func unicodeCaretAndSelection() throws {
        _ = NSApplication.shared
        let controller = SourceEditorController()
        controller.source = "First\r\n中文🌊e\u{301}Wave\nEnd"
        let selection = (controller.source as NSString).range(of: "Wave")
        controller.reveal(selection)
        #expect(controller.caretInfo?.title == "Ln 2, Col 5  ·  4 selected")
        #expect(controller.searchSelection == "Wave")
        let position = try #require(controller.editorPosition)
        controller.goToLine(3)
        #expect(controller.caretInfo?.title == "Ln 3, Col 1")
        controller.restoreEditorPosition(position, selectionLength: selection.length)
        #expect(controller.searchSelection == "Wave")
        controller.reveal(NSRange(location: 0, length: controller.source.utf16.count))
        #expect(controller.searchSelection.isEmpty)
        #expect(controller.caretInfo?.title.hasSuffix("3 lines") == true)
    }

    @Test @MainActor func highlightSplitAndMergedLines() async throws {
        _ = NSApplication.shared
        let editor = SourceEditorController()
        editor.source = "中文\n% comment \\cite{a}\n\\section{Final}"
        let text = try #require((editor.view as? NSScrollView)?.documentView as? NSTextView)
        let layout = try #require(text.layoutManager)
        func color(_ token: String) -> NSColor? {
            let index = (editor.source as NSString).range(of: token).location
            guard index != NSNotFound else { return nil }
            return layout.temporaryAttribute(.foregroundColor, atCharacterIndex: index, effectiveRange: nil) as? NSColor
        }
        try await Task.sleep(for: .milliseconds(180))
        #expect(color("cite") == AppPalette.syntaxComment)
        let start = (editor.source as NSString).range(of: "\\cite").location
        text.insertText("\n", replacementRange: NSRange(location: start, length: 0))
        try await Task.sleep(for: .milliseconds(180))
        #expect(color("cite") == AppPalette.syntaxCommand)
        #expect(color("comment") == AppPalette.syntaxComment)
        text.insertText("", replacementRange: NSRange(location: start, length: 1))
        text.insertText("🌊", replacementRange: NSRange(location: 0, length: 2))
        try await Task.sleep(for: .milliseconds(180))
        #expect(color("cite") == AppPalette.syntaxComment)
        #expect(color("section") == AppPalette.syntaxCommand)
        editor.usesLaTeXSyntax = false
        editor.usesBibTeXSyntax = true
        editor.source = "@book{testkey, author={Smith, John}, title={Waves}}"
        try await Task.sleep(for: .milliseconds(180))
        #expect(color("@book") == AppPalette.syntaxCommand)
        #expect(color("testkey") == AppPalette.syntaxMath)
        #expect(color("Smith") == nil)
        #expect(color("title") == AppPalette.syntaxArgument)
    }
}
