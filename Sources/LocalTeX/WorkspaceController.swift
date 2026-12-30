import AppKit
import PDFKit
import UniformTypeIdentifiers

enum WorkspaceLayout: String, Codable {
    case split
    case editorOnly
    case pdfOnly
}

@MainActor
final class WorkspaceController: NSViewController {
    private static let pdfDarkAppearanceKey = "PDFPreviewDarkAppearance"
    private static let pdfAppearanceDidChange = Notification.Name("LocalTeXPDFPreviewAppearanceChanged")

    struct SidebarLayout {
        var width: CGFloat?
        var isCollapsed: Bool
    }

    struct TabPreview {
        let session: ProjectBuildSession
        let viewport: PreviewPDFView.TabViewport?
        let liveOrigin: CGPoint?
        let searchQuery: String?
        let showsLog: Bool
    }

    private weak var document: TeXDocument?
    private let emptyTabs: DocumentTabGroup?
    private let editor = SourceEditorController()
    private weak var openedMedia: OpenedMediaController?
    private var detachedEditorPosition: ProjectHistory.EditorPosition?
    private var detachedPreview: TabPreview?
    private let fileTree = FileTreeController()
    private let outline = TexOutlineController()
    private let tabStrip = FileTabStrip()
    private let split = WorkspaceSplitViewController()
    private let columns = WorkspaceSplitViewController()
    private let sidebar = WorkspaceSplitViewController(isVertical: false)
    private lazy var sidebarItem = NSSplitViewItem(viewController: FrostedSidebarController(content: sidebar))
    private var lastSidebarWidth: CGFloat?
    private lazy var projectButton = WorkspaceToolbarButton(title: AppIdentity.displayName, symbol: "folder.fill",
        showsChevron: true, style: .project, target: self, action: #selector(showProjectMenu(_:)))
    private lazy var backButton = WorkspaceToolbarButton(symbol: "chevron.left", target: self, action: #selector(goBack))
    private lazy var forwardButton = WorkspaceToolbarButton(symbol: "chevron.right", target: self, action: #selector(goForward))
    private lazy var searchButton = WorkspaceToolbarButton(title: "Search Project", symbol: "magnifyingglass",
        style: .search, shortcut: "⇧⌘F", target: self, action: #selector(showProjectSearch(_:)))
    private lazy var layoutButton = WorkspaceToolbarButton(title: "Layout", symbol: "rectangle.split.2x1",
        showsChevron: true, target: self, action: #selector(showLayoutMenu(_:)))
    private lazy var logButton = WorkspaceToolbarButton(symbol: "list.bullet.rectangle",
        target: self, action: #selector(toggleLog(_:)))
    private var pdfView = PreviewPDFView()
    private var nextPDFView: PreviewPDFView?
    private lazy var pdfPageNavigator = PDFPageNavigator(pdfView: pdfView)
    private lazy var pdfSearchBar = PDFSearchBar(pdfView: pdfView)
    private let previewPlaceholder = NSView()
    private let previewHint = NSTextField(labelWithString: "Open a LaTeX or Typst document")
    private let compileButton = PreviewCompileButton()
    private lazy var liveButton = WorkspaceToolbarButton(symbol: "bolt", target: self, action: #selector(toggleTeXpresso(_:)))
    private weak var attachedLiveView: TeXpressoView?
    private lazy var sourceJumpButton = WorkspaceToolbarButton(symbol: "arrow.right", style: .jump,
        target: self, action: #selector(showSourceInPDF(_:)))
    private var sourceJumpDividerConstraint: NSLayoutConstraint?
    private var splitEditorFraction: CGFloat?
    private let zoomLabel = NSTextField(labelWithString: "—")
    private let zoomInButton = NSButton()
    private let zoomOutButton = NSButton()
    private let fitButton = NSButton()
    private let pdfAppearanceButton = NSButton()
    private let logView = NSTextView()
    private let logPanel = NSView()
    private let rawLogScroll = NSScrollView()
    private let buildProblems = BuildProblemsView()
    private let logModeControl = NSSegmentedControl()
    private let statusImage = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "")
    private lazy var positionButton = NSButton(title: "", target: self, action: #selector(promptForLine))
    private lazy var sectionButton = NSButton(title: "", target: self, action: #selector(showSections))
    private var outlineFile: URL?
    private var logHeight: NSLayoutConstraint?
    private var logHeaderHeight: NSLayoutConstraint?
    private var projectFolder: URL?
    private var fileURLObservation: NSKeyValueObservation?
    private var buildSession: ProjectBuildSession?
    private var projectSearch: ProjectSearchController?
    private var sourceLinkTask: Task<Void, Never>?
    private var linkNotice: String?
    private var autosaveWarning: String?
    private var externalFileNotice: String?
    private var isCreatingProjectEntry = false
    private var isImportingImages = false
    private var isCleaningBuildFiles = false

    private(set) var workspaceLayout: WorkspaceLayout = .split
    var hasBuildTarget: Bool { buildSession != nil }
    var canCompile: Bool { buildSession?.isBuilding == false }
    var canStopCompilation: Bool { buildSession?.phase == .building }
    var canShowSourceInPDF: Bool {
        if isTeXpressoEnabled { return canEditSource && documentURL != nil }
        return sourcePreviewLocation() != nil
    }
    var canCleanBuildFiles: Bool {
        !isCleaningBuildFiles && buildFilesDirectory != nil
    }
    var buildFilesDirectory: URL? {
        projectDirectory.flatMap(TectonicCompiler.buildArtifactDirectory(in:))
    }
    var canExport: Bool { buildSession?.preview != nil && (!isTeXpressoEnabled || buildSession?.phase == .complete) }
    var canFitPreview: Bool { visibleLive != nil || pdfView.document != nil }
    var canZoomIn: Bool { visibleLive.map { $0.view.scale < 5 } ?? (canExport && pdfView.canZoomIn) }
    var canZoomOut: Bool { visibleLive.map { $0.view.scale > 0.1 } ?? (canExport && pdfView.canZoomOut) }
    var canUseTeXpresso: Bool { buildSession?.target != nil && !usesTypstCompiler }
    var isTeXpressoEnabled: Bool { buildSession?.liveTeX != nil }
    private var visibleLive: TeXpressoPreview? {
        guard let live = buildSession?.liveTeX, live.hasFrame else { return nil }
        return live
    }
    var isSidebarVisible: Bool { !sidebarItem.isCollapsed }
    var isAutoCompiling: Bool { buildSession?.automatic == true }
    var usesTypstCompiler: Bool { buildSession?.isTypst == true }
    var canSearchProject: Bool { fileTreeRoot != nil }
    var projectDirectory: URL? { fileTreeRoot }
    private(set) var projectMainDocument: URL?
    var documentURL: URL? { document?.fileURL }
    var documentTabs: DocumentTabGroup? { document?.tabs ?? emptyTabs }
    var projectTabDocumentURLs: [URL] { documentTabs?.documents.compactMap(\.fileURL) ?? [] }
    var hasActiveDocument: Bool { document != nil }
    var canEditSource: Bool { document?.kind.isEditable == true }
    var canToggleComment: Bool { canUseLaTeXCommands || document?.kind == .typst }
    var canUseLaTeXCommands: Bool {
        guard let document, document.kind.isEditable else { return false }
        if document.kind == .latex { return true }
        let ext = document.fileURL?.pathExtension.lowercased() ?? ""
        return ["sty", "cls", "clo", "def", "fd", "dtx", "ins"].contains(ext)
    }
    var hasMarkedText: Bool { canEditSource && editor.hasMarkedText }

    private var fileTreeRoot: URL? {
        projectFolder ?? document?.fileURL?.deletingLastPathComponent()
    }
    private var tabWorkspaces: [WorkspaceController] {
        hasActiveDocument ? documentTabs?.documents.compactMap(\.workspace) ?? [self] : [self]
    }

    init(document: TeXDocument) {
        self.document = document
        emptyTabs = nil
        super.init(nibName: nil, bundle: nil)
    }

    init(emptyTabs: DocumentTabGroup, projectDirectory: URL?) {
        self.emptyTabs = emptyTabs
        projectFolder = projectDirectory
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSView()
        view = root
        editor.usesLaTeXSyntax = canUseLaTeXCommands
        editor.usesTypstSyntax = document?.kind == .typst
        editor.usesBibTeXSyntax = documentURL?.pathExtension.lowercased() == "bib"

        for pane in [fileTree, outline] as [NSViewController] {
            let item = NSSplitViewItem(viewController: pane)
            item.minimumThickness = 95
            sidebar.addSplitViewItem(item)
        }
        sidebarItem.minimumThickness = 208
        sidebarItem.maximumThickness = 340
        sidebarItem.preferredThicknessFraction = 0.18
        sidebarItem.holdingPriority = NSLayoutConstraint.Priority(rawValue: NSLayoutConstraint.Priority.defaultLow.rawValue + 1)
        sidebarItem.canCollapse = true
        sidebarItem.canCollapseFromWindowResize = false
        split.addSplitViewItem(sidebarItem)
        let main = NSSplitViewItem(viewController: makeMainPane())
        main.minimumThickness = 521
        split.addSplitViewItem(main)
        addChild(split)

        let titleBar = makeTitleBar()
        let statusBar = makeStatusBar()
        for child in [titleBar, split.view, statusBar] {
            child.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(child)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: root.trailingAnchor)
            ])
        }
        NSLayoutConstraint.activate([
            titleBar.topAnchor.constraint(equalTo: root.topAnchor),
            titleBar.heightAnchor.constraint(equalToConstant: WorkspaceTitleBar.height),
            split.view.topAnchor.constraint(equalTo: titleBar.bottomAnchor),
            split.view.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: 26),
            statusBar.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        editor.source = document?.source ?? ""
        outlineFile = documentURL.map(ProjectBuildSession.normalized)
        editor.onCaretChange = { [weak self] in self?.updateCaret() }
        outline.onSectionChange = { [weak self] title in self?.updateSection(title) }
        updateCaret()
        editor.documentUndoManager = document?.undoManager
        editor.onChange = { [weak self] source in
            guard let self else { return }
            document?.source = source
            refreshProjectOutline()
            ProjectBuildSession.sourceDidChange(in: document, primary: buildSession)
        }
        editor.onImageDrop = { [weak self] files, offset in self?.importImages(files, at: offset) ?? false }
        outline.onNavigate = { [weak self] heading in self?.revealOutlineHeading(heading) }
        editor.referenceCandidates = { [weak self] kind, query in
            guard let input = self?.referenceInput() else { return [] }
            return await ProjectReferenceIndex.shared.candidates(for: kind, matching: query, in: input)
        }
        editor.onSourceLink = { [weak self] link in self?.openSourceLink(link) }
        tabStrip.onSelect = { [weak self] id in self?.documentTabs?.select(id) }
        tabStrip.onClose = { [weak self] id in self?.documentTabs?.close(id) }
        fileTree.onChooseRoot = { [weak self] in self?.chooseProjectFolder() }
        fileTree.onCreateEntry = { [weak self] kind, directory in self?.createProjectEntry(kind, in: directory) }
        fileTree.onOpenFile = { [weak self] url in self?.openProjectFile(url) }
        fileTree.onSetMainFile = { [weak self] url in self?.setMainFile(url) }
        fileTree.onRefresh = { [weak self] in
            self?.bindBuildSession()
            self?.buildSession?.refreshWatchFiles()
        }
        fileURLObservation = document?.observe(\.fileURL, options: [.old]) { [weak self] _, change in
            let previousURL = change.oldValue ?? nil
            Task { @MainActor in self?.documentLocationChanged(from: previousURL) }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(updatePDFAppearance(_:)),
                                               name: Self.pdfAppearanceDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshOutlineOnActivation(_:)),
                                               name: NSApplication.didBecomeActiveNotification, object: NSApp)
        updatePDFAppearance()
        updateFileTree()
        bindBuildSession()
        updatePreviewControls()
        if !hasBuildTarget { updateStandaloneStatus() }
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        refreshProjectOutline()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        bindLiveView()
        document?.checkForExternalFileChanges()
    }

    private func makeMainPane() -> NSViewController {
        let controller = NSViewController()
        let container = NSView()
        controller.view = container
        let sourcePane = makePane(header: tabStrip, content: makeEditorContent())
        compileButton.target = self
        compileButton.action = #selector(performPreviewBuildAction(_:))
        liveButton.setAccessibilityIdentifier("ToggleTeXpresso")
        let previewHeader = PDFPreviewHeader(compileButton: compileButton, liveButton: liveButton, navigator: pdfPageNavigator,
                                            trailingControls: makePreviewControls(), zoomLabel: zoomLabel)
        let previewPane = makePane(header: previewHeader, content: makePreview())
        for pane in [sourcePane, previewPane] {
            let item = NSSplitViewItem(viewController: pane)
            item.minimumThickness = 260
            item.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
            columns.addSplitViewItem(item)
        }
        controller.addChild(columns)

        makeLogPanel()
        for child in [columns.view, logPanel] {
            child.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(child)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: container.trailingAnchor)
            ])
        }
        let logHeight = logPanel.heightAnchor.constraint(equalToConstant: 0)
        self.logHeight = logHeight
        logPanel.isHidden = true
        NSLayoutConstraint.activate([
            columns.view.topAnchor.constraint(equalTo: container.topAnchor),
            columns.view.bottomAnchor.constraint(equalTo: logPanel.topAnchor),
            logHeight,
            logPanel.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])

        sourceJumpButton.toolTip = "Show in PDF (⇧⌘J)"
        sourceJumpButton.setAccessibilityLabel("Show in PDF")
        sourceJumpButton.setAccessibilityIdentifier("ShowSourceInPDF")
        sourceJumpButton.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(sourceJumpButton)
        let sourceJumpDividerConstraint = sourceJumpButton.centerXAnchor.constraint(equalTo: previewPane.view.leadingAnchor)
        self.sourceJumpDividerConstraint = sourceJumpDividerConstraint
        NSLayoutConstraint.activate([
            sourceJumpDividerConstraint,
            sourceJumpButton.topAnchor.constraint(equalTo: columns.view.topAnchor, constant: FileTabStrip.height + 8)
        ])
        return controller
    }

    func setWorkspaceLayout(_ layout: WorkspaceLayout) {
        documentTabs?.workspaceLayout = layout
        guard workspaceLayout != layout else { return }
        _ = view
        let sourceItem = columns.splitViewItems[0]
        let previewItem = columns.splitViewItems[1]
        let viewport = layout == .editorOnly || workspaceLayout == .editorOnly ? pdfView.captureTabViewport() : nil
        if workspaceLayout == .split {
            splitEditorFraction = editorSplitFraction
        }
        if layout == .pdfOnly, let window = view.window, let focusedView = window.firstResponder as? NSView,
           focusedView.isDescendant(of: sourceItem.viewController.view) {
            endTypingGroup()
            window.makeFirstResponder(nil)
        }

        workspaceLayout = layout
        switch layout {
        case .split: layoutButton.setSymbol("rectangle.split.2x1")
        case .editorOnly: layoutButton.setSymbol("rectangle.lefthalf.filled")
        case .pdfOnly: layoutButton.setSymbol("rectangle.righthalf.filled")
        }
        sourceJumpDividerConstraint?.isActive = false
        switch layout {
        case .split:
            sourceItem.isCollapsed = false
            previewItem.isCollapsed = false
            sourceJumpDividerConstraint?.isActive = true
            restoreEditorSplitFraction(splitEditorFraction)
        case .editorOnly:
            sourceItem.isCollapsed = false
            previewItem.isCollapsed = true
            focusEditor()
        case .pdfOnly:
            previewItem.isCollapsed = false
            sourceItem.isCollapsed = true
        }
        if let viewport { pdfView.restoreTabViewport(viewport) }
        updateSourceJumpButton()
    }

    var editorSplitFraction: CGFloat? {
        guard isViewLoaded, workspaceLayout == .split else { return splitEditorFraction }
        view.layoutSubtreeIfNeeded()
        let divider = columns.splitView
        let width = divider.bounds.width - divider.dividerThickness
        let editorWidth = columns.splitViewItems[0].viewController.view.frame.width
        return width > 0 && editorWidth > 0 ? editorWidth / width : splitEditorFraction
    }

    func restoreEditorSplitFraction(_ fraction: CGFloat?) {
        guard let fraction else { return }
        splitEditorFraction = fraction
        guard workspaceLayout == .split else { return }
        view.layoutSubtreeIfNeeded()
        let divider = columns.splitView
        let desired = fraction * (divider.bounds.width - divider.dividerThickness)
        let minimum = divider.minPossiblePositionOfDivider(at: 0)
        let maximum = divider.maxPossiblePositionOfDivider(at: 0)
        divider.setPosition(min(maximum, max(minimum, desired)), ofDividerAt: 0)
    }

    private func revealEditorIfNeeded() {
        if workspaceLayout == .pdfOnly { setWorkspaceLayout(.split) }
    }

    private func makeEditorContent() -> NSViewController {
        guard let document else { return makeEmptyEditor() }
        guard let data = document.mediaData else { return editor }
        let media = OpenedMediaController(kind: document.kind, data: data, name: document.displayName)
        openedMedia = media
        return media
    }

    private func makeEmptyEditor() -> NSViewController {
        let controller = NSViewController()
        let surface = WorkspaceSurface(AppPalette.editor)
        controller.view = surface
        let icon = NSImageView(image: NSImage(named: "AppIcon") ?? NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 60),
            icon.heightAnchor.constraint(equalToConstant: 60)
        ])
        let hint = NSTextField(labelWithString: "No file open")
        hint.textColor = AppPalette.secondaryText
        hint.font = .systemFont(ofSize: 14, weight: .semibold)
        let open = WorkspaceToolbarButton(title: canSearchProject ? "Quick Open…" : "Open File…",
                                          symbol: canSearchProject ? "doc.text.magnifyingglass" : "folder",
                                          style: .command, shortcut: canSearchProject ? "⌘P" : "⌘O",
                                          target: self, action: #selector(openFileFromEmptyEditor(_:)))
        open.toolTip = canSearchProject ? "Quick Open (⌘P)" : "Open File (⌘O)"
        let newFile = WorkspaceToolbarButton(title: "New Document", symbol: "square.and.pencil",
                                              style: .command, shortcut: "⌘N", target: self,
                                              action: #selector(newFileFromEmptyEditor(_:)))
        let actions = NSStackView(views: [icon, hint, open, newFile])
        if canNavigate(.reopen) {
            let reopen = WorkspaceToolbarButton(title: "Reopen Closed File", symbol: "arrow.uturn.backward",
                                                style: .command, shortcut: "⇧⌘T",
                                                target: self, action: #selector(reopenClosedFile))
            reopen.toolTip = "Reopen Closed File (⇧⌘T)"
            actions.addArrangedSubview(reopen)
        }
        actions.orientation = .vertical
        actions.alignment = .centerX
        actions.spacing = 2
        actions.setCustomSpacing(7, after: icon)
        actions.setCustomSpacing(13, after: hint)
        actions.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(actions)
        NSLayoutConstraint.activate([
            actions.centerXAnchor.constraint(equalTo: surface.centerXAnchor),
            actions.centerYAnchor.constraint(equalTo: surface.centerYAnchor)
        ])
        return controller
    }

    @objc private func newFileFromEmptyEditor(_ sender: Any?) {
        (NSApp.delegate as? AppDelegate)?.newFile(sender)
    }

    @objc private func openFileFromEmptyEditor(_ sender: Any?) {
        if canSearchProject { showQuickOpen() }
        else { (NSApp.delegate as? AppDelegate)?.openFile(sender) }
    }

    @objc func toggleSidebar(_ sender: Any?) {
        let layout = sidebarLayout
        restoreSidebar(SidebarLayout(width: layout.width, isCollapsed: !layout.isCollapsed))
        if sidebarItem.isCollapsed { focusEditor() }
    }

    var sidebarLayout: SidebarLayout {
        let width = sidebarItem.isCollapsed ? lastSidebarWidth : sidebarItem.viewController.view.frame.width
        return SidebarLayout(width: width.flatMap { $0 > 0 ? $0 : nil }, isCollapsed: sidebarItem.isCollapsed)
    }

    func restoreSidebar(_ layout: SidebarLayout) {
        lastSidebarWidth = layout.width
        sidebarItem.isCollapsed = layout.isCollapsed
        guard !layout.isCollapsed, let width = layout.width else { return }
        view.layoutSubtreeIfNeeded()
        let divider = split.splitView
        let minimum = divider.minPossiblePositionOfDivider(at: 0)
        let maximum = divider.maxPossiblePositionOfDivider(at: 0)
        divider.setPosition(min(maximum, max(minimum, width)), ofDividerAt: 0)
    }

    private func updateFileTree(refresh: Bool = false) {
        let rootChanged = fileTree.setRoot(fileTreeRoot)
        if refresh && !rootChanged {
            fileTree.reload()
        }
        fileTree.selectFile(document?.fileURL)
        updateToolbar()
    }

    private func documentLocationChanged(from previousURL: URL?) {
        guard previousURL?.standardizedFileURL.path != document?.fileURL?.standardizedFileURL.path else { return }
        outlineFile = documentURL.map(ProjectBuildSession.normalized)
        editor.usesBibTeXSyntax = documentURL?.pathExtension.lowercased() == "bib"
        updateCaret()
        updateFileTree(refresh: true)
        let previousBuild = buildSession
        bindBuildSession()
        if let previousBuild, let buildSession, previousBuild !== buildSession,
           previousBuild.target == previousURL.map(ProjectBuildSession.normalized),
           buildSession.target == document?.fileURL.map(ProjectBuildSession.normalized) {
            buildSession.keepPreview(from: previousBuild)
        }
        if let root = fileTreeRoot.map(ProjectBuildSession.normalized) {
            for workspace in tabWorkspaces where workspace !== self
                && workspace.fileTreeRoot.map(ProjectBuildSession.normalized) == root {
                workspace.updateFileTree(refresh: true)
                workspace.bindBuildSession()
            }
        }
        document?.tabs?.refresh()
        noteProjectChanged()
    }

    private func setProjectFolder(_ url: URL?) {
        projectFolder = url
        guard isViewLoaded else { return }
        updateFileTree()
        bindBuildSession()
    }

    func useProjectDirectory(_ url: URL) {
        for workspace in tabWorkspaces { workspace.setProjectFolder(url) }
        noteProjectChanged()
    }

    private func noteProjectChanged() {
        if let active = tabWorkspaces.first(where: { $0.isViewLoaded && $0.view.window?.isMainWindow == true }) {
            (NSApp.delegate as? AppDelegate)?.noteProjectChanged(active)
        }
    }

    private func chooseProjectFolder() {
        guard let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose Project Folder"
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = fileTreeRoot
        Task {
            guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return }
            useProjectDirectory(url)
        }
    }

    private func createProjectEntry(_ kind: FileTreeController.CreationKind, in directory: URL) {
        guard let window = view.window, window.attachedSheet == nil, !isCreatingProjectEntry else { return }
        isCreatingProjectEntry = true

        Task {
            defer { isCreatingProjectEntry = false }
            let isFolder = kind == .folder
            let title = isFolder ? "New Folder" : "New File"
            let directoryName = directory.lastPathComponent.isEmpty ? directory.path : directory.lastPathComponent
            let location = "The new item will be created in “\(directoryName)”."
            var input = ""
            let defaultExtension = usesTypstCompiler ? "typ" : "tex"
            var feedback = isFolder ? location : location + " A .\(defaultExtension) extension is added if you leave it out."

            while view.window === window {
                let alert = NSAlert()
                alert.messageText = title
                alert.informativeText = feedback
                alert.addButton(withTitle: "Create")
                alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"

                let field = NSTextField(string: input)
                field.frame.size = NSSize(width: 280, height: 24)
                field.placeholderString = isFolder ? "Folder name" : "File name"
                field.setAccessibilityLabel(field.placeholderString)
                alert.accessoryView = field
                alert.window.initialFirstResponder = field

                guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn,
                      view.window === window else { return }
                input = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !input.isEmpty else {
                    feedback = "Enter a name."
                    continue
                }
                let invalidCharacters = CharacterSet(charactersIn: "/:").union(.controlCharacters)
                guard !input.hasPrefix("."), input.rangeOfCharacter(from: invalidCharacters) == nil else {
                    feedback = "Names must start with a character other than a period and cannot contain slashes, colons, or control characters."
                    continue
                }

                var entry = directory.appendingPathComponent(input, isDirectory: isFolder)
                if !isFolder && entry.pathExtension.isEmpty {
                    entry.appendPathExtension(defaultExtension)
                }
                do {
                    if isFolder {
                        try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: false)
                    } else {
                        try Data().write(to: entry, options: .withoutOverwriting)
                    }
                } catch let error as CocoaError where error.code == .fileWriteFileExists {
                    feedback = "“\(entry.lastPathComponent)” already exists here."
                    continue
                } catch {
                    feedback = error.localizedDescription
                    continue
                }

                let root = fileTreeRoot.map(ProjectBuildSession.normalized)
                for workspace in tabWorkspaces where workspace.isViewLoaded
                    && workspace.fileTreeRoot.map(ProjectBuildSession.normalized) == root {
                    workspace.fileTree.reload()
                }
                fileTree.selectFile(entry)
                if !isFolder && ProjectFileKind.detect(for: entry)?.isEditable == true {
                    openProjectFile(entry)
                }
                return
            }
        }
    }

    private var imageWorkingDirectory: URL? {
        (buildSession?.target ?? projectMainDocument ?? documentURL)?.deletingLastPathComponent() ?? fileTreeRoot
    }

    private func importImages(_ files: [URL], at offset: Int) -> Bool {
        guard canUseLaTeXCommands, let document, let window = view.window,
              window.attachedSheet == nil, !isImportingImages else { return false }
        guard let root = fileTreeRoot.map(ProjectBuildSession.normalized),
              let workingDirectory = imageWorkingDirectory.map(ProjectBuildSession.normalized) else {
            showImageImportMessage("Choose a Project Folder First", message: "Save this document or choose a project folder to import figures.",
                                   in: window)
            return false
        }
        let original = editor.source
        isImportingImages = true
        Task { [weak self, weak document, weak window] in
            defer { self?.isImportingImages = false }
            let result = await Task.detached(priority: .userInitiated) {
                ProjectImageImport.add(files, to: root, relativeTo: workingDirectory)
            }.value
            guard let self else { return }
            for workspace in tabWorkspaces where workspace.isViewLoaded
                && workspace.fileTreeRoot.map(ProjectBuildSession.normalized) == root {
                workspace.fileTree.reload()
            }

            var feedback = result.failures.prefix(4).joined(separator: "\n")
            if result.failures.count > 4 { feedback += "\n\(result.failures.count - 4) more files." }
            if !result.paths.isEmpty {
                let isSameDocument = document != nil && self.document === document && document?.workspace === self
                let isSameProject = fileTreeRoot.map(ProjectBuildSession.normalized) == root
                    && imageWorkingDirectory.map(ProjectBuildSession.normalized) == workingDirectory
                if !isSameDocument || !isSameProject
                    || !editor.insertImagePaths(result.paths, at: offset, expectedSource: original) {
                    if !feedback.isEmpty { feedback += "\n\n" }
                    feedback += "The figures are available in the project. Drag them into the editor again to insert their paths."
                }
            }
            if !feedback.isEmpty, let window,
               (window.contentViewController as? WorkspaceController)?.projectDirectory.map(ProjectBuildSession.normalized) == root {
                showImageImportMessage("Image Drop Was Incomplete", message: feedback, in: window)
            }
        }
        return true
    }

    private func showImageImportMessage(_ title: String, message: String, in window: NSWindow) {
        guard window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.beginSheetModal(for: window, completionHandler: nil)
    }

    func openProjectFile(_ url: URL, onOpened: ((WorkspaceController) -> Void)? = nil,
                         onFailure: (() -> Void)? = nil) {
        guard let tabs = documentTabs else { onFailure?(); return }
        let folder = fileTreeRoot
        NSDocumentController.shared.openDocument(withContentsOf: url, display: false) { [weak self] opened, _, error in
            guard let opened = opened as? TeXDocument else {
                if let onFailure { onFailure() }
                else if let error { NSApp.presentError(error) }
                return
            }
            if opened.workspace == nil {
                if self?.documentTabs === tabs {
                    opened.prepareWorkspace(in: tabs)
                    opened.workspace?.setProjectFolder(folder)
                } else {
                    opened.makeWindowControllers()
                }
            }
            guard let group = opened.tabs else { onFailure?(); return }
            group.show(opened) { [weak opened] shown in
                if shown, let workspace = opened?.workspace { onOpened?(workspace) }
                else { onFailure?() }
            }
        }
    }

    private func referenceInput() -> ProjectReferenceIndex.Input {
        let root = fileTreeRoot.map(ProjectBuildSession.normalized)
        let file = documentURL.map(ProjectBuildSession.normalized)
        var openSources = root.map { ProjectBuildSession.openSources(in: $0) } ?? [:]
        if let file { openSources[file] = editor.source }
        return ProjectReferenceIndex.Input(root: root, openSources: openSources,
                                           untitledSource: file == nil ? editor.source : nil, currentFile: file)
    }

    private func openSourceLink(_ link: SourceLink) {
        sourceLinkTask?.cancel()
        setLinkNotice(nil)
        let input = referenceInput()
        let main = projectMainDocument
        sourceLinkTask = Task { [weak self] in
            let destination = await link.resolve(in: input, main: main)
            guard !Task.isCancelled, let window = self?.view.window, window.contentViewController === self else { return }
            guard let destination else {
                self?.setLinkNotice("Couldn’t find “\(link.value)” in this project")
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled { self?.setLinkNotice(nil) }
                return
            }
            self?.jump(to: destination.file, range: destination.range)
        }
    }

    private func setLinkNotice(_ message: String?) {
        guard linkNotice != message else { return }
        linkNotice = message
        if let buildSession { updateStatus(buildSession) }
        else { updateStandaloneStatus() }
    }

    func activateProjectTab() { document?.showWindows() }

    var navigationLocation: SourceNavigation.Location? {
        guard let file = documentURL.map(ProjectHistory.normalized) else { return nil }
        return .init(file: file, position: editorPosition, selectionLength: canEditSource ? editor.selectionLength : 0)
    }

    func canNavigate(_ direction: SourceNavigation.Direction) -> Bool {
        documentTabs?.navigation.canGo(direction) == true && projectDirectory != nil && !hasMarkedText
    }

    @objc func goBack() { traverse(.back) }
    @objc func goForward() { traverse(.forward) }
    @objc func reopenClosedFile() { traverse(.reopen) }

    private func updateNavigationButtons() {
        backButton.isEnabled = canNavigate(.back)
        forwardButton.isEnabled = canNavigate(.forward)
    }

    private func traverse(_ direction: SourceNavigation.Direction) {
        guard let tabs = documentTabs, let root = projectDirectory.map(ProjectHistory.normalized),
              view.window?.attachedSheet == nil, !hasMarkedText else { return }
        let origin = navigationLocation
        guard let next = tabs.navigation.begin(direction, from: origin, in: root) else {
            updateNavigationButtons()
            return
        }
        updateNavigationButtons()
        let restore: (WorkspaceController) -> Void = { workspace in
            tabs.navigation.finish(direction, from: origin, succeeded: workspace.documentTabs === tabs)
            workspace.revealEditorIfNeeded()
            workspace.focusEditor()
            if let position = next.position, workspace.canEditSource {
                workspace.editor.restoreEditorPosition(position, selectionLength: next.selectionLength)
            }
            workspace.updateNavigationButtons()
        }
        if origin?.file == next.file {
            restore(self)
        } else {
            openProjectFile(next.file, onOpened: restore, onFailure: { [weak self] in
                tabs.navigation.finish(direction, from: origin, succeeded: false)
                self?.updateNavigationButtons()
                NSSound.beep()
            })
        }
    }

    // Only deliberate jumps belong in the history. Tab switching and session
    // restoration also use openProjectFile, but should leave both stacks alone.
    private func jump(to file: URL?, range: NSRange? = nil, line: Int? = nil,
                      onOpened: ((WorkspaceController) -> Void)? = nil) {
        let origin = navigationLocation
        let tabs = documentTabs
        let reveal: (WorkspaceController) -> Void = { destination in
            destination.revealEditorIfNeeded()
            if let range, destination.canEditSource { destination.editor.reveal(range) }
            else if let line, destination.canEditSource { destination.editor.goToLine(line) }
            else { destination.focusEditor() }
            if let tabs, destination.documentTabs === tabs {
                tabs.navigation.rememberJump(from: origin, to: destination.navigationLocation)
                destination.updateNavigationButtons()
            }
            onOpened?(destination)
        }
        if let file, ProjectHistory.normalized(file) != origin?.file {
            openProjectFile(file, onOpened: reveal)
        } else {
            reveal(self)
        }
    }

    func updateFileTabs(_ tabs: [FileTabStrip.Tab], selected: ObjectIdentifier?) {
        tabStrip.update(tabs, selected: selected)
        updateNavigationButtons()
    }

    func focusEditor() {
        if canEditSource && workspaceLayout != .pdfOnly { editor.focusEditor() }
    }

    var editorPosition: ProjectHistory.EditorPosition? {
        canEditSource ? detachedEditorPosition ?? editor.editorPosition : nil
    }

    func restoreEditorPosition(_ position: ProjectHistory.EditorPosition) {
        if canEditSource { editor.restoreEditorPosition(position) }
    }

    func reloadExternalSource() {
        guard let document else { return }
        if isViewLoaded {
            if document.kind.isEditable {
                let position = editorPosition
                editor.source = document.source
                if let position { editor.restoreEditorPosition(position) }
                refreshProjectOutline()
            } else if let data = document.mediaData {
                openedMedia?.replaceData(data)
            }
        }
        ProjectBuildSession.sourceDidChange(in: document, primary: buildSession)
    }

    func rememberEditorPositionBeforeTabSwitch() {
        // AppKit can resize and scroll a text view when its workspace leaves the window.
        detachedEditorPosition = editorPosition
    }

    func restoreEditorPositionAfterTabSwitch() {
        guard let position = detachedEditorPosition else { return }
        detachedEditorPosition = nil
        if canEditSource { editor.restoreEditorScroll(position) }
    }

    func rememberPreviewBeforeTabSwitch() -> TabPreview? {
        if let buildSession, visibleLive != nil || pdfView.document != nil {
            detachedPreview = TabPreview(session: buildSession, viewport: pdfView.captureTabViewport(),
                                         liveOrigin: visibleLive?.view.contentView.bounds.origin,
                                         searchQuery: pdfSearchBar.visibleQuery, showsLog: !logPanel.isHidden)
        } else {
            detachedPreview = nil
        }
        return detachedPreview
    }

    func restorePreviewAfterTabSwitch(_ previous: TabPreview?) {
        bindLiveView()
        let preview = previous?.session === buildSession ? previous : detachedPreview
        detachedPreview = nil
        guard let preview, preview.session === buildSession else { return }
        pdfSearchBar.restoreVisibleQuery(isTeXpressoEnabled ? nil : preview.searchQuery)
        setLogVisible(preview.showsLog)
        view.layoutSubtreeIfNeeded()
        if let origin = preview.liveOrigin, let canvas = visibleLive?.view {
            canvas.layoutSubtreeIfNeeded()
            canvas.contentView.scroll(to: origin)
            canvas.reflectScrolledClipView(canvas.contentView)
        } else if let viewport = preview.viewport {
            pdfView.restoreTabViewport(viewport)
        }
        updatePreviewControls()
    }

    var projectWorkspaceState: ProjectHistory.WorkspaceState {
        let sidebar = sidebarLayout
        let savedPDF: ProjectHistory.PDFPosition?
        if let target = buildSession?.target, let viewport = pdfView.captureSavedViewport() {
            savedPDF = .init(target: target, viewport: viewport)
        } else {
            savedPDF = documentTabs?.pendingProjectPDF
        }
        return .init(layout: workspaceLayout, sidebarWidth: sidebar.width, sidebarCollapsed: sidebar.isCollapsed,
                     editorFraction: editorSplitFraction, pdf: savedPDF)
    }

    func restoreProjectWorkspace(_ state: ProjectHistory.WorkspaceState) {
        restoreSidebar(SidebarLayout(width: state.sidebarWidth.flatMap { $0.isFinite && $0 > 0 ? $0 : nil },
                                     isCollapsed: state.sidebarCollapsed))
        setWorkspaceLayout(state.layout)
        restoreEditorSplitFraction(state.editorFraction.flatMap { $0.isFinite && (0...1).contains($0) ? $0 : nil })
        documentTabs?.pendingProjectPDF = state.pdf
        restoreProjectPDFIfReady()
    }

    func restoreProjectPDFIfReady() {
        guard let tabs = documentTabs, let saved = tabs.pendingProjectPDF,
              buildSession?.target == saved.target, pdfView.document != nil,
              view.window?.contentViewController === self else { return }
        tabs.pendingProjectPDF = nil
        view.layoutSubtreeIfNeeded()
        pdfView.restoreSavedViewport(saved.viewport)
    }

    func endTypingGroup() {
        if canEditSource { editor.endTypingGroup() }
    }

    @objc func compile(_ sender: Any?) {
        bindBuildSession()
        buildSession?.compile()
    }

    @objc private func performPreviewBuildAction(_ sender: Any?) {
        if usesTypstCompiler && (isAutoCompiling || canCompile) { toggleAutoCompile() }
        else if canStopCompilation { stopCompilation() }
        else { compile(sender) }
    }

    func stopCompilation() {
        buildSession?.stopCompilation()
    }

    func restartTypstPreview() {
        buildSession?.restartTypstPreview()
    }

    @objc func toggleTeXpresso(_ sender: Any?) {
        guard canUseTeXpresso else { return }
        if !isTeXpressoEnabled && TeXpressoPreview.findEngine() == nil {
            let alert = NSAlert()
            alert.messageText = "TeXpresso is not installed"
            alert.informativeText = "Run scripts/install-texpresso.sh from the PageQuoin source folder, or select a compatible headless binary in Build → Choose TeXpresso…"
            if let window = view.window { alert.beginSheetModal(for: window) }
            return
        }
        buildSession?.toggleTeXpresso()
    }

    func refreshTeXpressoEngine(selected: Bool) {
        if selected && canUseTeXpresso && !isTeXpressoEnabled { buildSession?.toggleTeXpresso() }
        else { buildSession?.restartTeXpresso() }
    }

    private func sourcePreviewLocation() -> (ProjectBuildSession, SyncTeXMap.PDFLocation)? {
        guard canEditSource else { return nil }
        let file = documentURL
        let line = editor.caretLine
        let workspaces = file == nil ? [self] : [self] + tabWorkspaces.filter { $0 !== self }
        for workspace in workspaces {
            guard let session = workspace.buildSession, file != nil || session.target == nil,
                  let location = session.preview?.syncTeX?.forward(file: file, line: line) else { continue }
            return (session, location)
        }
        return nil
    }

    @objc func showSourceInPDF(_ sender: Any? = nil) {
        if let live = buildSession?.liveTeX, let file = documentURL, canEditSource {
            if workspaceLayout == .editorOnly { setWorkspaceLayout(.split) }
            live.show(file: ProjectBuildSession.normalized(file), line: editor.caretLine)
            return
        }
        guard let (session, location) = sourcePreviewLocation() else { return }
        if workspaceLayout == .editorOnly { setWorkspaceLayout(.split) }
        attachBuildSession(session)
        _ = pdfView.revealSourceLocation(pageIndex: location.pageIndex, rect: location.rect)
    }

    private func showSourceFromPDF(pageIndex: Int, point: CGPoint) -> Bool {
        guard let session = buildSession, let preview = session.preview,
              let location = preview.syncTeX?.inverse(pageIndex: pageIndex, point: point) else { return false }
        return navigateToSource(file: location.file, line: location.line) { [weak self] workspace in
            guard let self, workspace !== self, workspace.documentTabs === documentTabs else { return }
            workspace.attachBuildSession(session)
            if workspace.pdfView.document === preview.document {
                let rect = CGRect(origin: point, size: CGSize(width: 1, height: 1))
                _ = workspace.pdfView.revealSourceLocation(pageIndex: pageIndex, rect: rect, highlightLine: false)
            }
        }
    }

    func showBuildFiles() {
        if let buildFilesDirectory { NSWorkspace.shared.open(buildFilesDirectory) }
    }

    func cleanBuildFiles() {
        guard canCleanBuildFiles, let directory = projectDirectory, let window = view.window,
              window.attachedSheet == nil else { return }
        isCleaningBuildFiles = true
        Task { [weak self, weak window] in
            defer { self?.isCleaningBuildFiles = false }
            do {
                try await Task.detached {
                    try TectonicCompiler.cleanBuildArtifacts(in: directory)
                }.value
                if let self, view.window === window {
                    statusLabel.stringValue = "Build files cleaned"
                }
            } catch {
                if let window, window.isVisible, window.attachedSheet == nil {
                    _ = await NSAlert(error: error).beginSheetModal(for: window)
                }
            }
        }
    }

    func toggleAutoCompile() {
        bindBuildSession()
        buildSession?.toggleAutomatic()
    }

    private func bindBuildSession() {
        let folder = fileTreeRoot
        projectMainDocument = ProjectBuildSession.mainFile(in: folder, for: documentURL)
        fileTree.setMainFile(projectMainDocument)
        refreshProjectOutline()
        let session: ProjectBuildSession
        if let target = projectMainDocument ?? document.flatMap({ compilationSource(for: $0, in: folder) }) {
            session = ProjectBuildSession.shared(root: folder, target: target)
        } else if let document, document.kind.isBuildSource && document.fileURL == nil {
            if let buildSession, buildSession.target == nil { return }
            session = ProjectBuildSession.untitled(document: document)
        } else {
            if let buildSession {
                buildSession.detach(self)
                self.buildSession = nil
                display(nil)
                bindLiveView()
                showLog("No build log yet.")
                updateBuildProblems(nil)
                setLogVisible(false)
                updatePreviewControls()
            }
            updateStandaloneStatus()
            updateToolbar()
            return
        }
        attachBuildSession(session)
    }

    private func attachBuildSession(_ session: ProjectBuildSession) {
        guard buildSession !== session else { return }
        buildSession?.detach(self)
        detachedPreview = nil
        pdfView.discardPendingTabViewport()
        buildSession = session
        session.attach(self)
    }

    private func compilationSource(for document: TeXDocument, in folder: URL?) -> URL? {
        if document.kind.isBuildSource { return document.fileURL }
        guard let root = folder.map(ProjectBuildSession.normalized) else { return nil }
        return document.tabs?.documents.lazy.compactMap { candidate -> URL? in
            guard candidate.kind.isBuildSource, let location = candidate.fileURL else { return nil }
            let file = ProjectBuildSession.normalized(location)
            return ProjectBuildSession.contains(file, in: root) ? file : nil
        }.first
    }

    private func refreshProjectOutline() {
        guard isViewLoaded else { return }
        if document?.kind == .typst {
            outline.updateTypst(source: editor.source, file: documentURL.map(ProjectBuildSession.normalized))
            return
        }
        outline.update { [weak self] in self?.projectOutlineSource() }
    }

    @objc private func refreshOutlineOnActivation(_ notification: Notification) {
        guard isViewLoaded, view.window?.isMainWindow == true else { return }
        bindBuildSession()
        buildSession?.refreshSharedPreview()
    }

    private func projectOutlineSource() -> ProjectOutline {
        let source = canUseLaTeXCommands ? editor.source : ""
        let fallback = ProjectOutline.document(source: source, file: documentURL.map(ProjectBuildSession.normalized))
        guard let folder = fileTreeRoot else { return fallback }
        let root = ProjectBuildSession.normalized(folder)
        let target = projectMainDocument ?? openOutlineMainFile(in: root)
            ?? document.flatMap { compilationSource(for: $0, in: root) }
        guard let target, ProjectFileKind.detect(for: target) == .latex,
              ProjectBuildSession.contains(ProjectBuildSession.normalized(target), in: root) else { return fallback }
        return .project(main: target, root: root, openSources: ProjectBuildSession.openSources(in: root))
    }

    private func openOutlineMainFile(in root: URL) -> URL? {
        // An open full document remains the outline root when a referenced fragment becomes active.
        let documents = [document].compactMap { $0 } + (documentTabs?.documents ?? [])
        return documents.lazy.compactMap { document -> URL? in
            guard document.kind == .latex, let url = document.fileURL,
                  document.source.contains("\\documentclass") else { return nil }
            let file = ProjectBuildSession.normalized(url)
            return ProjectBuildSession.contains(file, in: root) ? file : nil
        }.first
    }

    private func revealOutlineHeading(_ heading: TeXOutlineHeading) {
        if let file = heading.file, let root = fileTreeRoot.map(ProjectBuildSession.normalized),
           !ProjectBuildSession.contains(file, in: root) { return }
        jump(to: heading.file, range: heading.range)
    }

    @discardableResult
    private func setMainFile(_ url: URL?) -> Bool {
        guard let folder = fileTreeRoot, ProjectBuildSession.setMainFile(url, in: folder) else { return false }
        bindBuildSession()
        let root = ProjectBuildSession.normalized(folder)
        for case let document as TeXDocument in NSDocumentController.shared.documents {
            if let workspace = document.workspace, workspace !== self,
               workspace.fileTreeRoot.map(ProjectBuildSession.normalized) == root {
                workspace.bindBuildSession()
            }
        }
        return true
    }

    func closeWorkspace() {
        sourceLinkTask?.cancel()
        projectSearch?.dismiss()
        discardNextPreview()
        if let document, document.kind.isEditable {
            // The next watch snapshot must switch closed buffers back to disk,
            // even when a save or discard left the document clean.
            ProjectBuildSession.sourceDidChange(in: document, primary: buildSession,
                                                liveOnly: !document.isDocumentEdited)
        }
        buildSession?.detach(self)
        buildSession = nil
    }

    func applyProjectReplacement(_ file: ProjectReplacementFile, replacement: String) -> Bool {
        guard let document, canEditSource else { return false }
        _ = view
        return editor.applyProjectReplacement(ranges: file.ranges, replacement: replacement, expected: document.source)
    }

    @objc func showProjectSearch(_ sender: Any? = nil) {
        guard let root = fileTreeRoot, let parent = view.window else { return }
        guard parent.attachedSheet == nil else { return }
        let search = ProjectSearchController(root: root, openSources: ProjectBuildSession.openSources(in: root))
        if canEditSource { search.initialQuery = editor.searchSelection }
        search.openSourcesProvider = { ProjectBuildSession.openSources(in: root) }
        search.onNavigate = { [weak self] url, range in self?.jump(to: url, range: range) }
        projectSearch = search
        search.show(attachedTo: parent)
    }

    @objc func showSections() { showQuickOpen(query: "@") }

    func showQuickOpen(query: String = "") {
        guard let root = fileTreeRoot, let parent = view.window, parent.attachedSheet == nil else { return }
        let openFiles = [documentURL].compactMap { $0 } + projectTabDocumentURLs
        let search = ProjectSearchController(root: root, openFiles: openFiles)
        search.initialQuery = query
        search.currentSource = canEditSource ? outlineFile : nil
        search.outlineProvider = { [weak self] in
            guard let self else { return [] }
            let typst = document?.kind == .typst
            let source = typst ? editor.source : ""
            let file = outlineFile
            let snapshot = typst ? nil : projectOutlineSource()
            let worker = Task.detached(priority: .userInitiated) {
                if typst { return TypstSyntax.headings(in: source, file: file) }
                return snapshot?.headings() ?? []
            }
            return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        }
        search.onOpenFile = { [weak self] url, line in self?.jump(to: url, line: line) }
        search.onNavigate = { [weak self] url, range in self?.jump(to: url, range: range) }
        projectSearch = search
        search.show(attachedTo: parent)
    }

    func toggleComment() {
        if canToggleComment { editor.toggleComment() }
    }

    func completeCommand() {
        if canUseLaTeXCommands { editor.completeCommand() }
    }

    func openLinkAtCaret() {
        if canUseLaTeXCommands { editor.openLinkAtCaret() }
    }

    @objc func promptForLine() {
        guard canEditSource, let window = view.window else { return }
        if canSearchProject && documentURL != nil {
            showQuickOpen(query: ":")
            return
        }
        let alert = NSAlert()
        alert.messageText = "Go to Line"
        alert.addButton(withTitle: "Go")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 180, height: 24))
        field.placeholderString = "Line number"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        Task {
            guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn,
                  let line = Int(field.stringValue.trimmingCharacters(in: .whitespaces)), line > 0 else { return }
            jump(to: nil, line: line)
        }
    }

    @objc func exportPDF(_ sender: Any?) {
        guard let pdfData = buildSession?.preview?.data, let window = view.window else { return }
        let panel = NSSavePanel()
        panel.title = "Export PDF"
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        let target = projectMainDocument ?? document?.fileURL
        let name = target?.deletingPathExtension().lastPathComponent ?? "Untitled"
        panel.nameFieldStringValue = name + ".pdf"
        panel.directoryURL = target?.deletingLastPathComponent()
        Task {
            let response = await panel.beginSheetModal(for: window)
            guard response == .OK, let url = panel.url else { return }
            do {
                try pdfData.write(to: url, options: .atomic)
            } catch {
                _ = await NSAlert(error: error).beginSheetModal(for: window)
            }
        }
    }

    @objc func toggleLog(_ sender: Any?) {
        setLogVisible(logPanel.isHidden)
    }

    @objc func zoomIn(_ sender: Any?) {
        guard canZoomIn else { return }
        if let visibleLive { return visibleLive.view.zoomIn() }
        pdfView.autoScales = false
        pdfView.zoomIn(sender)
    }

    @objc func zoomOut(_ sender: Any?) {
        guard canZoomOut else { return }
        if let visibleLive { return visibleLive.view.zoomOut() }
        pdfView.autoScales = false
        pdfView.zoomOut(sender)
    }

    @objc func fitPDF(_ sender: Any?) {
        if let visibleLive { return visibleLive.view.fitWidth() }
        guard canFitPreview else { return }
        pdfView.autoScales = true
        updatePreviewControls()
    }

    var canSearchPDF: Bool { visibleLive == nil && pdfView.document != nil }

    var hasPDFFindFocus: Bool {
        guard canSearchPDF, !pdfView.isHiddenOrHasHiddenAncestor, let window = pdfView.window,
              window === NSApp.keyWindow else { return false }
        if workspaceLayout == .pdfOnly || pdfSearchBar.hasFocus { return true }
        return (window.firstResponder as? NSView)?.isDescendant(of: pdfView) == true
    }

    func findInPDF(_ action: NSTextFinder.Action = .showFindInterface) {
        guard canSearchPDF else { return }
        if workspaceLayout == .editorOnly { setWorkspaceLayout(.split) }
        switch action {
        case .nextMatch: pdfSearchBar.move(1)
        case .previousMatch: pdfSearchBar.move(-1)
        default: pdfSearchBar.show()
        }
    }

    func buildDidChange(_ session: ProjectBuildSession) {
        guard buildSession === session else { return }
        if pdfView.document !== session.preview?.document {
            display(session.preview)
            restoreProjectPDFIfReady()
            for workspace in tabWorkspaces where workspace !== self && workspace.isViewLoaded {
                workspace.updateSourceJumpButton()
            }
        }
        bindLiveView()
        if logView.string != session.log {
            showLog(session.log)
            if session.phase == .failed && !session.isTypstLive { setLogVisible(true) }
        }
        updateBuildProblems(session)
        updateStatus(session)
        updatePreviewControls()
        updateToolbar()
    }

    // A tab owns its PDFKit view, but the project owns the live canvas. Move that
    // canvas to the selected tab so a tab switch never restarts the engine or scrolls.
    private func bindLiveView() {
        guard isViewLoaded, view.window != nil, let container = pdfView.superview else { return }
        let live = buildSession?.liveTeX
        if let previous = attachedLiveView, previous !== live?.view, previous.superview === container {
            previous.removeFromSuperview()
            attachedLiveView = nil
        }
        if let live, live.view.superview !== container {
            let canvas = live.view
            canvas.removeFromSuperview()
            canvas.isHidden = !live.hasFrame
            canvas.darkMode = pdfView.usesDarkAppearance
            if !pdfView.frame.isEmpty { canvas.frame = pdfView.frame }
            insertPreview(canvas, in: container)
            attachedLiveView = canvas
            live.onChange = { [weak self] in self?.refreshLiveView() }
            live.onInverse = { [weak self] file, line in
                self?.navigateToSource(file: file, line: line)
            }
            canvas.onPageChange = { [weak self] _ in
                guard let self else { return }
                pdfPageNavigator.showLive(visibleLive)
            }
            canvas.onScaleChange = { [weak self] _ in self?.updatePreviewControls() }
        }
        refreshLiveView()
    }

    private func refreshLiveView() {
        let live = buildSession?.liveTeX
        let showing = live?.hasFrame == true
        if showing { pdfSearchBar.restoreVisibleQuery(nil) }
        live?.view.isHidden = !showing
        pdfView.isHidden = showing || pdfView.document == nil
        previewPlaceholder.isHidden = showing || pdfView.document != nil
        if let live {
            previewHint.stringValue = live.warning == nil ? "Starting TeXpresso…" : "Waiting for valid LaTeX"
        } else if buildSession?.phase == .building {
            previewHint.stringValue = usesTypstCompiler ? "Starting preview…" : "Compiling…"
        } else if buildSession?.phase == .failed {
            previewHint.stringValue = "Check the build log with ⌘L"
        } else {
            previewHint.stringValue = hasBuildTarget ? "Press ⌘R to compile" : "Open a LaTeX or Typst document"
        }
        pdfPageNavigator.showLive(visibleLive)
        updatePreviewControls()
        if let buildSession { updateStatus(buildSession) }
    }

    private func display(_ preview: ProjectBuildSession.Preview?) {
        if buildSession?.isTypstLive == true, let preview, let container = pdfView.superview,
           pdfView.window != nil, !pdfView.isHiddenOrHasHiddenAncestor,
           let viewport = pdfView.captureTabViewport() {
            if nextPDFView?.document === preview.document { return }
            let next = nextPDFView ?? PreviewPDFView()
            if nextPDFView == nil { configurePreview(next) }
            nextPDFView = next
            next.usesDarkAppearance = pdfView.usesDarkAppearance
            if next.superview == nil {
                next.frame = pdfView.frame
                insertPreview(next, in: container, behind: pdfView)
            }
            next.prepareLivePreview(preview.document, viewport: viewport) { [weak self] in
                guard let self, let next = nextPDFView, let current = buildSession?.preview,
                      current.document === next.document else { return }
                // Keep any scrolling or zooming that happened during rendering.
                if let latest = pdfView.captureTabViewport(), latest != viewport {
                    next.restoreTabViewport(latest)
                }
                let focused = (pdfView.window?.firstResponder as? NSView)?.isDescendant(of: pdfView) == true
                nextPDFView = pdfView
                pdfView = next
                pdfPageNavigator.bind(to: next)
                pdfSearchBar.setPreviewData(current.data, in: next)
                if focused { next.window?.makeFirstResponder(next) }
                discardNextPreview()
                restoreProjectPDFIfReady()
                updatePreviewControls()
            }
            return
        }
        discardNextPreview()
        pdfView.replaceDocument(preview?.document)
        previewPlaceholder.isHidden = preview != nil
        pdfSearchBar.setPreviewData(preview?.data, in: pdfView)
    }

    private func discardNextPreview() {
        guard let next = nextPDFView else { return }
        next.cancelLivePreview()
        next.removeFromSuperview()
        next.document = nil
    }

    @objc private func previewChanged(_ notification: Notification) {
        if notification.object as? PreviewPDFView === pdfView { updatePreviewControls() }
    }

    private func updatePreviewControls() {
        zoomOutButton.isEnabled = canZoomOut
        zoomInButton.isEnabled = canZoomIn
        fitButton.isEnabled = canFitPreview
        if let visibleLive {
            zoomLabel.stringValue = "\(Int((100 * visibleLive.view.scale).rounded()))%"
            return
        }
        guard let pdf = pdfView.document, pdf.pageCount > 0 else {
            zoomLabel.stringValue = "—"
            return
        }
        let scale = pdfView.scaleFactor
        zoomLabel.stringValue = scale.isFinite && scale > 0 ? "\(Int((100 * scale).rounded()))%" : "—"
    }

    func setAutosaveWarning(_ warning: String?) {
        guard autosaveWarning != warning else { return }
        autosaveWarning = warning
        if let buildSession { updateStatus(buildSession) }
        else { updateStandaloneStatus() }
    }

    func setExternalFileNotice(_ notice: String?) {
        guard externalFileNotice != notice else { return }
        externalFileNotice = notice
        if let buildSession { updateStatus(buildSession) }
        else { updateStandaloneStatus() }
    }

    private func updateStandaloneStatus() {
        if let linkNotice {
            statusLabel.stringValue = linkNotice
        } else if let externalFileNotice {
            statusLabel.stringValue = externalFileNotice
        } else if autosaveWarning != nil {
            statusLabel.stringValue = "Autosave failed"
        } else {
            switch document?.kind {
            case .image: statusLabel.stringValue = "Read-only image"
            case .pdf: statusLabel.stringValue = "Read-only PDF"
            default: statusLabel.stringValue = "Ready"
            }
        }
        statusLabel.toolTip = linkNotice ?? externalFileNotice ?? autosaveWarning
        let hasWarning = linkNotice != nil || externalFileNotice != nil || autosaveWarning != nil
        let symbol = hasWarning ? "exclamationmark.circle.fill" : "circle"
        statusImage.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        statusImage.contentTintColor = hasWarning ? AppPalette.warning : AppPalette.secondaryText
    }

    private func updateStatus(_ session: ProjectBuildSession) {
        let message: String
        let symbol: String
        let color: NSColor
        switch session.phase {
        case .ready where session.liveTeX != nil, .outdated where session.liveTeX != nil:
            (message, symbol, color) = (session.liveTeX?.hasFrame == true ? "Live Preview" : "Starting Live Preview…",
                                       "bolt.fill", AppPalette.accent)
        case .ready:
            (message, symbol, color) = ("Ready", "circle", AppPalette.secondaryText)
        case .building where session.isTypstLive:
            (message, symbol, color) = ("Starting preview…", "bolt.fill", AppPalette.accent)
        case .building:
            (message, symbol, color) = ("Compiling with \(session.engineName)…", "arrow.clockwise", AppPalette.accent)
        case .stopping:
            (message, symbol, color) = ("Stopping compilation…", "stop.circle", AppPalette.secondaryText)
        case .stopped:
            (message, symbol, color) = ("Compilation stopped", "stop.circle", AppPalette.secondaryText)
        case .complete:
            message = session.exportedPDF.map { "Saved \($0.lastPathComponent)" }
                ?? (session.isTypstLive ? "Ready" : "Build complete")
            if session.pdfExportWarning == nil {
                (symbol, color) = ("checkmark.circle.fill", AppPalette.success)
            } else {
                (symbol, color) = ("exclamationmark.circle.fill", AppPalette.warning)
            }
        case .outdated:
            if session.automatic {
                (message, symbol, color) = ("Updating preview…", "circle.dotted", AppPalette.secondaryText)
            } else {
                (message, symbol, color) = ("Source changed · Press ⌘R to update the preview", "circle.dotted", AppPalette.warning)
            }
        case .failed:
            if session.isTypstLive, let issue = session.diagnostics.first(where: { $0.severity == .error }) {
                message = [issue.location, issue.message, "⌘L for details"].compactMap { $0 }.joined(separator: " · ")
            } else {
                message = !canExport ? "Build failed · See the build log" : "Build failed · Showing the last successful PDF"
            }
            (symbol, color) = ("exclamationmark.circle.fill", AppPalette.error)
        }
        let problemCount = session.diagnostics.count
        let problems = problemCount == 1 ? "1 problem" : "\(problemCount) problems"
        let liveWarning = linkNotice ?? session.liveTeX?.warning ?? session.liveTeXFailure
        let liveLabel = session.liveTeX != nil ? "TeXpresso" : nil
        statusLabel.stringValue = [externalFileNotice, liveWarning, message, liveLabel, problemCount > 0 ? problems : nil, session.target?.lastPathComponent,
                                   session.automatic ? (session.isTypst ? "Live Preview" : "Auto-compile") : nil,
                                   autosaveWarning == nil ? nil : "Autosave failed",
                                   session.pdfExportWarning == nil ? nil : "PDF not saved"]
            .compactMap { $0 }.joined(separator: " · ")
        let warnings = [externalFileNotice, liveWarning, autosaveWarning, session.pdfExportWarning].compactMap { $0 }
        statusLabel.toolTip = warnings.isEmpty ? nil : warnings.joined(separator: "\n")
        statusImage.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        statusImage.contentTintColor = liveWarning == nil ? color : AppPalette.warning
    }

    private func makePane(header: NSView, content: NSViewController) -> NSViewController {
        let controller = NSViewController()
        let panel = NSView()
        controller.view = panel
        controller.addChild(content)
        content.view.clipsToBounds = true
        for child in [header, content.view] {
            child.translatesAutoresizingMaskIntoConstraints = false
            panel.addSubview(child)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: panel.topAnchor),
            header.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: FileTabStrip.height),
            content.view.topAnchor.constraint(equalTo: header.bottomAnchor),
            content.view.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            content.view.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            content.view.bottomAnchor.constraint(equalTo: panel.bottomAnchor)
        ])
        return controller
    }

    private func makeHeader(title: String, symbol: String, accessory: NSView?) -> NSView {
        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 11.5, weight: .semibold)
        heading.textColor = AppPalette.secondaryText
        heading.lineBreakMode = .byTruncatingTail
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        icon.contentTintColor = AppPalette.accent
        let titleGroup = NSStackView(views: [icon, heading])
        titleGroup.alignment = .centerY
        titleGroup.spacing = 7
        return makeHeader(leading: titleGroup, accessory: accessory)
    }

    private func makeHeader(leading: NSView, accessory: NSView?) -> NSView {
        let header = WorkspaceSurface(AppPalette.chrome)
        let rule = WorkspaceSurface(AppPalette.rule)
        for child in [leading, rule] {
            child.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(child)
        }
        NSLayoutConstraint.activate([
            leading.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 12),
            leading.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            leading.trailingAnchor.constraint(lessThanOrEqualTo: header.trailingAnchor, constant: -12),
            rule.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            rule.bottomAnchor.constraint(equalTo: header.bottomAnchor),
            rule.heightAnchor.constraint(equalToConstant: 1)
        ])
        if let accessory {
            accessory.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(accessory)
            NSLayoutConstraint.activate([
                accessory.leadingAnchor.constraint(greaterThanOrEqualTo: leading.trailingAnchor, constant: 8),
                accessory.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -9),
                accessory.centerYAnchor.constraint(equalTo: header.centerYAnchor)
            ])
        }
        return header
    }

    private func makePreviewControls() -> NSView {
        let buttons: [(NSButton, String, String, Selector)] = [
            (zoomOutButton, "minus", "Zoom Out (⌘−)", #selector(zoomOut(_:))),
            (zoomInButton, "plus", "Zoom In (⌘+)", #selector(zoomIn(_:))),
            (fitButton, "arrow.up.left.and.arrow.down.right", "Fit PDF (⌘0)", #selector(fitPDF(_:))),
            (pdfAppearanceButton, "moon", "Use Dark PDF Appearance", #selector(togglePDFAppearance(_:)))
        ]
        for (button, symbol, label, action) in buttons {
            button.title = ""
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
            button.imagePosition = .imageOnly
            button.bezelStyle = .accessoryBarAction
            button.showsBorderOnlyWhileMouseInside = true
            button.contentTintColor = AppPalette.secondaryText
            button.target = self
            button.action = action
            button.toolTip = label
            button.widthAnchor.constraint(equalToConstant: button == fitButton || button == pdfAppearanceButton ? 24 : 22).isActive = true
            button.heightAnchor.constraint(equalToConstant: 24).isActive = true
        }
        pdfAppearanceButton.setAccessibilityIdentifier("TogglePDFAppearance")
        zoomLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        zoomLabel.textColor = AppPalette.secondaryText
        zoomLabel.alignment = .center
        zoomLabel.setAccessibilityLabel("PDF Zoom")
        zoomLabel.toolTip = "Hold Control and scroll to zoom"
        zoomLabel.widthAnchor.constraint(equalToConstant: 39).isActive = true
        let steppers = NSStackView(views: [zoomOutButton, zoomLabel, zoomInButton])
        steppers.alignment = .centerY
        steppers.spacing = 0
        steppers.detachesHiddenViews = true
        steppers.translatesAutoresizingMaskIntoConstraints = false
        let tray = WorkspaceSurface(AppPalette.raised, radius: 7)
        tray.addSubview(steppers)
        NSLayoutConstraint.activate([
            steppers.leadingAnchor.constraint(equalTo: tray.leadingAnchor, constant: 2),
            steppers.trailingAnchor.constraint(equalTo: tray.trailingAnchor, constant: -2),
            steppers.topAnchor.constraint(equalTo: tray.topAnchor),
            steppers.bottomAnchor.constraint(equalTo: tray.bottomAnchor)
        ])
        let controls = NSStackView(views: [tray, fitButton, pdfAppearanceButton])
        controls.alignment = .centerY
        controls.spacing = 3
        return controls
    }

    @objc private func togglePDFAppearance(_ sender: Any?) {
        UserDefaults.standard.set(!pdfView.usesDarkAppearance, forKey: Self.pdfDarkAppearanceKey)
        NotificationCenter.default.post(name: Self.pdfAppearanceDidChange, object: nil)
    }

    @objc private func updatePDFAppearance(_ notification: Notification? = nil) {
        let isDark = UserDefaults.standard.bool(forKey: Self.pdfDarkAppearanceKey)
        pdfView.usesDarkAppearance = isDark
        buildSession?.liveTeX?.view.darkMode = isDark
        nextPDFView?.usesDarkAppearance = isDark
        let label = isDark ? "Use Light PDF Appearance" : "Use Dark PDF Appearance"
        pdfAppearanceButton.image = NSImage(systemSymbolName: isDark ? "sun.max" : "moon", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        pdfAppearanceButton.contentTintColor = isDark ? AppPalette.accent : AppPalette.secondaryText
        pdfAppearanceButton.toolTip = label
        pdfAppearanceButton.setAccessibilityLabel(label)
    }

    private func configurePreview(_ pdfView: PreviewPDFView) {
        for notification in [Notification.Name.PDFViewScaleChanged, .PDFViewPageChanged] {
            NotificationCenter.default.addObserver(self, selector: #selector(previewChanged(_:)),
                                                   name: notification, object: pdfView)
        }
        pdfView.displayMode = .singlePageContinuous
        pdfView.backgroundColor = AppPalette.preview
        pdfView.displaysPageBreaks = true
        pdfView.pageBreakMargins = NSEdgeInsets(top: 21, left: 18, bottom: 21, right: 18)
        pdfView.pageShadowsEnabled = true
        pdfView.minScaleFactor = 0.15
        pdfView.maxScaleFactor = 5
        pdfView.isHidden = true
        pdfView.onSourceJump = { [weak self] page, point in self?.showSourceFromPDF(pageIndex: page, point: point) == true }
    }

    private func insertPreview(_ child: NSView, in container: NSView, behind front: NSView? = nil) {
        child.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(child, positioned: front == nil ? .above : .below, relativeTo: front)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            child.topAnchor.constraint(equalTo: pdfSearchBar.bottomAnchor),
            child.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
    }

    private func makePreview() -> NSViewController {
        let controller = NSViewController()
        let container = WorkspaceSurface(AppPalette.preview)
        controller.view = container

        configurePreview(pdfView)
        pdfSearchBar.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(pdfSearchBar)
        NSLayoutConstraint.activate([
            pdfSearchBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            pdfSearchBar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            pdfSearchBar.topAnchor.constraint(equalTo: container.topAnchor)
        ])
        insertPreview(pdfView, in: container)
        insertPreview(previewPlaceholder, in: container)

        let artwork = NSImageView()
        artwork.image = NSImage(systemSymbolName: "doc.richtext", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 42, weight: .light))
        artwork.contentTintColor = AppPalette.folderTint
        let title = NSTextField(labelWithString: "PDF Preview")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.textColor = AppPalette.text
        previewHint.textColor = AppPalette.secondaryText
        previewHint.font = .systemFont(ofSize: 12)
        let emptyState = NSStackView(views: [artwork, title, previewHint])
        emptyState.setCustomSpacing(5, after: title)
        emptyState.orientation = .vertical
        emptyState.alignment = .centerX
        emptyState.spacing = 13
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        previewPlaceholder.addSubview(emptyState)
        NSLayoutConstraint.activate([
            emptyState.centerXAnchor.constraint(equalTo: previewPlaceholder.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: previewPlaceholder.centerYAnchor)
        ])
        return controller
    }

    private func makeLogPanel() {
        rawLogScroll.hasVerticalScroller = true
        rawLogScroll.autohidesScrollers = true
        rawLogScroll.backgroundColor = AppPalette.editor
        rawLogScroll.documentView = logView
        logView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        logView.backgroundColor = AppPalette.editor
        logView.textColor = AppPalette.text
        logView.isEditable = false
        logView.isRichText = false
        logView.string = "No build log yet."
        logView.textContainerInset = NSSize(width: 12, height: 8)
        logView.isVerticallyResizable = true
        logView.autoresizingMask = [.width]
        logView.textContainer?.widthTracksTextView = true
        logView.setAccessibilityLabel("Raw Build Log")
        logModeControl.segmentCount = 2
        logModeControl.setLabel("Problems", forSegment: 0)
        logModeControl.setLabel("Raw Log", forSegment: 1)
        logModeControl.trackingMode = .selectOne
        logModeControl.selectedSegment = 0
        logModeControl.controlSize = .small
        logModeControl.target = self
        logModeControl.action = #selector(changeBuildLogMode(_:))
        logModeControl.setAccessibilityIdentifier("BuildLogMode")
        logModeControl.setAccessibilityLabel("Build Log View")
        buildProblems.onNavigate = { [weak self] source in
            guard let self, let session = buildSession else { return }
            navigateToSource(file: source.file, line: source.line) { workspace in
                workspace.attachBuildSession(session)
                workspace.logModeControl.selectedSegment = 0
                workspace.changeBuildLogMode(nil)
                workspace.setLogVisible(true)
            }
        }
        let header = makeHeader(title: "Build Log", symbol: "terminal", accessory: logModeControl)
        for child in [header, rawLogScroll, buildProblems] {
            child.translatesAutoresizingMaskIntoConstraints = false
            logPanel.addSubview(child)
        }
        let headerHeight = header.heightAnchor.constraint(equalToConstant: 0)
        logHeaderHeight = headerHeight
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: logPanel.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: logPanel.trailingAnchor),
            header.topAnchor.constraint(equalTo: logPanel.topAnchor),
            headerHeight,
        ])
        for child in [rawLogScroll, buildProblems] {
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: logPanel.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: logPanel.trailingAnchor),
                child.topAnchor.constraint(equalTo: header.bottomAnchor),
                child.bottomAnchor.constraint(equalTo: logPanel.bottomAnchor),
            ])
        }
        updateBuildProblems(nil)
        changeBuildLogMode(nil)
    }

    @objc private func changeBuildLogMode(_ sender: Any?) {
        let showsRawLog = logModeControl.selectedSegment == 1
        rawLogScroll.isHidden = !showsRawLog
        buildProblems.isHidden = showsRawLog
    }

    private func updateBuildProblems(_ session: ProjectBuildSession?) {
        let diagnostics = session?.diagnostics ?? []
        let title = diagnostics.isEmpty ? "Problems" : "Problems (\(diagnostics.count))"
        if logModeControl.label(forSegment: 0) != title { logModeControl.setLabel(title, forSegment: 0) }
        let emptyMessage: String
        switch session?.phase {
        case .building: emptyMessage = "Running \(session?.engineName ?? "compiler")…"
        case .stopping: emptyMessage = "Stopping \(session?.engineName ?? "compiler")…"
        case .stopped: emptyMessage = "Compilation stopped."
        case .complete: emptyMessage = "No build problems reported."
        case .outdated: emptyMessage = "Compile to check the current source."
        case .failed: emptyMessage = "See the raw build log for details."
        case .ready, nil: emptyMessage = "No build yet."
        }
        buildProblems.update(diagnostics, emptyMessage: emptyMessage)
    }

    @discardableResult
    private func navigateToSource(file: URL?, line: Int, onOpened: ((WorkspaceController) -> Void)? = nil) -> Bool {
        if let file = file.map(ProjectBuildSession.normalized),
           documentURL.map(ProjectBuildSession.normalized) != file {
            guard let root = projectDirectory.map(ProjectBuildSession.normalized),
                  ProjectBuildSession.contains(file, in: root), ProjectFileKind.detect(for: file)?.isEditable == true,
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return false }
        } else if !canEditSource { return false }
        jump(to: file, line: line, onOpened: onOpened)
        return true
    }

    private func showLog(_ message: String) {
        logView.string = message
        logView.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }

    private func setLogVisible(_ visible: Bool) {
        if !visible && (view.window?.firstResponder === logView || buildProblems.hasFocus) {
            focusEditor()
        }
        logButton.isActive = visible
        logPanel.isHidden = !visible
        logHeight?.constant = visible ? 184 : 0
        logHeaderHeight?.constant = visible ? 32 : 0
    }

    private func updateCaret() {
        guard canEditSource, let caret = editor.caretInfo else { return }
        if positionButton.title != caret.title { positionButton.title = caret.title }
        outline.followCaret(file: outlineFile, offset: caret.offset, lineEnd: caret.lineEnd)
    }

    private func updateSection(_ title: String?) {
        sectionButton.title = title ?? ""
        sectionButton.toolTip = title.map { "\($0)\nGo to Section (⇧⌘P)" }
        sectionButton.isHidden = title == nil || !canSearchProject || !canEditSource
    }

    private func makeStatusBar() -> NSView {
        let statusBar = WorkspaceSurface(AppPalette.statusBar)
        let line = WorkspaceSurface(AppPalette.rule)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = AppPalette.secondaryText
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sectionButton.image = NSImage(systemSymbolName: "list.bullet.indent", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .medium))
        sectionButton.imagePosition = .imageLeading
        sectionButton.imageHugsTitle = true
        sectionButton.lineBreakMode = .byTruncatingTail
        sectionButton.isHidden = true
        sectionButton.setAccessibilityLabel("Go to Section")
        positionButton.isHidden = !canEditSource
        positionButton.setAccessibilityLabel("Go to Line")
        positionButton.toolTip = "Go to Line (⇧⌘L)"
        for button in [sectionButton, positionButton] {
            button.bezelStyle = .accessoryBarAction
            button.showsBorderOnlyWhileMouseInside = true
            button.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            button.contentTintColor = AppPalette.secondaryText
        }
        let details = NSStackView(views: [sectionButton, positionButton])
        details.spacing = 6
        details.alignment = .centerY
        details.detachesHiddenViews = true
        positionButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        for child in [line, statusImage, statusLabel, details] {
            child.translatesAutoresizingMaskIntoConstraints = false
            statusBar.addSubview(child)
        }
        NSLayoutConstraint.activate([
            line.topAnchor.constraint(equalTo: statusBar.topAnchor),
            line.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor),
            line.heightAnchor.constraint(equalToConstant: 1),
            statusImage.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor, constant: 12),
            statusImage.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            statusImage.widthAnchor.constraint(equalToConstant: 13),
            statusImage.heightAnchor.constraint(equalToConstant: 13),
            statusLabel.leadingAnchor.constraint(equalTo: statusImage.trailingAnchor, constant: 6),
            statusLabel.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: details.leadingAnchor, constant: -12),
            details.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            details.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor, constant: -9),
            sectionButton.widthAnchor.constraint(lessThanOrEqualTo: statusBar.widthAnchor, multiplier: 0.24)
        ])
        return statusBar
    }

    private func makeTitleBar() -> NSView {
        let sidebarButton = WorkspaceToolbarButton(symbol: "sidebar.left", target: self,
                                                   action: #selector(toggleSidebar(_:)))
        sidebarButton.toolTip = "Toggle Sidebar (⌥⌘S)"
        sidebarButton.setAccessibilityLabel("Toggle Sidebar")
        backButton.toolTip = "Go Back (⌘[)"
        forwardButton.toolTip = "Go Forward (⌘])"
        backButton.setAccessibilityLabel("Go Back")
        forwardButton.setAccessibilityLabel("Go Forward")
        updateNavigationButtons()
        projectButton.setAccessibilityIdentifier("ProjectMenu")
        searchButton.toolTip = "Search Project (⇧⌘F)"
        searchButton.setAccessibilityIdentifier("ProjectSearch")
        layoutButton.toolTip = "Layout Options"
        layoutButton.setAccessibilityIdentifier("WorkspaceLayout")
        layoutButton.setAccessibilityLabel("Layout Options")
        logButton.toolTip = "Build Log (⌘L)"
        logButton.setAccessibilityLabel("Build Log")
        return WorkspaceTitleBar(sidebar: sidebarButton, back: backButton, forward: forwardButton,
                                 project: projectButton, search: searchButton,
                                 layout: layoutButton, log: logButton)
    }

    func installToolbar(on window: NSWindow) {
        window.isOpaque = false
        window.backgroundColor = AppPalette.titleBar
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.standardWindowButton(.documentIconButton)?.isHidden = true
        updateToolbar()
    }

    @objc private func showProjectMenu(_ sender: Any?) {
        guard let button = sender as? NSButton, let app = NSApp.delegate as? AppDelegate,
              view.window?.attachedSheet == nil else { return }
        let bottom = button.isFlipped ? button.bounds.maxY : button.bounds.minY
        let mainDocuments = projectDirectory.map(makeMainDocumentMenu)
        app.projectMenu(for: projectDirectory, mainDocuments: mainDocuments).popUp(positioning: nil,
            at: NSPoint(x: button.bounds.minX, y: bottom), in: button)
    }

    private func makeMainDocumentMenu(in folder: URL) -> NSMenu {
        let root = ProjectBuildSession.normalized(folder)
        let menu = NSMenu(title: "Main Document")
        let selected = ProjectBuildSession.selectedMainFile(in: root)
        let automatic = ProjectBuildSession.automaticMainFile(in: root, for: documentURL)
        let automaticTitle = automatic.map { "Automatic — \($0.lastPathComponent)" } ?? "Automatic"
        let autoItem = menu.addItem(withTitle: automaticTitle, action: #selector(selectMainDocument(_:)), keyEquivalent: "")
        autoItem.target = self
        autoItem.state = selected == nil ? .on : .off

        var candidates = ProjectBuildSession.topLevelBuildSources(in: root)
        if let selected, !candidates.contains(selected) { candidates.append(selected) }
        if !candidates.isEmpty { menu.addItem(.separator()) }
        for file in candidates {
            let relativePath = file.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
            let item = menu.addItem(withTitle: relativePath, action: #selector(selectMainDocument(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = file
            item.state = file == selected ? .on : .off
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Choose Another File…", action: #selector(chooseMainDocument(_:)),
                     keyEquivalent: "").target = self
        return menu
    }

    @objc private func selectMainDocument(_ sender: NSMenuItem) {
        setMainFile(sender.representedObject as? URL)
    }

    @objc private func chooseMainDocument(_ sender: Any?) {
        guard let root = projectDirectory, let window = view.window, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose Main Document"
        panel.prompt = "Set Main Document"
        panel.directoryURL = root
        panel.allowedContentTypes = ["tex", "ltx", "typ"].compactMap { UTType(filenameExtension: $0) }
        Task { [weak self] in
            guard await panel.beginSheetModal(for: window) == .OK, let file = panel.url, let self else { return }
            if !setMainFile(file) {
                let alert = NSAlert()
                alert.messageText = "Choose a TeX or Typst File in This Project"
                alert.informativeText = "The main document must be inside the project folder."
                _ = await alert.beginSheetModal(for: window)
            }
        }
    }

    @objc private func showLayoutMenu(_ sender: NSButton) {
        guard let window = sender.window, window.attachedSheet == nil else { return }
        let menu = NSMenu(title: "Layout Options")
        let choices: [(WorkspaceLayout, String)] = [
            (.split, "Split View"), (.editorOnly, "Editor Only"), (.pdfOnly, "PDF Only")
        ]
        for (layout, title) in choices {
            let item = NSMenuItem(title: title, action: #selector(selectWorkspaceLayout(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = layout
            item.state = layout == workspaceLayout ? .on : .off
            menu.addItem(item)
        }
        let bottom = sender.isFlipped ? sender.bounds.maxY : sender.bounds.minY
        menu.popUp(positioning: nil, at: NSPoint(x: sender.bounds.minX, y: bottom), in: sender)
    }

    @objc private func selectWorkspaceLayout(_ sender: NSMenuItem) {
        if let layout = sender.representedObject as? WorkspaceLayout {
            setWorkspaceLayout(layout)
        }
    }

    private func updateToolbar() {
        compileButton.update(phase: buildSession?.phase, targetName: buildSession?.target?.lastPathComponent,
                             livePreview: usesTypstCompiler ? isAutoCompiling : nil)
        liveButton.isHidden = !canUseTeXpresso
        if liveButton.isActive != isTeXpressoEnabled {
            liveButton.isActive = isTeXpressoEnabled
            liveButton.setSymbol(isTeXpressoEnabled ? "bolt.fill" : "bolt")
        }
        liveButton.toolTip = isTeXpressoEnabled ? "Pause TeXpresso and show compiled PDF" : "Start TeXpresso Live Preview"
        liveButton.setAccessibilityLabel(liveButton.toolTip)
        compileButton.superview?.needsLayout = true
        updateSourceJumpButton()
        let name = projectDirectory?.lastPathComponent ?? ""
        projectButton.title = name.isEmpty ? AppIdentity.displayName : name
        projectButton.toolTip = projectDirectory?.path ?? "Open or switch projects"
        projectButton.setAccessibilityLabel("\(projectButton.title), Project Menu")
        searchButton.isEnabled = canSearchProject
        logButton.isEnabled = hasBuildTarget
    }

    private func updateSourceJumpButton() {
        sourceJumpButton.isHidden = !canEditSource || usesTypstCompiler || workspaceLayout != .split
        sourceJumpButton.isEnabled = canShowSourceInPDF
    }
}

private final class PDFPreviewHeader: WorkspaceSurface {
    private let compileButton: PreviewCompileButton
    private let liveButton: NSButton
    private let navigator: PDFPageNavigator
    private let trailingControls: NSView
    private let zoomLabel: NSTextField
    private let rule = WorkspaceSurface(AppPalette.rule)
    private let controlsSize: NSSize
    private let zoomLabelWidth: CGFloat

    init(compileButton: PreviewCompileButton, liveButton: NSButton, navigator: PDFPageNavigator, trailingControls: NSView,
         zoomLabel: NSTextField) {
        self.compileButton = compileButton
        self.liveButton = liveButton
        self.navigator = navigator
        self.trailingControls = trailingControls
        self.zoomLabel = zoomLabel
        controlsSize = trailingControls.fittingSize
        zoomLabelWidth = zoomLabel.fittingSize.width
        super.init(AppPalette.chrome)
        setAccessibilityLabel("PDF Preview")
        for child in [compileButton, liveButton, navigator, trailingControls, rule] { addSubview(child) }
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let navigationSize = navigator.intrinsicContentSize
        let navigationWidth = navigator.isHidden ? 0 : navigationSize.width
        // Reserve the page field and adjacent arrows before shortening the other controls.
        let liveWidth: CGFloat = liveButton.isHidden ? 0 : 30
        let compactNavigation = navigator.isHidden ? 0 : navigator.compactWidth
        let roomy = bounds.width >= PreviewCompileButton.regularWidth + liveWidth + navigationWidth + controlsSize.width + 36
        let edge: CGFloat = roomy ? 10 : 6
        let gap: CGFloat = roomy ? 8 : 4
        let available = bounds.width - liveWidth - controlsSize.width - 2 * (edge + gap)
        compileButton.isCompact = available < PreviewCompileButton.regularWidth + compactNavigation
        zoomLabel.isHidden = available < compileButton.intrinsicContentSize.width + compactNavigation
        let compileSize = compileButton.intrinsicContentSize
        compileButton.frame = NSRect(x: bounds.minX + edge, y: floor(bounds.midY - compileSize.height / 2),
                                     width: compileSize.width, height: compileSize.height)
        liveButton.frame = NSRect(x: compileButton.frame.maxX + 4, y: floor(bounds.midY - 13), width: 26, height: 26)
        let controlsWidth = zoomLabel.isHidden ? controlsSize.width - zoomLabelWidth : controlsSize.width
        trailingControls.frame = NSRect(x: bounds.maxX - edge - controlsWidth, y: floor(bounds.midY - controlsSize.height / 2),
                                         width: controlsWidth, height: controlsSize.height)
        let left = compileButton.frame.maxX + liveWidth + gap
        let right = trailingControls.frame.minX - gap
        let width = max(0, min(navigationWidth, right - left))
        let preferredX = bounds.midX - width / 2
        let x = min(max(left, preferredX), right - width)
        navigator.frame = NSRect(x: x, y: floor(bounds.midY - navigationSize.height / 2), width: width,
                                 height: navigationSize.height)
        rule.frame = NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: 1)
    }
}

private final class PreviewCompileButton: NSButton {
    static let regularWidth: CGFloat = 110
    private static let play = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
    private static let stop = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
    private static let pause = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
    private var hovered = false {
        didSet { if oldValue != hovered { needsDisplay = true } }
    }
    private var showsPause = false
    private var showsStop = false
    var isCompact = false {
        didSet {
            if oldValue != isCompact { needsDisplay = true }
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        font = .systemFont(ofSize: 12, weight: .semibold)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
        setAccessibilityIdentifier("CompilePDF")
        update(phase: nil, targetName: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override var intrinsicContentSize: NSSize { NSSize(width: isCompact ? 28 : Self.regularWidth, height: 28) }

    func update(phase: ProjectBuildSession.Phase?, targetName: String?, livePreview: Bool? = nil) {
        isEnabled = phase != nil && phase != .stopping
        showsPause = livePreview == true
        showsStop = !showsPause && (phase == .building || phase == .stopping)
        switch phase {
        case _ where showsPause:
            title = "Live Preview"
            toolTip = "Pause Typst Live Preview"
        case _ where livePreview == false && !showsStop:
            title = "Resume"
            toolTip = "Resume Typst Live Preview"
        case .building:
            title = "Stop"
            toolTip = "Stop Compilation (⌘.)"
        case .stopping:
            title = "Stopping…"
            toolTip = "Stopping compilation"
        default:
            title = "Compile PDF"
            toolTip = targetName.map { "Compile \($0) (⌘R)" } ?? "Compile PDF (⌘R)"
        }
        setAccessibilityLabel(toolTip)
        needsDisplay = true
    }

    private var buttonPath: NSBezierPath {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 1), xRadius: 8, yRadius: 8)
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = buttonPath
        if !isEnabled || showsStop {
            (isHighlighted ? AppPalette.hover : AppPalette.control).setFill()
            shape.fill()
        } else {
            let color = isHighlighted ? AppPalette.actionPressed : hovered ? AppPalette.actionHover : AppPalette.action
            color.setFill()
            shape.fill()
            // A subtle inner edge keeps the primary action clear against the strip.
            AppPalette.actionPressed.withAlphaComponent(0.35).setStroke()
            shape.lineWidth = 1 / (window?.backingScaleFactor ?? 1)
            shape.stroke()
        }

        let tint = !isEnabled ? AppPalette.disabledText : showsStop ? AppPalette.error : AppPalette.actionText
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: 12), .foregroundColor: tint
        ]
        let label = (isCompact ? "" : title) as NSString
        let size = label.size(withAttributes: attributes)
        let symbol = showsPause ? Self.pause : (showsStop ? Self.stop : Self.play)
        let iconWidth: CGFloat = symbol == nil ? 0 : 10
        let gap: CGFloat = iconWidth > 0 && !isCompact ? 6 : 0
        let start = bounds.midX - (iconWidth + gap + size.width) / 2
        let image = symbol?.withSymbolConfiguration(.init(paletteColors: [tint]))
        image?.draw(in: NSRect(x: start, y: bounds.midY - 5, width: iconWidth, height: 10))
        label.draw(at: NSPoint(x: start + iconWidth + gap, y: bounds.midY - size.height / 2),
                   withAttributes: attributes)
    }

    override var focusRingMaskBounds: NSRect { buttonPath.bounds }
    override func drawFocusRingMask() { buttonPath.fill() }
}

class WorkspaceSurface: NSView {
    private let fill: NSColor
    private let radius: CGFloat

    init(_ fill: NSColor, radius: CGFloat = 0) {
        self.fill = fill
        self.radius = radius
        super.init(frame: .zero)
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        fill.setFill()
        if radius == 0 {
            NSBezierPath.fill(dirtyRect.intersection(bounds))
        } else {
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
