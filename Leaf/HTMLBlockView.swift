import AppKit
import CoreGraphics
import LeafCore
import QuartzCore

/// Native AppKit Heavy Block view for Markdown HTML blocks (e.g. centered README headers
/// with `<img>`/`<h2>`/`<a>`, or `<p class="fragment">` HTML panels).
/// Renders a native preview by default and toggles into syntax-highlighted HTML source editing on demand.
final class HTMLBlockView: NSView, HeavyBlockViewProtocol, NSTextViewDelegate {
    let blockID: BlockID
    private(set) var rawHTML: String
    private(set) var parsedElements: [HTMLBlockElement] = []
    private(set) var isEditingSource: Bool = false
    private(set) var crossBlockSelectionHighlight: BlockSelectionHighlight = .none
    private(set) var findMatchRanges: [Range<Int>] = []
    private(set) var activeFindMatchRange: Range<Int>?

    private let pipeline: ImageAssetPipeline
    private let assetStore: any AssetStore
    private let documentURLProvider: () -> URL?
    var backingScaleProvider: (() -> CGFloat)?

    var onHTMLChanged: ((BlockID, String) -> Void)?
    var onDeleteBlock: ((BlockID) -> Void)?
    var onExitBelow: ((BlockID) -> Void)?
    var onNavigateOut: ((BlockID, CanvasNavigationDirection) -> Bool)?
    var onFocusGained: ((BlockID) -> Void)?
    var onSelectionChanged: ((BlockID, NSRange) -> Void)?
    var onComposingChanged: ((Bool) -> Void)?
    var onHeightChanged: ((Bool) -> Void)?
    var onOpenURL: ((URL) -> Void)?
    weak var selectionCoordinator: (any CanvasSelectionCoordinating)? {
        didSet {
            htmlTextView.selectionCoordinator = selectionCoordinator
        }
    }

    override var isFlipped: Bool { true }
    var focusableResponderView: NSView { htmlTextView }

    private var themePalette: LeafThemePalette = LeafTheme.palette(for: .system)
    private var editorPreferences: EditorPreferences = .default
    private var isApplyingHighlight = false
    private var lastCommittedHTML: String = ""
    private var isHovered = false
    private var hoverTrackingArea: NSTrackingArea?

    static let editHeaderStripHeight: CGFloat = 24
    let editHeaderStripHeight: CGFloat = HTMLBlockView.editHeaderStripHeight

    let htmlToggleButton = NSButton(title: "HTML", target: nil, action: nil)
    let editorBoxView: NSView = FlippedHTMLPreviewContainer()
    let htmlTextView: CodeEditorTextView
    private let previewContainer = FlippedHTMLPreviewContainer()

    private struct PreviewTextItem {
        let view: HTMLPreviewTextView
        let topSpacing: CGFloat
    }

    @MainActor
    private final class PreviewImageEntry {
        let element: HTMLImageElement
        let container: NSView
        let imageLayer = CALayer()
        var decodedImage: DecodedImage?
        nonisolated(unsafe) var loadTask: Task<Void, Never>?

        init(element: HTMLImageElement) {
            self.element = element
            self.container = NSView()
            container.wantsLayer = true
            imageLayer.contentsGravity = .resizeAspect
            container.layer?.addSublayer(imageLayer)
        }
    }

    private enum PreviewItem {
        case text(HTMLPreviewTextView, bottomGap: CGFloat)
        case headingRule(NSView, bottomGap: CGFloat)
        case image(PreviewImageEntry, bottomGap: CGFloat)
        case divider(NSView, bottomGap: CGFloat)
    }

    private var previewItems: [PreviewItem] = []
    private var imageEntries: [PreviewImageEntry] = []

    override func removeFromSuperview() {
        for entry in imageEntries {
            entry.loadTask?.cancel()
            entry.loadTask = nil
        }
        super.removeFromSuperview()
    }

    private var codeFont: NSFont {
        NSFont.monospacedSystemFont(ofSize: CGFloat(editorPreferences.codeBlockFontSize), weight: .regular)
    }
    private var codeLineHeight: CGFloat {
        CGFloat(editorPreferences.codeBlockLineHeight)
    }

    /// Header-like HTML blocks containing an image render seamlessly on the canvas background;
    /// text-only HTML blocks (such as `<p class="fragment">`) render in a subtle Typora-style HTML panel.
    var usesSubtlePanelFrame: Bool {
        if isEditingSource || isHovered || crossBlockSelectionHighlight != .none {
            return true
        }
        return !parsedElements.contains { element in
            if case .image = element { return true }
            return false
        }
    }

    init(
        block: Block,
        pipeline: ImageAssetPipeline,
        assetStore: any AssetStore,
        documentURLProvider: @escaping () -> URL?
    ) {
        self.blockID = block.id
        self.rawHTML = block.plainText
        self.pipeline = pipeline
        self.assetStore = assetStore
        self.documentURLProvider = documentURLProvider

        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = true
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)
        storage.addLayoutManager(layoutManager)
        self.htmlTextView = CodeEditorTextView(frame: .zero, textContainer: textContainer)

        super.init(frame: NSRect(x: 0, y: 0, width: 680, height: 64))
        wantsLayer = true
        layer?.cornerRadius = 3
        layer?.borderWidth = 1

        setupSubviews()
        rebuildParsedPreview()
        applyHighlightedHTML(rawHTML, preservingSelection: false)
        lastCommittedHTML = rawHTML
        if parsedElements.isEmpty {
            isEditingSource = true
        }
        updateModeVisibility()
        applyAppearanceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    deinit {
        MainActor.assumeIsolated {
            for entry in imageEntries {
                entry.loadTask?.cancel()
            }
        }
    }

    func teardownForRemoval() {
        for entry in imageEntries {
            entry.loadTask?.cancel()
            entry.loadTask = nil
        }
        imageEntries.removeAll()
        previewItems.removeAll()
        onHTMLChanged = nil
        onDeleteBlock = nil
        onExitBelow = nil
        onNavigateOut = nil
        onFocusGained = nil
        onSelectionChanged = nil
        onComposingChanged = nil
        onHeightChanged = nil
        onOpenURL = nil
        selectionCoordinator = nil
    }

    // MARK: - HeavyBlockViewProtocol

    func update(with block: Block) {
        let updated = block.plainText
        guard updated != rawHTML else { return }
        rawHTML = updated
        lastCommittedHTML = updated
        if !htmlTextView.hasMarkedText() {
            applyHighlightedHTML(updated, preservingSelection: false)
        }
        rebuildParsedPreview()
        if parsedElements.isEmpty && !isEditingSource {
            isEditingSource = true
        }
        updateModeVisibility()
        applyAppearanceColors()
        needsLayout = true
    }

    func applyAppearance(palette: LeafThemePalette, preferences: EditorPreferences) {
        themePalette = palette
        editorPreferences = preferences
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.applyAppearanceColors()
            self.htmlTextView.insertionPointColor = palette.caretColor
            self.htmlTextView.selectedTextAttributes = [.backgroundColor: palette.selectionFill]
            if !self.htmlTextView.hasMarkedText() {
                self.applyHighlightedHTML(self.htmlTextView.string, preservingSelection: true)
            }
            self.refreshPreviewTextStyles()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.applyAppearanceColors()
            self.htmlTextView.insertionPointColor = self.themePalette.caretColor
            self.htmlTextView.selectedTextAttributes = [.backgroundColor: self.themePalette.selectionFill]
            if !self.htmlTextView.hasMarkedText() {
                self.applyHighlightedHTML(self.htmlTextView.string, preservingSelection: true)
            }
            self.refreshPreviewTextStyles()
        }
    }

    func setCrossBlockSelection(_ highlight: BlockSelectionHighlight) {
        guard crossBlockSelectionHighlight != highlight else { return }
        crossBlockSelectionHighlight = highlight
        applyAppearanceColors()
        applyTemporaryOverlayAttributes()
    }

    func setFindHighlights(ranges: [Range<Int>], activeRange: Range<Int>?) {
        let clamped = FindHighlightStyle.clamp(
            ranges: ranges,
            activeRange: activeRange,
            utf16Length: (htmlTextView.string as NSString).length
        )
        if findMatchRanges == clamped.ranges && activeFindMatchRange == clamped.activeRange {
            return
        }
        findMatchRanges = clamped.ranges
        activeFindMatchRange = clamped.activeRange
        if !findMatchRanges.isEmpty && !isEditingSource {
            setEditingSource(true, focusEditor: false, notifyHeight: true)
        }
        applyTemporaryOverlayAttributes()
    }

    func boundingRectInSelf(forUTF16Range range: Range<Int>) -> NSRect {
        if !isEditingSource {
            return bounds
        }
        let totalLen = (htmlTextView.string as NSString).length
        guard totalLen > 0,
              let lm = htmlTextView.layoutManager,
              let tc = htmlTextView.textContainer else {
            return NSRect(x: htmlTextView.frame.minX, y: editHeaderStripHeight + 10, width: max(20, htmlTextView.frame.width), height: codeLineHeight)
        }
        lm.ensureLayout(for: tc)
        let lower = max(0, min(range.lowerBound, totalLen))
        let upper = max(lower, min(range.upperBound, totalLen))
        let charRange = NSRange(location: lower, length: max(1, min(upper - lower, totalLen - lower)))
        let glyphRange = lm.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
        let origin = htmlTextView.textContainerOrigin
        var rectInText = lm.boundingRect(forGlyphRange: glyphRange, in: tc).offsetBy(dx: origin.x, dy: origin.y)
        rectInText.size.width = max(4, rectInText.width)
        rectInText.size.height = max(codeLineHeight, rectInText.height)
        return convert(rectInText, from: htmlTextView)
    }

    func nearestUTF16Offset(atViewPoint point: NSPoint) -> Int {
        let totalLen = (htmlTextView.string as NSString).length
        guard totalLen > 0 else { return 0 }
        if !isEditingSource {
            return point.y >= bounds.midY ? totalLen : 0
        }
        let pointInText = htmlTextView.convert(point, from: self)
        let idx = htmlTextView.characterIndexForInsertion(at: pointInText)
        return max(0, min(idx, totalLen))
    }

    func focusFromAbove() {
        setEditingSource(true, focusEditor: true, notifyHeight: true)
        htmlTextView.setSelectedRange(NSRange(location: 0, length: 0))
    }

    func focusFromBelow() {
        setEditingSource(true, focusEditor: true, notifyHeight: true)
        let len = (htmlTextView.string as NSString).length
        htmlTextView.setSelectedRange(NSRange(location: len, length: 0))
    }

    func restoreSelection(utf16Range: Range<Int>, makeFirstResponder: Bool) {
        if window != nil && (makeFirstResponder || !utf16Range.isEmpty) && !isEditingSource {
            setEditingSource(true, focusEditor: false, notifyHeight: true)
        }
        let len = (htmlTextView.string as NSString).length
        let lower = max(0, min(utf16Range.lowerBound, len))
        let upper = max(lower, min(utf16Range.upperBound, len))
        isApplyingHighlight = true
        defer { isApplyingHighlight = false }
        if makeFirstResponder {
            window?.makeFirstResponder(htmlTextView)
        }
        htmlTextView.setSelectedRange(NSRange(location: lower, length: upper - lower))
    }

    func setEditingSource(_ editing: Bool, focusEditor: Bool = false, notifyHeight: Bool = true) {
        let target = parsedElements.isEmpty ? true : editing
        let changed = isEditingSource != target
        isEditingSource = target
        if !target {
            rebuildParsedPreview()
        }
        updateModeVisibility()
        applyAppearanceColors()
        if focusEditor && target {
            window?.makeFirstResponder(htmlTextView)
        }
        needsLayout = true
        if changed && notifyHeight {
            onHeightChanged?(true)
        }
    }

    // MARK: - Tracking & Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
        updateModeVisibility()
        applyAppearanceColors()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        updateModeVisibility()
        applyAppearanceColors()
    }

    // MARK: - Layout & Sizing

    func computeRequiredHeight(forWidth width: CGFloat) -> CGFloat {
        let targetWidth = max(120, width)
        if isEditingSource {
            let textWidth = max(120, targetWidth - 24)
            htmlTextView.textContainer?.containerSize = NSSize(width: textWidth, height: CGFloat.greatestFiniteMagnitude)
            if let lm = htmlTextView.layoutManager, let tc = htmlTextView.textContainer {
                lm.ensureLayout(for: tc)
                let usedHeight = lm.usedRect(for: tc).height
                return editHeaderStripHeight + max(codeLineHeight + 24, ceil(max(usedHeight, codeLineHeight)) + 28)
            }
            return editHeaderStripHeight + 56
        }

        let insetX: CGFloat = usesSubtlePanelFrame ? 12 : 0
        let insetY: CGFloat = usesSubtlePanelFrame ? 10 : 4
        let innerWidth = max(120, targetWidth - insetX * 2)
        var y = insetY

        for (idx, item) in previewItems.enumerated() {
            let itemHeight = measurePreviewItem(item, maxWidth: innerWidth)
            y += itemHeight
            if idx < previewItems.count - 1 {
                y += bottomGap(for: item)
            }
        }
        return max(32, ceil(y + insetY))
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if isEditingSource {
            let localPoint = convert(point, from: superview)
            if localPoint.y < editHeaderStripHeight {
                if !htmlToggleButton.isHidden && htmlToggleButton.frame.contains(localPoint) {
                    return super.hitTest(point)
                }
                return nil
            }
        }
        return super.hitTest(point)
    }

    override func layout() {
        super.layout()
        let w = bounds.width

        htmlToggleButton.sizeToFit()
        let badgeWidth = max(44, ceil(htmlToggleButton.frame.width) + 10)

        if isEditingSource {
            htmlToggleButton.frame = NSRect(x: max(4, w - badgeWidth), y: 2, width: badgeWidth, height: 20)
            let boxHeight = max(32, bounds.height - editHeaderStripHeight)
            editorBoxView.frame = NSRect(x: 0, y: editHeaderStripHeight, width: w, height: boxHeight)
            htmlTextView.frame = NSRect(x: 4, y: 4, width: max(120, w - 8), height: max(24, boxHeight - 8))
            htmlTextView.textContainer?.containerSize = NSSize(
                width: max(120, htmlTextView.frame.width - 16),
                height: CGFloat.greatestFiniteMagnitude
            )
            return
        }

        htmlToggleButton.frame = NSRect(x: max(4, w - badgeWidth - 6), y: 5, width: badgeWidth, height: 20)
        previewContainer.frame = bounds
        let insetX: CGFloat = usesSubtlePanelFrame ? 12 : 0
        let insetY: CGFloat = usesSubtlePanelFrame ? 10 : 4
        let innerWidth = max(120, w - insetX * 2)
        var y = insetY

        for (idx, item) in previewItems.enumerated() {
            let itemHeight = measurePreviewItem(item, maxWidth: innerWidth)
            switch item {
            case .text(let textView, _):
                textView.frame = NSRect(x: insetX, y: y, width: innerWidth, height: itemHeight)
                textView.textContainer?.containerSize = NSSize(width: innerWidth, height: CGFloat.greatestFiniteMagnitude)
            case .headingRule(let ruleView, _):
                ruleView.frame = NSRect(x: insetX, y: y, width: innerWidth, height: 1.0)
            case .image(let entry, _):
                let displaySize = resolvedImageDisplaySize(for: entry, maxWidth: innerWidth)
                let x: CGFloat
                switch entry.element.alignment {
                case .left:
                    x = insetX
                case .center:
                    x = insetX + floor((innerWidth - displaySize.width) / 2.0)
                case .right:
                    x = insetX + max(0, innerWidth - displaySize.width)
                }
                entry.container.frame = NSRect(x: x, y: y, width: displaySize.width, height: displaySize.height)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                entry.imageLayer.frame = entry.container.bounds
                CATransaction.commit()
            case .divider(let dividerView, _):
                dividerView.frame = NSRect(x: insetX, y: y + floor((itemHeight - 2.0) / 2.0), width: innerWidth, height: 2.0)
            }
            y += itemHeight
            if idx < previewItems.count - 1 {
                y += bottomGap(for: item)
            }
        }
    }

    private func bottomGap(for item: PreviewItem) -> CGFloat {
        switch item {
        case .text(_, let gap), .headingRule(_, let gap), .image(_, let gap), .divider(_, let gap):
            return gap
        }
    }

    private func measurePreviewItem(_ item: PreviewItem, maxWidth: CGFloat) -> CGFloat {
        switch item {
        case .text(let textView, _):
            textView.textContainer?.containerSize = NSSize(width: maxWidth, height: CGFloat.greatestFiniteMagnitude)
            if let lm = textView.layoutManager, let tc = textView.textContainer {
                lm.ensureLayout(for: tc)
                return max(18, ceil(lm.usedRect(for: tc).height))
            }
            return 22
        case .headingRule:
            return 1
        case .image(let entry, _):
            return resolvedImageDisplaySize(for: entry, maxWidth: maxWidth).height
        case .divider:
            return 10
        }
    }

    func resolvedImageDisplaySize(forWidth maxWidth: CGFloat, atImageIndex index: Int = 0) -> CGSize? {
        guard index >= 0 && index < imageEntries.count else { return nil }
        return resolvedImageDisplaySize(for: imageEntries[index], maxWidth: maxWidth)
    }

    private func resolvedImageDisplaySize(for entry: PreviewImageEntry, maxWidth: CGFloat) -> CGSize {
        let clampedMaxWidth = max(40, maxWidth)
        let intrinsic = entry.decodedImage?.intrinsicPixelSize
        let explicitW = entry.element.widthSpec.map { CGFloat($0.resolvedPoints(relativeTo: Double(clampedMaxWidth))) }
        let explicitH: CGFloat? = {
            guard let spec = entry.element.heightSpec else { return nil }
            switch spec {
            case .points(let pt):
                return CGFloat(pt)
            case .percentage:
                return nil
            }
        }()

        var width: CGFloat
        var height: CGFloat

        if let w = explicitW, let h = explicitH {
            width = w
            height = h
        } else if let w = explicitW {
            width = w
            if let intrinsic, intrinsic.width > 0, intrinsic.height > 0 {
                height = w * (intrinsic.height / intrinsic.width)
            } else {
                height = w
            }
        } else if let h = explicitH {
            height = h
            if let intrinsic, intrinsic.width > 0, intrinsic.height > 0 {
                width = h * (intrinsic.width / intrinsic.height)
            } else {
                width = h
            }
        } else if let intrinsic, intrinsic.width > 0, intrinsic.height > 0 {
            if let zoom = entry.element.zoom {
                // In CSS/Typora, `zoom` multiplies the image's natural CSS pixel dimensions.
                width = intrinsic.width * CGFloat(zoom)
                height = intrinsic.height * CGFloat(zoom)
            } else {
                let scaleFactor = backingScaleProvider?() ?? window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
                width = intrinsic.width / max(1, scaleFactor)
                height = intrinsic.height / max(1, scaleFactor)
                let fitScale = min(1.0, min(clampedMaxWidth / max(1, width), 420.0 / max(1, height)))
                width *= fitScale
                height *= fitScale
            }
        } else {
            let fallback: CGFloat = entry.element.zoom.map { max(48, min(clampedMaxWidth, 320.0 * CGFloat($0))) } ?? min(140, clampedMaxWidth)
            width = fallback
            height = fallback
        }

        // Apply CSS `max-width` / `max-height` and container bounds while preserving aspect ratio.
        var maxAllowedW = clampedMaxWidth
        if let maxWSpec = entry.element.maxWidthSpec {
            maxAllowedW = min(maxAllowedW, CGFloat(maxWSpec.resolvedPoints(relativeTo: Double(clampedMaxWidth))))
        }
        var maxAllowedH: CGFloat = 560.0
        if case .points(let pt) = entry.element.maxHeightSpec {
            maxAllowedH = min(maxAllowedH, CGFloat(pt))
        }

        let clampScale = min(1.0, min(maxAllowedW / max(1, width), maxAllowedH / max(1, height)))
        width *= clampScale
        height *= clampScale

        return CGSize(width: max(16, floor(width)), height: max(16, floor(height)))
    }

    // MARK: - NSTextViewDelegate

    func textDidChange(_ notification: Notification) {
        guard !isApplyingHighlight else { return }
        if htmlTextView.selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            return
        }
        let html = htmlTextView.string
        if htmlTextView.hasMarkedText() {
            onHeightChanged?(true)
            return
        }
        commitHTMLIfChanged(html)
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !isApplyingHighlight && !htmlTextView.isSettingMarkedText && !htmlTextView.hasMarkedText() else { return }
        if htmlTextView.selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            return
        }
        onSelectionChanged?(blockID, htmlTextView.selectedRange())
    }

    private func commitHTMLIfChanged(_ html: String) {
        rawHTML = html
        applyHighlightedHTML(html, preservingSelection: true)
        if html != lastCommittedHTML {
            lastCommittedHTML = html
            onHTMLChanged?(blockID, html)
        }
        onSelectionChanged?(blockID, htmlTextView.selectedRange())
        onHeightChanged?(true)
    }

    // MARK: - Setup & Preview Building

    private func setupSubviews() {
        previewContainer.wantsLayer = true
        previewContainer.onDoubleClick = { [weak self] in
            self?.setEditingSource(true, focusEditor: true, notifyHeight: true)
        }
        addSubview(previewContainer)

        editorBoxView.wantsLayer = true
        editorBoxView.layer?.cornerRadius = 3
        editorBoxView.layer?.borderWidth = 1
        addSubview(editorBoxView)

        htmlTextView.delegate = self
        htmlTextView.isRichText = false
        htmlTextView.isEditable = true
        htmlTextView.isSelectable = true
        htmlTextView.allowsUndo = false
        htmlTextView.drawsBackground = false
        htmlTextView.isVerticallyResizable = false
        htmlTextView.isHorizontallyResizable = false
        htmlTextView.isAutomaticQuoteSubstitutionEnabled = false
        htmlTextView.isAutomaticDashSubstitutionEnabled = false
        htmlTextView.isAutomaticTextReplacementEnabled = false
        htmlTextView.isAutomaticSpellingCorrectionEnabled = false
        htmlTextView.textContainerInset = NSSize(width: 8, height: 10)
        htmlTextView.onCommandEnter = { [weak self] in
            guard let self else { return }
            self.setEditingSource(false, focusEditor: false, notifyHeight: true)
            self.onExitBelow?(self.blockID)
        }
        htmlTextView.onDeleteEmptyBlock = { [weak self] in
            guard let self else { return }
            self.onDeleteBlock?(self.blockID)
        }
        htmlTextView.onNavigateOut = { [weak self] direction in
            guard let self else { return false }
            self.setEditingSource(false, focusEditor: false, notifyHeight: true)
            return self.onNavigateOut?(self.blockID, direction) ?? false
        }
        htmlTextView.onFocusGained = { [weak self] in
            guard let self else { return }
            self.onFocusGained?(self.blockID)
        }
        htmlTextView.onFocusLost = { [weak self] in
            guard let self else { return }
            if !self.parsedElements.isEmpty && self.findMatchRanges.isEmpty {
                self.setEditingSource(false, focusEditor: false, notifyHeight: true)
            }
        }
        htmlTextView.onComposingChanged = { [weak self] composing in
            self?.onComposingChanged?(composing)
        }
        htmlTextView.onCompositionCommitted = { [weak self] in
            guard let self, !self.isApplyingHighlight else { return }
            self.commitHTMLIfChanged(self.htmlTextView.string)
        }
        editorBoxView.addSubview(htmlTextView)

        htmlToggleButton.bezelStyle = .recessed
        htmlToggleButton.controlSize = .mini
        htmlToggleButton.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .medium)
        htmlToggleButton.toolTip = "Toggle HTML Source"
        htmlToggleButton.target = self
        htmlToggleButton.action = #selector(toggleHTMLSourceClicked)
        addSubview(htmlToggleButton)
    }

    @objc private func toggleHTMLSourceClicked() {
        setEditingSource(!isEditingSource, focusEditor: !isEditingSource, notifyHeight: true)
    }

    private func updateModeVisibility() {
        previewContainer.isHidden = isEditingSource
        editorBoxView.isHidden = !isEditingSource
        htmlTextView.isHidden = !isEditingSource
        let showBadge = isEditingSource || isHovered || usesSubtlePanelFrame
        htmlToggleButton.isHidden = !showBadge
        htmlToggleButton.state = isEditingSource ? .on : .off
    }

    private func applyAppearanceColors() {
        let isHighlighted = crossBlockSelectionHighlight != .none
        if isEditingSource {
            layer?.borderWidth = 0
            layer?.borderColor = NSColor.clear.cgColor
            layer?.backgroundColor = NSColor.clear.cgColor
            editorBoxView.layer?.borderWidth = isHighlighted ? 1.5 : 1.0
            editorBoxView.layer?.borderColor = (isHighlighted ? themePalette.accent : themePalette.codeBlockBorder).cgColor
            editorBoxView.layer?.backgroundColor = themePalette.htmlPanelBackground.cgColor
        } else if isHighlighted {
            layer?.borderWidth = 1.5
            layer?.borderColor = themePalette.accent.cgColor
            layer?.backgroundColor = themePalette.htmlPanelBackground.cgColor
        } else if usesSubtlePanelFrame {
            layer?.borderWidth = 1.0
            layer?.borderColor = themePalette.codeBlockBorder.cgColor
            layer?.backgroundColor = themePalette.htmlPanelBackground.cgColor
        } else {
            layer?.borderWidth = 0
            layer?.borderColor = NSColor.clear.cgColor
            layer?.backgroundColor = NSColor.clear.cgColor
        }
        htmlToggleButton.contentTintColor = isEditingSource ? themePalette.accent : themePalette.secondaryText
    }

    private func rebuildParsedPreview() {
        for entry in imageEntries {
            entry.loadTask?.cancel()
            entry.loadTask = nil
        }
        imageEntries.removeAll()
        previewItems.removeAll()
        for subview in previewContainer.subviews {
            subview.removeFromSuperview()
        }

        parsedElements = HTMLBlockParser.parseElements(from: rawHTML)
        for item in previewItems {
            switch item {
            case .headingRule(let ruleView, _):
                ruleView.layer?.backgroundColor = themePalette.headingRule.cgColor
            case .divider(let dividerView, _):
                dividerView.layer?.backgroundColor = themePalette.thematicBreak.cgColor
            case .text, .image:
                break
            }
        }
        for element in parsedElements {
            switch element {
            case .image(let img):
                let entry = PreviewImageEntry(element: img)
                previewContainer.addSubview(entry.container)
                imageEntries.append(entry)
                previewItems.append(.image(entry, bottomGap: 10))
                loadImage(for: entry)

            case .heading(let level, let runs, let alignment):
                let tv = makePreviewTextView(
                    attributedString: renderHeadingAttributedString(level: level, runs: runs, alignment: alignment)
                )
                previewContainer.addSubview(tv)
                if level == 1 || level == 2 {
                    previewItems.append(.text(tv, bottomGap: 5))
                    let rule = NSView()
                    rule.wantsLayer = true
                    rule.layer?.backgroundColor = themePalette.headingRule.cgColor
                    previewContainer.addSubview(rule)
                    previewItems.append(.headingRule(rule, bottomGap: 10))
                } else {
                    previewItems.append(.text(tv, bottomGap: 8))
                }

            case .paragraph(let runs, let alignment):
                let tv = makePreviewTextView(
                    attributedString: renderParagraphAttributedString(runs: runs, alignment: alignment)
                )
                previewContainer.addSubview(tv)
                previewItems.append(.text(tv, bottomGap: 8))

            case .listItem(let kind, let depth, let runs):
                let prefix: String
                switch kind {
                case .unordered: prefix = "• "
                case .ordered(let n): prefix = "\(n). "
                case .task(let checked): prefix = checked ? "☑ " : "☐ "
                }
                var fullRuns = [InlineRun(text: prefix)]
                fullRuns.append(contentsOf: runs)
                let tv = makePreviewTextView(
                    attributedString: renderParagraphAttributedString(
                        runs: fullRuns,
                        alignment: .left,
                        indent: CGFloat(depth + 1) * 18.0
                    )
                )
                previewContainer.addSubview(tv)
                previewItems.append(.text(tv, bottomGap: 4))

            case .thematicBreak:
                let divider = NSView()
                divider.wantsLayer = true
                divider.layer?.backgroundColor = themePalette.thematicBreak.cgColor
                previewContainer.addSubview(divider)
                previewItems.append(.divider(divider, bottomGap: 10))

            case .comment(let text):
                let attr = NSAttributedString(
                    string: text,
                    attributes: [
                        .font: codeFont,
                        .foregroundColor: themePalette.htmlComment
                    ]
                )
                let tv = makePreviewTextView(attributedString: attr)
                previewContainer.addSubview(tv)
                previewItems.append(.text(tv, bottomGap: 6))
            }
        }
    }

    private func refreshPreviewTextStyles() {
        guard !parsedElements.isEmpty else { return }
        // Re-apply styled attributed strings without cancelling in-flight image loads.
        var textIdx = 0
        let textViews: [HTMLPreviewTextView] = previewItems.compactMap {
            if case .text(let tv, _) = $0 { return tv }
            return nil
        }
        for item in previewItems {
            switch item {
            case .headingRule(let ruleView, _):
                ruleView.layer?.backgroundColor = themePalette.headingRule.cgColor
            case .divider(let dividerView, _):
                dividerView.layer?.backgroundColor = themePalette.thematicBreak.cgColor
            case .text, .image:
                break
            }
        }
        for element in parsedElements {
            switch element {
            case .heading(let level, let runs, let alignment):
                if textIdx < textViews.count {
                    textViews[textIdx].textStorage?.setAttributedString(
                        renderHeadingAttributedString(level: level, runs: runs, alignment: alignment)
                    )
                    textIdx += 1
                }
            case .paragraph(let runs, let alignment):
                if textIdx < textViews.count {
                    textViews[textIdx].textStorage?.setAttributedString(
                        renderParagraphAttributedString(runs: runs, alignment: alignment)
                    )
                    textIdx += 1
                }
            case .listItem(let kind, let depth, let runs):
                if textIdx < textViews.count {
                    let prefix: String
                    switch kind {
                    case .unordered: prefix = "• "
                    case .ordered(let n): prefix = "\(n). "
                    case .task(let checked): prefix = checked ? "☑ " : "☐ "
                    }
                    var fullRuns = [InlineRun(text: prefix)]
                    fullRuns.append(contentsOf: runs)
                    textViews[textIdx].textStorage?.setAttributedString(
                        renderParagraphAttributedString(runs: fullRuns, alignment: .left, indent: CGFloat(depth + 1) * 18.0)
                    )
                    textIdx += 1
                }
            case .comment(let text):
                if textIdx < textViews.count {
                    textViews[textIdx].textStorage?.setAttributedString(
                        NSAttributedString(string: text, attributes: [.font: codeFont, .foregroundColor: themePalette.htmlComment])
                    )
                    textIdx += 1
                }
            case .image, .thematicBreak:
                break
            }
        }
    }

    private func makePreviewTextView(attributedString: NSAttributedString) -> HTMLPreviewTextView {
        let storage = NSTextStorage(attributedString: attributedString)
        let lm = NSLayoutManager()
        let tc = NSTextContainer(size: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
        tc.widthTracksTextView = true
        tc.lineFragmentPadding = 0
        lm.addTextContainer(tc)
        storage.addLayoutManager(lm)

        let tv = HTMLPreviewTextView(frame: .zero, textContainer: tc)
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.isVerticallyResizable = false
        tv.isHorizontallyResizable = false
        tv.textContainerInset = .zero
        tv.onLinkClicked = { [weak self] rawDestination in
            self?.openDestination(rawDestination)
        }
        tv.onDoubleClick = { [weak self] in
            self?.setEditingSource(true, focusEditor: true, notifyHeight: true)
        }
        return tv
    }

    private func openDestination(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let direct = URL(string: trimmed), direct.scheme != nil {
            onOpenURL?(direct)
            return
        }
        if let docURL = documentURLProvider() {
            let resolved = URL(fileURLWithPath: trimmed, relativeTo: docURL.deletingLastPathComponent()).standardizedFileURL
            onOpenURL?(resolved)
        }
    }

    private func renderHeadingAttributedString(
        level: Int,
        runs: [InlineRun],
        alignment: HTMLTextAlignment
    ) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.alignment = nsTextAlignment(alignment)
        style.lineHeightMultiple = CGFloat(editorPreferences.headingLineHeightMultiple)
        let size = CGFloat(editorPreferences.headingFontSize(level: level))
        let weight: NSFont.Weight = level <= 4 ? .bold : .semibold
        let baseFont = LeafTypography.bodyFont(family: editorPreferences.bodyFontFamily, size: size, weight: weight)
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: level >= 6 ? themePalette.secondaryText : themePalette.primaryText,
            .paragraphStyle: style
        ]
        return renderRuns(runs, baseAttrs: baseAttrs)
    }

    private func renderParagraphAttributedString(
        runs: [InlineRun],
        alignment: HTMLTextAlignment,
        indent: CGFloat = 0
    ) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.alignment = nsTextAlignment(alignment)
        style.lineHeightMultiple = CGFloat(editorPreferences.lineHeightMultiple)
        style.firstLineHeadIndent = indent
        style.headIndent = indent
        let baseFont = LeafTypography.bodyFont(
            family: editorPreferences.bodyFontFamily,
            size: CGFloat(editorPreferences.fontSize),
            weight: .regular
        )
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: themePalette.primaryText,
            .paragraphStyle: style
        ]
        return renderRuns(runs, baseAttrs: baseAttrs)
    }

    private func renderRuns(_ runs: [InlineRun], baseAttrs: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let output = NSMutableAttributedString()
        for run in runs {
            var attrs = baseAttrs
            FlowTextView.applyInlineAttributes(
                style: run.style,
                linkDestination: run.linkDestination,
                palette: themePalette,
                to: &attrs
            )
            if let destination = run.linkDestination {
                attrs[.link] = destination
            }
            output.append(NSAttributedString(string: run.text, attributes: attrs))
        }
        return output
    }

    private func nsTextAlignment(_ alignment: HTMLTextAlignment) -> NSTextAlignment {
        switch alignment {
        case .left: return .left
        case .center: return .center
        case .right: return .right
        }
    }

    private func loadImage(for entry: PreviewImageEntry) {
        let source = entry.element.source
        let documentURL = documentURLProvider()
        let scale = backingScaleProvider?() ?? window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let targetWidthPt: CGFloat
        if let widthSpec = entry.element.widthSpec {
            targetWidthPt = CGFloat(widthSpec.resolvedPoints(relativeTo: Double(editorPreferences.maxReadingWidth)))
        } else {
            targetWidthPt = CGFloat(editorPreferences.maxReadingWidth)
        }
        let maxPixelWidth = max(64, Int((targetWidthPt * scale).rounded(.up)))
        let maxPixelHeight = max(64, Int((520.0 * scale).rounded(.up)))

        entry.loadTask = Task { @MainActor [weak self, weak entry] in
            guard let self, let entry else { return }
            do {
                let decoded = try await self.pipeline.loadImage(
                    source: source,
                    assetStore: self.assetStore,
                    documentURL: documentURL,
                    targetPixelWidth: maxPixelWidth,
                    maxPixelHeight: maxPixelHeight,
                    backingScale: scale
                )
                guard !Task.isCancelled else { return }
                entry.decodedImage = decoded
                entry.imageLayer.contents = decoded.cgImage
                self.needsLayout = true
                self.onHeightChanged?(false)
            } catch {
                // Keep placeholder size quietly if offline or invalid asset path.
            }
        }
    }

    // MARK: - HTML Source Highlighting

    private func applyHighlightedHTML(_ html: String, preservingSelection: Bool) {
        isApplyingHighlight = true
        defer { isApplyingHighlight = false }

        let savedSelection = htmlTextView.selectedRange()
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = codeLineHeight
        style.maximumLineHeight = codeLineHeight
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: codeFont,
            .foregroundColor: themePalette.primaryText,
            .paragraphStyle: style
        ]
        let output = NSMutableAttributedString(string: html, attributes: baseAttrs)
        let spans = SyntaxHighlighter.highlight(code: html, language: .html)
        let totalLen = output.length
        for span in spans {
            let range = NSRange(location: span.utf16Range.lowerBound, length: span.utf16Range.count)
            guard NSMaxRange(range) <= totalLen else { continue }
            output.addAttribute(.foregroundColor, value: themePalette.syntaxColor(for: span.kind), range: range)
        }
        htmlTextView.textStorage?.setAttributedString(output)
        htmlTextView.typingAttributes = baseAttrs

        if preservingSelection {
            let loc = max(0, min(savedSelection.location, totalLen))
            let len = max(0, min(savedSelection.length, totalLen - loc))
            htmlTextView.setSelectedRange(NSRange(location: loc, length: len))
        }
        applyTemporaryOverlayAttributes()
    }

    private func applyTemporaryOverlayAttributes() {
        guard let lm = htmlTextView.layoutManager else { return }
        let totalLen = (htmlTextView.string as NSString).length
        FindHighlightStyle.applyTemporaryHighlights(
            FindHighlightSet(ranges: findMatchRanges, activeRange: activeFindMatchRange),
            to: lm,
            utf16Length: totalLen,
            clearExisting: true,
            matchColor: themePalette.findMatchFill,
            activeColor: themePalette.findActiveFill
        )
        switch crossBlockSelectionHighlight {
        case .none:
            break
        case .wholeBlock:
            if totalLen > 0 {
                lm.addTemporaryAttribute(
                    .backgroundColor,
                    value: themePalette.selectionFill,
                    forCharacterRange: NSRange(location: 0, length: totalLen)
                )
            }
        case .textRange(let range):
            let lower = max(0, min(range.lowerBound, totalLen))
            let upper = max(lower, min(range.upperBound, totalLen))
            if upper > lower {
                lm.addTemporaryAttribute(
                    .backgroundColor,
                    value: themePalette.selectionFill,
                    forCharacterRange: NSRange(location: lower, length: upper - lower)
                )
            }
        }
        htmlTextView.needsDisplay = true
    }
}

private final class FlippedHTMLPreviewContainer: NSView {
    override var isFlipped: Bool { true }
    var onDoubleClick: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        super.mouseDown(with: event)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if MarkdownFileDrop.containsMarkdownFile(sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if MarkdownFileDrop.containsMarkdownFile(sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if MarkdownFileDrop.containsMarkdownFile(sender.draggingPasteboard) {
            return enclosingEditorCanvasHost()?.handleMarkdownFileDrop(from: sender) ?? false
        }
        return super.performDragOperation(sender)
    }
}

private final class HTMLPreviewTextView: NSTextView {
    var onLinkClicked: ((String) -> Void)?
    var onDoubleClick: (() -> Void)?

    override func clicked(onLink link: Any, at charIndex: Int) {
        if let str = link as? String {
            onLinkClicked?(str)
        } else if let url = link as? URL {
            onLinkClicked?(url.absoluteString)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        super.mouseDown(with: event)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if MarkdownFileDrop.containsMarkdownFile(sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if MarkdownFileDrop.containsMarkdownFile(sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if MarkdownFileDrop.containsMarkdownFile(sender.draggingPasteboard) {
            return enclosingEditorCanvasHost()?.handleMarkdownFileDrop(from: sender) ?? false
        }
        return super.performDragOperation(sender)
    }
}
