import AppKit
import PDFKit
import Testing
@testable import LocalTeX

@MainActor
struct WorkspaceAppearanceTests {
    @Test func pageControlsStayWithinTheToolbar() throws {
        _ = NSApplication.shared
        let view = PDFView(frame: NSRect(x: 0, y: 0, width: 480, height: 540))
        let pdf = PDFDocument()
        for index in 0..<123 {
            pdf.insert(PDFPage(), at: index)
        }
        view.document = pdf
        let navigator = PDFPageNavigator(pdfView: view)
        let field = try #require(navigator.subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
        field.stringValue = "123"
        let full = navigator.intrinsicContentSize
        for width in [80, navigator.compactWidth, full.width - 1, full.width, full.width + 20] {
            navigator.setFrameSize(NSSize(width: width, height: full.height))
            navigator.layoutSubtreeIfNeeded()
            let controls = navigator.subviews.filter { !$0.isHidden }.sorted { $0.frame.minX < $1.frame.minX }
            #expect(!field.isHidden)
            #expect(field.bounds.width >= field.fittingSize.width)
            #expect(controls.allSatisfy { navigator.bounds.contains($0.frame) })
            #expect(zip(controls, controls.dropFirst()).allSatisfy { $0.frame.maxX <= $1.frame.minX })
            let arrows = controls.compactMap { $0 as? NSButton }
            if width >= navigator.compactWidth { #expect(arrows.count >= 2) }
            if width >= full.width { #expect(arrows.count == 4) }
        }
    }

    @Test func literalNamesUseTheirOwnColorWithoutTintingProse() async throws {
        _ = NSApplication.shared
        let editor = SourceEditorController()
        editor.source = #"""
        \section{Summary}
        \begin{equation}
        \Citep[see][p. 10]{river,wave} \label{eq:speed}
        \input{sections/中文} % \cite{ignored}
        \cite{unfinished
        """#
        let scroll = try #require(editor.view as? NSScrollView)
        let text = try #require(scroll.documentView as? NSTextView)
        let layout = try #require(text.layoutManager)
        try await Task.sleep(for: .milliseconds(180))
        func color(_ token: String) -> NSColor? {
            let index = (editor.source as NSString).range(of: token).location
            guard index != NSNotFound else { return nil }
            return layout.temporaryAttribute(.foregroundColor, atCharacterIndex: index, effectiveRange: nil) as? NSColor
        }
        #expect(color("Summary") == nil)
        #expect(color("Citep") == AppPalette.syntaxCommand)
        for token in ["equation", "river", "wave", "eq:speed", "中文"] {
            #expect(color(token) == AppPalette.syntaxArgument)
        }
        #expect(color("ignored") == AppPalette.syntaxComment)
        #expect(color("unfinished") == nil)
    }
}
