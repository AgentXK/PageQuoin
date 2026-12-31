import AppKit
import PDFKit
import Testing
@testable import LocalTeX

@MainActor
struct WorkspaceAppearanceTests {
    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    @Test func settingsFontPickerCompletesAndPreviewsTypedNames() throws {
        _ = NSApplication.shared
        let saved = EditorTypography.current
        let settings = EditorSettingsController()
        defer { settings.close() }
        let views = descendants(try #require(settings.window?.contentView))
        let picker = try #require(views.compactMap { $0 as? NSComboBox }.first)
        let sample = try #require(views.compactMap { $0 as? NSTextView }.first { !$0.isEditable && !$0.string.isEmpty })
        #expect(picker.isEditable && picker.completes)
        #expect(picker.numberOfItems > 1)
        #expect(settings.comboBox(picker, completedString: "sys") == "System Monospace")

        let family = saved.family == "Menlo" ? "Helvetica" : "Menlo"
        picker.stringValue = "  \(family.lowercased())  "
        settings.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: picker))
        let font = sample.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        #expect(font?.familyName == family)
        #expect(EditorTypography.current == saved)
    }

    @Test func settingsPreviewShowsDraftSizeWithoutChangingTheDocument() throws {
        _ = NSApplication.shared
        let saved = EditorTypography.current
        let document = SourceEditorController()
        document.source = "Existing document"
        let settings = EditorSettingsController()
        defer { settings.close() }

        let views = descendants(try #require(settings.window?.contentView))
        let field = try #require(views.first { $0.accessibilityIdentifier() == "SettingsSize" } as? NSTextField)
        let sample = try #require(views.compactMap { $0 as? NSTextView }.first { !$0.isEditable && !$0.string.isEmpty })
        let source = try #require((document.view as? NSScrollView)?.documentView as? NSTextView)
        let size = saved.size == 18 ? 16 : 18
        field.integerValue = size
        settings.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))

        func pointSize(_ view: NSTextView) -> CGFloat? {
            (view.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize
        }
        #expect(pointSize(sample) == CGFloat(size))
        #expect(pointSize(source) == saved.font.pointSize)
        #expect(EditorTypography.current == saved)
    }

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
