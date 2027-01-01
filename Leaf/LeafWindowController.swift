import AppKit
import LeafCore
import QuartzCore
import SwiftUI

private final class LeafWindowRootView: NSView {
    var onKeyEquivalent: ((NSEvent) -> Bool)?
    var onEffectiveAppearanceChanged: (() -> Void)?
    var onOpenDroppedMarkdownURLs: (([URL]) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if onKeyEquivalent?(event) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onEffectiveAppearanceChanged?()
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        MarkdownFileDrop.containsMarkdownFile(sender.draggingPasteboard) ? .copy : []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        MarkdownFileDrop.containsMarkdownFile(sender.draggingPasteboard) ? .copy : []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = MarkdownFileDrop.extractMarkdownFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        onOpenDroppedMarkdownURLs?(urls)
        return true
    }
}

final class LeafWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    static let sidebarWidth: CGFloat = 244
    static let sidebarAnimationDuration: TimeInterval = LeafMotion.standardDuration

    let canvasHost: EditorCanvasHost
    let sidebarModel: SidebarViewModel
    let sidebarToggleButton = NSButton()
    let workspaceCoordinator: WorkspaceCoordinator
    let appearanceStore: AppearanceSettingsStore

    /// Optional test/automation override for Reduce Motion (falls back to canvasHost override, then macOS system setting).
    var reduceMotionOverride: Bool? {
        didSet {
            sidebarModel.reduceMotionOverride = reduceMotionOverride ?? canvasHost.reduceMotionOverride
        }
    }
    /// Optional injectable document-switching handler; defaults to native NSDocumentController coordination.
    var onOpenDocumentURL: ((URL) -> Void)?
    /// Optional injectable async document opener for local Markdown links; defaults to
    /// `NSDocumentController.shared.openDocument(withContentsOf:display:false)`.
    typealias LocalMarkdownDocumentOpenCompletion = @MainActor (LeafDocument?, Bool, Error?) -> Void
    var localMarkdownDocumentOpener: (@MainActor (URL, @escaping LocalMarkdownDocumentOpenCompletion) -> Void)?

    private(set) var isSidebarVisible: Bool = false
    private(set) var lastSidebarTransitionUsedAnimation: Bool = false
    private(set) var lastSidebarTransitionDuration: TimeInterval = 0
    private(set) var isTornDown: Bool = false

    private let rootView = LeafWindowRootView()
    private let sidebarToggleAccessory = NSTitlebarAccessoryViewController()
    private let sidebarContainerView = NSVisualEffectView()
    private let sidebarTintView = NSView()
    private let sidebarDividerView = NSView()
    private var sidebarHostingView: NSHostingView<SidebarView>?
    private var sidebarWidthConstraint: NSLayoutConstraint?
    private var sidebarTransitionToken: UInt64 = 0
    private var appearanceObserver: NotificationToken?
    let unusedAssetCoordinator = UnusedAssetCleanupCoordinator()

    init(
        session: EditorSession,
        documentURL: URL? = nil,
        workspaceCoordinator: WorkspaceCoordinator = .shared,
        appearanceStore: AppearanceSettingsStore = .shared,
        onUserEdit: @escaping () -> Void,
        onUndoRedoApplied: (() -> Void)? = nil,
        onReloadExternalDiskVersion: (() -> Void)? = nil,
        onKeepCurrentEdits: (() -> Void)? = nil
    ) {
        self.workspaceCoordinator = workspaceCoordinator
        self.appearanceStore = appearanceStore
        self.canvasHost = EditorCanvasHost(
            session: session,
            appearanceStore: appearanceStore,
            onUserEdit: onUserEdit
        )
        self.canvasHost.onUndoRedoApplied = onUndoRedoApplied
        self.canvasHost.onReloadExternalDiskVersion = onReloadExternalDiskVersion
        self.canvasHost.onKeepCurrentEdits = onKeepCurrentEdits

        let workspaceStore = WorkspaceTreeStore(rootURL: session.workspaceURL)
        self.sidebarModel = SidebarViewModel(
            workspaceStore: workspaceStore,
            appearanceStore: appearanceStore,
            activeDocumentURL: documentURL ?? session.documentURL
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 880, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        // Restore the document and window state without a full-resolution bitmap snapshot.
        window.disableSnapshotRestoration()
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .visible
        window.toolbar = nil
        window.tabbingMode = .preferred
        window.minSize = NSSize(width: 480, height: 360)
        window.contentView = rootView
        let initialFocus = canvasHost.initialFocusView
        (initialFocus as? FlowTextView)?.defersInputContext = true
        window.initialFirstResponder = initialFocus
        window.center()

        super.init(window: window)
        window.delegate = self

        configureLayout()
        wireCallbacks()
        observeAppearanceChanges()
        applyWindowTheme()
        syncInitialOutlineAndDocumentState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func close() {
        performWindowTeardown()
        super.close()
    }

    func windowWillClose(_ notification: Notification) {
        performWindowTeardown()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        LinkNavigationCoordinator.shared.handleDocumentWindowActivated(self)
    }

    func windowDidBecomeMain(_ notification: Notification) {
        LinkNavigationCoordinator.shared.handleDocumentWindowActivated(self)
    }

    private func performWindowTeardown() {
        isTornDown = true
        LinkNavigationCoordinator.shared.invalidateNavigations(from: self)
        unusedAssetCoordinator.teardown(hostWindow: window)
        sidebarModel.workspaceStore.stopWatching()
        canvasHost.teardown()
    }

    // MARK: - Sidebar Presentation & Tab Switching

    @objc func toggleSidebar(_ sender: Any?) {
        setSidebarVisible(!isSidebarVisible, animated: true)
    }

    @objc func showWorkspaceSidebar(_ sender: Any?) {
        showSidebar(tab: .workspace)
    }

    @objc func showOutlineSidebar(_ sender: Any?) {
        showSidebar(tab: .outline)
    }

    private func showSidebar(tab: SidebarTab) {
        sidebarModel.selectTab(tab)
        syncCoordinatorPresentation()
        if !isSidebarVisible {
            setSidebarVisible(true, animated: true)
        }
    }

    func setSidebarVisible(_ visible: Bool, animated: Bool = true) {
        guard isSidebarVisible != visible else { return }
        isSidebarVisible = visible
        syncCoordinatorPresentation()
        updateSidebarToggleButtonState()

        let useAnimation = animated && !shouldReduceMotion()
        lastSidebarTransitionUsedAnimation = useAnimation
        lastSidebarTransitionDuration = useAnimation ? Self.sidebarAnimationDuration : 0

        sidebarTransitionToken &+= 1
        let token = sidebarTransitionToken

        let targetWidth: CGFloat = visible ? Self.sidebarWidth : 0
        let wasHidden = sidebarContainerView.isHidden
        if visible {
            ensureSidebarHostingView()
            sidebarContainerView.isHidden = false
            sidebarDividerView.isHidden = false
        }

        if useAnimation {
            // Only fade in from 0 when opening from fully hidden; reversing mid-collapse keeps current alpha smoothly.
            if visible && wasHidden {
                sidebarContainerView.alphaValue = 0
                sidebarDividerView.alphaValue = 0
            }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = Self.sidebarAnimationDuration
                ctx.allowsImplicitAnimation = true
                // Expand uses subtle elastic spring settle; collapse uses non-overshooting ease-out so width never goes negative.
                ctx.timingFunction = visible
                    ? LeafMotion.springSettleTimingFunction
                    : LeafMotion.easeOutTimingFunction
                sidebarWidthConstraint?.animator().constant = targetWidth
                sidebarContainerView.animator().alphaValue = visible ? 1 : 0
                sidebarDividerView.animator().alphaValue = visible ? 1 : 0
                rootView.layoutSubtreeIfNeeded()
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.sidebarTransitionToken == token else { return }
                    if !self.isSidebarVisible {
                        self.sidebarContainerView.isHidden = true
                        self.sidebarDividerView.isHidden = true
                        self.sidebarContainerView.alphaValue = 1
                        self.sidebarDividerView.alphaValue = 1
                    }
                }
            })
        } else {
            sidebarWidthConstraint?.constant = targetWidth
            sidebarContainerView.alphaValue = 1
            sidebarDividerView.alphaValue = 1
            sidebarContainerView.isHidden = !visible
            sidebarDividerView.isHidden = !visible
            rootView.layoutSubtreeIfNeeded()
        }
    }

    // MARK: - Workspace Management

    @objc func openWorkspace(_ sender: Any?) {
        let initialDirectory = sidebarModel.workspaceStore.rootURL
            ?? sidebarModel.activeDocumentURL?.deletingLastPathComponent()
        Self.presentWorkspaceOpenPanel(for: window, initialDirectory: initialDirectory) { [weak self] folderURL in
            self?.openWorkspace(url: folderURL, revealSidebar: true, animated: true)
        }
    }

    // MARK: - Unused Asset Folder Audit & Trash Cleanup

    private var resolvedActiveDocumentURL: URL? {
        sidebarModel.activeDocumentURL
            ?? canvasHost.session.documentURL
            ?? (document as? NSDocument)?.fileURL
    }

    @objc func checkUnusedAssets(_ sender: Any?) {
        unusedAssetCoordinator.startAudit(
            hostWindow: window,
            appearance: appearanceStore.palette.forcedAppearance,
            session: canvasHost.session,
            documentURL: resolvedActiveDocumentURL,
            workspaceURL: sidebarModel.workspaceStore.rootURL
        )
    }

    static func presentWorkspaceOpenPanel(
        for window: NSWindow?,
        initialDirectory: URL?,
        onSelect: @escaping @MainActor (URL) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = "打开 Workspace"
        panel.message = "选择一个包含 Markdown 文档的本地文件夹"
        panel.directoryURL = initialDirectory

        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let folderURL = panel.url else { return }
            onSelect(folderURL)
        }

        if let window {
            panel.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            handleResponse(panel.runModal())
        }
    }

    func openWorkspace(
        url: URL,
        revealSidebar: Bool = true,
        animated: Bool = true,
        preserveExpandedFolders: Set<URL>? = nil
    ) {
        let canonical = WorkspaceDirectoryScanner.canonicalURL(url)
        canvasHost.session.setWorkspaceURL(canonical)
        sidebarModel.workspaceStore.setRootURL(
            canonical,
            preserveExpandedFolders: preserveExpandedFolders
        )
        if let activeDoc = sidebarModel.activeDocumentURL {
            sidebarModel.workspaceStore.expandAncestors(of: activeDoc)
        }

        if revealSidebar {
            sidebarModel.selectTab(.workspace)
            if !isSidebarVisible {
                setSidebarVisible(true, animated: animated)
            }
        }
        syncCoordinatorPresentation()
    }

    func updateActiveDocumentURL(_ url: URL?) {
        sidebarModel.updateActiveDocumentURL(url)
        if let url,
           sidebarModel.workspaceStore.rootURL == nil,
           let presentation = workspaceCoordinator.activePresentation,
           WorkspaceDirectoryScanner.contains(documentURL: url, in: presentation.rootURL) {
            openWorkspace(
                url: presentation.rootURL,
                revealSidebar: false,
                animated: false,
                preserveExpandedFolders: presentation.expandedFolderURLs
            )
        }
    }

    func restoreWorkspacePresentationIfApplicable(for documentURL: URL?) {
        // New untitled windows stay canvas-first with sidebar collapsed by default.
        guard let documentURL,
              let presentation = workspaceCoordinator.activePresentation,
              WorkspaceDirectoryScanner.contains(documentURL: documentURL, in: presentation.rootURL) else {
            return
        }
        applyWorkspacePresentation(presentation)
    }

    func applyWorkspacePresentation(_ presentation: WorkspacePresentationState) {
        openWorkspace(
            url: presentation.rootURL,
            revealSidebar: false,
            animated: false,
            preserveExpandedFolders: presentation.expandedFolderURLs
        )
        sidebarModel.selectTab(presentation.activeTab)
        if presentation.isSidebarVisible && !isSidebarVisible {
            setSidebarVisible(true, animated: false)
        }
    }

    func currentWorkspacePresentation() -> WorkspacePresentationState? {
        guard let rootURL = sidebarModel.workspaceStore.rootURL else { return nil }
        return WorkspacePresentationState(
            rootURL: rootURL,
            isSidebarVisible: isSidebarVisible,
            activeTab: sidebarModel.activeTab,
            expandedFolderURLs: sidebarModel.workspaceStore.expandedFolderURLs
        )
    }

    // MARK: - Canvas Menu Forwarding

    @objc func toggleSourceMode(_ sender: Any?) {
        canvasHost.toggleSourceMode(sender)
    }

    @objc func toggleTypewriterMode(_ sender: Any?) {
        canvasHost.toggleTypewriterMode(sender)
    }

    @objc func toggleParagraphFocus(_ sender: Any?) {
        canvasHost.toggleParagraphFocus(sender)
    }

    @objc func addFrontMatterProperty(_ sender: Any?) {
        canvasHost.addFrontMatterProperty(sender)
    }

    @objc func undo(_ sender: Any?) {
        canvasHost.undo(sender)
    }

    @objc func redo(_ sender: Any?) {
        canvasHost.redo(sender)
    }

    override func selectAll(_ sender: Any?) {
        canvasHost.selectAllDocument()
    }

    @objc func pasteAsPlainText(_ sender: Any?) {
        canvasHost.pasteAsPlainText(sender)
    }

    @objc func showFindBar(_ sender: Any?) {
        canvasHost.showFindBar(sender)
    }

    @objc func showFindAndReplaceBar(_ sender: Any?) {
        canvasHost.showFindAndReplaceBar(sender)
    }

    @objc func findNext(_ sender: Any?) {
        canvasHost.findNext(sender)
    }

    @objc func findPrevious(_ sender: Any?) {
        canvasHost.findPrevious(sender)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleSidebar(_:)) {
            menuItem.title = isSidebarVisible ? "Hide Sidebar" : "Show Sidebar"
            return true
        }
        if menuItem.action == #selector(showWorkspaceSidebar(_:)) {
            menuItem.state = (isSidebarVisible && sidebarModel.activeTab == .workspace) ? .on : .off
            return true
        }
        if menuItem.action == #selector(showOutlineSidebar(_:)) {
            menuItem.state = (isSidebarVisible && sidebarModel.activeTab == .outline) ? .on : .off
            return true
        }
        if menuItem.action == #selector(openWorkspace(_:)) {
            return true
        }
        if menuItem.action == #selector(checkUnusedAssets(_:)) {
            return UnusedAssetAuditService.resolveDefaultScope(
                documentURL: resolvedActiveDocumentURL,
                workspaceURL: sidebarModel.workspaceStore.rootURL
            ) != nil
        }
        return canvasHost.validateMenuItem(menuItem)
    }

    // MARK: - Private Setup & Coordination

    private func configureLayout() {
        rootView.translatesAutoresizingMaskIntoConstraints = true
        rootView.wantsLayer = true

        sidebarContainerView.translatesAutoresizingMaskIntoConstraints = false
        sidebarContainerView.material = .sidebar
        sidebarContainerView.blendingMode = .behindWindow
        sidebarContainerView.state = .followsWindowActiveState
        sidebarContainerView.wantsLayer = true
        sidebarContainerView.layer?.masksToBounds = true
        sidebarContainerView.isHidden = true
        rootView.addSubview(sidebarContainerView)

        sidebarTintView.translatesAutoresizingMaskIntoConstraints = false
        sidebarTintView.wantsLayer = true
        sidebarContainerView.addSubview(sidebarTintView)

        sidebarDividerView.translatesAutoresizingMaskIntoConstraints = false
        sidebarDividerView.wantsLayer = true
        sidebarDividerView.isHidden = true
        rootView.addSubview(sidebarDividerView)

        canvasHost.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(canvasHost)

        configureSidebarToggleButton()
        installSidebarToggleTitlebarAccessory()

        let widthConstraint = sidebarContainerView.widthAnchor.constraint(equalToConstant: 0)
        sidebarWidthConstraint = widthConstraint

        NSLayoutConstraint.activate([
            sidebarContainerView.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            sidebarContainerView.topAnchor.constraint(equalTo: rootView.topAnchor),
            sidebarContainerView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            widthConstraint,

            sidebarTintView.leadingAnchor.constraint(equalTo: sidebarContainerView.leadingAnchor),
            sidebarTintView.trailingAnchor.constraint(equalTo: sidebarContainerView.trailingAnchor),
            sidebarTintView.topAnchor.constraint(equalTo: sidebarContainerView.topAnchor),
            sidebarTintView.bottomAnchor.constraint(equalTo: sidebarContainerView.bottomAnchor),

            sidebarDividerView.leadingAnchor.constraint(equalTo: sidebarContainerView.trailingAnchor),
            sidebarDividerView.topAnchor.constraint(equalTo: rootView.topAnchor),
            sidebarDividerView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            sidebarDividerView.widthAnchor.constraint(equalToConstant: 1),

            canvasHost.leadingAnchor.constraint(equalTo: sidebarContainerView.trailingAnchor),
            canvasHost.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            canvasHost.topAnchor.constraint(equalTo: rootView.topAnchor),
            canvasHost.bottomAnchor.constraint(equalTo: rootView.bottomAnchor)
        ])
    }

    private func ensureSidebarHostingView() {
        guard sidebarHostingView == nil else { return }
        let hostingView = NSHostingView(rootView: SidebarView(model: sidebarModel))
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        sidebarContainerView.addSubview(hostingView)
        // Pin SwiftUI sidebar content at constant width to trailing edge so 150ms slide never squishes text.
        NSLayoutConstraint.activate([
            hostingView.trailingAnchor.constraint(equalTo: sidebarContainerView.trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: sidebarContainerView.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: sidebarContainerView.bottomAnchor),
            hostingView.widthAnchor.constraint(equalToConstant: Self.sidebarWidth)
        ])
        sidebarHostingView = hostingView
    }

    private func installSidebarToggleTitlebarAccessory() {
        // Host the minimal sidebar toggle in a leading titlebar accessory so AppKit automatically
        // keeps window titles and document proxy icons clear on macOS 26/27 without adding an NSToolbar.
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 34, height: 32))
        container.addSubview(sidebarToggleButton)
        NSLayoutConstraint.activate([
            sidebarToggleButton.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 4),
            sidebarToggleButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -4),
            sidebarToggleButton.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            sidebarToggleButton.widthAnchor.constraint(equalToConstant: 26),
            sidebarToggleButton.heightAnchor.constraint(equalToConstant: 24)
        ])
        sidebarToggleAccessory.view = container
        sidebarToggleAccessory.layoutAttribute = .leading
        window?.addTitlebarAccessoryViewController(sidebarToggleAccessory)
    }

    private func configureSidebarToggleButton() {
        sidebarToggleButton.translatesAutoresizingMaskIntoConstraints = false
        sidebarToggleButton.bezelStyle = .accessoryBarAction
        sidebarToggleButton.isBordered = false
        sidebarToggleButton.image = NSImage(
            systemSymbolName: "sidebar.left",
            accessibilityDescription: "Toggle Sidebar"
        )
        sidebarToggleButton.imagePosition = .imageOnly
        sidebarToggleButton.contentTintColor = .secondaryLabelColor
        sidebarToggleButton.toolTip = "显示或隐藏侧边栏 (⌃⌘S)"
        sidebarToggleButton.target = self
        sidebarToggleButton.action = #selector(toggleSidebar(_:))
        sidebarToggleButton.setAccessibilityIdentifier("leaf.sidebar.toggle")
        updateSidebarToggleButtonState()
    }

    private func updateSidebarToggleButtonState() {
        let palette = appearanceStore.palette
        sidebarToggleButton.contentTintColor = isSidebarVisible ? palette.accent : palette.secondaryText
    }

    private func observeAppearanceChanges() {
        appearanceObserver = appearanceStore.observeChanges { [weak self] in
            self?.applyWindowTheme()
        }
    }

    func applyWindowTheme() {
        let palette = appearanceStore.palette
        window?.appearance = palette.forcedAppearance
        window?.backgroundColor = palette.canvasBackground
        unusedAssetCoordinator.applyAppearance(palette.forcedAppearance)
        rootView.effectiveAppearance.performAsCurrentDrawingAppearance {
            self.sidebarTintView.layer?.backgroundColor = palette.sidebarTint.cgColor
            self.sidebarDividerView.layer?.backgroundColor = palette.sidebarDivider.cgColor
            self.updateSidebarToggleButtonState()
        }
    }

    private func wireCallbacks() {
        sidebarModel.onOpenWorkspaceFolder = { [weak self] in
            self?.openWorkspace(nil)
        }
        sidebarModel.onSelectDocument = { [weak self] url in
            self?.openDocumentFromWorkspace(at: url)
        }
        sidebarModel.onSelectOutlineItem = { [weak self] item, index in
            LinkNavigationCoordinator.shared.beginNavigation()
            self?.canvasHost.scrollToOutlineItem(
                blockID: item.id,
                outlineIndex: index,
                animated: true
            )
        }
        canvasHost.onOutlineChanged = { [weak self] outline, activeHeadingID in
            self?.sidebarModel.syncOutline(outline, activeHeadingID: activeHeadingID)
        }
        canvasHost.onActiveOutlineHeadingChanged = { [weak self] activeHeadingID in
            self?.sidebarModel.setActiveOutlineHeadingID(activeHeadingID)
        }
        canvasHost.onOpenDroppedMarkdownURLs = { [weak self] urls in
            self?.openDroppedMarkdownFiles(urls)
        }
        canvasHost.activeDocumentURLProvider = { [weak self] in
            self?.resolvedActiveDocumentURL
        }
        canvasHost.onOpenLocalMarkdownLink = { [weak self] target in
            self?.openLocalMarkdownLink(target)
        }
        rootView.onKeyEquivalent = { [weak self] event in
            self?.handleWindowKeyEquivalent(event) ?? false
        }
        rootView.onEffectiveAppearanceChanged = { [weak self] in
            self?.applyWindowTheme()
        }
        rootView.onOpenDroppedMarkdownURLs = { [weak self] urls in
            self?.openDroppedMarkdownFiles(urls)
        }
    }

    private func handleWindowKeyEquivalent(_ event: NSEvent) -> Bool {
        if canvasHost.handleFindKeyEquivalent(event) {
            return true
        }
        if canvasHost.handleWritingModeKeyEquivalent(event) {
            return true
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags == [.command, .control],
              let key = event.charactersIgnoringModifiers?.lowercased() else {
            return false
        }
        switch key {
        case "s":
            toggleSidebar(nil)
            return true
        case "1":
            showWorkspaceSidebar(nil)
            return true
        case "2":
            showOutlineSidebar(nil)
            return true
        default:
            return false
        }
    }

    private func syncInitialOutlineAndDocumentState() {
        canvasHost.notifyOutlineDidChange()
        if let docURL = sidebarModel.activeDocumentURL {
            sidebarModel.workspaceStore.expandAncestors(of: docURL)
        }
    }

    private func syncCoordinatorPresentation() {
        if let state = currentWorkspacePresentation() {
            workspaceCoordinator.activePresentation = state
        }
    }

    func openDroppedMarkdownFiles(_ urls: [URL]) {
        let validURLs = urls.compactMap { url -> URL? in
            guard WorkspaceDirectoryScanner.isExistingMarkdownFile(url) else { return nil }
            return WorkspaceDirectoryScanner.canonicalURL(url)
        }
        guard !validURLs.isEmpty else { return }

        LinkNavigationCoordinator.shared.beginNavigation()

        if validURLs.count == 1, let single = validURLs.first {
            openDocumentFromWorkspace(at: single)
            return
        }

        if let onOpenDocumentURL {
            for url in validURLs {
                onOpenDocumentURL(url)
            }
            return
        }

        let presentation = currentWorkspacePresentation()
        if let presentation {
            workspaceCoordinator.activePresentation = presentation
        }

        let currentDocument = document as? LeafDocument
        let shouldCloseCleanUntitledPlaceholder = currentDocument?.isCleanUntitledPlaceholder ?? false
        var anchorWindow: NSWindow? = shouldCloseCleanUntitledPlaceholder ? nil : window

        Task { @MainActor in
            var openedAny = false
            for canonical in validURLs {
                let wasAlreadyOpen = (NSDocumentController.shared.document(for: canonical) != nil)
                guard let (openedDocument, documentWasAlreadyOpen) = try? await NSDocumentController.shared.openDocument(
                    withContentsOf: canonical,
                    display: true
                ),
                let leafDoc = openedDocument as? LeafDocument,
                let openedController = leafDoc.windowControllers.first as? LeafWindowController else {
                    continue
                }
                openedAny = true
                let alreadyOpen = wasAlreadyOpen || documentWasAlreadyOpen
                if let presentation, (!alreadyOpen || openedController.sidebarModel.workspaceStore.rootURL == nil) {
                    openedController.applyWorkspacePresentation(presentation)
                }
                if !alreadyOpen, let openedWindow = openedController.window {
                    if let targetAnchor = anchorWindow {
                        tabWindowIfNeeded(openedWindow, into: targetAnchor)
                    } else {
                        anchorWindow = openedWindow
                    }
                }
            }
            if openedAny,
               shouldCloseCleanUntitledPlaceholder,
               let currentDocument {
                currentDocument.closeIfStillPlaceholder()
            }
        }
    }

    private func openDocumentFromWorkspace(at url: URL) {
        let canonical = WorkspaceDirectoryScanner.canonicalURL(url)
        LinkNavigationCoordinator.shared.beginNavigation(targetDocumentURL: canonical)
        if sidebarModel.isActiveDocument(canonical) {
            if let focusView = canvasHost.initialFocusView {
                window?.makeFirstResponder(focusView)
            }
            return
        }

        if let onOpenDocumentURL {
            onOpenDocumentURL(canonical)
            return
        }

        let presentation = currentWorkspacePresentation()
        if let presentation {
            workspaceCoordinator.activePresentation = presentation
        }

        let currentDocument = document as? LeafDocument
        let shouldCloseCleanUntitledPlaceholder = currentDocument?.isCleanUntitledPlaceholder ?? false
        let currentWindow = window
        let wasAlreadyOpen = (NSDocumentController.shared.document(for: canonical) != nil)

        NSDocumentController.shared.openDocument(
            withContentsOf: canonical,
            display: true
        ) { [weak self] openedDocument, documentWasAlreadyOpen, error in
            guard error == nil, let self else { return }
            Task { @MainActor in
                guard let leafDoc = openedDocument as? LeafDocument,
                      let openedController = leafDoc.windowControllers.first as? LeafWindowController else {
                    return
                }
                let alreadyOpen = wasAlreadyOpen || documentWasAlreadyOpen
                if let presentation, (!alreadyOpen || openedController.sidebarModel.workspaceStore.rootURL == nil) {
                    openedController.applyWorkspacePresentation(presentation)
                }
                // Tab newly opened documents into the current window, while preserving existing
                // side-by-side multi-window layouts for already-open documents.
                if !alreadyOpen, !shouldCloseCleanUntitledPlaceholder,
                   let openedWindow = openedController.window {
                    self.tabWindowIfNeeded(openedWindow, into: currentWindow)
                }
                if shouldCloseCleanUntitledPlaceholder,
                   let currentDocument,
                   currentDocument !== leafDoc {
                    currentDocument.closeIfStillPlaceholder()
                }
            }
        }
    }

    private func openLocalMarkdownLink(_ target: LocalMarkdownLinkTarget) {
        let canonical = WorkspaceDirectoryScanner.canonicalURL(target.url)

        if let currentURL = resolvedActiveDocumentURL,
           WorkspaceDirectoryScanner.canonicalURL(currentURL) == canonical {
            LinkNavigationCoordinator.shared.beginNavigation(targetDocumentURL: canonical)
            window?.makeKeyAndOrderFront(nil)
            Self.navigateToHeadingIfPresent(in: self, target: target)
            return
        }

        if let existingDocument = existingOpenDocument(forCanonicalURL: canonical) {
            LinkNavigationCoordinator.shared.beginNavigation(targetDocumentURL: canonical)
            Self.activateOpenDocument(existingDocument)
            Self.navigateToHeadingIfPresent(in: existingDocument, target: target)
            return
        }

        if let validationError = Self.validateLocalMarkdownFile(at: canonical, target: target) {
            LinkNavigationCoordinator.shared.invalidateNavigation()
            canvasHost.reportLinkNavigationError(validationError)
            return
        }

        let token = LinkNavigationCoordinator.shared.beginNavigation(
            targetDocumentURL: canonical,
            sourceController: self
        )

        let sourcePresentation = currentWorkspacePresentation()
        let targetInsideSourceWorkspace = sourcePresentation.map {
            WorkspaceDirectoryScanner.contains(documentURL: canonical, in: $0.rootURL)
        } ?? false
        if let sourcePresentation {
            workspaceCoordinator.activePresentation = sourcePresentation
        }

        let currentDocument = document as? LeafDocument
        let shouldCloseCleanUntitledPlaceholder = currentDocument?.isCleanUntitledPlaceholder ?? false
        let currentWindow = window

        let handleOpened: LocalMarkdownDocumentOpenCompletion = { [weak self] openedDocument, documentWasAlreadyOpen, error in
            guard LinkNavigationCoordinator.shared.isCurrent(token),
                  let self,
                  !self.isTornDown else {
                // Earlier navigation completed after a newer navigation, tab/window switch,
                // external document open, or source window close superseded it: never steal focus.
                // Close a freshly opened undisplayed document only when no newer navigation is
                // waiting on the exact same canonical file (AppKit coalesces concurrent opens).
                if !documentWasAlreadyOpen,
                   let leafDoc = openedDocument,
                   leafDoc.windowControllers.isEmpty,
                   LinkNavigationCoordinator.shared.activeTargetDocumentURL != canonical {
                    leafDoc.close()
                }
                return
            }
            LinkNavigationCoordinator.shared.completeNavigation(token)
            if let error {
                self.canvasHost.reportLinkNavigationError(
                    Self.classifyDocumentOpenError(error, url: target.url)
                )
                return
            }
            guard let leafDoc = openedDocument else { return }
            if !documentWasAlreadyOpen {
                if leafDoc.windowControllers.isEmpty {
                    leafDoc.makeWindowControllers()
                }
                guard let openedController = leafDoc.windowControllers.first as? LeafWindowController else {
                    return
                }
                if let sourcePresentation,
                   targetInsideSourceWorkspace,
                   openedController.sidebarModel.workspaceStore.rootURL == nil {
                    openedController.applyWorkspacePresentation(sourcePresentation)
                }
                if let openedWindow = openedController.window {
                    if !shouldCloseCleanUntitledPlaceholder {
                        self.tabWindowIfNeeded(openedWindow, into: currentWindow)
                    } else {
                        openedWindow.makeKeyAndOrderFront(nil)
                    }
                }
                if shouldCloseCleanUntitledPlaceholder,
                   let currentDocument,
                   currentDocument !== leafDoc {
                    currentDocument.closeIfStillPlaceholder()
                }
                Self.navigateToHeadingIfPresent(in: openedController, target: target)
            } else {
                Self.activateOpenDocument(leafDoc)
                Self.navigateToHeadingIfPresent(in: leafDoc, target: target)
            }
        }

        if let opener = localMarkdownDocumentOpener {
            opener(canonical, handleOpened)
        } else {
            NSDocumentController.shared.openDocument(
                withContentsOf: canonical,
                display: false
            ) { openedDocument, documentWasAlreadyOpen, error in
                let finish: @MainActor () -> Void = {
                    handleOpened(openedDocument as? LeafDocument, documentWasAlreadyOpen, error)
                }
                if Thread.isMainThread {
                    MainActor.assumeIsolated(finish)
                } else {
                    Task { @MainActor in
                        finish()
                    }
                }
            }
        }
    }

    private static func navigateToHeadingIfPresent(in targetDocument: LeafDocument, target: LocalMarkdownLinkTarget) {
        guard let controller = targetDocument.windowControllers.first as? LeafWindowController else {
            return
        }
        navigateToHeadingIfPresent(in: controller, target: target)
    }

    private static func navigateToHeadingIfPresent(
        in controller: LeafWindowController,
        target: LocalMarkdownLinkTarget
    ) {
        guard let fragment = target.fragment else { return }
        _ = controller.canvasHost.navigateToHeading(
            fragment: fragment,
            animated: true,
            reportingDocumentURL: controller.resolvedActiveDocumentURL ?? target.url
        )
    }

    private func tabWindowIfNeeded(_ openedWindow: NSWindow, into anchorWindow: NSWindow?) {
        if let anchorWindow,
           openedWindow !== anchorWindow,
           openedWindow.tabGroup !== anchorWindow.tabGroup {
            anchorWindow.addTabbedWindow(openedWindow, ordered: .above)
        }
        openedWindow.makeKeyAndOrderFront(nil)
    }

    private static func validateLocalMarkdownFile(
        at canonical: URL,
        target: LocalMarkdownLinkTarget
    ) -> LinkNavigationError? {
        var st = stat()
        if stat(canonical.path, &st) != 0 {
            let err = errno
            switch err {
            case EACCES, EPERM:
                return .permissionDenied(url: target.url)
            case ENOENT, ENOTDIR:
                return .documentNotFound(url: target.url)
            case ENAMETOOLONG, EINVAL:
                return .invalidPath(destination: target.rawDestination)
            default:
                return .unreadableDocument(
                    url: target.url,
                    underlyingDescription: String(cString: strerror(err))
                )
            }
        }
        if (st.st_mode & S_IFMT) == S_IFDIR {
            return .invalidPath(destination: target.rawDestination)
        }
        guard FileManager.default.isReadableFile(atPath: canonical.path) else {
            return .permissionDenied(url: target.url)
        }
        return nil
    }

    private func existingOpenDocument(forCanonicalURL canonical: URL) -> LeafDocument? {
        NSDocumentController.shared.documents.compactMap { $0 as? LeafDocument }.first { doc in
            guard let fileURL = doc.fileURL ?? doc.session.documentURL else { return false }
            return WorkspaceDirectoryScanner.canonicalURL(fileURL) == canonical
        }
    }

    private static func activateOpenDocument(_ targetDocument: LeafDocument) {
        if targetDocument.windowControllers.isEmpty {
            targetDocument.makeWindowControllers()
        }
        guard let targetWindow = targetDocument.windowControllers.first?.window else { return }
        if let tabGroup = targetWindow.tabGroup {
            tabGroup.selectedWindow = targetWindow
        }
        targetWindow.makeKeyAndOrderFront(nil)
    }

    private static func classifyDocumentOpenError(_ error: Error, url: URL) -> LinkNavigationError {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            switch nsError.code {
            case NSFileReadNoSuchFileError, NSFileNoSuchFileError:
                return .documentNotFound(url: url)
            case NSFileReadNoPermissionError:
                return .permissionDenied(url: url)
            default:
                break
            }
        }
        if nsError.domain == NSPOSIXErrorDomain {
            if nsError.code == Int(ENOENT) {
                return .documentNotFound(url: url)
            }
            if nsError.code == Int(EACCES) || nsError.code == Int(EPERM) {
                return .permissionDenied(url: url)
            }
        }
        return .unreadableDocument(url: url, underlyingDescription: error.localizedDescription)
    }

    private func shouldReduceMotion() -> Bool {
        if let reduceMotionOverride {
            return reduceMotionOverride
        }
        if let canvasOverride = canvasHost.reduceMotionOverride {
            return canvasOverride
        }
        return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }
}
