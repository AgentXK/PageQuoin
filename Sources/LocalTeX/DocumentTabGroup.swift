import AppKit

@MainActor
final class DocumentTabGroup: NSObject {
    private final class Member {
        weak var document: TeXDocument?

        init(_ document: TeXDocument) {
            self.document = document
        }
    }

    private struct WindowClose {
        let selectedTab: TeXDocument
        var remaining: ArraySlice<TeXDocument>
        var cancelled = false
    }

    private var members: [Member] = []
    private weak var active: TeXDocument?
    private weak var window: DocumentTabWindow?
    private weak var closeRequested: TeXDocument?
    private var windowClose: WindowClose?
    private var deferredOpenings: [() -> Void] = []

    var workspaceLayout: WorkspaceLayout = .split
    var navigation = SourceNavigation()
    var pendingProjectPDF: ProjectHistory.PDFPosition?
    var documents: [TeXDocument] { members.compactMap(\.document) }
    var canSwitchTabs: Bool { documents.count > 1 && canStartClose }

    private var canStartClose: Bool {
        windowClose == nil && closeRequested == nil && window?.attachedSheet == nil
    }

    func isReviewingClose(of document: TeXDocument) -> Bool {
        windowClose != nil || closeRequested === document
    }

    func add(_ document: TeXDocument) {
        members.append(Member(document))
        if let file = document.fileURL { navigation.didOpen(ProjectHistory.normalized(file)) }
        refresh()
    }

    func show(_ document: TeXDocument, onShown: ((Bool) -> Void)? = nil) {
        if windowClose != nil || (active !== document && !canStartClose) {
            deferredOpenings.append { [weak self, weak document] in
                if let self, let document { show(document, onShown: onShown) }
                else { onShown?(false) }
            }
            return
        }
        let shown = display(document)
        onShown?(shown)
    }

    @discardableResult
    private func display(_ document: TeXDocument) -> Bool {
        guard documents.contains(where: { $0 === document }), let workspace = document.workspace,
              let controller = document.windowControllers.first else { return false }
        let isNewWindow = window == nil
        let window = window ?? DocumentTabWindow(tabs: self)
        var previousPreview: WorkspaceController.TabPreview?
        if active !== document {
            let frame = window.frame
            let previous = window.contentViewController as? WorkspaceController
            let sidebar = previous?.sidebarLayout
            let editorFraction = previous?.editorSplitFraction
            previousPreview = previous?.rememberPreviewBeforeTabSwitch()
            active?.workspace?.rememberEditorPositionBeforeTabSwitch()
            active?.workspace?.endTypingGroup()
            window.makeFirstResponder(nil)
            active?.windowControllers.first?.window = nil
            active = document
            window.contentViewController = workspace
            controller.window = window
            window.releaseFromEmptyWorkspace()
            window.contentMinSize = NSSize(width: 740, height: 420 + WorkspaceTitleBar.height)
            controller.synchronizeWindowTitleWithDocumentName()
            window.isDocumentEdited = document.isDocumentEdited
            workspace.installToolbar(on: window)
            window.routeCloseButtonToWindow()
            if isNewWindow {
                NotificationCenter.default.addObserver(self, selector: #selector(sheetEnded(_:)),
                                                       name: NSWindow.didEndSheetNotification, object: window)
                window.setContentSize(NSSize(width: 1180, height: 720 + WorkspaceTitleBar.height))
                window.center()
            } else if !window.styleMask.contains(.fullScreen) {
                window.setFrame(frame, display: false)
            }
            if let sidebar { workspace.restoreSidebar(sidebar) }
            workspace.setWorkspaceLayout(workspaceLayout)
            workspace.restoreEditorSplitFraction(editorFraction)
            self.window = window
            workspace.focusEditor()
        }
        refresh()
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        workspace.restorePreviewAfterTabSwitch(previousPreview)
        workspace.restoreProjectPDFIfReady()
        workspace.restoreEditorPositionAfterTabSwitch()
        noteActiveProject()
        return true
    }

    func select(_ id: ObjectIdentifier) {
        guard canStartClose,
              let document = documents.first(where: { ObjectIdentifier($0) == id }) else { return }
        show(document)
    }

    func selectRelative(_ offset: Int) {
        let tabs = documents
        guard tabs.count > 1, let index = tabs.firstIndex(where: { $0 === active }) else { return }
        select(ObjectIdentifier(tabs[(index + offset + tabs.count) % tabs.count]))
    }

    func close(_ id: ObjectIdentifier) {
        guard let document = documents.first(where: { ObjectIdentifier($0) == id }) else { return }
        requestClose(document)
    }

    func closeActiveTab() -> Bool {
        guard let active else { return false }
        requestClose(active)
        return true
    }

    func requestWindowClose() -> Bool {
        guard let active else { return false }
        guard canStartClose else { return true }
        windowClose = WindowClose(selectedTab: active, remaining: documents[...])
        continueWindowClose()
        return true
    }

    private func requestClose(_ document: TeXDocument) {
        guard canStartClose else { return }
        reviewClose(document)
    }

    private func reviewClose(_ document: TeXDocument) {
        closeRequested = document
        // Show the document on the shared window so AppKit can attach its save sheet.
        if document.isDocumentEdited && active !== document { display(document) }
        document.canClose(withDelegate: self, shouldClose: #selector(closeDecision(_:shouldClose:contextInfo:)),
                          contextInfo: nil)
    }

    @objc private func closeDecision(_ document: NSDocument, shouldClose: Bool,
                                     contextInfo: UnsafeMutableRawPointer?) {
        guard let document = document as? TeXDocument else { return }
        Task { @MainActor [weak self] in
            guard let self, closeRequested === document else { return }
            closeRequested = nil
            if windowClose != nil {
                if !shouldClose { windowClose?.cancelled = true }
                continueWindowClose()
            } else if shouldClose {
                document.close(keepingProjectWindow: true)
            }
            flushOpenings()
        }
    }

    private func continueWindowClose() {
        guard var closing = windowClose, closeRequested == nil, window?.attachedSheet == nil else { return }
        if !closing.cancelled, let next = closing.remaining.popFirst() {
            windowClose = closing
            reviewClose(next)
            return
        }
        // Keep the selected tab and its position in project history even if reviewing
        // unsaved changes temporarily selected other tabs.
        if active !== closing.selectedTab { display(closing.selectedTab) }
        if !closing.cancelled, let window {
            noteActiveProject()
            closeWindow(window)
            for document in documents { document.close() }
        }
        windowClose = nil
    }

    @objc private func sheetEnded(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.continueWindowClose()
            self?.flushOpenings()
        }
    }

    private func flushOpenings() {
        guard canStartClose else { return }
        let openings = deferredOpenings
        deferredOpenings.removeAll()
        for open in openings { open() }
    }

    func remove(_ document: TeXDocument, keepingProjectWindow: Bool) {
        if keepingProjectWindow, let location = document.workspace?.navigationLocation {
            navigation.rememberClosed(location)
        }
        let previous = documents
        members.removeAll { $0.document == nil || $0.document === document }
        if active === document, !documents.isEmpty {
            let next = documents[min(previous.firstIndex(where: { $0 === document }) ?? 0, documents.count - 1)]
            show(next)
        } else if active === document, let window {
            if keepingProjectWindow { showEmptyWorkspace(in: window, afterClosing: document) }
            else { closeWindow(window) }
        } else {
            if active === document {
                active = nil
                window = nil
                flushOpenings()
            }
            refresh()
            noteActiveProject()
        }
    }

    private func closeWindow(_ window: DocumentTabWindow) {
        // The shared project window must be closed before NSDocument tears down its views.
        window.makeFirstResponder(nil)
        active?.windowControllers.first?.window = nil
        active = nil
        self.window = nil
        window.close()
    }

    private func showEmptyWorkspace(in window: DocumentTabWindow, afterClosing document: TeXDocument) {
        let frame = window.frame
        let wasKey = window.isKeyWindow
        let directory = document.workspace?.projectDirectory
        let sidebar = document.workspace?.sidebarLayout
        let editorFraction = document.workspace?.editorSplitFraction
        let preview = document.workspace?.rememberPreviewBeforeTabSwitch()
        window.retainForEmptyWorkspace()
        window.makeFirstResponder(nil)
        document.windowControllers.first?.window = nil
        active = nil
        let workspace = WorkspaceController(emptyTabs: self, projectDirectory: directory)
        window.contentViewController = workspace
        let projectName = directory?.lastPathComponent ?? ""
        window.title = projectName.isEmpty ? AppIdentity.displayName : projectName
        window.representedURL = nil
        window.isDocumentEdited = false
        workspace.installToolbar(on: window)
        window.routeCloseButtonToWindow()
        if !window.styleMask.contains(.fullScreen) { window.setFrame(frame, display: false) }
        if let sidebar { workspace.restoreSidebar(sidebar) }
        workspace.setWorkspaceLayout(workspaceLayout)
        workspace.restoreEditorSplitFraction(editorFraction)
        if wasKey { window.makeKeyAndOrderFront(nil) }
        else if !window.isVisible { window.orderFront(nil) }
        workspace.restorePreviewAfterTabSwitch(preview)
        workspace.restoreProjectPDFIfReady()
        (NSApp.delegate as? AppDelegate)?.noteProjectChanged(workspace)
        flushOpenings()
    }

    func refresh() {
        let rows = documents.map { document in
            FileTabStrip.Tab(id: ObjectIdentifier(document),
                             name: document.fileURL?.lastPathComponent ?? document.displayName,
                             path: document.fileURL?.path, isEdited: document.isDocumentEdited, kind: document.kind)
        }
        active?.workspace?.updateFileTabs(rows, selected: active.map(ObjectIdentifier.init))
    }

    private func noteActiveProject() {
        if let workspace = active?.workspace {
            (NSApp.delegate as? AppDelegate)?.noteProjectChanged(workspace)
        }
    }
}

@MainActor
private final class DocumentTabWindow: NSWindow {
    // Once the last document controller detaches, the project view keeps the tab group
    // and this registry keeps the open window until a new document takes ownership.
    private static var documentFreeWindows: [ObjectIdentifier: DocumentTabWindow] = [:]
    private weak var tabs: DocumentTabGroup?

    init(tabs: DocumentTabGroup) {
        self.tabs = tabs
        super.init(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 720 + WorkspaceTitleBar.height),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                   backing: .buffered, defer: false)
        tabbingMode = .disallowed
        isReleasedWhenClosed = false
        isRestorable = false
    }

    func retainForEmptyWorkspace() {
        Self.documentFreeWindows[ObjectIdentifier(self)] = self
    }

    func releaseFromEmptyWorkspace() {
        Self.documentFreeWindows.removeValue(forKey: ObjectIdentifier(self))
    }

    func routeCloseButtonToWindow() {
        // Attaching a document controller can rebind the red button to that document.
        let button = standardWindowButton(.closeButton)
        button?.target = self
        button?.action = #selector(performClose(_:))
    }

    override func performClose(_ sender: Any?) {
        guard attachedSheet == nil, styleMask.contains(.closable) else { return }
        if tabs?.requestWindowClose() == true { return }
        close()
    }

    override func close() {
        if let workspace = contentViewController as? WorkspaceController, !workspace.hasActiveDocument {
            workspace.closeWorkspace()
        }
        super.close()
        contentViewController = nil
        releaseFromEmptyWorkspace()
    }

    override func selectNextTab(_ sender: Any?) {
        tabs?.selectRelative(1)
    }

    override func selectPreviousTab(_ sender: Any?) {
        tabs?.selectRelative(-1)
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(selectNextTab(_:)) || item.action == #selector(selectPreviousTab(_:)) {
            return tabs?.canSwitchTabs == true
        }
        return super.validateUserInterfaceItem(item)
    }
}
