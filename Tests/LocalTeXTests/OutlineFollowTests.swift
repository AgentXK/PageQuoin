import AppKit
import Testing
@testable import LocalTeX

@MainActor
struct OutlineFollowTests {
    private func waitFor(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(ready())
    }

    @Test func projectFollowsTheActiveSourceAndKeepsCollapsedBranches() async throws {
        _ = NSApplication.shared
        let controller = TexOutlineController()
        let scroll = try #require(controller.view.subviews.compactMap { $0 as? NSScrollView }.first)
        let outline = try #require(scroll.documentView as? NSOutlineView)
        let root = URL(fileURLWithPath: "/OutlineTests", isDirectory: true)
        let main = root.appendingPathComponent("main.tex")
        let child = root.appendingPathComponent("chapter.tex")
        let mainSource = #"\section{Main}\input{chapter}\section{End}"#
        let chapter = "🚢\n\\subsection{航速}\nBody"
        var changes: [String?] = []
        var navigations = 0
        controller.onSectionChange = { changes.append($0) }
        controller.onNavigate = { _ in navigations += 1 }
        controller.followCaret(file: child, offset: 3, lineEnd: chapter.utf16.count - 5)
        controller.update { .project(main: main, root: root, openSources: [main: mainSource, child: chapter]) }
        try await waitFor { outline.numberOfRows == 3 }
        #expect(outline.selectedRow == 1)
        let parent = try #require(outline.item(atRow: 0))
        outline.collapseItem(parent)
        #expect(outline.selectedRow == 0)
        controller.followCaret(file: child, offset: chapter.utf16.count)
        #expect(!outline.isItemExpanded(parent))
        #expect(outline.selectedRow == 0)
        outline.expandItem(parent)
        #expect(outline.selectedRow == 1)
        controller.followCaret(file: main, offset: mainSource.utf16.count)
        #expect(outline.selectedRow == 2)
        controller.followCaret(file: child, offset: 0)
        #expect(outline.selectedRow == -1)
        #expect(changes == ["航速", "End", nil])
        #expect(navigations == 0)
    }

    @Test func returnUsesRefreshedTypstTitleRange() async throws {
        _ = NSApplication.shared
        let controller = TexOutlineController()
        let scroll = try #require(controller.view.subviews.compactMap { $0 as? NSScrollView }.first)
        let outline = try #require(scroll.documentView as? NSOutlineView)
        let text = "= First\n== 子标题"
        var destination: TeXOutlineHeading?
        controller.onNavigate = { destination = $0 }
        controller.updateTypst(source: text, file: nil)
        controller.followCaret(file: nil, offset: text.utf16.count)
        try await waitFor { outline.selectedRow == 1 }
        let updated = "🚢\n" + text
        controller.updateTypst(source: updated, file: nil)
        let enter = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                  timestamp: 0, windowNumber: 0, context: nil, characters: "\r",
                                                  charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        outline.keyDown(with: enter)
        #expect(destination == nil)
        try await waitFor { destination != nil }
        #expect(destination?.range == (updated as NSString).range(of: "子标题"))
    }
}
