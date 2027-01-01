import AppKit
import LeafCore
import QuartzCore
import SwiftUI

internal final class LeafCanvasScrollView: NSScrollView {
    var onUserManualScroll: (() -> Void)?

    override func scrollWheel(with event: NSEvent) {
        onUserManualScroll?()
        super.scrollWheel(with: event)
    }
}

internal final class FlippedCanvasDocumentView: NSView {
    override var isFlipped: Bool { true }
    var onMouseDown: ((NSEvent) -> Bool)?
    var onMouseDragged: ((NSEvent) -> Void)?
    var onMouseUp: ((NSEvent) -> Bool)?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 1 && onMouseDown?(event) == true {
            return
        }
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if let onMouseDragged {
            onMouseDragged(event)
            return
        }
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if let onMouseUp {
            _ = onMouseUp(event)
            return
        }
        super.mouseUp(with: event)
    }
}

/// Native AppKit hybrid canvas host projecting EditorSession's Flow Segments and Heavy Blocks
/// into TextKit 2 views and standalone native Heavy Block views with 150ms interruptible Core Animation.
final class EditorCanvasHost: NSView, NSPopoverDelegate, NSMenuItemValidation {
    let session: EditorSession
    let imagePipeline: ImageAssetPipeline
    let mermaidRenderer: any MermaidRendering
    let appearanceStore: AppearanceSettingsStore
    var onUserEdit: (() -> Void)?
    var onUndoRedoApplied: (() -> Void)?
    var onReloadExternalDiskVersion: (() -> Void)?
    var onKeepCurrentEdits: (() -> Void)?
    var onOutlineChanged: ((DocumentOutline, BlockID?) -> Void)?
    var onActiveOutlineHeadingChanged: ((BlockID?) -> Void)?
    var onOpenDroppedMarkdownURLs: (([URL]) -> Void)?
    var onOpenLocalMarkdownLink: ((LocalMarkdownLinkTarget) -> Void)?
    var activeDocumentURLProvider: (() -> URL?)?
    var urlOpener: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    private(set) var lastLinkNavigationError: LinkNavigationError?
    /// Test hook to force Reduce Motion on or off; when `nil`, follows macOS accessibility setting.
    var reduceMotionOverride: Bool? {
        didSet {
            syncSmoothCaretAcrossFlowViews(animated: false)
        }
    }
    /// Test hook to fix the display backing scale factor for deterministic ImageIO downsampling tests.
    var imageBackingScaleOverride: CGFloat?
    /// Pasteboard used by Cmd+C/X/V/Cmd+Shift+V; defaults to `.general` and can be swapped in tests.
    var clipboardPasteboard: NSPasteboard = .general

    var themePalette: LeafThemePalette { appearanceStore.palette }
    var editorPreferences: EditorPreferences { appearanceStore.preferences }

    private struct ActiveLinkPopover {
        let popover: NSPopover
        let model: LinkPopoverModel
        let anchorRect: NSRect
        weak var anchorView: NSView?
        weak var tableView: TableBlockView?
    }

    private struct ActiveImagePopover {
        let popover: NSPopover
        let model: ImagePropertiesPopoverModel
        weak var imageView: ImageBlockView?
    }

    let scrollView = LeafCanvasScrollView()
    internal var _sourceEditorView: SourceModeEditorView?
    internal var _externalChangeBanner: ExternalChangeBannerView?
    internal var _findReplaceBar: FindReplaceBarView?
    internal var _frontMatterView: FrontMatterPropertiesView?
    internal(set) var isFrontMatterCollapsed: Bool = false
    /// Created on first switch to Source Mode (or access) so rendered-mode windows never pay for a dormant NSTextView.
    var sourceEditorView: SourceModeEditorView { ensureSourceEditorView() }
    /// Created on first external conflict (or access) so normal windows never pay for hidden banner controls.
    var externalChangeBanner: ExternalChangeBannerView { ensureExternalChangeBanner() }
    /// Created on first Find/Replace invocation (or access) so windows never pay for 9 hidden bar controls.
    var findReplaceBar: FindReplaceBarView { ensureFindReplaceBar() }
    internal let documentContainer = FlippedCanvasDocumentView()
    private var renderedTopConstraint: NSLayoutConstraint?
    private var sourceTopConstraint: NSLayoutConstraint?
    internal var findBarTopConstraint: NSLayoutConstraint?
    private(set) var canvasItems: [CanvasItem] = []
    internal var mountedViews: [UUID: NSView] = [:]
    /// Document-container frame for every CanvasItem (both mounted and virtualized off-screen items).
    internal var itemFrames: [UUID: NSRect] = [:]
    private var cachedMeasuredHeights: [UUID: (width: CGFloat, height: CGFloat)] = [:]
    private var isUpdatingVirtualization: Bool = false
    private static let virtualizationItemThreshold: Int = 6
    internal var activeDragSelection: DragSelectionSession?
    internal var isRestoringResponder: Bool = false
    internal weak var preFindResponder: NSResponder?
    internal var findBarTransitionToken: UInt64 = 0
    internal(set) var isFindBarVisible: Bool = false
    internal(set) var isReplaceBarExpanded: Bool = false
    internal(set) var findMatches: [FindMatch] = []
    internal(set) var currentFindMatchIndex: Int?
    internal(set) var findOptions = FindOptions(isCaseSensitive: false)
    internal(set) var lastFindScrollUsedAnimation: Bool = false
    internal(set) var lastFindScrollDuration: TimeInterval = 0
    internal(set) var isTypewriterCenteredLocked: Bool = false
    internal(set) var isTypewriterUserScrolledAway: Bool = false
    internal(set) var lastTypewriterScrollUsedAnimation: Bool = false
    internal(set) var lastTypewriterScrollDuration: TimeInterval = 0
    internal(set) var lastTypewriterScrollTargetY: CGFloat?
    internal let typewriterScrollAnimator = EaseOutAnimationDriver()
    internal var typewriterAnimationStartY: CGFloat = 0
    internal var typewriterAnimationTargetY: CGFloat?
    internal var isProgrammaticCanvasScrolling: Bool = false
    internal var isAdjustingScrollForLayout: Bool = false
    internal var lastObservedScrollY: CGFloat = 0
    static let paragraphFocusDimmedAlpha: CGFloat = 0.3
    internal(set) var paragraphFocusActiveBlockIDs: Set<BlockID> = []
    internal(set) var lastParagraphFocusTransitionUsedAnimation: Bool = false
    internal(set) var lastParagraphFocusTransitionDuration: TimeInterval = 0
    internal var lastSyncedParagraphFocusActive: Bool = false
    private(set) var lastLayoutUsedAnimation: Bool = false
    private(set) var lastAnimationDuration: TimeInterval = 0
    private(set) var lastModeTransitionUsedAnimation: Bool = false
    private(set) var lastModeTransitionDuration: TimeInterval = 0
    private(set) var lastOutlineScrollUsedAnimation: Bool = false
    private(set) var lastOutlineScrollDuration: TimeInterval = 0
    private(set) var currentActiveOutlineHeadingID: BlockID?
    private(set) var isExternalChangeBannerVisible: Bool = false
    private var modeTransitionToken: UInt64 = 0
    private var programmaticScrollToken: UInt64 = 0
    private var isProgrammaticOutlineScrolling: Bool = false
    private var pinnedActiveOutlineHeadingID: BlockID?
    private var lastProgrammaticScrollTargetY: CGFloat?
    private var cachedOutline: DocumentOutline = .empty
    private var cachedHeadingOffsets: [(BlockID, Double)] = []
    private var linkPopoverSession: ActiveLinkPopover?
    private var imagePopoverSession: ActiveImagePopover?
    private var appearanceObserver: NotificationToken?
    private var accessibilityObserver: NotificationToken?
    private var lastLaidOutViewportWidth: CGFloat = 0
    private var lastLaidOutContentWidth: CGFloat = 0
    private var lastLaidOutMinHeight: CGFloat = 0

    var flowTextViews: [FlowTextView] { mountedViewsInOrder(as: FlowTextView.self) }
    var codeBlockViews: [CodeBlockView] { mountedViewsInOrder(as: CodeBlockView.self) }
    var mermaidBlockViews: [MermaidBlockView] { mountedViewsInOrder(as: MermaidBlockView.self) }
    var htmlBlockViews: [HTMLBlockView] { mountedViewsInOrder(as: HTMLBlockView.self) }
    var thematicBreakViews: [ThematicBreakView] { mountedViewsInOrder(as: ThematicBreakView.self) }
    var tableBlockViews: [TableBlockView] { mountedViewsInOrder(as: TableBlockView.self) }
    var imageBlockViews: [ImageBlockView] { mountedViewsInOrder(as: ImageBlockView.self) }

    private func mountedViewsInOrder<T: NSView>(as type: T.Type) -> [T] {
        canvasItems.compactMap { mountedViews[$0.id] as? T }
    }

    var initialFocusView: NSView? {
        if session.mode == .source {
            return sourceEditorView.textView
        }
        // Prefer the first Flow Segment when the document opens with a rendered HTML header
        // or Mermaid diagram block so opening a document keeps it in preview mode.
        if let firstItem = canvasItems.first,
           (mountedViews[firstItem.id] is HTMLBlockView || mountedViews[firstItem.id] is MermaidBlockView),
           let firstFlow = flowTextViews.first {
            return firstFlow
        }
        guard let firstItem = canvasItems.first, let view = mountedViews[firstItem.id] else {
            return nil
        }
        if let flow = view as? FlowTextView {
            return flow
        }
        if let heavy = view as? HeavyBlockViewProtocol {
            return heavy.focusableResponderView
        }
        return view
    }

    var activeLinkPopover: NSPopover? { linkPopoverSession?.popover }
    var activeLinkPopoverModel: LinkPopoverModel? { linkPopoverSession?.model }
    var activeLinkAnchorRect: NSRect? { linkPopoverSession?.anchorRect }
    var activeImagePopover: NSPopover? { imagePopoverSession?.popover }
    var activeImagePopoverModel: ImagePropertiesPopoverModel? { imagePopoverSession?.model }

    private let horizontalMargin: CGFloat = 56
    private var maxReadingWidth: CGFloat { CGFloat(appearanceStore.preferences.maxReadingWidth) }
    internal let topPadding: CGFloat = 24
    internal let bottomPadding: CGFloat = 48
    private let segmentGap: CGFloat = 12
    static let transitionDuration: TimeInterval = LeafMotion.standardDuration

    init(
        session: EditorSession,
        imagePipeline: ImageAssetPipeline = ImageAssetPipeline(),
        mermaidRenderer: any MermaidRendering = SharedWebKitMermaidRenderer.shared,
        appearanceStore: AppearanceSettingsStore = .shared,
        onUserEdit: (() -> Void)? = nil
    ) {
        self.session = session
        self.imagePipeline = imagePipeline
        self.mermaidRenderer = mermaidRenderer
        self.appearanceStore = appearanceStore
        self.onUserEdit = onUserEdit
        super.init(frame: NSRect(x: 0, y: 0, width: 880, height: 680))
        wantsLayer = true
        layer?.backgroundColor = appearanceStore.palette.canvasBackground.cgColor

        registerForDraggedTypes([.fileURL, .png, .tiff])
        configureScrollView()
        observeAppearanceAndAccessibilityChanges()
        applyAppearancePreferences(relayout: false)
        reloadFromSession(caretPosition: session.selection?.focus, animated: false)
        if session.mode == .source {
            let sourceView = ensureSourceEditorView()
            sourceView.loadSourceText(session.sourceText, preservingScrollAndSelection: false)
            scrollView.isHidden = true
            scrollView.alphaValue = 0
            sourceView.isHidden = false
            sourceView.alphaValue = 1
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func teardown() {
        stopTypewriterAnimation()
        dismissLinkPopover()
        dismissImagePopover(restoreFocus: false)
        cachedMeasuredHeights.removeAll()

        for view in mountedViews.values {
            if let flowView = view as? FlowTextView {
                flowView.teardownForRemoval()
            } else if let imageView = view as? ImageBlockView {
                imageView.teardownForRemoval()
            } else if let htmlView = view as? HTMLBlockView {
                htmlView.teardownForRemoval()
            } else if let mermaidView = view as? MermaidBlockView {
                mermaidView.teardownForRemoval()
            }
            view.removeFromSuperview()
        }
        mountedViews.removeAll()
        itemFrames.removeAll()
        cachedMeasuredHeights.removeAll()
        canvasItems.removeAll()
        imagePipeline.cache.removeAll()
        _frontMatterView?.removeFromSuperview()
        _frontMatterView = nil
        _sourceEditorView?.textView.textStorage?.setAttributedString(NSAttributedString())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func applyAppearancePreferences(relayout: Bool = true) {
        let palette = appearanceStore.palette
        let preferences = appearanceStore.preferences
        let savedRenderedScroll = scrollView.contentView.bounds.origin
        let savedSourceScroll = _sourceEditorView?.currentScrollOrigin

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // Update window appearance before resolving dynamic palette tokens so switching
        // between `.light`, `.midnight`, and `.system` never flashes in the wrong appearance.
        if let window, window.appearance?.name != palette.forcedAppearanceName {
            window.appearance = palette.forcedAppearance
        }

        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = palette.canvasBackground.cgColor
        }
        _sourceEditorView?.applyAppearance(palette: palette, preferences: preferences)
        _findReplaceBar?.applyAppearance(palette: palette)
        _externalChangeBanner?.applyAppearance(palette: palette)
        _frontMatterView?.applyAppearance(palette: palette)

        cachedMeasuredHeights.removeAll()

        for view in mountedViews.values {
            if let flowView = view as? FlowTextView {
                flowView.applyAppearance(palette: palette, preferences: preferences)
            } else if let heavyView = view as? HeavyBlockViewProtocol {
                heavyView.applyAppearance(palette: palette, preferences: preferences)
            }
        }

        if let linkPopover = linkPopoverSession?.popover {
            linkPopover.appearance = palette.forcedAppearance
        }
        if let imagePopover = imagePopoverSession?.popover {
            imagePopover.appearance = palette.forcedAppearance
        }

        if !isTypewriterModeActive {
            cancelTypewriterScrollAndClearLock()
        }

        if relayout {
            layoutCanvasItems(animated: false, newlyInserted: [])
            let maxY = max(0, documentContainer.frame.height - scrollView.contentSize.height)
            let clampedY = max(0, min(savedRenderedScroll.y, maxY))
            performLayoutOrProgrammaticScroll(toY: clampedY)
            if session.mode == .source, let savedSourceScroll {
                _sourceEditorView?.restoreScrollOrigin(savedSourceScroll)
            }
        }

        CATransaction.commit()
        syncParagraphFocus(animated: relayout, forceSync: true)
    }

    private func observeAppearanceAndAccessibilityChanges() {
        appearanceObserver = appearanceStore.observeChanges { [weak self] in
            self?.applyAppearancePreferences(relayout: true)
        }
        accessibilityObserver = NotificationToken(
            center: NSWorkspace.shared.notificationCenter,
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncSmoothCaretAcrossFlowViews(animated: false)
            }
        }
    }

    private func syncSmoothCaretAcrossFlowViews(animated: Bool) {
        for flowView in flowTextViews {
            flowView.syncSmoothCaret(animated: animated)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = self.themePalette.canvasBackground.cgColor
        }
    }

    override func layout() {
        let previousAdjusting = isAdjustingScrollForLayout
        isAdjustingScrollForLayout = true
        super.layout()
        let (viewportWidth, contentWidth) = currentContentWidth()
        let minHeight = scrollView.contentSize.height > 0 ? scrollView.contentSize.height : bounds.height
        let viewportChanged = abs(viewportWidth - lastLaidOutViewportWidth) > 0.5
            || abs(contentWidth - lastLaidOutContentWidth) > 0.5
            || abs(minHeight - lastLaidOutMinHeight) > 0.5
        if viewportChanged {
            layoutCanvasItems(animated: false, newlyInserted: [])
        }
        lastObservedScrollY = scrollView.contentView.bounds.minY
        isAdjustingScrollForLayout = previousAdjusting
        if viewportChanged {
            recenterTypewriterCaretIfLockedAfterViewportChange()
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let firstResponderView = window?.firstResponder as? NSView
        let isResponderInSelf = firstResponderView?.isDescendant(of: self) == true
        let isResponderInFindBar = _findReplaceBar.map { firstResponderView?.isDescendant(of: $0) == true } ?? false
        let isResponderInFrontMatter = _frontMatterView.map { firstResponderView?.isDescendant(of: $0) == true } ?? false
        let isResponderInEditingCanvas = isResponderInSelf && !isResponderInFindBar && !isResponderInFrontMatter

        if isResponderInFrontMatter && handleFrontMatterKeyEquivalent(event) {
            return true
        }

        if isResponderInSelf && handleFindKeyEquivalent(event) {
            return true
        }

        if isResponderInFindBar {
            let fieldUndo = (firstResponderView as? NSTextView)?.undoManager
            if event.isCommandZ && fieldUndo?.canUndo != true {
                if !isAnyTextViewComposing() && !session.isComposing {
                    _ = performUndo()
                }
                return true
            }
            if event.isCommandShiftZ && fieldUndo?.canRedo != true {
                if !isAnyTextViewComposing() && !session.isComposing {
                    _ = performRedo()
                }
                return true
            }
        }

        if handleWritingModeKeyEquivalent(event) {
            return true
        }
        if event.isCommandSlash, isResponderInEditingCanvas {
            if isAnyTextViewComposing() || session.isComposing {
                return true
            }
            toggleSourceMode(nil)
            return true
        }
        if event.isCommandOptionT, isResponderInEditingCanvas {
            if isAnyTextViewComposing() || session.isComposing {
                return super.performKeyEquivalent(with: event)
            }
            insertTable(nil)
            return true
        }
        if session.mode == .rendered, isResponderInEditingCanvas {
            if event.isCommandZ {
                if isAnyTextViewComposing() || session.isComposing {
                    return true
                }
                _ = performUndo()
                return true
            }
            if event.isCommandShiftZ {
                if isAnyTextViewComposing() || session.isComposing {
                    return true
                }
                _ = performRedo()
                return true
            }
            if event.isCommandA {
                if isAnyTextViewComposing() || session.isComposing {
                    return true
                }
                if let codeEditor = firstResponderView as? CodeEditorTextView {
                    codeEditor.selectAll(nil)
                } else {
                    selectAllDocument()
                }
                return true
            }
            if event.isCommandShiftV {
                if isAnyTextViewComposing() || session.isComposing {
                    return true
                }
                _ = pasteFromPasteboard(clipboardPasteboard, asPlainText: true)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(undo(_:)) {
            if session.mode == .source {
                return !sourceEditorView.textView.hasMarkedText() && (sourceEditorView.textView.undoManager?.canUndo ?? false)
            }
            return session.canUndo && !session.isComposing && !isAnyTextViewComposing()
        }
        if menuItem.action == #selector(redo(_:)) {
            if session.mode == .source {
                return !sourceEditorView.textView.hasMarkedText() && (sourceEditorView.textView.undoManager?.canRedo ?? false)
            }
            return session.canRedo && !session.isComposing && !isAnyTextViewComposing()
        }
        if menuItem.action == #selector(selectAll(_:)) {
            return !session.isComposing && !isAnyTextViewComposing()
        }
        if let clipboardValid = validateClipboardMenuAction(menuItem.action) {
            return clipboardValid
        }
        if let findValid = validateFindMenuAction(menuItem.action) {
            return findValid
        }
        if menuItem.action == #selector(toggleSourceMode(_:)) {
            menuItem.state = session.mode == .source ? .on : .off
            return !session.isComposing && !isAnyTextViewComposing()
        }
        if menuItem.action == #selector(toggleTypewriterMode(_:)) {
            menuItem.state = appearanceStore.typewriterModeEnabled ? .on : .off
            return true
        }
        if menuItem.action == #selector(toggleParagraphFocus(_:)) {
            menuItem.state = appearanceStore.paragraphFocusEnabled ? .on : .off
            return true
        }
        if menuItem.action == #selector(insertTable(_:))
            || menuItem.action == #selector(editLink(_:))
            || menuItem.action == #selector(addFrontMatterProperty(_:)) {
            return session.mode == .rendered && !session.isComposing && !isAnyTextViewComposing()
        }
        return true
    }

    internal func isAnyTextViewComposing() -> Bool {
        if _sourceEditorView?.textView.hasMarkedText() == true {
            return true
        }
        if let firstTextView = window?.firstResponder as? NSTextView,
           firstTextView.isDescendant(of: self),
           firstTextView.hasMarkedText() {
            return true
        }
        return false
    }

    @objc func toggleSourceMode(_ sender: Any?) {
        setEditorMode(session.mode == .rendered ? .source : .rendered, animated: true)
    }

    override func selectAll(_ sender: Any?) {
        selectAllDocument()
    }

    func setEditorMode(_ targetMode: EditorMode, animated: Bool = true) {
        guard session.mode != targetMode else { return }
        guard !session.isComposing && !isAnyTextViewComposing() else { return }

        dismissLinkPopover()
        dismissImagePopover(restoreFocus: false)

        let incomingView: NSView
        let outgoingView: NSView

        switch targetMode {
        case .source:
            cancelTypewriterScrollAndClearLock()
            _frontMatterView?.exitRawYAMLEditingWithoutCommit()
            session.setMode(.source)
            layoutCanvasItems(animated: false, newlyInserted: [])
            sourceEditorView.loadSourceText(session.sourceText, preservingScrollAndSelection: false)
            incomingView = sourceEditorView
            outgoingView = scrollView

        case .rendered:
            _ = session.updateSourceText(sourceEditorView.textView.string)
            session.setMode(.rendered)
            reloadFromSession(
                caretPosition: session.selection?.focus,
                animated: false,
                suppressImplicitAnimation: true
            )
            incomingView = scrollView
            outgoingView = sourceEditorView
        }

        let useAnimation = animated && !shouldReduceMotion()
        lastModeTransitionUsedAnimation = useAnimation
        lastModeTransitionDuration = useAnimation ? Self.transitionDuration : 0

        modeTransitionToken &+= 1
        let token = modeTransitionToken

        incomingView.isHidden = false

        if useAnimation {
            incomingView.alphaValue = 0
            outgoingView.isHidden = false
            outgoingView.alphaValue = 1

            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = Self.transitionDuration
                ctx.allowsImplicitAnimation = true
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                incomingView.animator().alphaValue = 1
                outgoingView.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.modeTransitionToken == token else { return }
                    outgoingView.isHidden = true
                    outgoingView.alphaValue = 1
                }
            })
        } else {
            incomingView.alphaValue = 1
            outgoingView.alphaValue = 1
            outgoingView.isHidden = true
        }

        if let window {
            switch targetMode {
            case .source:
                window.makeFirstResponder(sourceEditorView.textView)
            case .rendered:
                if let focusPos = session.selection?.focus {
                    focusPositionIfNeeded(focusPos, forceResponderTransfer: true)
                } else if let initial = initialFocusView {
                    window.makeFirstResponder(initial)
                }
            }
        }
        notifyOutlineDidChange()
        syncParagraphFocus(animated: false, forceSync: true)
        refreshFindMatchesIfVisible(scrollToActive: false)
    }

    func setExternalChangeBannerVisible(_ visible: Bool, animated: Bool = true) {
        guard isExternalChangeBannerVisible != visible else { return }
        isExternalChangeBannerVisible = visible

        renderedTopConstraint?.isActive = false
        sourceTopConstraint?.isActive = false

        if visible {
            let banner = ensureExternalChangeBanner()
            banner.isHidden = false
            renderedTopConstraint = scrollView.topAnchor.constraint(equalTo: banner.bottomAnchor)
            if let sourceView = _sourceEditorView {
                sourceTopConstraint = sourceView.topAnchor.constraint(equalTo: banner.bottomAnchor)
            }
        } else {
            renderedTopConstraint = scrollView.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor)
            if let sourceView = _sourceEditorView {
                sourceTopConstraint = sourceView.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor)
            }
        }
        renderedTopConstraint?.isActive = true
        sourceTopConstraint?.isActive = true
        updateFindBarTopAnchorForBannerVisibility()

        let useAnimation = animated && !shouldReduceMotion()
        if visible {
            let banner = ensureExternalChangeBanner()
            if useAnimation {
                banner.alphaValue = 0
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = Self.transitionDuration
                    ctx.allowsImplicitAnimation = true
                    banner.animator().alphaValue = 1
                    layoutSubtreeIfNeeded()
                }
            } else {
                banner.alphaValue = 1
                layoutSubtreeIfNeeded()
            }
        } else if let banner = _externalChangeBanner {
            if useAnimation {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = Self.transitionDuration
                    ctx.allowsImplicitAnimation = true
                    banner.animator().alphaValue = 0
                    layoutSubtreeIfNeeded()
                }, completionHandler: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, !self.isExternalChangeBannerVisible else { return }
                        self._externalChangeBanner?.isHidden = true
                        self._externalChangeBanner?.alphaValue = 1
                    }
                })
            } else {
                banner.isHidden = true
                banner.alphaValue = 1
                layoutSubtreeIfNeeded()
            }
        }
    }

    /// Reloads the session from external Markdown while preserving scroll offset and selection
    /// (including range and table-cell selections) without stealing focus or animating layout.
    func reloadPreservingViewportAndSelection(from markdown: String, documentURL: URL?) {
        dismissLinkPopover()
        dismissImagePopover(restoreFocus: false)

        let hadFocusInCanvas = (window?.firstResponder as? NSView)?.isDescendant(of: self) ?? false

        switch session.mode {
        case .rendered:
            let savedScrollOrigin = scrollView.contentView.bounds.origin
            let selectionSnapshot = session.captureSelectionSnapshot()

            session.load(markdown: markdown, documentURL: documentURL)
            session.restoreSelection(from: selectionSnapshot)
            reloadFromSession(caretPosition: nil, animated: false, suppressImplicitAnimation: true)
            applySessionSelectionToRenderedViews(makeFirstResponder: hadFocusInCanvas)

            // Restore vertical scroll origin after layout/selection sync so silent reload never jumps.
            let maxY = max(0, documentContainer.frame.height - scrollView.contentSize.height)
            let clampedY = max(0, min(savedScrollOrigin.y, maxY))
            performLayoutOrProgrammaticScroll(toY: clampedY)
            notifyOutlineDidChange()
            refreshFindMatchesIfVisible(scrollToActive: false)

        case .source:
            session.load(markdown: markdown, documentURL: documentURL)
            sourceEditorView.loadSourceText(session.sourceText, preservingScrollAndSelection: true)
            if hadFocusInCanvas {
                let preservedScroll = sourceEditorView.currentScrollOrigin
                window?.makeFirstResponder(sourceEditorView.textView)
                sourceEditorView.restoreScrollOrigin(preservedScroll)
            }
            notifyOutlineDidChange()
            refreshFindMatchesIfVisible(scrollToActive: false)
        }
    }

    internal func applySessionSelectionToRenderedViews(makeFirstResponder: Bool) {
        isRestoringResponder = true
        defer {
            isRestoringResponder = false
            if !isProgrammaticOutlineScrolling {
                syncActiveOutlineHeadingFromSelection()
            }
        }

        syncSelectionHighlights()

        if let cellSel = session.activeTableCellSelection,
           let tableView = ensureMountedView(forBlockID: cellSel.blockID) as? TableBlockView {
            tableView.restoreCellSelection(
                at: cellSel.coordinate,
                utf16Range: cellSel.utf16Range,
                makeFirstResponder: makeFirstResponder
            )
            return
        }

        guard let selection = session.selection else { return }

        if session.usesCanvasCrossSegmentHighlight {
            guard makeFirstResponder else { return }
            focusResponderViewWithoutMutatingSelection(forBlockID: selection.focus.blockID)
            return
        }

        for item in canvasItems {
            switch item {
            case .flowSegment(let segment):
                if segment.blocks.contains(where: { $0.id == selection.focus.blockID }),
                   let flowView = ensureMountedView(for: item) as? FlowTextView {
                    flowView.restoreSelection(selection, makeFirstResponder: makeFirstResponder)
                    return
                }
            case .heavyBlock(let block):
                guard block.id == selection.focus.blockID else { continue }
                let mounted = ensureMountedView(for: item)
                if let codeView = mounted as? CodeBlockView {
                    let lower: Int
                    let upper: Int
                    if selection.anchor.blockID == block.id {
                        lower = min(selection.anchor.utf16Offset, selection.focus.utf16Offset)
                        upper = max(selection.anchor.utf16Offset, selection.focus.utf16Offset)
                    } else {
                        lower = selection.focus.utf16Offset
                        upper = selection.focus.utf16Offset
                    }
                    codeView.restoreSelection(utf16Range: lower..<upper, makeFirstResponder: makeFirstResponder)
                } else if let htmlView = mounted as? HTMLBlockView {
                    let lower: Int
                    let upper: Int
                    if selection.anchor.blockID == block.id {
                        lower = min(selection.anchor.utf16Offset, selection.focus.utf16Offset)
                        upper = max(selection.anchor.utf16Offset, selection.focus.utf16Offset)
                    } else {
                        lower = selection.focus.utf16Offset
                        upper = selection.focus.utf16Offset
                    }
                    htmlView.restoreSelection(utf16Range: lower..<upper, makeFirstResponder: makeFirstResponder)
                } else if let mermaidView = mounted as? MermaidBlockView {
                    let lower: Int
                    let upper: Int
                    if selection.anchor.blockID == block.id {
                        lower = min(selection.anchor.utf16Offset, selection.focus.utf16Offset)
                        upper = max(selection.anchor.utf16Offset, selection.focus.utf16Offset)
                    } else {
                        lower = selection.focus.utf16Offset
                        upper = selection.focus.utf16Offset
                    }
                    mermaidView.restoreSelection(utf16Range: lower..<upper, makeFirstResponder: makeFirstResponder)
                } else if makeFirstResponder, let heavyView = mounted as? HeavyBlockViewProtocol {
                    heavyView.focusFromAbove()
                }
                return
            }
        }
    }

    private func focusResponderViewWithoutMutatingSelection(forBlockID blockID: BlockID) {
        for item in canvasItems {
            switch item {
            case .flowSegment(let segment):
                if segment.blocks.contains(where: { $0.id == blockID }),
                   let flowView = ensureMountedView(for: item) as? FlowTextView {
                    window?.makeFirstResponder(flowView)
                    return
                }
            case .heavyBlock(let block):
                guard block.id == blockID, let heavyView = ensureMountedView(for: item) as? HeavyBlockViewProtocol else {
                    continue
                }
                window?.makeFirstResponder(heavyView.focusableResponderView)
                return
            }
        }
        if let initial = initialFocusView {
            window?.makeFirstResponder(initial)
        }
    }

    @objc func insertTable(_ sender: Any?) {
        guard session.mode == .rendered, !session.isComposing else { return }
        let tableID = session.insertTable()
        reloadFromSession(
            caretPosition: DocumentPosition(blockID: tableID, utf16Offset: 0),
            animated: true
        )
        notifyDocumentDidMutate()
    }

    internal func notifyDocumentDidMutate() {
        refreshFindMatchesIfVisible(scrollToActive: false)
        onUserEdit?()
    }

    private var shouldVirtualizeOffscreenItems: Bool {
        canvasItems.count > Self.virtualizationItemThreshold
    }

    private func unmountView(forID id: UUID) {
        guard let view = mountedViews.removeValue(forKey: id) else { return }
        if let imagePopover = imagePopoverSession, imagePopover.model.blockID.rawValue == id {
            dismissImagePopover(restoreFocus: false)
        }
        if let flowView = view as? FlowTextView {
            flowView.teardownForRemoval()
        } else if let imageView = view as? ImageBlockView {
            imageView.teardownForRemoval()
        } else if let htmlView = view as? HTMLBlockView {
            htmlView.teardownForRemoval()
        } else if let mermaidView = view as? MermaidBlockView {
            mermaidView.teardownForRemoval()
        }
        view.removeFromSuperview()
    }

    private func pinnedItemIDs(for items: [CanvasItem], caretPosition: DocumentPosition?) -> Set<UUID> {
        var pinned: Set<UUID> = []
        if let first = items.first {
            pinned.insert(first.id)
        }
        var targetBlocks: Set<BlockID> = []
        if let caretPosition {
            targetBlocks.insert(caretPosition.blockID)
        }
        if let sel = session.selection {
            targetBlocks.insert(sel.anchor.blockID)
            targetBlocks.insert(sel.focus.blockID)
        }
        if let cellSel = session.activeTableCellSelection {
            targetBlocks.insert(cellSel.blockID)
        }
        if let drag = activeDragSelection {
            targetBlocks.insert(drag.anchorPosition.blockID)
            if let tableCell = drag.startedInTableCell {
                targetBlocks.insert(tableCell.blockID)
            }
        }
        if let imagePopover = imagePopoverSession {
            pinned.insert(imagePopover.model.blockID.rawValue)
        }
        if let linkPopover = linkPopoverSession {
            targetBlocks.insert(linkPopover.model.targetSelection.anchor.blockID)
            targetBlocks.insert(linkPopover.model.targetSelection.focus.blockID)
        }
        if let responderView = window?.firstResponder as? NSView {
            for (id, view) in mountedViews where responderView === view || responderView.isDescendant(of: view) {
                pinned.insert(id)
                break
            }
        }
        for item in items {
            switch item {
            case .flowSegment(let segment):
                if !targetBlocks.isEmpty && segment.blocks.contains(where: { targetBlocks.contains($0.id) }) {
                    pinned.insert(segment.id)
                }
            case .heavyBlock(let block):
                if targetBlocks.contains(block.id) {
                    pinned.insert(item.id)
                }
            }
        }
        return pinned
    }

    private func activeViewportRect(fallbackWidth: CGFloat) -> NSRect {
        let visible = scrollView.contentView.bounds
        if visible.height > 1 {
            return visible
        }
        return NSRect(x: 0, y: 0, width: fallbackWidth, height: max(680, bounds.height))
    }

    private func mountWindowRect(for visibleRect: NSRect) -> NSRect {
        let preloadMargin = min(900, max(500, visibleRect.height * 0.9))
        return visibleRect.insetBy(dx: 0, dy: -preloadMargin)
    }

    private func unmountWindowRect(for visibleRect: NSRect) -> NSRect {
        let preloadMargin = min(900, max(500, visibleRect.height * 0.9))
        return visibleRect.insetBy(dx: 0, dy: -(preloadMargin + 400))
    }

    private func estimatedHeight(for item: CanvasItem, contentWidth: CGFloat) -> CGFloat {
        switch item {
        case .heavyBlock(let block):
            switch block.kind {
            case .thematicBreak:
                return 18
            case .table(let data):
                let colCount = max(1, data.columnCount)
                let colWidth = max(48, (contentWidth - 2) / CGFloat(colCount) - 26)
                let charWidth = max(6.5, CGFloat(editorPreferences.tableBodyFontSize) * 0.56)
                let charsPerLine = max(8, floor(colWidth / charWidth))
                let lineHeight = CGFloat(editorPreferences.tableBodyFontSize) * 1.3
                var gridHeight: CGFloat = 0
                for r in 0..<data.rowCount {
                    let cells = r == 0 ? data.headers : data.rows[r - 1]
                    var maxLines: CGFloat = 1
                    for cell in cells {
                        let count = CGFloat(cell.plainText.count)
                        if count > charsPerLine {
                            maxLines = max(maxLines, ceil(count / charsPerLine))
                        }
                    }
                    gridHeight += max(36, ceil(maxLines * lineHeight) + 16)
                }
                return 24 + max(34, gridHeight) + 2
            case .codeBlock:
                if block.isMermaidCodeBlock {
                    return 220
                }
                let lineHeight = CGFloat(editorPreferences.codeBlockLineHeight)
                let lineCount = max(1, block.plainText.split(separator: "\n", omittingEmptySubsequences: false).count)
                return CodeBlockView.headerStripHeight + max(lineHeight + 20, ceil(CGFloat(lineCount) * lineHeight) + 20)
            case .image:
                return 192
            case .htmlBlock:
                let lineCount = max(1, block.plainText.split(separator: "\n", omittingEmptySubsequences: false).count)
                return max(44, ceil(CGFloat(lineCount) * 20) + 16)
            default:
                return 40
            }
        case .flowSegment(let segment):
            let bodyFontSize = CGFloat(editorPreferences.fontSize)
            let bodyLineHeight = bodyFontSize * CGFloat(editorPreferences.lineHeightMultiple)
            let headingLineMult = CGFloat(editorPreferences.headingLineHeightMultiple)
            let charWidth = max(6.5, bodyFontSize * 0.54)
            var totalHeight: CGFloat = 4
            for (idx, block) in segment.blocks.enumerated() {
                let blockLineHeight: CGFloat
                let blockCharWidth: CGFloat
                let indent: CGFloat
                switch block.kind {
                case .heading(let level):
                    let size = CGFloat(editorPreferences.headingFontSize(level: level))
                    blockLineHeight = size * headingLineMult
                    blockCharWidth = max(7.0, size * 0.56)
                    indent = 0
                case .listItem(_, let depth):
                    blockLineHeight = bodyLineHeight
                    blockCharWidth = charWidth
                    indent = CGFloat(depth + 1) * 24
                case .blockquote(let depth):
                    blockLineHeight = bodyLineHeight
                    blockCharWidth = charWidth
                    indent = CGFloat(max(1, depth)) * 18
                default:
                    blockLineHeight = bodyLineHeight
                    blockCharWidth = charWidth
                    indent = 0
                }
                let usableWidth = max(80, contentWidth - indent)
                let charsPerLine = max(12, floor(usableWidth / blockCharWidth))
                let textCount = CGFloat(block.plainText.count)
                let lines = max(1, ceil(max(1, textCount) / charsPerLine))
                totalHeight += lines * blockLineHeight
                if idx + 1 < segment.blocks.count {
                    totalHeight += 12
                }
            }
            return max(36, ceil(totalHeight))
        }
    }

    private func resolvedHeight(for item: CanvasItem, contentWidth: CGFloat) -> CGFloat {
        if let view = mountedViews[item.id] {
            let h = measureMountedViewHeight(view, forWidth: contentWidth)
            cachedMeasuredHeights[item.id] = (contentWidth, h)
            return h
        }
        if let cached = cachedMeasuredHeights[item.id], abs(cached.width - contentWidth) <= 0.5 {
            return cached.height
        }
        return estimatedHeight(for: item, contentWidth: contentWidth)
    }

    private func measureMountedViewHeight(_ view: NSView, forWidth contentWidth: CGFloat) -> CGFloat {
        if let flowView = view as? FlowTextView {
            return flowView.computeRequiredHeight(forWidth: contentWidth)
        } else if let heavyView = view as? HeavyBlockViewProtocol {
            return heavyView.computeRequiredHeight(forWidth: contentWidth)
        } else {
            return max(28, view.intrinsicContentSize.height)
        }
    }

    @discardableResult
    internal func ensureMountedView(for item: CanvasItem, caretPosition: DocumentPosition? = nil) -> NSView? {
        if let existing = mountedViews[item.id] {
            return existing
        }
        let created: NSView?
        switch item {
        case .flowSegment(let segment):
            let flowView = makeFlowTextView(for: segment)
            if let caretPosition, segment.blocks.contains(where: { $0.id == caretPosition.blockID }) {
                flowView.apply(segment: segment, caretPosition: caretPosition, deferLayout: true)
            }
            created = flowView
        case .heavyBlock(let block):
            created = makeHeavyBlockView(for: block)
        }
        guard let view = created else { return nil }
        if let index = canvasItems.firstIndex(where: { $0.id == item.id }) {
            addMountedSubview(view, forItemAt: index, in: canvasItems)
        } else {
            documentContainer.addSubview(view)
        }
        mountedViews[item.id] = view

        let (_, contentWidth) = currentContentWidth()
        let exactHeight = measureMountedViewHeight(view, forWidth: contentWidth)
        cachedMeasuredHeights[item.id] = (contentWidth, exactHeight)

        if let existingFrame = itemFrames[item.id] {
            view.frame = NSRect(x: existingFrame.minX, y: existingFrame.minY, width: existingFrame.width, height: exactHeight)
            (view as? FlowTextView)?.refreshViewportLayout()
            if abs(exactHeight - existingFrame.height) > 0.5 {
                reconcileFramesAfterHeightUpdate(adjustingScrollAboveViewport: false)
            }
        } else {
            layoutCanvasItems(animated: false, newlyInserted: [])
        }
        syncSelectionHighlightsForMountedView(view, item: item)
        syncFindHighlightsForMountedView(view, item: item)
        syncParagraphFocusForMountedView(view, item: item)
        return view
    }

    @discardableResult
    internal func ensureMountedView(forBlockID blockID: BlockID) -> NSView? {
        for item in canvasItems {
            switch item {
            case .flowSegment(let segment):
                if segment.blocks.contains(where: { $0.id == blockID }) {
                    return ensureMountedView(for: item)
                }
            case .heavyBlock(let block):
                if block.id == blockID {
                    return ensureMountedView(for: item)
                }
            }
        }
        return nil
    }

    private func syncSelectionHighlightsForMountedView(_ view: NSView, item: CanvasItem) {
        switch item {
        case .flowSegment(let segment):
            guard let flowView = view as? FlowTextView else { return }
            let range = session.usesCanvasCrossSegmentHighlight
                ? session.flowSegmentSelectedRange(for: segment)
                : nil
            flowView.setCrossBlockSelectedRange(range)
        case .heavyBlock(let block):
            guard let heavyView = view as? HeavyBlockViewProtocol else { return }
            let highlight: BlockSelectionHighlight = session.usesCanvasCrossSegmentHighlight
                ? session.selectionHighlight(forBlockID: block.id)
                : .none
            heavyView.setCrossBlockSelection(highlight)
        }
    }

    func reloadFromSession(
        caretPosition: DocumentPosition? = nil,
        animated: Bool = false,
        suppressImplicitAnimation: Bool = false
    ) {
        let previousIDs = canvasItems.map(\.id)
        let newItems = session.canvasProjection.items
        let newIDSet = Set(newItems.map(\.id))

        // Remove views whose CanvasItem no longer exists.
        for id in Array(mountedViews.keys) where !newIDSet.contains(id) {
            unmountView(forID: id)
        }
        for id in Array(cachedMeasuredHeights.keys) where !newIDSet.contains(id) {
            cachedMeasuredHeights.removeValue(forKey: id)
        }
        for id in Array(itemFrames.keys) where !newIDSet.contains(id) {
            itemFrames.removeValue(forKey: id)
        }

        syncFrontMatterViewFromSession()

        let virtualize = newItems.count > Self.virtualizationItemThreshold
        let (viewportWidth, contentWidth) = currentContentWidth()
        let originX = floor((viewportWidth - contentWidth) / 2)
        let visibleRect = activeViewportRect(fallbackWidth: viewportWidth)
        let mountRect = mountWindowRect(for: visibleRect)
        let unmountRect = unmountWindowRect(for: visibleRect)
        let pinned = virtualize ? pinnedItemIDs(for: newItems, caretPosition: caretPosition) : []

        var newlyInserted: [NSView] = []
        var estimatedY = initialTopY(for: newItems, contentWidth: contentWidth)
        var estimatedHeights: [(item: CanvasItem, height: CGFloat)] = []
        estimatedHeights.reserveCapacity(newItems.count)

        autoreleasepool {
            for (idx, item) in newItems.enumerated() {
                if let existing = mountedViews[item.id] {
                    switch item {
                    case .flowSegment(let segment):
                        let targetCaret: DocumentPosition? = caretPosition.flatMap { pos in
                            segment.blocks.contains(where: { $0.id == pos.blockID }) ? pos : nil
                        }
                        (existing as? FlowTextView)?.apply(segment: segment, caretPosition: targetCaret)
                    case .heavyBlock(let block):
                        if !mountedHeavyViewMatchesBlockKind(existing, block: block) {
                            unmountView(forID: item.id)
                        } else {
                            (existing as? HeavyBlockViewProtocol)?.update(with: block)
                        }
                    }
                    cachedMeasuredHeights.removeValue(forKey: item.id)
                }

                let h: CGFloat
                if let existing = mountedViews[item.id] {
                    h = measureMountedViewHeight(existing, forWidth: contentWidth)
                    cachedMeasuredHeights[item.id] = (contentWidth, h)
                } else if let cached = cachedMeasuredHeights[item.id], abs(cached.width - contentWidth) <= 0.5 {
                    h = cached.height
                } else {
                    h = estimatedHeight(for: item, contentWidth: contentWidth)
                }

                let provisionalFrame = NSRect(x: originX, y: estimatedY, width: contentWidth, height: h)
                let shouldBeMounted = !virtualize || pinned.contains(item.id) || provisionalFrame.intersects(mountRect)
                let shouldUnmount = virtualize && !pinned.contains(item.id) && !provisionalFrame.intersects(unmountRect)

                var finalHeight = h
                if mountedViews[item.id] == nil && shouldBeMounted {
                    let created: NSView?
                    switch item {
                    case .flowSegment(let segment):
                        let targetCaret: DocumentPosition? = caretPosition.flatMap { pos in
                            segment.blocks.contains(where: { $0.id == pos.blockID }) ? pos : nil
                        }
                        let flowView = makeFlowTextView(for: segment)
                        if let targetCaret {
                            flowView.apply(segment: segment, caretPosition: targetCaret, deferLayout: true)
                        }
                        created = flowView
                    case .heavyBlock(let block):
                        created = makeHeavyBlockView(for: block)
                    }
                    if let view = created {
                        addMountedSubview(view, forItemAt: idx, in: newItems)
                        mountedViews[item.id] = view
                        newlyInserted.append(view)
                        finalHeight = measureMountedViewHeight(view, forWidth: contentWidth)
                        cachedMeasuredHeights[item.id] = (contentWidth, finalHeight)
                    }
                } else if mountedViews[item.id] != nil && shouldUnmount {
                    unmountView(forID: item.id)
                }

                estimatedHeights.append((item, finalHeight))
                estimatedY += finalHeight
                if idx + 1 < newItems.count {
                    estimatedY += interItemGap(between: item, and: newItems[idx + 1])
                }
            }
        }

        canvasItems = newItems
        let structureChanged = previousIDs != newItems.map(\.id)
        let heightChanged = !previousIDs.isEmpty && estimatedHeights.contains { entry in
            guard let view = mountedViews[entry.item.id] else { return false }
            return abs(view.frame.height - entry.height) > 1.0
        }
        let shouldAnimate = !suppressImplicitAnimation && (animated || (!previousIDs.isEmpty && (structureChanged || heightChanged)))
        layoutCanvasItems(
            animated: shouldAnimate,
            newlyInserted: newlyInserted,
            precomputedHeights: estimatedHeights
        )

        if let caretPosition {
            focusPositionIfNeeded(caretPosition, forceResponderTransfer: structureChanged)
        }
        syncSelectionHighlights()
        syncFindHighlights()
        notifyOutlineDidChange()
    }

    // MARK: - Scroll View Setup

    private func configureScrollView() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder
        addSubview(scrollView)

        let topConstraint = scrollView.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor)
        renderedTopConstraint = topConstraint
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            topConstraint,
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        documentContainer.onMouseDown = { [weak self] event in
            self?.handleMouseDownForDragSelection(event) ?? false
        }
        documentContainer.onMouseDragged = { [weak self] event in
            self?.handleMouseDraggedForDragSelection(event)
        }
        documentContainer.onMouseUp = { [weak self] event in
            self?.handleMouseUpForDragSelection(event) ?? true
        }
        scrollView.documentView = documentContainer
        scrollView.onUserManualScroll = { [weak self] in
            self?.handleUserManualScroll()
        }
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScrollBoundsDidChangeNotification(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLiveScrollWillStartNotification(_:)),
            name: NSScrollView.willStartLiveScrollNotification,
            object: scrollView
        )
    }

    @objc private func handleScrollBoundsDidChangeNotification(_ notification: Notification) {
        handleCanvasScrollDidChange()
    }

    @objc private func handleLiveScrollWillStartNotification(_ notification: Notification) {
        handleUserManualScroll()
    }

    internal func ensureSourceEditorView() -> SourceModeEditorView {
        if let existing = _sourceEditorView {
            return existing
        }
        let sourceView = SourceModeEditorView()
        sourceView.translatesAutoresizingMaskIntoConstraints = false
        sourceView.isHidden = session.mode != .source
        sourceView.onSourceTextChanged = { [weak self] text in
            guard let self else { return }
            if self.session.updateSourceText(text) {
                self.notifyOutlineDidChange()
                self.notifyDocumentDidMutate()
            }
        }
        sourceView.onComposingChanged = { [weak self] composing in
            self?.session.setComposing(composing)
        }
        sourceView.onViewportOrSelectionChanged = { [weak self] utf16Offset, isAtBottom in
            self?.handleSourceViewportOrSelectionChange(utf16Offset: utf16Offset, isAtBottom: isAtBottom)
        }
        sourceView.highlightSpansProvider = { [weak self] in
            self?.session.sourceHighlightSpans() ?? []
        }
        sourceView.onOpenDroppedMarkdownURLs = { [weak self] urls in
            self?.openDroppedMarkdownURLs(urls)
        }
        sourceView.applyAppearance(palette: themePalette, preferences: editorPreferences)
        addSubview(sourceView, positioned: .above, relativeTo: scrollView)

        let topAnchorTarget = (isExternalChangeBannerVisible ? _externalChangeBanner?.bottomAnchor : nil)
            ?? safeAreaLayoutGuide.topAnchor
        let srcTopConstraint = sourceView.topAnchor.constraint(equalTo: topAnchorTarget)
        sourceTopConstraint = srcTopConstraint
        NSLayoutConstraint.activate([
            sourceView.leadingAnchor.constraint(equalTo: leadingAnchor),
            sourceView.trailingAnchor.constraint(equalTo: trailingAnchor),
            srcTopConstraint,
            sourceView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        _sourceEditorView = sourceView
        return sourceView
    }

    internal func ensureExternalChangeBanner() -> ExternalChangeBannerView {
        if let existing = _externalChangeBanner {
            return existing
        }
        let banner = ExternalChangeBannerView()
        banner.translatesAutoresizingMaskIntoConstraints = false
        banner.isHidden = !isExternalChangeBannerVisible
        banner.onReloadDiskVersion = { [weak self] in
            self?.onReloadExternalDiskVersion?()
        }
        banner.onKeepCurrentEdits = { [weak self] in
            self?.onKeepCurrentEdits?()
        }
        banner.applyAppearance(palette: themePalette)
        if let findBar = _findReplaceBar {
            addSubview(banner, positioned: .below, relativeTo: findBar)
        } else {
            addSubview(banner)
        }

        NSLayoutConstraint.activate([
            banner.leadingAnchor.constraint(equalTo: leadingAnchor),
            banner.trailingAnchor.constraint(equalTo: trailingAnchor),
            banner.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor)
        ])
        _externalChangeBanner = banner
        return banner
    }

    // MARK: - View Factories

    private func makeFlowTextView(for segment: FlowSegment) -> FlowTextView {
        let (_, contentWidth) = currentContentWidth()
        let view = FlowTextView(
            segment: segment,
            palette: themePalette,
            preferences: editorPreferences,
            initialWidth: contentWidth
        )
        view.translatesAutoresizingMaskIntoConstraints = true
        view.reduceMotionProvider = { [weak self] in
            self?.shouldReduceMotion() ?? false
        }
        view.onSelectionChanged = { [weak self] selection in
            guard let self, !self.isRestoringResponder else { return }
            self.session.setSelection(selection)
            self.syncSelectionHighlights()
            self.syncActiveOutlineHeadingFromSelection()
        }
        view.onReplaceText = { [weak self] selection, replacement in
            guard let self else { return selection.focus }
            let caret = self.session.replaceText(in: selection, with: replacement)
            self.reloadFromSession(caretPosition: caret, animated: false)
            self.revealCollapsedCaretForKeyboardAction(animated: true)
            self.notifyDocumentDidMutate()
            return caret
        }
        view.onInsertParagraphBreak = { [weak self] position in
            guard let self else { return position }
            let oldCount = self.canvasItems.count
            let caret = self.session.insertParagraphBreak(at: position)
            let splitOccurred = self.session.canvasProjection.items.count != oldCount
            self.reloadFromSession(caretPosition: caret, animated: splitOccurred)
            self.revealCollapsedCaretForKeyboardAction(animated: true)
            self.notifyDocumentDidMutate()
            return caret
        }
        view.onReplaceSelectionWithParagraphBreak = { [weak self] selection in
            guard let self else { return selection.focus }
            let oldCount = self.canvasItems.count
            let caret = self.session.replaceSelectionWithParagraphBreak(selection)
            let splitOccurred = self.session.canvasProjection.items.count != oldCount
            self.reloadFromSession(caretPosition: caret, animated: splitOccurred)
            self.revealCollapsedCaretForKeyboardAction(animated: true)
            self.notifyDocumentDidMutate()
            return caret
        }
        view.onDeleteBackward = { [weak self] position in
            guard let self else { return position }
            let hadBlocks = self.session.blocks
            let oldCount = self.canvasItems.count
            let caret = self.session.deleteBackward(at: position)
            if self.session.blocks != hadBlocks || self.session.selection?.focus != position {
                let merged = self.session.canvasProjection.items.count != oldCount
                self.reloadFromSession(caretPosition: caret, animated: merged)
                self.revealCollapsedCaretForKeyboardAction(animated: true)
                if self.session.blocks != hadBlocks {
                    self.notifyDocumentDidMutate()
                }
            }
            return caret
        }
        view.onComposingChanged = { [weak self] composing in
            self?.session.setComposing(composing)
        }
        view.onHeightChanged = { [weak self, weak view] in
            guard let self, let view else { return }
            let (_, contentWidth) = self.currentContentWidth()
            let neededHeight = view.computeRequiredHeight(forWidth: contentWidth)
            if abs(view.frame.height - neededHeight) > 0.5 {
                self.layoutCanvasItems(animated: false, newlyInserted: [])
            }
        }
        view.onIndentBlock = { [weak self] blockID in
            self?.performBlockAction { $0.indentBlock(at: blockID) } ?? false
        }
        view.onOutdentBlock = { [weak self] blockID in
            self?.performBlockAction { $0.outdentBlock(at: blockID) } ?? false
        }
        view.onToggleTaskItem = { [weak self] blockID in
            self?.performBlockAction(revealCaret: false) { $0.toggleTaskItem(at: blockID) } ?? false
        }
        view.onTypingStyleQuery = { [weak self] in
            self?.session.currentTypingStyle ?? .plain
        }
        view.onResolveLinkAtPosition = { [weak self] position in
            self?.session.link(at: position, includeTrailingEdge: false)
        }
        view.onOpenLinkPopover = { [weak self, weak view] link, anchorRect in
            guard let self, let view else { return }
            self.presentLinkPopover(for: link, anchorRect: anchorRect, in: view)
        }
        view.onRequestLinkPopover = { [weak self] in
            self?.presentLinkPopoverForCurrentSelection()
        }
        view.onNavigateOut = { [weak self, weak view] direction in
            guard let self, let view else { return false }
            return self.navigate(fromItemID: view.segmentID, direction: direction)
        }
        view.onPasteFromPasteboard = { [weak self] pasteboard in
            self?.handlePaste(from: pasteboard) ?? false
        }
        view.onHandleImageDrop = { [weak self] draggingInfo in
            self?.handleImageDrop(from: draggingInfo) ?? false
        }
        view.onHandleMarkdownFileDrop = { [weak self] draggingInfo in
            self?.handleMarkdownFileDrop(from: draggingInfo) ?? false
        }
        view.selectionCoordinator = self
        return view
    }

    private func makeHeavyBlockView(for block: Block) -> NSView? {
        switch block.kind {
        case .thematicBreak:
            let hrView = ThematicBreakView(block: block)
            hrView.onDeleteBlock = { [weak self] blockID in
                self?.deleteHeavyBlock(blockID)
            }
            hrView.onExitBelow = { [weak self] blockID in
                self?.exitHeavyBlockBelow(blockID)
            }
            hrView.onNavigateOut = { [weak self] blockID, direction in
                self?.navigate(fromItemID: blockID.rawValue, direction: direction) ?? false
            }
            hrView.onFocusGained = { [weak self] blockID in
                guard let self, !self.isRestoringResponder else { return }
                self.session.setSelection(.collapsed(at: DocumentPosition(blockID: blockID, utf16Offset: 0)))
                self.syncSelectionHighlights()
                self.syncActiveOutlineHeadingFromSelection()
            }
            hrView.selectionCoordinator = self
            hrView.applyAppearance(palette: themePalette, preferences: editorPreferences)
            return hrView

        case .codeBlock:
            if block.isMermaidCodeBlock {
                return makeMermaidBlockView(for: block)
            }
            let codeView = CodeBlockView(block: block)
            codeView.onCodeChanged = { [weak self] blockID, code in
                guard let self else { return }
                self.session.updateCodeBlock(at: blockID, code: code)
                self.notifyDocumentDidMutate()
            }
            codeView.onLanguageChanged = { [weak self] blockID, language in
                guard let self else { return }
                let savedOffset = (self.mountedViews[blockID.rawValue] as? CodeBlockView)?.codeTextView.selectedRange().location ?? 0
                self.session.setCodeBlockLanguage(language, at: blockID)
                if SyntaxLanguage.isMermaidIdentifier(language) {
                    self.unmountView(forID: blockID.rawValue)
                    self.reloadFromSession(
                        caretPosition: DocumentPosition(blockID: blockID, utf16Offset: savedOffset),
                        animated: true
                    )
                }
                self.notifyDocumentDidMutate()
            }
            codeView.onDeleteBlock = { [weak self] blockID in
                self?.deleteHeavyBlock(blockID)
            }
            codeView.onExitBelow = { [weak self] blockID in
                self?.exitHeavyBlockBelow(blockID)
            }
            codeView.onNavigateOut = { [weak self] blockID, direction in
                self?.navigate(fromItemID: blockID.rawValue, direction: direction) ?? false
            }
            codeView.onFocusGained = { [weak self] blockID in
                guard let self, !self.isRestoringResponder else { return }
                let range = (self.mountedViews[blockID.rawValue] as? CodeBlockView)?.codeTextView.selectedRange() ?? NSRange(location: 0, length: 0)
                self.syncCodeBlockSelection(blockID: blockID, range: range)
            }
            codeView.onSelectionChanged = { [weak self] blockID, range in
                guard let self, !self.isRestoringResponder else { return }
                self.syncCodeBlockSelection(blockID: blockID, range: range)
            }
            codeView.onComposingChanged = { [weak self] composing in
                self?.session.setComposing(composing)
            }
            codeView.onHeightChanged = { [weak self] animated in
                self?.layoutCanvasItems(animated: animated, newlyInserted: [])
            }
            codeView.codeTextView.onDirectionalSelectionSync = { [weak self] anchor, focus in
                guard let self, !self.isRestoringResponder else { return }
                self.session.setSelection(
                    DocumentSelection(
                        anchor: DocumentPosition(blockID: block.id, utf16Offset: anchor),
                        focus: DocumentPosition(blockID: block.id, utf16Offset: focus)
                    )
                )
            }
            codeView.codeTextView.selectionCoordinator = self
            codeView.applyAppearance(palette: themePalette, preferences: editorPreferences)
            return codeView

        case .table:
            let tableView = TableBlockView(block: block)
            tableView.reduceMotionProvider = { [weak self] in
                self?.shouldReduceMotion() ?? false
            }
            tableView.onReplaceCellText = { [weak self] blockID, coord, range, replacement in
                guard let self else { return (TableCell(), range.lowerBound) }
                let caret = self.session.replaceTextInTableCell(
                    blockID: blockID,
                    coordinate: coord,
                    utf16Range: range,
                    with: replacement
                )
                let updatedCell = self.tableData(for: blockID)?.cell(at: coord) ?? TableCell()
                self.notifyDocumentDidMutate()
                return (updatedCell, caret)
            }
            tableView.onDeleteCellBackward = { [weak self] blockID, coord, offset in
                guard let self else { return (TableCell(), offset) }
                let caret = self.session.deleteBackwardInTableCell(
                    blockID: blockID,
                    coordinate: coord,
                    utf16Offset: offset
                )
                let updatedCell = self.tableData(for: blockID)?.cell(at: coord) ?? TableCell()
                self.notifyDocumentDidMutate()
                return (updatedCell, caret)
            }
            tableView.onComposingChanged = { [weak self] composing in
                self?.session.setComposing(composing)
            }
            tableView.onCellSelectionChanged = { [weak self] blockID, coord, range in
                guard let self, !self.isRestoringResponder else { return }
                self.session.setTableCellSelection(
                    TableCellSelection(
                        blockID: blockID,
                        coordinate: coord,
                        utf16Range: range.location..<(range.location + range.length)
                    )
                )
                self.syncSelectionHighlights()
                self.syncActiveOutlineHeadingFromSelection()
            }
            tableView.onTypingStyleQuery = { [weak self] blockID, coord, offset, isReplacing in
                self?.session.currentTableCellTypingStyle(
                    blockID: blockID,
                    coordinate: coord,
                    utf16Offset: offset,
                    isReplacingRange: isReplacing
                ) ?? .plain
            }
            tableView.onTab = { [weak self] blockID, coord in
                guard let self else { return (.exitedBelow(nil), nil) }
                let result = self.session.moveToNextTableCell(in: blockID, from: coord)
                if case .movedToCell(_, let didAppendRow) = result, didAppendRow {
                    self.onUserEdit?()
                    return (result, self.tableData(for: blockID))
                }
                return (result, nil)
            }
            tableView.onBacktab = { [weak self] blockID, coord in
                guard let self else { return .exitedAbove(nil) }
                return self.session.moveToPreviousTableCell(in: blockID, from: coord)
            }
            tableView.onMoveVertical = { [weak self] blockID, coord, delta in
                guard let self else { return delta < 0 ? .exitedAbove(nil) : .exitedBelow(nil) }
                return self.session.moveTableCellVertically(in: blockID, from: coord, deltaRow: delta)
            }
            tableView.onExitBelow = { [weak self] blockID in
                self?.exitTableBelow(blockID)
            }
            tableView.onNavigateOut = { [weak self] blockID, direction in
                self?.navigate(fromItemID: blockID.rawValue, direction: direction) ?? false
            }
            tableView.onInsertRowAfter = { [weak self] blockID, row in
                self?.performTableMutation(blockID: blockID) { $0.insertTableRow(in: blockID, afterRow: row) }
            }
            tableView.onDeleteRowAt = { [weak self] blockID, row in
                self?.performTableMutation(blockID: blockID) { $0.deleteTableRow(in: blockID, atRow: row) }
            }
            tableView.onInsertColumnAfter = { [weak self] blockID, col in
                self?.performTableMutation(blockID: blockID) { $0.insertTableColumn(in: blockID, afterColumn: col) }
            }
            tableView.onDeleteColumnAt = { [weak self] blockID, col in
                self?.performTableMutation(blockID: blockID) { $0.deleteTableColumn(in: blockID, atColumn: col) }
            }
            tableView.onSetColumnAlignment = { [weak self] blockID, col, alignment in
                guard let self,
                      self.session.setTableColumnAlignment(alignment, in: blockID, column: col),
                      let data = self.tableData(for: blockID) else {
                    return nil
                }
                self.onUserEdit?()
                return data
            }
            tableView.onDeleteBlock = { [weak self] blockID in
                self?.deleteHeavyBlock(blockID)
            }
            tableView.onResolveCellLink = { [weak self] blockID, coord, offset in
                self?.session.tableCellLink(
                    blockID: blockID,
                    coordinate: coord,
                    utf16Offset: offset,
                    includeTrailingEdge: false
                )
            }
            tableView.onOpenCellLinkPopover = { [weak self] cellView, blockID, coord, link, anchorRect in
                self?.presentLinkPopoverForTableCell(
                    cellView: cellView,
                    blockID: blockID,
                    coordinate: coord,
                    existingLink: link,
                    targetRange: link.utf16Range,
                    anchorRect: anchorRect
                )
            }
            tableView.onRequestCellLinkPopover = { [weak self] cellView, blockID, coord in
                self?.presentLinkPopoverForTableCellSelection(cellView: cellView, blockID: blockID, coordinate: coord)
            }
            tableView.onHeightChanged = { [weak self] animated in
                self?.layoutCanvasItems(animated: animated, newlyInserted: [])
            }
            tableView.selectionCoordinator = self
            tableView.applyAppearance(palette: themePalette, preferences: editorPreferences)
            return tableView

        case .image:
            let imageView = ImageBlockView(
                block: block,
                pipeline: imagePipeline,
                assetStore: session.assetStore,
                documentURLProvider: { [weak self] in self?.session.documentURL }
            )
            imageView.backingScaleProvider = { [weak self] in
                if let override = self?.imageBackingScaleOverride {
                    return override
                }
                return self?.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            }
            imageView.reduceMotionProvider = { [weak self] in
                self?.shouldReduceMotion() ?? false
            }
            imageView.onUpdateImage = { [weak self] blockID, imageData in
                self?.updateImageBlock(blockID: blockID, imageData: imageData)
            }
            imageView.onDeleteBlock = { [weak self] blockID in
                self?.deleteHeavyBlock(blockID)
            }
            imageView.onExitBelow = { [weak self] blockID in
                self?.exitHeavyBlockBelow(blockID)
            }
            imageView.onNavigateOut = { [weak self] blockID, direction in
                self?.navigate(fromItemID: blockID.rawValue, direction: direction) ?? false
            }
            imageView.onFocusGained = { [weak self] blockID in
                guard let self, !self.isRestoringResponder else { return }
                self.session.setSelection(.collapsed(at: DocumentPosition(blockID: blockID, utf16Offset: 0)))
                self.syncSelectionHighlights()
                self.syncActiveOutlineHeadingFromSelection()
            }
            imageView.onHeightChanged = { [weak self] animated in
                self?.layoutCanvasItems(animated: animated, newlyInserted: [])
            }
            imageView.onRequestEditPopover = { [weak self] imageBlockView, anchorRect in
                self?.presentImagePopover(for: imageBlockView, anchorRect: anchorRect)
            }
            imageView.selectionCoordinator = self
            imageView.applyAppearance(palette: themePalette, preferences: editorPreferences)
            return imageView

        case .htmlBlock:
            let htmlView = HTMLBlockView(
                block: block,
                pipeline: imagePipeline,
                assetStore: session.assetStore,
                documentURLProvider: { [weak self] in self?.session.documentURL }
            )
            htmlView.backingScaleProvider = { [weak self] in
                if let override = self?.imageBackingScaleOverride {
                    return override
                }
                return self?.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            }
            htmlView.onHTMLChanged = { [weak self] blockID, html in
                guard let self else { return }
                self.session.updateHTMLBlock(at: blockID, html: html)
                self.notifyDocumentDidMutate()
            }
            htmlView.onDeleteBlock = { [weak self] blockID in
                self?.deleteHeavyBlock(blockID)
            }
            htmlView.onExitBelow = { [weak self] blockID in
                self?.exitHeavyBlockBelow(blockID)
            }
            htmlView.onNavigateOut = { [weak self] blockID, direction in
                self?.navigate(fromItemID: blockID.rawValue, direction: direction) ?? false
            }
            htmlView.onFocusGained = { [weak self] blockID in
                guard let self, !self.isRestoringResponder else { return }
                let range = (self.mountedViews[blockID.rawValue] as? HTMLBlockView)?.htmlTextView.selectedRange() ?? NSRange(location: 0, length: 0)
                self.syncCodeBlockSelection(blockID: blockID, range: range)
            }
            htmlView.onSelectionChanged = { [weak self] blockID, range in
                guard let self, !self.isRestoringResponder else { return }
                self.syncCodeBlockSelection(blockID: blockID, range: range)
            }
            htmlView.onComposingChanged = { [weak self] composing in
                self?.session.setComposing(composing)
            }
            htmlView.onHeightChanged = { [weak self] animated in
                self?.layoutCanvasItems(animated: animated, newlyInserted: [])
            }
            htmlView.onOpenURL = { [weak self] url in
                _ = self?.urlOpener(url)
            }
            htmlView.htmlTextView.onDirectionalSelectionSync = { [weak self] anchor, focus in
                guard let self, !self.isRestoringResponder else { return }
                self.session.setSelection(
                    DocumentSelection(
                        anchor: DocumentPosition(blockID: block.id, utf16Offset: anchor),
                        focus: DocumentPosition(blockID: block.id, utf16Offset: focus)
                    )
                )
            }
            htmlView.selectionCoordinator = self
            htmlView.applyAppearance(palette: themePalette, preferences: editorPreferences)
            return htmlView

        case .paragraph, .heading, .blockquote, .listItem, .htmlComment, .rawMarkdown:
            return nil
        }
    }

    private func mountedHeavyViewMatchesBlockKind(_ view: NSView, block: Block) -> Bool {
        switch block.kind {
        case .codeBlock:
            return block.isMermaidCodeBlock ? (view is MermaidBlockView) : (view is CodeBlockView)
        case .thematicBreak:
            return view is ThematicBreakView
        case .table:
            return view is TableBlockView
        case .image:
            return view is ImageBlockView
        case .htmlBlock:
            return view is HTMLBlockView
        default:
            return true
        }
    }

    private func makeMermaidBlockView(for block: Block) -> MermaidBlockView {
        let mermaidView = MermaidBlockView(block: block, renderer: mermaidRenderer)
        mermaidView.backingScaleProvider = { [weak self] in
            if let override = self?.imageBackingScaleOverride {
                return override
            }
            return self?.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        }
        mermaidView.onCodeChanged = { [weak self] blockID, code in
            guard let self else { return }
            self.session.updateCodeBlock(at: blockID, code: code)
            self.notifyDocumentDidMutate()
        }
        mermaidView.onLanguageChanged = { [weak self] blockID, language in
            guard let self else { return }
            let savedOffset = (self.mountedViews[blockID.rawValue] as? MermaidBlockView)?.codeTextView.selectedRange().location ?? 0
            self.session.setCodeBlockLanguage(language, at: blockID)
            if !SyntaxLanguage.isMermaidIdentifier(language) {
                self.unmountView(forID: blockID.rawValue)
                self.reloadFromSession(
                    caretPosition: DocumentPosition(blockID: blockID, utf16Offset: savedOffset),
                    animated: true
                )
            }
            self.notifyDocumentDidMutate()
        }
        mermaidView.onDeleteBlock = { [weak self] blockID in
            self?.deleteHeavyBlock(blockID)
        }
        mermaidView.onExitBelow = { [weak self] blockID in
            self?.exitHeavyBlockBelow(blockID)
        }
        mermaidView.onNavigateOut = { [weak self] blockID, direction in
            self?.navigate(fromItemID: blockID.rawValue, direction: direction) ?? false
        }
        mermaidView.onFocusGained = { [weak self] blockID in
            guard let self, !self.isRestoringResponder else { return }
            if let mv = self.mountedViews[blockID.rawValue] as? MermaidBlockView, mv.isEditingSource {
                self.syncCodeBlockSelection(blockID: blockID, range: mv.codeTextView.selectedRange())
            } else {
                self.session.setSelection(.collapsed(at: DocumentPosition(blockID: blockID, utf16Offset: 0)))
                self.syncSelectionHighlights()
                self.syncActiveOutlineHeadingFromSelection()
            }
        }
        mermaidView.onSelectionChanged = { [weak self] blockID, range in
            guard let self, !self.isRestoringResponder else { return }
            self.syncCodeBlockSelection(blockID: blockID, range: range)
        }
        mermaidView.onComposingChanged = { [weak self] composing in
            self?.session.setComposing(composing)
        }
        mermaidView.onHeightChanged = { [weak self] animated in
            self?.layoutCanvasItems(animated: animated, newlyInserted: [])
        }
        mermaidView.codeTextView.onDirectionalSelectionSync = { [weak self] anchor, focus in
            guard let self, !self.isRestoringResponder else { return }
            self.session.setSelection(
                DocumentSelection(
                    anchor: DocumentPosition(blockID: block.id, utf16Offset: anchor),
                    focus: DocumentPosition(blockID: block.id, utf16Offset: focus)
                )
            )
        }
        mermaidView.selectionCoordinator = self
        mermaidView.applyAppearance(palette: themePalette, preferences: editorPreferences)
        return mermaidView
    }

    private func syncCodeBlockSelection(blockID: BlockID, range: NSRange) {
        let anchor = DocumentPosition(blockID: blockID, utf16Offset: range.location)
        let focus = DocumentPosition(blockID: blockID, utf16Offset: range.location + range.length)
        session.setSelection(DocumentSelection(anchor: anchor, focus: focus))
        syncSelectionHighlights()
        syncActiveOutlineHeadingFromSelection()
    }

    // MARK: - Live Outline Navigation & Scroll Tracking

    static func scrollClipView(
        of scrollView: NSScrollView,
        toY targetY: CGFloat,
        animated: Bool,
        duration: TimeInterval = transitionDuration,
        onComplete: (@MainActor () -> Void)? = nil
    ) {
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = duration
                ctx.allowsImplicitAnimation = true
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                scrollView.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: targetY))
            }, completionHandler: {
                Task { @MainActor in
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                    onComplete?()
                }
            })
        } else {
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            onComplete?()
        }
    }

    func headingVerticalOffset(for blockID: BlockID) -> CGFloat? {
        for item in canvasItems {
            guard case .flowSegment(let segment) = item,
                  let blockIndex = segment.blocks.firstIndex(where: { $0.id == blockID }) else {
                continue
            }
            if let flowView = mountedViews[segment.id] as? FlowTextView {
                let localRect = flowView.boundingRect(
                    for: .collapsed(at: DocumentPosition(blockID: blockID, utf16Offset: 0))
                )
                let docRect = flowView.convert(localRect, to: documentContainer)
                return docRect.minY
            }
            if let frame = itemFrames[segment.id] {
                let fraction = CGFloat(blockIndex) / CGFloat(max(1, segment.blocks.count))
                return frame.minY + frame.height * fraction
            }
        }
        return nil
    }

    func activeOutlineHeadingIDForCurrentScroll() -> BlockID? {
        guard !cachedOutline.isEmpty else { return nil }
        if cachedHeadingOffsets.isEmpty {
            rebuildCachedHeadingOffsets()
        }
        guard !cachedHeadingOffsets.isEmpty else {
            return session.activeOutlineHeadingID()
        }
        let currentY = scrollView.contentView.bounds.minY
        let maxY = max(0, documentContainer.frame.height - scrollView.contentSize.height)
        let isAtBottom = maxY > 1 && currentY >= maxY - 2
        return DocumentOutline.activeHeadingID(
            forScrollY: Double(currentY),
            headingOffsets: cachedHeadingOffsets,
            activationMargin: 48,
            isAtBottom: isAtBottom
        )
    }

    /// Smoothly scrolls the canvas to the target heading Block and places the caret at its start.
    @discardableResult
    func scrollToOutlineItem(
        blockID: BlockID,
        outlineIndex: Int? = nil,
        animated: Bool = true
    ) -> Bool {
        dismissLinkPopover()
        dismissImagePopover(restoreFocus: false)

        let useAnimation = animated && !shouldReduceMotion()
        lastOutlineScrollUsedAnimation = useAnimation
        lastOutlineScrollDuration = useAnimation ? Self.transitionDuration : 0

        if session.mode == .source {
            let resolvedIndex = outlineIndex
                ?? session.outline.items.firstIndex(where: { $0.id == blockID })
                ?? cachedOutline.items.firstIndex(where: { $0.id == blockID })
            guard let resolvedIndex,
                  let utf16Offset = session.sourceHeadingUTF16Offset(atOutlineIndex: resolvedIndex) else {
                return false
            }
            if !sourceEditorView.textView.hasMarkedText() && sourceEditorView.textView.string != session.sourceText {
                sourceEditorView.loadSourceText(session.sourceText, preservingScrollAndSelection: true)
            }
            window?.layoutIfNeeded()
            layoutSubtreeIfNeeded()
            pinnedActiveOutlineHeadingID = blockID
            updateActiveOutlineHeading(blockID)
            sourceEditorView.scrollToUTF16Offset(
                utf16Offset,
                animated: useAnimation,
                duration: Self.transitionDuration
            )
            return true
        }

        guard session.navigateToOutlineItem(blockID: blockID) != nil else {
            return false
        }

        window?.layoutIfNeeded()
        layoutSubtreeIfNeeded()
        _ = ensureMountedView(forBlockID: blockID)
        layoutCanvasItems(animated: false, newlyInserted: [])
        let headingY = headingVerticalOffset(for: blockID) ?? 0
        let maxY = max(0, documentContainer.frame.height - scrollView.contentSize.height)
        let targetY = max(0, min(headingY - 36, maxY))

        let startingOrigin = scrollView.contentView.bounds.origin
        pinnedActiveOutlineHeadingID = blockID
        lastProgrammaticScrollTargetY = targetY
        updateActiveOutlineHeading(blockID)

        isProgrammaticOutlineScrolling = true
        isTypewriterCenteredLocked = false
        applySessionSelectionToRenderedViews(makeFirstResponder: true)
        if scrollView.contentView.bounds.origin != startingOrigin {
            scrollView.contentView.scroll(to: startingOrigin)
        }

        programmaticScrollToken &+= 1
        let token = programmaticScrollToken

        Self.scrollClipView(
            of: scrollView,
            toY: targetY,
            animated: useAnimation,
            duration: Self.transitionDuration
        ) { [weak self] in
            guard let self, self.programmaticScrollToken == token else { return }
            self.isProgrammaticOutlineScrolling = false
            self.lastObservedScrollY = self.scrollView.contentView.bounds.minY
        }
        lastObservedScrollY = targetY
        return true
    }

    internal func notifyOutlineDidChange() {
        let outline = session.outline
        cachedOutline = outline
        if session.mode == .rendered {
            rebuildCachedHeadingOffsets()
        } else {
            cachedHeadingOffsets = []
        }

        let activeID: BlockID?
        if let pinned = pinnedActiveOutlineHeadingID,
           outline.items.contains(where: { $0.id == pinned }) {
            activeID = pinned
        } else if session.mode == .rendered {
            pinnedActiveOutlineHeadingID = nil
            activeID = session.activeOutlineHeadingID() ?? activeOutlineHeadingIDForCurrentScroll()
        } else {
            pinnedActiveOutlineHeadingID = nil
            let caretOffset = sourceEditorView.currentSelectedRange.location
            activeID = session.activeSourceOutlineHeadingID(
                atUTF16Offset: caretOffset,
                isAtBottom: sourceEditorView.isScrolledToBottom
            )
        }
        currentActiveOutlineHeadingID = activeID
        onOutlineChanged?(outline, activeID)
    }

    private func rebuildCachedHeadingOffsets() {
        guard !cachedOutline.isEmpty else {
            cachedHeadingOffsets = []
            return
        }
        let headingIDs = Set(cachedOutline.items.map(\.id))
        var offsetByID: [BlockID: Double] = [:]
        offsetByID.reserveCapacity(cachedOutline.items.count)

        for item in canvasItems {
            guard case .flowSegment(let segment) = item else { continue }
            var segmentHeadingIDs: Set<BlockID> = []
            for block in segment.blocks where headingIDs.contains(block.id) {
                segmentHeadingIDs.insert(block.id)
            }
            guard !segmentHeadingIDs.isEmpty else { continue }
            if let flowView = mountedViews[segment.id] as? FlowTextView {
                let baseY = flowView.frame.minY
                for (blockID, localY) in flowView.blockTopOffsets(for: segmentHeadingIDs) {
                    offsetByID[blockID] = Double(baseY + localY)
                }
            } else if let frame = itemFrames[segment.id] {
                let count = max(1, segment.blocks.count)
                for (idx, block) in segment.blocks.enumerated() where segmentHeadingIDs.contains(block.id) {
                    let fraction = CGFloat(idx) / CGFloat(count)
                    offsetByID[block.id] = Double(frame.minY + frame.height * fraction)
                }
            }
        }

        var offsets: [(BlockID, Double)] = []
        offsets.reserveCapacity(cachedOutline.items.count)
        for item in cachedOutline.items {
            if let y = offsetByID[item.id] {
                offsets.append((item.id, y))
            }
        }
        cachedHeadingOffsets = offsets
    }

    private func syncActiveOutlineHeadingFromSelection() {
        guard session.mode == .rendered else { return }
        pinnedActiveOutlineHeadingID = nil
        lastProgrammaticScrollTargetY = nil
        let active = session.activeOutlineHeadingID() ?? activeOutlineHeadingIDForCurrentScroll()
        updateActiveOutlineHeading(active)
    }

    private func handleCanvasScrollDidChange() {
        guard session.mode == .rendered else { return }
        let currentY = scrollView.contentView.bounds.minY
        let scrollChanged = abs(currentY - lastObservedScrollY) > 0.5
        if scrollChanged && !isProgrammaticCanvasScrolling && !isProgrammaticOutlineScrolling && !isAdjustingScrollForLayout {
            handleUserManualScroll()
        }
        lastObservedScrollY = currentY

        updateViewportVirtualization()
        updateImageViewportVisibility()
        guard !isProgrammaticOutlineScrolling else { return }
        if let pinned = pinnedActiveOutlineHeadingID, let targetY = lastProgrammaticScrollTargetY {
            if abs(currentY - targetY) <= 2.0 {
                updateActiveOutlineHeading(pinned)
                return
            }
            pinnedActiveOutlineHeadingID = nil
            lastProgrammaticScrollTargetY = nil
        }
        updateActiveOutlineHeading(activeOutlineHeadingIDForCurrentScroll())
    }

    private func updateImageViewportVisibility() {
        let visibleRect = scrollView.contentView.bounds
        guard visibleRect.height > 1 else {
            for view in mountedViews.values {
                (view as? ImageBlockView)?.setNearViewport(true)
            }
            return
        }
        let preloadMargin = min(600, max(320, visibleRect.height))
        let activeRect = visibleRect.insetBy(dx: 0, dy: -preloadMargin)

        for view in mountedViews.values {
            guard let imageView = view as? ImageBlockView else { continue }
            imageView.setNearViewport(imageView.frame.intersects(activeRect))
        }
    }

    private func handleSourceViewportOrSelectionChange(utf16Offset: Int, isAtBottom: Bool) {
        guard session.mode == .source else { return }
        pinnedActiveOutlineHeadingID = nil
        lastProgrammaticScrollTargetY = nil
        let active = session.activeSourceOutlineHeadingID(
            atUTF16Offset: utf16Offset,
            isAtBottom: isAtBottom
        )
        updateActiveOutlineHeading(active)
    }

    private func updateActiveOutlineHeading(_ headingID: BlockID?) {
        guard currentActiveOutlineHeadingID != headingID else { return }
        currentActiveOutlineHeadingID = headingID
        onActiveOutlineHeadingChanged?(headingID)
    }

    // MARK: - Heavy Block Actions & Cross-Segment Focus Navigation

    private func deleteHeavyBlock(_ blockID: BlockID) {
        if imagePopoverSession?.model.blockID == blockID {
            dismissImagePopover(restoreFocus: false)
        }
        let caret = session.deleteHeavyBlock(at: blockID)
        reloadFromSession(caretPosition: caret, animated: true)
        revealCollapsedCaretForKeyboardAction(animated: true)
        notifyDocumentDidMutate()
    }

    private func updateImageBlock(blockID: BlockID, imageData: ImageData) {
        let previousImage: ImageData?
        if let existing = session.blocks.first(where: { $0.id == blockID }),
           case .image(let existingData) = existing.kind {
            previousImage = existingData
        } else {
            previousImage = nil
        }

        guard session.updateImage(
            at: blockID,
            altText: imageData.altText,
            source: imageData.source,
            title: imageData.title,
            scale: imageData.scale
        ), let updatedBlock = session.blocks.first(where: { $0.id == blockID }) else {
            return
        }

        if let imageView = mountedViews[blockID.rawValue] as? ImageBlockView {
            imageView.update(with: updatedBlock)
        }

        if let previousImage, case .image(let updatedImage) = updatedBlock.kind {
            let markdownChanged = previousImage.altText != updatedImage.altText
                || previousImage.source != updatedImage.source
                || previousImage.title != updatedImage.title
            if markdownChanged {
                onUserEdit?()
            }
        }
    }

    // MARK: - Clipboard Copy/Cut/Paste & Image Drag-and-Drop

    @objc func copy(_ sender: Any?) {
        if session.mode == .source {
            sourceEditorView.textView.copy(sender)
            return
        }
        _ = copySelectionToPasteboard(clipboardPasteboard)
    }

    @objc func cut(_ sender: Any?) {
        if session.mode == .source {
            sourceEditorView.textView.cut(sender)
            return
        }
        _ = cutSelectionToPasteboard(clipboardPasteboard)
    }

    @objc func paste(_ sender: Any?) {
        if session.mode == .source {
            sourceEditorView.textView.paste(sender)
            return
        }
        _ = pasteFromPasteboard(clipboardPasteboard, asPlainText: false)
    }

    @objc func pasteAsPlainText(_ sender: Any?) {
        if session.mode == .source {
            sourceEditorView.textView.pasteAsPlainText(sender)
            return
        }
        _ = pasteFromPasteboard(clipboardPasteboard, asPlainText: true)
    }

    @discardableResult
    func handlePaste(
        from pasteboard: NSPasteboard,
        after blockID: BlockID? = nil,
        asPlainText: Bool = false
    ) -> Bool {
        guard session.mode == .rendered, !session.isComposing && !isAnyTextViewComposing() else {
            return false
        }

        if !asPlainText && (blockID != nil || !isSelectionInsideCodeOrTableCell()) {
            // 1. Finder-copied image file URLs always take priority.
            let imageURLs = ImagePasteboard.extractImageFileURLs(from: pasteboard)
            if !imageURLs.isEmpty {
                return !handleDroppedImageURLs(imageURLs, after: blockID).isEmpty
            }

            // 2. Raw screenshot/image data (`.png`/`.tiff`) is used when no HTML/text representation is present
            //    so apps that attach a `.tiff` preview alongside rich HTML tables/text (e.g. Numbers/Excel)
            //    paste sanitized HTML instead of a flattened image.
            let hasHTML = readHTMLString(from: pasteboard) != nil
            let hasPlainText = pasteboard.string(forType: .string)?.isEmpty == false
            if !hasHTML && !hasPlainText,
               handleImageDataPaste(from: pasteboard, after: blockID) {
                return true
            }
        }

        return pasteTextOrHTML(from: pasteboard, asPlainText: asPlainText)
    }

    private func isSelectionInsideCodeOrTableCell() -> Bool {
        if session.activeTableCellSelection != nil {
            return true
        }
        if let sel = session.selection,
           sel.anchor.blockID == sel.focus.blockID,
           let block = session.blocks.first(where: { $0.id == sel.focus.blockID }) {
            switch block.kind {
            case .codeBlock, .htmlBlock:
                return true
            default:
                break
            }
        }
        return false
    }

    @discardableResult
    internal func handleImagePaste(from pasteboard: NSPasteboard, after blockID: BlockID? = nil) -> Bool {
        guard session.mode == .rendered, !session.isComposing && !isAnyTextViewComposing() else {
            return false
        }

        let imageURLs = ImagePasteboard.extractImageFileURLs(from: pasteboard)
        if !imageURLs.isEmpty {
            return !handleDroppedImageURLs(imageURLs, after: blockID).isEmpty
        }

        return handleImageDataPaste(from: pasteboard, after: blockID)
    }

    private func handleImageDataPaste(from pasteboard: NSPasteboard, after blockID: BlockID?) -> Bool {
        if let payload = ImagePasteboard.extractImageData(from: pasteboard) {
            do {
                let insertedID = try session.insertPastedImage(
                    data: payload.data,
                    suggestedFilename: payload.suggestedFilename,
                    altText: "",
                    after: blockID
                )
                reloadFromSession(
                    caretPosition: DocumentPosition(blockID: insertedID, utf16Offset: 0),
                    animated: true
                )
                onUserEdit?()
                return true
            } catch {
                NSSound.beep()
                return false
            }
        }
        return false
    }

    @discardableResult
    func handleDroppedImageURLs(_ urls: [URL], after blockID: BlockID? = nil) -> [BlockID] {
        guard session.mode == .rendered, !session.isComposing else { return [] }
        let imageURLs = urls.filter { ImagePasteboard.isImageFileURL($0) }
        guard !imageURLs.isEmpty else { return [] }

        var insertedIDs: [BlockID] = []
        var anchorBlockID = blockID
        for url in imageURLs {
            do {
                let createdID = try session.insertDroppedImage(
                    fileURL: url,
                    altText: "",
                    after: anchorBlockID
                )
                insertedIDs.append(createdID)
                anchorBlockID = createdID
            } catch {
                NSSound.beep()
            }
        }

        if let lastID = insertedIDs.last {
            reloadFromSession(
                caretPosition: DocumentPosition(blockID: lastID, utf16Offset: 0),
                animated: true
            )
            onUserEdit?()
        }
        return insertedIDs
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if MarkdownFileDrop.containsMarkdownFile(sender.draggingPasteboard) {
            return .copy
        }
        return ImagePasteboard.containsImage(sender.draggingPasteboard) ? .copy : []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if MarkdownFileDrop.containsMarkdownFile(sender.draggingPasteboard) {
            return .copy
        }
        return ImagePasteboard.containsImage(sender.draggingPasteboard) ? .copy : []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if MarkdownFileDrop.containsMarkdownFile(sender.draggingPasteboard) {
            return handleMarkdownFileDrop(from: sender)
        }
        return handleImageDrop(from: sender)
    }

    @discardableResult
    func handleMarkdownFileDrop(from draggingInfo: any NSDraggingInfo) -> Bool {
        let urls = MarkdownFileDrop.extractMarkdownFileURLs(from: draggingInfo.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        openDroppedMarkdownURLs(urls)
        return true
    }

    private func openDroppedMarkdownURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if let onOpenDroppedMarkdownURLs {
            onOpenDroppedMarkdownURLs(urls)
            return
        }
        for url in urls {
            NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, _ in }
        }
    }

    @discardableResult
    func handleImageDrop(from draggingInfo: any NSDraggingInfo) -> Bool {
        handleImagePaste(from: draggingInfo.draggingPasteboard)
    }

    private func tableData(for blockID: BlockID) -> TableData? {
        guard let block = session.blocks.first(where: { $0.id == blockID }),
              case .table(let data) = block.kind else {
            return nil
        }
        return data
    }

    private func performTableMutation(
        blockID: BlockID,
        _ mutation: (EditorSession) -> TableCellCoordinate?
    ) -> (TableData, TableCellCoordinate)? {
        guard let coord = mutation(session),
              let data = tableData(for: blockID) else {
            return nil
        }
        notifyDocumentDidMutate()
        return (data, coord)
    }

    internal func exitHeavyBlockBelow(_ blockID: BlockID) {
        let caret = session.exitHeavyBlockBelow(at: blockID)
        reloadFromSession(caretPosition: caret, animated: true)
        revealCollapsedCaretForKeyboardAction(animated: true)
        notifyDocumentDidMutate()
    }

    private func exitTableBelow(_ blockID: BlockID) {
        let oldCount = session.blocks.count
        let caret = session.exitTableBelow(at: blockID)
        let insertedParagraph = session.blocks.count != oldCount
        if insertedParagraph {
            reloadFromSession(caretPosition: caret, animated: true)
            revealCollapsedCaretForKeyboardAction(animated: true)
            notifyDocumentDidMutate()
        } else {
            focusPositionIfNeeded(caret, forceResponderTransfer: true)
            revealCollapsedCaretForKeyboardAction(animated: true)
        }
    }

    @discardableResult
    func navigate(fromItemID: UUID, direction: CanvasNavigationDirection) -> Bool {
        guard let currentIndex = canvasItems.firstIndex(where: { $0.id == fromItemID }) else {
            return false
        }
        let targetIndex = direction == .up ? currentIndex - 1 : currentIndex + 1
        guard targetIndex >= 0 && targetIndex < canvasItems.count else {
            return false
        }
        focusCanvasItem(at: targetIndex, fromAbove: direction == .down)
        revealCollapsedCaretForKeyboardAction(animated: true)
        return true
    }

    func focusCanvasItem(at index: Int, fromAbove: Bool) {
        guard index >= 0 && index < canvasItems.count else { return }
        let item = canvasItems[index]
        guard let view = ensureMountedView(for: item) else { return }

        switch item {
        case .flowSegment(let segment):
            if let flowView = view as? FlowTextView {
                if fromAbove {
                    flowView.focusAtStart()
                    if let firstBlock = segment.blocks.first {
                        session.setSelection(.collapsed(at: DocumentPosition(blockID: firstBlock.id, utf16Offset: 0)))
                    }
                } else {
                    flowView.focusAtEnd()
                    if let lastBlock = segment.blocks.last {
                        let endOffset = (lastBlock.plainText as NSString).length
                        session.setSelection(.collapsed(at: DocumentPosition(blockID: lastBlock.id, utf16Offset: endOffset)))
                    }
                }
                syncSelectionHighlights()
                syncActiveOutlineHeadingFromSelection()
            }
        case .heavyBlock(let block):
            if let tableView = view as? TableBlockView {
                if fromAbove {
                    tableView.focusFromAbove()
                } else {
                    tableView.focusFromBelow()
                }
                let coord = tableView.activeCell
                let len = (tableView.cellView(at: coord)?.string as NSString?)?.length ?? 0
                let offset = fromAbove ? 0 : len
                session.setTableCellSelection(
                    TableCellSelection(blockID: block.id, coordinate: coord, utf16Range: offset..<offset)
                )
            } else if let heavyView = view as? HeavyBlockViewProtocol {
                if fromAbove {
                    heavyView.focusFromAbove()
                    session.setSelection(.collapsed(at: DocumentPosition(blockID: block.id, utf16Offset: 0)))
                } else {
                    heavyView.focusFromBelow()
                    let endOffset = (block.plainText as NSString).length
                    session.setSelection(.collapsed(at: DocumentPosition(blockID: block.id, utf16Offset: endOffset)))
                }
                if !(heavyView is CodeBlockView) && !(heavyView is HTMLBlockView) && !(heavyView is MermaidBlockView) {
                    ensureDocumentRectVisible(view.frame)
                }
            }
            syncSelectionHighlights()
            syncActiveOutlineHeadingFromSelection()
        }
    }

    private func focusPositionIfNeeded(_ position: DocumentPosition, forceResponderTransfer: Bool) {
        for item in canvasItems {
            switch item {
            case .flowSegment(let segment):
                if segment.blocks.contains(where: { $0.id == position.blockID }),
                   let flowView = ensureMountedView(for: item) as? FlowTextView {
                    if forceResponderTransfer || window?.firstResponder !== flowView {
                        flowView.focus(at: position)
                    }
                    return
                }
            case .heavyBlock(let block):
                if block.id == position.blockID {
                    let mounted = ensureMountedView(for: item)
                    if let tableView = mounted as? TableBlockView {
                        let targetCoord: TableCellCoordinate
                        let targetOffset: Int
                        if let cellSel = session.activeTableCellSelection, cellSel.blockID == block.id {
                            targetCoord = cellSel.coordinate
                            targetOffset = cellSel.utf16Range.lowerBound
                        } else {
                            targetCoord = TableCellCoordinate(row: 0, column: 0)
                            targetOffset = 0
                        }
                        let responderInTable = (window?.firstResponder as? NSView)?.isDescendant(of: tableView) ?? false
                        if forceResponderTransfer || !responderInTable {
                            tableView.focusCell(at: targetCoord, utf16Offset: targetOffset)
                        }
                    } else if let codeView = mounted as? CodeBlockView {
                        let shouldTransfer = forceResponderTransfer || window?.firstResponder !== codeView.codeTextView
                        codeView.restoreSelection(
                            utf16Range: position.utf16Offset..<position.utf16Offset,
                            makeFirstResponder: shouldTransfer
                        )
                    } else if let htmlView = mounted as? HTMLBlockView {
                        if window != nil && (forceResponderTransfer || window?.firstResponder !== htmlView.htmlTextView) {
                            htmlView.restoreSelection(
                                utf16Range: position.utf16Offset..<position.utf16Offset,
                                makeFirstResponder: true
                            )
                        }
                    } else if let mermaidView = mounted as? MermaidBlockView {
                        if window != nil && (forceResponderTransfer || window?.firstResponder !== mermaidView.codeTextView) {
                            mermaidView.restoreSelection(
                                utf16Range: position.utf16Offset..<position.utf16Offset,
                                makeFirstResponder: true
                            )
                        }
                    } else if let heavyView = mounted as? HeavyBlockViewProtocol {
                        if forceResponderTransfer || window?.firstResponder !== heavyView.focusableResponderView {
                            heavyView.focusFromAbove()
                        }
                    }
                    return
                }
            }
        }
    }

    // MARK: - 150ms Interruptible Core Animation Layout Pass

    internal func shouldReduceMotion() -> Bool {
        if let reduceMotionOverride {
            return reduceMotionOverride
        }
        return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func currentContentWidth() -> (viewportWidth: CGFloat, contentWidth: CGFloat) {
        let viewportWidth = max(320, scrollView.contentSize.width > 0 ? scrollView.contentSize.width : bounds.width)
        let contentWidth = min(maxReadingWidth, max(240, viewportWidth - horizontalMargin * 2))
        return (viewportWidth, contentWidth)
    }

    private func computeItemHeights(forWidth contentWidth: CGFloat) -> [(item: CanvasItem, height: CGFloat)] {
        var result: [(item: CanvasItem, height: CGFloat)] = []
        result.reserveCapacity(canvasItems.count)
        for item in canvasItems {
            result.append((item, resolvedHeight(for: item, contentWidth: contentWidth)))
        }
        return result
    }

    private func initialTopY(for items: [CanvasItem], contentWidth: CGFloat) -> CGFloat {
        let fmHeight = frontMatterPanelHeight(forWidth: contentWidth)
        let baseTop = fmHeight > 0 ? (topPadding + fmHeight + Self.frontMatterBottomGap) : topPadding
        if case .heavyBlock(let firstBlock) = items.first,
           case .codeBlock = firstBlock.kind,
           !firstBlock.isMermaidCodeBlock {
            let minimumY = fmHeight > 0 ? (topPadding + fmHeight) : 6
            return max(minimumY, baseTop - CodeBlockView.headerStripHeight)
        }
        return baseTop
    }

    private func addMountedSubview(_ view: NSView, forItemAt index: Int, in items: [CanvasItem]) {
        if index > 0 {
            for prevIdx in stride(from: index - 1, through: 0, by: -1) {
                if let prevView = mountedViews[items[prevIdx].id], prevView.superview === documentContainer {
                    documentContainer.addSubview(view, positioned: .above, relativeTo: prevView)
                    return
                }
            }
        }
        if index + 1 < items.count {
            for nextIdx in (index + 1)..<items.count {
                if let nextView = mountedViews[items[nextIdx].id], nextView.superview === documentContainer {
                    documentContainer.addSubview(view, positioned: .below, relativeTo: nextView)
                    return
                }
            }
        }
        documentContainer.addSubview(view)
    }

    private func interItemGap(between previous: CanvasItem, and next: CanvasItem) -> CGFloat {
        // CodeBlockView reserves a 24pt transparent strip above its box for its floating header pill.
        // Overlap above the box so the visible code block top border keeps the exact same margin
        // below preceding content while hitTest passes clicks through when hidden.
        if case .heavyBlock(let nextBlock) = next,
           case .codeBlock = nextBlock.kind,
           !nextBlock.isMermaidCodeBlock {
            if case .heavyBlock(let prevBlock) = previous, case .thematicBreak = prevBlock.kind {
                return 6 - CodeBlockView.headerStripHeight
            }
            return segmentGap - CodeBlockView.headerStripHeight
        }
        // ThematicBreakView is 18pt tall (8pt top + 2pt bar + 8pt bottom).
        // With FlowTextView's 2pt vertical inset, a 6pt gap puts ~16pt above and below the 2pt line
        // (or ~8pt below an H1/H2 underline), matching Typora's 16px collapsed HR margin.
        if case .heavyBlock(let prevBlock) = previous, case .thematicBreak = prevBlock.kind {
            return 6
        }
        if case .heavyBlock(let nextBlock) = next, case .thematicBreak = nextBlock.kind {
            return 6
        }
        // TableBlockView reserves a 24pt transparent strip above its grid for its floating toolbar.
        // Overlap above the grid so the visible table top border sits at a compact ~16pt margin
        // below preceding text (matching Typora) while hitTest passes clicks through when hidden.
        if case .heavyBlock(let nextBlock) = next, case .table = nextBlock.kind {
            if case .flowSegment = previous {
                return -18
            }
            return -8
        }
        // Adjacent chunked FlowSegments should keep the exact same paragraph spacing as blocks inside one FlowTextView.
        // Each FlowTextView already adds 2pt top and 2pt bottom textContainerInset (4pt total).
        if case .flowSegment(let prevSeg) = previous,
           case .flowSegment(let nextSeg) = next,
           let prevLast = prevSeg.blocks.last,
           let nextFirst = nextSeg.blocks.first {
            let desired = FlowTextView.collapsedParagraphSpacing(from: prevLast.kind, to: nextFirst.kind)
            return max(0, desired - 4)
        }
        return segmentGap
    }

    private func updateViewportVirtualization() {
        guard shouldVirtualizeOffscreenItems, !isUpdatingVirtualization else { return }
        let visibleRect = scrollView.contentView.bounds
        guard visibleRect.height > 1 else { return }

        isUpdatingVirtualization = true
        defer { isUpdatingVirtualization = false }

        let mountRect = mountWindowRect(for: visibleRect)
        let unmountRect = unmountWindowRect(for: visibleRect)
        let pinned = pinnedItemIDs(for: canvasItems, caretPosition: nil)
        let (_, contentWidth) = currentContentWidth()

        var didChangeHeights = false
        var didMountOrUnmount = false

        autoreleasepool {
            for id in Array(mountedViews.keys) {
                guard !pinned.contains(id) else { continue }
                if let frame = itemFrames[id], !frame.intersects(unmountRect) {
                    unmountView(forID: id)
                    didMountOrUnmount = true
                }
            }

            for (idx, item) in canvasItems.enumerated() {
                guard mountedViews[item.id] == nil else { continue }
                guard let frame = itemFrames[item.id] else { continue }
                guard pinned.contains(item.id) || frame.intersects(mountRect) else { continue }

                let created: NSView?
                switch item {
                case .flowSegment(let segment):
                    created = makeFlowTextView(for: segment)
                case .heavyBlock(let block):
                    created = makeHeavyBlockView(for: block)
                }
                guard let view = created else { continue }
                addMountedSubview(view, forItemAt: idx, in: canvasItems)
                mountedViews[item.id] = view
                didMountOrUnmount = true

                let exactHeight = measureMountedViewHeight(view, forWidth: contentWidth)
                cachedMeasuredHeights[item.id] = (contentWidth, exactHeight)
                view.frame = NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: exactHeight)
                view.alphaValue = targetViewAlpha(for: item)
                (view as? FlowTextView)?.refreshViewportLayout()
                syncSelectionHighlightsForMountedView(view, item: item)
                syncFindHighlightsForMountedView(view, item: item)
                syncParagraphFocusForMountedView(view, item: item)

                if abs(exactHeight - frame.height) > 0.5 {
                    didChangeHeights = true
                }
            }
        }

        if didChangeHeights {
            reconcileFramesAfterHeightUpdate(adjustingScrollAboveViewport: true)
        } else if didMountOrUnmount {
            rebuildCachedHeadingOffsets()
        }
    }

    private func reconcileFramesAfterHeightUpdate(adjustingScrollAboveViewport: Bool) {
        let (viewportWidth, contentWidth) = currentContentWidth()
        let originX = floor((viewportWidth - contentWidth) / 2)
        let visibleTop = scrollView.contentView.bounds.minY

        var aboveViewportDeltaY: CGFloat = 0
        _ = layoutFrontMatterView(originX: originX, contentWidth: contentWidth)
        var y = initialTopY(for: canvasItems, contentWidth: contentWidth)
        var newFrames: [UUID: NSRect] = [:]
        newFrames.reserveCapacity(canvasItems.count)

        for (idx, item) in canvasItems.enumerated() {
            // Only newly mounted items changed height. Reuse the other frames so
            // scrolling doesn't have to count text in every off-screen paragraph.
            let h: CGFloat
            if let cached = cachedMeasuredHeights[item.id], abs(cached.width - contentWidth) <= 0.5 {
                h = cached.height
            } else if let old = itemFrames[item.id], abs(old.width - contentWidth) <= 0.5 {
                h = old.height
            } else {
                h = resolvedHeight(for: item, contentWidth: contentWidth)
            }
            let newRect = NSRect(x: originX, y: y, width: contentWidth, height: h)
            if adjustingScrollAboveViewport, let oldRect = itemFrames[item.id], oldRect.maxY <= visibleTop + 0.5 {
                aboveViewportDeltaY += (h - oldRect.height)
            }
            newFrames[item.id] = newRect
            if let view = mountedViews[item.id], view.frame != newRect {
                view.frame = newRect
                (view as? FlowTextView)?.refreshViewportLayout()
            }
            y += h
            if idx + 1 < canvasItems.count {
                y += interItemGap(between: item, and: canvasItems[idx + 1])
            }
        }

        itemFrames = newFrames
        let contentBottom = canvasItems.isEmpty ? topPadding : y
        let minHeight = scrollView.contentSize.height > 0 ? scrollView.contentSize.height : bounds.height
        let documentHeight = max(minHeight, contentBottom + effectiveBottomPadding(viewportHeight: minHeight))
        let previousAdjusting = isAdjustingScrollForLayout
        isAdjustingScrollForLayout = true
        documentContainer.frame = NSRect(x: 0, y: 0, width: viewportWidth, height: documentHeight)
        lastObservedScrollY = scrollView.contentView.bounds.minY
        isAdjustingScrollForLayout = previousAdjusting

        if adjustingScrollAboveViewport && abs(aboveViewportDeltaY) > 0.5 {
            let maxY = max(0, documentHeight - scrollView.contentSize.height)
            let adjustedY = max(0, min(visibleTop + aboveViewportDeltaY, maxY))
            performLayoutOrProgrammaticScroll(toY: adjustedY)
        }
        rebuildCachedHeadingOffsets()
    }

    internal func layoutCanvasItems(
        animated: Bool,
        newlyInserted: [NSView],
        precomputedHeights: [(item: CanvasItem, height: CGFloat)]? = nil
    ) {
        let (viewportWidth, contentWidth) = currentContentWidth()
        let originX = floor((viewportWidth - contentWidth) / 2)
        let measured = precomputedHeights ?? computeItemHeights(forWidth: contentWidth)

        _ = layoutFrontMatterView(originX: originX, contentWidth: contentWidth)
        var y = initialTopY(for: measured.map(\.item), contentWidth: contentWidth)
        var newFrames: [UUID: NSRect] = [:]
        newFrames.reserveCapacity(measured.count)
        var targetFrames: [(CanvasItem, NSView, NSRect)] = []
        targetFrames.reserveCapacity(mountedViews.count)

        for (idx, entry) in measured.enumerated() {
            let rect = NSRect(x: originX, y: y, width: contentWidth, height: entry.height)
            newFrames[entry.item.id] = rect
            if let view = mountedViews[entry.item.id] {
                targetFrames.append((entry.item, view, rect))
            }
            y += entry.height
            if idx + 1 < measured.count {
                y += interItemGap(between: entry.item, and: measured[idx + 1].item)
            }
        }
        itemFrames = newFrames

        let contentBottom = measured.isEmpty ? topPadding : y
        let minHeight = scrollView.contentSize.height > 0 ? scrollView.contentSize.height : bounds.height
        let documentHeight = max(minHeight, contentBottom + effectiveBottomPadding(viewportHeight: minHeight))

        lastLaidOutViewportWidth = viewportWidth
        lastLaidOutContentWidth = contentWidth
        lastLaidOutMinHeight = minHeight

        let previousAdjusting = isAdjustingScrollForLayout
        isAdjustingScrollForLayout = true
        documentContainer.frame = NSRect(x: 0, y: 0, width: viewportWidth, height: documentHeight)
        lastObservedScrollY = scrollView.contentView.bounds.minY
        isAdjustingScrollForLayout = previousAdjusting

        let useAnimation = animated && !shouldReduceMotion()
        lastLayoutUsedAnimation = useAnimation
        lastAnimationDuration = useAnimation ? Self.transitionDuration : 0

        let insertedSet = Set(newlyInserted.map(ObjectIdentifier.init))
        // Preserve full target height on newly inserted views and growing FlowTextViews from frame 0
        // so TextKit 2 never clips bottom lines during split, merge, or block-morph animations.
        for (item, view, targetRect) in targetFrames {
            let targetAlpha = targetViewAlpha(for: item)
            if insertedSet.contains(ObjectIdentifier(view)) {
                view.frame = NSRect(
                    x: targetRect.minX,
                    y: targetRect.minY - (useAnimation ? 6 : 0),
                    width: targetRect.width,
                    height: targetRect.height
                )
                view.alphaValue = useAnimation ? 0.0 : targetAlpha
                (view as? FlowTextView)?.refreshViewportLayout()
            } else if useAnimation, let flowView = view as? FlowTextView, targetRect.height > flowView.frame.height {
                flowView.frame = NSRect(
                    x: flowView.frame.minX,
                    y: flowView.frame.minY,
                    width: targetRect.width,
                    height: targetRect.height
                )
                flowView.refreshViewportLayout()
            }
        }

        if useAnimation {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = Self.transitionDuration
                ctx.allowsImplicitAnimation = true
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                for (item, view, rect) in targetFrames {
                    view.animator().frame = rect
                    view.animator().alphaValue = targetViewAlpha(for: item)
                }
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    for view in self.mountedViews.values {
                        (view as? FlowTextView)?.refreshViewportLayout()
                    }
                    self.updateViewportVirtualization()
                    self.updateImageViewportVisibility()
                    self.rebuildCachedHeadingOffsets()
                }
            })
        } else {
            for (item, view, rect) in targetFrames {
                view.frame = rect
                view.alphaValue = targetViewAlpha(for: item)
                (view as? FlowTextView)?.refreshViewportLayout()
            }
            updateViewportVirtualization()
            updateImageViewportVisibility()
            rebuildCachedHeadingOffsets()
        }
    }

    // MARK: - Link Popover Presentation

    @objc func editLink(_ sender: Any?) {
        presentLinkPopoverForCurrentSelection()
    }

    @discardableResult
    func presentLinkPopoverForCurrentSelection() -> Bool {
        guard session.mode == .rendered else { return false }

        if let cellSel = session.activeTableCellSelection,
           let tableView = ensureMountedView(forBlockID: cellSel.blockID) as? TableBlockView,
           let cellView = tableView.cellView(at: cellSel.coordinate) {
            presentLinkPopoverForTableCellSelection(
                cellView: cellView,
                blockID: cellSel.blockID,
                coordinate: cellSel.coordinate
            )
            return true
        }

        guard let selection = session.selection ?? session.blocks.first.map({
            DocumentSelection.collapsed(at: DocumentPosition(blockID: $0.id, utf16Offset: 0))
        }) else {
            return false
        }

        // Only single-block inline-formattable selections are eligible for inline links.
        guard selection.anchor.blockID == selection.focus.blockID,
              let block = session.blocks.first(where: { $0.id == selection.focus.blockID }),
              block.kind.supportsInlineFormatting,
              let flowView = flowTextView(containing: selection.focus.blockID) else {
            return false
        }

        if let existing = session.link(in: selection) {
            let rect = flowView.boundingRect(for: existing.selection)
            presentLinkPopover(for: existing, anchorRect: rect, in: flowView)
            return true
        }

        let selectedText = session.plainText(in: selection)
        let model = makeLinkPopoverModel(
            targetSelection: selection,
            isEditingExistingLink: false,
            text: selectedText,
            destination: ""
        )
        let rect = flowView.boundingRect(for: selection)
        presentLinkPopover(model: model, anchorRect: rect, in: flowView)
        return true
    }

    func dismissLinkPopover() {
        let existing = clearLinkPopoverState(restoreFocus: true)
        if let existing, existing.isShown {
            existing.performClose(nil)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPopover else { return }
        if closed === linkPopoverSession?.popover {
            _ = clearLinkPopoverState(restoreFocus: true)
        } else if closed === imagePopoverSession?.popover {
            _ = clearImagePopoverState(restoreFocus: true)
        }
    }

    private func presentImagePopover(for imageView: ImageBlockView, anchorRect: NSRect) {
        dismissLinkPopover()
        dismissImagePopover(restoreFocus: false)

        let blockID = imageView.blockID
        let model = ImagePropertiesPopoverModel(blockID: blockID, imageData: imageView.imageData)
        model.onSave = { [weak self] updatedImage in
            guard let self else { return }
            self.updateImageBlock(blockID: blockID, imageData: updatedImage)
            self.dismissImagePopover(restoreFocus: true)
        }
        model.onDelete = { [weak self] in
            guard let self else { return }
            self.dismissImagePopover(restoreFocus: false)
            self.deleteHeavyBlock(blockID)
        }
        model.onCancel = { [weak self] in
            self?.dismissImagePopover(restoreFocus: true)
        }

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !shouldReduceMotion()
        popover.appearance = themePalette.forcedAppearance
        popover.delegate = self
        popover.contentViewController = NSHostingController(
            rootView: ImagePropertiesPopoverView(
                model: model,
                appearanceStore: appearanceStore
            )
        )

        imagePopoverSession = ActiveImagePopover(
            popover: popover,
            model: model,
            imageView: imageView
        )
        imageView.setPopoverPresented(true)

        if imageView.window != nil {
            popover.show(relativeTo: anchorRect, of: imageView, preferredEdge: .maxY)
        }
    }

    func dismissImagePopover(restoreFocus: Bool = true) {
        let existing = clearImagePopoverState(restoreFocus: restoreFocus)
        if let existing, existing.isShown {
            existing.performClose(nil)
        }
    }

    private func clearImagePopoverState(restoreFocus: Bool) -> NSPopover? {
        guard let current = imagePopoverSession else { return nil }
        imagePopoverSession = nil
        current.imageView?.setPopoverPresented(false)
        if restoreFocus, let imageView = current.imageView, let window = imageView.window {
            window.makeFirstResponder(imageView)
        }
        return current.popover
    }

    private func clearLinkPopoverState(restoreFocus: Bool) -> NSPopover? {
        guard let current = linkPopoverSession else { return nil }
        linkPopoverSession = nil
        if restoreFocus, let restoreView = current.anchorView, let window = restoreView.window {
            window.makeFirstResponder(restoreView)
        }
        current.tableView?.setLinkPopoverPresented(false)
        return current.popover
    }

    private func presentLinkPopoverForTableCellSelection(
        cellView: TableCellTextView,
        blockID: BlockID,
        coordinate: TableCellCoordinate
    ) {
        let sel = cellView.selectedRange()
        let utf16Range = sel.location..<(sel.location + sel.length)
        let cellSelection = TableCellSelection(blockID: blockID, coordinate: coordinate, utf16Range: utf16Range)
        if let existing = session.tableCellLink(in: cellSelection) {
            let rect = cellView.boundingRect(forUTF16Range: existing.utf16Range)
            presentLinkPopoverForTableCell(
                cellView: cellView,
                blockID: blockID,
                coordinate: coordinate,
                existingLink: existing,
                targetRange: existing.utf16Range,
                anchorRect: rect
            )
        } else {
            let rect = cellView.boundingRect(forUTF16Range: utf16Range)
            presentLinkPopoverForTableCell(
                cellView: cellView,
                blockID: blockID,
                coordinate: coordinate,
                existingLink: nil,
                targetRange: utf16Range,
                anchorRect: rect
            )
        }
    }

    private func presentLinkPopoverForTableCell(
        cellView: TableCellTextView,
        blockID: BlockID,
        coordinate: TableCellCoordinate,
        existingLink: InlineLink?,
        targetRange: Range<Int>,
        anchorRect: NSRect
    ) {
        let selectedText = existingLink?.text ?? session.tableCellPlainText(
            in: TableCellSelection(blockID: blockID, coordinate: coordinate, utf16Range: targetRange)
        )
        let model = makeLinkPopoverModel(
            targetSelection: DocumentSelection(
                anchor: DocumentPosition(blockID: blockID, utf16Offset: targetRange.lowerBound),
                focus: DocumentPosition(blockID: blockID, utf16Offset: targetRange.upperBound)
            ),
            isEditingExistingLink: existingLink != nil,
            text: selectedText,
            destination: existingLink?.destination ?? ""
        )

        dismissLinkPopover()

        model.onSave = { [weak self] text, destination in
            guard let self else { return }
            let caret = self.session.setTableCellLink(
                blockID: blockID,
                coordinate: coordinate,
                utf16Range: targetRange,
                text: text,
                destination: destination
            )
            self.finishTableCellLinkEdit(blockID: blockID, coordinate: coordinate, caretOffset: caret)
        }
        model.onRemove = { [weak self] in
            guard let self else { return }
            let caret = self.session.removeTableCellLink(
                blockID: blockID,
                coordinate: coordinate,
                utf16Range: targetRange
            )
            self.finishTableCellLinkEdit(blockID: blockID, coordinate: coordinate, caretOffset: caret)
        }
        model.onOpen = { [weak self] target in
            guard let self else { return }
            self.openLinkTarget(target)
        }
        model.onCancel = { [weak self] in
            self?.dismissLinkPopover()
        }

        let tableView = mountedViews[blockID.rawValue] as? TableBlockView
        showLinkPopover(model: model, anchorRect: anchorRect, anchorView: cellView, tableView: tableView)
    }

    private func finishTableCellLinkEdit(blockID: BlockID, coordinate: TableCellCoordinate, caretOffset: Int) {
        // Refresh the cell BEFORE dismissing the popover so restoring first responder
        // reflects the updated caret offset and preserves pending plain typing style.
        if let tableView = mountedViews[blockID.rawValue] as? TableBlockView,
           let updatedCell = tableData(for: blockID)?.cell(at: coordinate) {
            tableView.refreshCell(at: coordinate, with: updatedCell, caretOffset: caretOffset)
        }
        dismissLinkPopover()
        notifyDocumentDidMutate()
    }

    private func flowTextView(containing blockID: BlockID) -> FlowTextView? {
        ensureMountedView(forBlockID: blockID) as? FlowTextView
    }

    private func presentLinkPopover(for link: InlineLink, anchorRect: NSRect, in flowView: FlowTextView) {
        let model = makeLinkPopoverModel(
            targetSelection: link.selection,
            isEditingExistingLink: true,
            text: link.text,
            destination: link.destination
        )
        presentLinkPopover(model: model, anchorRect: anchorRect, in: flowView)
    }

    private func makeLinkPopoverModel(
        targetSelection: DocumentSelection,
        isEditingExistingLink: Bool,
        text: String,
        destination: String
    ) -> LinkPopoverModel {
        LinkPopoverModel(
            targetSelection: targetSelection,
            isEditingExistingLink: isEditingExistingLink,
            text: text,
            destination: destination,
            documentURL: currentLinkBaseDocumentURL,
            headingCandidatesProvider: { [weak self] queryDestination in
                self?.session.headingLinkCandidates(forDestination: queryDestination)
            }
        )
    }

    private func presentLinkPopover(model: LinkPopoverModel, anchorRect: NSRect, in flowView: FlowTextView) {
        dismissLinkPopover()

        model.onSave = { [weak self, weak model] text, destination in
            guard let self, let model else { return }
            let caret = self.session.setLink(
                in: model.targetSelection,
                text: text,
                destination: destination,
                targetHeadingBlockID: model.pickedHeadingBlockID
            )
            self.dismissLinkPopover()
            self.reloadFromSession(caretPosition: caret, animated: false)
            self.notifyDocumentDidMutate()
        }
        model.onRemove = { [weak self, weak model] in
            guard let self, let model else { return }
            let caret = self.session.removeLink(in: model.targetSelection)
            self.dismissLinkPopover()
            self.reloadFromSession(caretPosition: caret, animated: false)
            self.notifyDocumentDidMutate()
        }
        model.onOpen = { [weak self] target in
            guard let self else { return }
            self.openLinkTarget(target)
        }
        model.onCancel = { [weak self] in
            self?.dismissLinkPopover()
        }

        showLinkPopover(model: model, anchorRect: anchorRect, anchorView: flowView)
    }

    private func showLinkPopover(
        model: LinkPopoverModel,
        anchorRect: NSRect,
        anchorView: NSView,
        tableView: TableBlockView? = nil
    ) {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !shouldReduceMotion()
        popover.appearance = themePalette.forcedAppearance
        popover.delegate = self
        popover.contentViewController = LinkPopoverHostingController(
            model: model,
            appearanceStore: appearanceStore
        )

        tableView?.setLinkPopoverPresented(true)
        linkPopoverSession = ActiveLinkPopover(
            popover: popover,
            model: model,
            anchorRect: anchorRect,
            anchorView: anchorView,
            tableView: tableView
        )

        if anchorView.window != nil {
            popover.show(relativeTo: anchorRect, of: anchorView, preferredEdge: .maxY)
        }
    }

    private var currentLinkBaseDocumentURL: URL? {
        activeDocumentURLProvider?() ?? session.documentURL
    }

    /// Navigates to a decoded Markdown heading fragment inside this canvas's live `Outline`.
    /// Preserves the current scroll position, selection, mode, and unsaved content when not found.
    @discardableResult
    func navigateToHeading(
        fragment: String,
        animated: Bool = true,
        reportingDocumentURL: URL? = nil
    ) -> Bool {
        lastLinkNavigationError = nil
        guard let target = session.resolveHeading(forFragment: fragment) else {
            reportLinkNavigationError(
                .headingNotFound(
                    fragment: fragment,
                    documentURL: reportingDocumentURL ?? currentLinkBaseDocumentURL
                )
            )
            return false
        }
        return scrollToOutlineItem(
            blockID: target.blockID,
            outlineIndex: target.outlineIndex,
            animated: animated
        )
    }

    private func openLinkTarget(_ target: LinkNavigationTarget) {
        guard target.isNavigable else { return }
        lastLinkNavigationError = nil
        dismissLinkPopover()

        switch target {
        case .localMarkdown(let localTarget):
            onOpenLocalMarkdownLink?(localTarget)
        case .external(let url):
            LinkNavigationCoordinator.shared.beginNavigation()
            _ = urlOpener(url)
        case .currentDocument(let fragment):
            guard let fragment else { return }
            LinkNavigationCoordinator.shared.beginNavigation()
            _ = navigateToHeading(fragment: fragment, animated: true)
        case .requiresSavedDocument(let rawDestination):
            LinkNavigationCoordinator.shared.beginNavigation()
            reportLinkNavigationError(.requiresSavedDocument(destination: rawDestination))
        case .invalidLocalMarkdown(let rawDestination):
            LinkNavigationCoordinator.shared.beginNavigation()
            reportLinkNavigationError(.invalidPath(destination: rawDestination))
        }
    }

    func reportLinkNavigationError(_ error: LinkNavigationError) {
        lastLinkNavigationError = error
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = error.title
        alert.informativeText = error.message
        alert.addButton(withTitle: "好")
        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    private func performBlockAction(
        revealCaret: Bool = true,
        _ action: (EditorSession) -> Bool
    ) -> Bool {
        let hadBlocks = session.blocks
        let caret = session.selection?.focus
        let handled = action(session)
        if session.blocks != hadBlocks {
            reloadFromSession(caretPosition: caret, animated: false)
            if revealCaret {
                revealCollapsedCaretForKeyboardAction(animated: true)
            }
            notifyDocumentDidMutate()
        }
        return handled
    }
}

extension NSView {
    func enclosingEditorCanvasHost() -> EditorCanvasHost? {
        var cursor: NSView? = superview
        while let view = cursor {
            if let host = view as? EditorCanvasHost {
                return host
            }
            cursor = view.superview
        }
        return nil
    }
}
