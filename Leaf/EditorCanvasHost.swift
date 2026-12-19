import AppKit
import LeafCore
import QuartzCore
import SwiftUI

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
    let appearanceStore: AppearanceSettingsStore
    var onUserEdit: (() -> Void)?
    var onUndoRedoApplied: (() -> Void)?
    var onReloadExternalDiskVersion: (() -> Void)?
    var onKeepCurrentEdits: (() -> Void)?
    var onOutlineChanged: ((DocumentOutline, BlockID?) -> Void)?
    var onActiveOutlineHeadingChanged: ((BlockID?) -> Void)?
    var onOpenDroppedMarkdownURLs: (([URL]) -> Void)?
    var urlOpener: (URL) -> Bool = { NSWorkspace.shared.open($0) }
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
    }

    private struct ActiveImagePopover {
        let popover: NSPopover
        let model: ImagePropertiesPopoverModel
        weak var imageView: ImageBlockView?
    }

    let scrollView = NSScrollView()
    let sourceEditorView = SourceModeEditorView()
    let externalChangeBanner = ExternalChangeBannerView()
    let findReplaceBar = FindReplaceBarView()
    internal let documentContainer = FlippedCanvasDocumentView()
    private var renderedTopConstraint: NSLayoutConstraint?
    private var sourceTopConstraint: NSLayoutConstraint?
    internal var findBarTopConstraint: NSLayoutConstraint?
    private(set) var canvasItems: [CanvasItem] = []
    internal var mountedViews: [UUID: NSView] = [:]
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
        // Prefer the first Flow Segment when the document opens with a rendered HTML header block
        // so opening a document with a top HTML header keeps the header in preview mode.
        if let firstItem = canvasItems.first,
           mountedViews[firstItem.id] is HTMLBlockView,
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
    private let topPadding: CGFloat = 24
    private let bottomPadding: CGFloat = 48
    private let segmentGap: CGFloat = 12
    static let transitionDuration: TimeInterval = LeafMotion.standardDuration

    init(
        session: EditorSession,
        imagePipeline: ImageAssetPipeline = ImageAssetPipeline(),
        appearanceStore: AppearanceSettingsStore = .shared,
        onUserEdit: (() -> Void)? = nil
    ) {
        self.session = session
        self.imagePipeline = imagePipeline
        self.appearanceStore = appearanceStore
        self.onUserEdit = onUserEdit
        super.init(frame: NSRect(x: 0, y: 0, width: 880, height: 680))
        wantsLayer = true
        layer?.backgroundColor = appearanceStore.palette.canvasBackground.cgColor

        registerForDraggedTypes([.fileURL, .png, .tiff])
        configureScrollView()
        configureSourceModeAndBanner()
        configureFindReplaceBar()
        observeAppearanceAndAccessibilityChanges()
        applyAppearancePreferences(relayout: false)
        reloadFromSession(caretPosition: session.selection?.focus, animated: false)
        if session.mode == .source {
            sourceEditorView.loadSourceText(session.sourceText, preservingScrollAndSelection: false)
            scrollView.isHidden = true
            scrollView.alphaValue = 0
            sourceEditorView.isHidden = false
            sourceEditorView.alphaValue = 1
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func teardown() {
        dismissLinkPopover()
        dismissImagePopover(restoreFocus: false)
        for view in mountedViews.values {
            if let flowView = view as? FlowTextView {
                flowView.teardownForRemoval()
            } else if let imageView = view as? ImageBlockView {
                imageView.teardownForRemoval()
            } else if let htmlView = view as? HTMLBlockView {
                htmlView.teardownForRemoval()
            }
            view.removeFromSuperview()
        }
        mountedViews.removeAll()
        canvasItems.removeAll()
        imagePipeline.cache.removeAll()
        sourceEditorView.textView.textStorage?.setAttributedString(NSAttributedString())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func applyAppearancePreferences(relayout: Bool = true) {
        let palette = appearanceStore.palette
        let preferences = appearanceStore.preferences
        let savedRenderedScroll = scrollView.contentView.bounds.origin
        let savedSourceScroll = sourceEditorView.currentScrollOrigin

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // Update window appearance before resolving dynamic palette tokens so switching
        // from `.midnight` to `.warmPaper`/`.system` never flashes in Dark Aqua.
        if let window, window.appearance?.name != palette.forcedAppearanceName {
            window.appearance = palette.forcedAppearance
        }

        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = palette.canvasBackground.cgColor
        }
        sourceEditorView.applyAppearance(palette: palette, preferences: preferences)
        findReplaceBar.applyAppearance(palette: palette)
        externalChangeBanner.applyAppearance(palette: palette)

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

        if relayout {
            layoutCanvasItems(animated: false, newlyInserted: [])
            let maxY = max(0, documentContainer.frame.height - scrollView.contentSize.height)
            let clampedY = max(0, min(savedRenderedScroll.y, maxY))
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: clampedY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            if session.mode == .source {
                sourceEditorView.restoreScrollOrigin(savedSourceScroll)
            }
        }

        CATransaction.commit()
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
        super.layout()
        let (viewportWidth, contentWidth) = currentContentWidth()
        let minHeight = scrollView.contentSize.height > 0 ? scrollView.contentSize.height : bounds.height
        if abs(viewportWidth - lastLaidOutViewportWidth) > 0.5
            || abs(contentWidth - lastLaidOutContentWidth) > 0.5
            || abs(minHeight - lastLaidOutMinHeight) > 0.5 {
            layoutCanvasItems(animated: false, newlyInserted: [])
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let firstResponderView = window?.firstResponder as? NSView
        let isResponderInSelf = firstResponderView?.isDescendant(of: self) == true
        let isResponderInFindBar = firstResponderView?.isDescendant(of: findReplaceBar) == true
        let isResponderInEditingCanvas = isResponderInSelf && !isResponderInFindBar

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
                selectAllDocument()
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
        if menuItem.action == #selector(insertTable(_:)) || menuItem.action == #selector(editLink(_:)) {
            return session.mode == .rendered && !session.isComposing && !isAnyTextViewComposing()
        }
        return true
    }

    internal func isAnyTextViewComposing() -> Bool {
        if sourceEditorView.textView.hasMarkedText() {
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
            session.setMode(.source)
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
        refreshFindMatchesIfVisible(scrollToActive: false)
    }

    func setExternalChangeBannerVisible(_ visible: Bool, animated: Bool = true) {
        guard isExternalChangeBannerVisible != visible else { return }
        isExternalChangeBannerVisible = visible

        renderedTopConstraint?.isActive = false
        sourceTopConstraint?.isActive = false

        if visible {
            externalChangeBanner.isHidden = false
            renderedTopConstraint = scrollView.topAnchor.constraint(equalTo: externalChangeBanner.bottomAnchor)
            sourceTopConstraint = sourceEditorView.topAnchor.constraint(equalTo: externalChangeBanner.bottomAnchor)
        } else {
            renderedTopConstraint = scrollView.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor)
            sourceTopConstraint = sourceEditorView.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor)
        }
        renderedTopConstraint?.isActive = true
        sourceTopConstraint?.isActive = true
        updateFindBarTopAnchorForBannerVisibility()

        let useAnimation = animated && !shouldReduceMotion()
        if visible {
            if useAnimation {
                externalChangeBanner.alphaValue = 0
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = Self.transitionDuration
                    ctx.allowsImplicitAnimation = true
                    externalChangeBanner.animator().alphaValue = 1
                    layoutSubtreeIfNeeded()
                }
            } else {
                externalChangeBanner.alphaValue = 1
                layoutSubtreeIfNeeded()
            }
        } else {
            if useAnimation {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = Self.transitionDuration
                    ctx.allowsImplicitAnimation = true
                    externalChangeBanner.animator().alphaValue = 0
                    layoutSubtreeIfNeeded()
                }, completionHandler: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, !self.isExternalChangeBannerVisible else { return }
                        self.externalChangeBanner.isHidden = true
                        self.externalChangeBanner.alphaValue = 1
                    }
                })
            } else {
                externalChangeBanner.isHidden = true
                externalChangeBanner.alphaValue = 1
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
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: clampedY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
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
           let tableView = mountedViews[cellSel.blockID.rawValue] as? TableBlockView {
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
                   let flowView = mountedViews[segment.id] as? FlowTextView {
                    flowView.restoreSelection(selection, makeFirstResponder: makeFirstResponder)
                    return
                }
            case .heavyBlock(let block):
                guard block.id == selection.focus.blockID else { continue }
                if let codeView = mountedViews[item.id] as? CodeBlockView {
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
                } else if let htmlView = mountedViews[item.id] as? HTMLBlockView {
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
                } else if makeFirstResponder, let heavyView = mountedViews[item.id] as? HeavyBlockViewProtocol {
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
                   let flowView = mountedViews[segment.id] as? FlowTextView {
                    window?.makeFirstResponder(flowView)
                    return
                }
            case .heavyBlock(let block):
                guard block.id == blockID, let heavyView = mountedViews[item.id] as? HeavyBlockViewProtocol else {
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

    func reloadFromSession(
        caretPosition: DocumentPosition? = nil,
        animated: Bool = false,
        suppressImplicitAnimation: Bool = false
    ) {
        let previousIDs = canvasItems.map(\.id)
        let newItems = session.canvasProjection.items
        let newIDSet = Set(newItems.map(\.id))

        // Remove views whose CanvasItem no longer exists.
        for (id, view) in mountedViews where !newIDSet.contains(id) {
            if let imagePopover = imagePopoverSession, imagePopover.model.blockID.rawValue == id {
                dismissImagePopover(restoreFocus: false)
            }
            if let flowView = view as? FlowTextView {
                flowView.teardownForRemoval()
            } else if let imageView = view as? ImageBlockView {
                imageView.teardownForRemoval()
            } else if let htmlView = view as? HTMLBlockView {
                htmlView.teardownForRemoval()
            }
            view.removeFromSuperview()
            mountedViews.removeValue(forKey: id)
        }

        var newlyInserted: [NSView] = []
        for item in newItems {
            switch item {
            case .flowSegment(let segment):
                let targetCaret: DocumentPosition? = caretPosition.flatMap { pos in
                    segment.blocks.contains(where: { $0.id == pos.blockID }) ? pos : nil
                }
                if let existing = mountedViews[segment.id] as? FlowTextView {
                    existing.apply(segment: segment, caretPosition: targetCaret)
                } else {
                    let flowView = makeFlowTextView(for: segment)
                    documentContainer.addSubview(flowView)
                    mountedViews[segment.id] = flowView
                    newlyInserted.append(flowView)
                    if let targetCaret {
                        flowView.apply(segment: segment, caretPosition: targetCaret)
                    }
                }

            case .heavyBlock(let block):
                if let existing = mountedViews[block.id.rawValue] as? HeavyBlockViewProtocol {
                    existing.update(with: block)
                } else if let heavyView = makeHeavyBlockView(for: block) {
                    documentContainer.addSubview(heavyView)
                    mountedViews[block.id.rawValue] = heavyView
                    newlyInserted.append(heavyView)
                }
            }
        }

        canvasItems = newItems
        let structureChanged = previousIDs != newItems.map(\.id)
        let (_, contentWidth) = currentContentWidth()
        let precomputedHeights = computeMountedItemHeights(forWidth: contentWidth)
        let heightChanged = !previousIDs.isEmpty && precomputedHeights.contains { abs($0.view.frame.height - $0.height) > 1.0 }
        let shouldAnimate = !suppressImplicitAnimation && (animated || (!previousIDs.isEmpty && (structureChanged || heightChanged)))
        layoutCanvasItems(
            animated: shouldAnimate,
            newlyInserted: newlyInserted,
            precomputedHeights: precomputedHeights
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
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScrollBoundsDidChangeNotification(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
    }

    @objc private func handleScrollBoundsDidChangeNotification(_ notification: Notification) {
        handleCanvasScrollDidChange()
    }

    private func configureSourceModeAndBanner() {
        sourceEditorView.translatesAutoresizingMaskIntoConstraints = false
        sourceEditorView.isHidden = true
        sourceEditorView.onSourceTextChanged = { [weak self] text in
            guard let self else { return }
            if self.session.updateSourceText(text) {
                self.notifyOutlineDidChange()
                self.notifyDocumentDidMutate()
            }
        }
        sourceEditorView.onComposingChanged = { [weak self] composing in
            self?.session.setComposing(composing)
        }
        sourceEditorView.onViewportOrSelectionChanged = { [weak self] utf16Offset, isAtBottom in
            self?.handleSourceViewportOrSelectionChange(utf16Offset: utf16Offset, isAtBottom: isAtBottom)
        }
        sourceEditorView.highlightSpansProvider = { [weak self] in
            self?.session.sourceHighlightSpans() ?? []
        }
        sourceEditorView.onOpenDroppedMarkdownURLs = { [weak self] urls in
            self?.openDroppedMarkdownURLs(urls)
        }
        addSubview(sourceEditorView)

        let srcTopConstraint = sourceEditorView.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor)
        sourceTopConstraint = srcTopConstraint
        NSLayoutConstraint.activate([
            sourceEditorView.leadingAnchor.constraint(equalTo: leadingAnchor),
            sourceEditorView.trailingAnchor.constraint(equalTo: trailingAnchor),
            srcTopConstraint,
            sourceEditorView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        externalChangeBanner.translatesAutoresizingMaskIntoConstraints = false
        externalChangeBanner.isHidden = true
        externalChangeBanner.onReloadDiskVersion = { [weak self] in
            self?.onReloadExternalDiskVersion?()
        }
        externalChangeBanner.onKeepCurrentEdits = { [weak self] in
            self?.onKeepCurrentEdits?()
        }
        addSubview(externalChangeBanner)

        NSLayoutConstraint.activate([
            externalChangeBanner.leadingAnchor.constraint(equalTo: leadingAnchor),
            externalChangeBanner.trailingAnchor.constraint(equalTo: trailingAnchor),
            externalChangeBanner.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor)
        ])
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
            self.notifyDocumentDidMutate()
            return caret
        }
        view.onInsertParagraphBreak = { [weak self] position in
            guard let self else { return position }
            let oldCount = self.canvasItems.count
            let caret = self.session.insertParagraphBreak(at: position)
            let splitOccurred = self.session.canvasProjection.items.count != oldCount
            self.reloadFromSession(caretPosition: caret, animated: splitOccurred)
            self.notifyDocumentDidMutate()
            return caret
        }
        view.onReplaceSelectionWithParagraphBreak = { [weak self] selection in
            guard let self else { return selection.focus }
            let oldCount = self.canvasItems.count
            let caret = self.session.replaceSelectionWithParagraphBreak(selection)
            let splitOccurred = self.session.canvasProjection.items.count != oldCount
            self.reloadFromSession(caretPosition: caret, animated: splitOccurred)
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
            self?.performBlockAction { $0.toggleTaskItem(at: blockID) } ?? false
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
            let codeView = CodeBlockView(block: block)
            codeView.onCodeChanged = { [weak self] blockID, code in
                guard let self else { return }
                self.session.updateCodeBlock(at: blockID, code: code)
                self.notifyDocumentDidMutate()
            }
            codeView.onLanguageChanged = { [weak self] blockID, language in
                guard let self else { return }
                self.session.setCodeBlockLanguage(language, at: blockID)
                self.onUserEdit?()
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
                  segment.blocks.contains(where: { $0.id == blockID }),
                  let flowView = mountedViews[segment.id] as? FlowTextView else {
                continue
            }
            let localRect = flowView.boundingRect(
                for: .collapsed(at: DocumentPosition(blockID: blockID, utf16Offset: 0))
            )
            let docRect = flowView.convert(localRect, to: documentContainer)
            return docRect.minY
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
            let resolvedIndex = outlineIndex ?? cachedOutline.items.firstIndex(where: { $0.id == blockID })
            guard let resolvedIndex,
                  let utf16Offset = session.sourceHeadingUTF16Offset(atOutlineIndex: resolvedIndex) else {
                return false
            }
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

        layoutCanvasItems(animated: false, newlyInserted: [])
        let headingY = headingVerticalOffset(for: blockID) ?? 0
        let maxY = max(0, documentContainer.frame.height - scrollView.contentSize.height)
        let targetY = max(0, min(headingY - 36, maxY))

        let startingOrigin = scrollView.contentView.bounds.origin
        pinnedActiveOutlineHeadingID = blockID
        lastProgrammaticScrollTargetY = targetY
        updateActiveOutlineHeading(blockID)

        isProgrammaticOutlineScrolling = true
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
        }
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
        var offsets: [(BlockID, Double)] = []
        offsets.reserveCapacity(cachedOutline.items.count)
        for item in cachedOutline.items {
            if let y = headingVerticalOffset(for: item.id) {
                offsets.append((item.id, Double(y)))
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
        updateImageViewportVisibility()
        guard !isProgrammaticOutlineScrolling else { return }
        let currentY = scrollView.contentView.bounds.minY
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

    private func exitHeavyBlockBelow(_ blockID: BlockID) {
        let caret = session.exitHeavyBlockBelow(at: blockID)
        reloadFromSession(caretPosition: caret, animated: true)
        notifyDocumentDidMutate()
    }

    private func exitTableBelow(_ blockID: BlockID) {
        let oldCount = session.blocks.count
        let caret = session.exitTableBelow(at: blockID)
        let insertedParagraph = session.blocks.count != oldCount
        if insertedParagraph {
            reloadFromSession(caretPosition: caret, animated: true)
            notifyDocumentDidMutate()
        } else {
            focusPositionIfNeeded(caret, forceResponderTransfer: true)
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
        return true
    }

    func focusCanvasItem(at index: Int, fromAbove: Bool) {
        guard index >= 0 && index < canvasItems.count else { return }
        let item = canvasItems[index]
        guard let view = mountedViews[item.id] else { return }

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
            }
        }
    }

    private func focusPositionIfNeeded(_ position: DocumentPosition, forceResponderTransfer: Bool) {
        for item in canvasItems {
            switch item {
            case .flowSegment(let segment):
                if segment.blocks.contains(where: { $0.id == position.blockID }),
                   let flowView = mountedViews[segment.id] as? FlowTextView {
                    if forceResponderTransfer || window?.firstResponder !== flowView {
                        flowView.focus(at: position)
                    }
                    return
                }
            case .heavyBlock(let block):
                if block.id == position.blockID {
                    if let tableView = mountedViews[item.id] as? TableBlockView {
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
                    } else if let codeView = mountedViews[item.id] as? CodeBlockView {
                        let shouldTransfer = forceResponderTransfer || window?.firstResponder !== codeView.codeTextView
                        codeView.restoreSelection(
                            utf16Range: position.utf16Offset..<position.utf16Offset,
                            makeFirstResponder: shouldTransfer
                        )
                    } else if let htmlView = mountedViews[item.id] as? HTMLBlockView {
                        if window != nil && (forceResponderTransfer || window?.firstResponder !== htmlView.htmlTextView) {
                            htmlView.restoreSelection(
                                utf16Range: position.utf16Offset..<position.utf16Offset,
                                makeFirstResponder: true
                            )
                        }
                    } else if let heavyView = mountedViews[item.id] as? HeavyBlockViewProtocol {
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

    private func computeMountedItemHeights(forWidth contentWidth: CGFloat) -> [(view: NSView, height: CGFloat)] {
        var result: [(view: NSView, height: CGFloat)] = []
        result.reserveCapacity(canvasItems.count)
        for item in canvasItems {
            guard let view = mountedViews[item.id] else { continue }
            let height: CGFloat
            if let flowView = view as? FlowTextView {
                height = flowView.computeRequiredHeight(forWidth: contentWidth)
            } else if let heavyView = view as? HeavyBlockViewProtocol {
                height = heavyView.computeRequiredHeight(forWidth: contentWidth)
            } else {
                height = max(28, view.intrinsicContentSize.height)
            }
            result.append((view, height))
        }
        return result
    }

    private func interItemGap(between previous: NSView, and next: NSView) -> CGFloat {
        // ThematicBreakView is 18pt tall (8pt top + 2pt bar + 8pt bottom).
        // With FlowTextView's 2pt vertical inset, a 6pt gap puts ~16pt above and below the 2pt line
        // (or ~8pt below an H1/H2 underline), matching Typora's 16px collapsed HR margin.
        if previous is ThematicBreakView || next is ThematicBreakView {
            return 6
        }
        // TableBlockView reserves a 24pt transparent strip above its grid for its floating toolbar.
        // Overlap above the grid so the visible table top border sits at a compact ~16pt margin
        // below preceding text (matching Typora) while hitTest passes clicks through when hidden.
        if next is TableBlockView {
            return previous is FlowTextView ? -18 : -8
        }
        return segmentGap
    }

    internal func layoutCanvasItems(
        animated: Bool,
        newlyInserted: [NSView],
        precomputedHeights: [(view: NSView, height: CGFloat)]? = nil
    ) {
        let (viewportWidth, contentWidth) = currentContentWidth()
        let originX = floor((viewportWidth - contentWidth) / 2)
        let measured = precomputedHeights ?? computeMountedItemHeights(forWidth: contentWidth)

        var y = topPadding
        var targetFrames: [(NSView, NSRect)] = []
        targetFrames.reserveCapacity(measured.count)

        for (idx, entry) in measured.enumerated() {
            targetFrames.append((entry.view, NSRect(x: originX, y: y, width: contentWidth, height: entry.height)))
            y += entry.height
            if idx + 1 < measured.count {
                y += interItemGap(between: entry.view, and: measured[idx + 1].view)
            }
        }

        let contentBottom = targetFrames.isEmpty ? topPadding : y
        let minHeight = scrollView.contentSize.height > 0 ? scrollView.contentSize.height : bounds.height
        let documentHeight = max(minHeight, contentBottom + bottomPadding)

        lastLaidOutViewportWidth = viewportWidth
        lastLaidOutContentWidth = contentWidth
        lastLaidOutMinHeight = minHeight

        documentContainer.frame = NSRect(x: 0, y: 0, width: viewportWidth, height: documentHeight)

        let useAnimation = animated && !shouldReduceMotion()
        lastLayoutUsedAnimation = useAnimation
        lastAnimationDuration = useAnimation ? Self.transitionDuration : 0

        let insertedSet = Set(newlyInserted.map(ObjectIdentifier.init))
        // Preserve full target height on newly inserted views and growing FlowTextViews from frame 0
        // so TextKit 2 never clips bottom lines during split, merge, or block-morph animations.
        for (view, targetRect) in targetFrames {
            if insertedSet.contains(ObjectIdentifier(view)) {
                view.frame = NSRect(
                    x: targetRect.minX,
                    y: targetRect.minY - (useAnimation ? 6 : 0),
                    width: targetRect.width,
                    height: targetRect.height
                )
                view.alphaValue = useAnimation ? 0.0 : 1.0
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
                for (view, rect) in targetFrames {
                    view.animator().frame = rect
                    view.animator().alphaValue = 1.0
                }
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    for view in self.mountedViews.values {
                        (view as? FlowTextView)?.refreshViewportLayout()
                    }
                    self.updateImageViewportVisibility()
                    self.rebuildCachedHeadingOffsets()
                }
            })
        } else {
            for (view, rect) in targetFrames {
                view.frame = rect
                view.alphaValue = 1.0
                (view as? FlowTextView)?.refreshViewportLayout()
            }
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
           let tableView = mountedViews[cellSel.blockID.rawValue] as? TableBlockView,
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
        let model = LinkPopoverModel(
            targetSelection: selection,
            isEditingExistingLink: false,
            text: selectedText,
            destination: "",
            documentURL: session.documentURL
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
        let model = LinkPopoverModel(
            targetSelection: DocumentSelection(
                anchor: DocumentPosition(blockID: blockID, utf16Offset: targetRange.lowerBound),
                focus: DocumentPosition(blockID: blockID, utf16Offset: targetRange.upperBound)
            ),
            isEditingExistingLink: existingLink != nil,
            text: selectedText,
            destination: existingLink?.destination ?? "",
            documentURL: session.documentURL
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
        model.onOpen = { [weak self] url in
            guard let self else { return }
            _ = self.urlOpener(url)
            self.dismissLinkPopover()
        }
        model.onCancel = { [weak self] in
            self?.dismissLinkPopover()
        }

        showLinkPopover(model: model, anchorRect: anchorRect, anchorView: cellView)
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
        flowTextViews.first { view in
            view.currentSegment.blocks.contains { $0.id == blockID }
        }
    }

    private func presentLinkPopover(for link: InlineLink, anchorRect: NSRect, in flowView: FlowTextView) {
        let model = LinkPopoverModel(
            targetSelection: link.selection,
            isEditingExistingLink: true,
            text: link.text,
            destination: link.destination,
            documentURL: session.documentURL
        )
        presentLinkPopover(model: model, anchorRect: anchorRect, in: flowView)
    }

    private func presentLinkPopover(model: LinkPopoverModel, anchorRect: NSRect, in flowView: FlowTextView) {
        dismissLinkPopover()

        model.onSave = { [weak self, weak model] text, destination in
            guard let self, let model else { return }
            let caret = self.session.setLink(
                in: model.targetSelection,
                text: text,
                destination: destination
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
        model.onOpen = { [weak self] url in
            guard let self else { return }
            _ = self.urlOpener(url)
            self.dismissLinkPopover()
        }
        model.onCancel = { [weak self] in
            self?.dismissLinkPopover()
        }

        showLinkPopover(model: model, anchorRect: anchorRect, anchorView: flowView)
    }

    private func showLinkPopover(model: LinkPopoverModel, anchorRect: NSRect, anchorView: NSView) {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !shouldReduceMotion()
        popover.appearance = themePalette.forcedAppearance
        popover.delegate = self
        popover.contentViewController = NSHostingController(
            rootView: LinkPopoverView(
                model: model,
                appearanceStore: appearanceStore
            )
        )

        linkPopoverSession = ActiveLinkPopover(
            popover: popover,
            model: model,
            anchorRect: anchorRect,
            anchorView: anchorView
        )

        if anchorView.window != nil {
            popover.show(relativeTo: anchorRect, of: anchorView, preferredEdge: .maxY)
        }
    }

    private func performBlockAction(_ action: (EditorSession) -> Bool) -> Bool {
        let hadBlocks = session.blocks
        let caret = session.selection?.focus
        let handled = action(session)
        if session.blocks != hadBlocks {
            reloadFromSession(caretPosition: caret, animated: false)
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
