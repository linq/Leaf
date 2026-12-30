import AppKit
import CoreGraphics
import LeafCore
import QuartzCore
import UniformTypeIdentifiers

private final class FlippedMermaidEditorBoxView: NSView {
    override var isFlipped: Bool { true }
}

/// Native AppKit Heavy Block view for fenced `mermaid` code blocks.
/// - View mode (default): shows the rendered diagram seamlessly on the canvas.
///   Single-click selects the whole block (Delete removes, Enter edits); double-click or hover Edit opens source editing.
/// - Edit mode: shows the syntax-highlighted Mermaid source editor above and a debounced live preview below.
///   Blur, Cmd+Enter, Escape, or arrow-key navigation out collapses back to View mode.
final class MermaidBlockView: NSView, HeavyBlockViewProtocol, NSTextViewDelegate {
    let blockID: BlockID
    private(set) var language: String
    private(set) var rawSource: String
    private(set) var isEditingSource: Bool = false
    private(set) var isDiagramSelected: Bool = false
    private(set) var showLineNumbers: Bool = false
    private(set) var crossBlockSelectionHighlight: BlockSelectionHighlight = .none
    private(set) var findMatchRanges: [Range<Int>] = []
    private(set) var activeFindMatchRange: Range<Int>?

    private(set) var lastValidOutput: MermaidRenderOutput?
    private(set) var latestErrorMessage: String?
    private(set) var isRendering: Bool = false

    private let renderer: any MermaidRendering
    var backingScaleProvider: (() -> CGFloat)?
    var zoomViewerPresenter: ((MermaidRenderOutput, LeafThemePalette) -> Void)?

    var onCodeChanged: ((BlockID, String) -> Void)?
    var onLanguageChanged: ((BlockID, String) -> Void)?
    var onDeleteBlock: ((BlockID) -> Void)?
    var onExitBelow: ((BlockID) -> Void)?
    var onNavigateOut: ((BlockID, CanvasNavigationDirection) -> Bool)?
    var onFocusGained: ((BlockID) -> Void)?
    var onSelectionChanged: ((BlockID, NSRange) -> Void)?
    var onComposingChanged: ((Bool) -> Void)?
    var onHeightChanged: ((Bool) -> Void)?

    weak var selectionCoordinator: (any CanvasSelectionCoordinating)? {
        didSet {
            codeTextView.selectionCoordinator = selectionCoordinator
            diagramSurfaceView.selectionCoordinator = selectionCoordinator
        }
    }

    override var isFlipped: Bool { true }
    var focusableResponderView: NSView {
        isEditingSource ? codeTextView : diagramSurfaceView
    }

    private var themePalette: LeafThemePalette = LeafTheme.palette(for: .system)
    private var editorPreferences: EditorPreferences = .default
    private var isApplyingHighlight = false
    private var lastCommittedSource: String = ""
    private var isHovered = false
    private var hoverTrackingArea: NSTrackingArea?

    private var renderTask: Task<Void, Never>?
    private var renderGeneration: Int = 0
    private var lastRenderedThemeTokens: MermaidThemeTokens?
    private var lastRenderedSource: String?
    private var activeZoomViewer: MermaidZoomViewerController?

    // Edit-mode subviews
    static let editHeaderStripHeight: CGFloat = 24
    let editHeaderStripHeight: CGFloat = MermaidBlockView.editHeaderStripHeight
    let editorBox: NSView = FlippedMermaidEditorBoxView()
    private let gutterField = NSTextField(labelWithString: "1")
    let codeTextView: CodeEditorTextView
    private var editHeader: MermaidEditHeaderControls?

    // Preview / view-mode subviews
    let diagramSurfaceView = MermaidDiagramSurfaceView()
    private let imageLayer = CALayer()
    private let placeholderLabel = NSTextField(labelWithString: "双击或按回车编写 Mermaid 图表")
    private let errorBanner = NSView()
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private var viewControls: MermaidViewHoverControls?

    /// Exposed for tests & inspection.
    var languagePopup: NSPopUpButton { ensureEditHeader().languagePopup }
    var isViewControlsVisible: Bool {
        guard let viewControls else { return false }
        return !viewControls.pill.isHidden && viewControls.pill.alphaValue > 0.01
    }

    private let editorVerticalPadding: CGFloat = 10
    private let editorPreviewGap: CGFloat = 10
    private let previewVerticalInset: CGFloat = 6
    private let debounceDelay: Duration = .milliseconds(220)

    private var codeFont: NSFont {
        NSFont.monospacedSystemFont(ofSize: CGFloat(editorPreferences.codeBlockFontSize), weight: .regular)
    }
    private var codeLineHeight: CGFloat {
        CGFloat(editorPreferences.codeBlockLineHeight)
    }

    init(
        block: Block,
        renderer: any MermaidRendering = SharedWebKitMermaidRenderer.shared
    ) {
        self.blockID = block.id
        if case .codeBlock(let lang) = block.kind {
            self.language = lang.isEmpty ? "mermaid" : lang
        } else {
            self.language = "mermaid"
        }
        self.rawSource = block.plainText
        self.renderer = renderer

        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = true
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)
        storage.addLayoutManager(layoutManager)
        self.codeTextView = CodeEditorTextView(frame: .zero, textContainer: textContainer)

        super.init(frame: NSRect(x: 0, y: 0, width: 680, height: 84))
        wantsLayer = true

        setupSubviews()
        lastCommittedSource = rawSource
        applyHighlightedText(rawSource, preservingSelection: false)
        updateModeVisibility()
        applyAppearanceColors()
        scheduleRender(debounced: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    deinit {
        MainActor.assumeIsolated {
            renderTask?.cancel()
            renderTask = nil
        }
    }

    override func removeFromSuperview() {
        renderTask?.cancel()
        renderTask = nil
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(teardownViewControlsIfIdle), object: nil)
        super.removeFromSuperview()
    }

    func teardownForRemoval() {
        renderTask?.cancel()
        renderTask = nil
        activeZoomViewer?.close()
        activeZoomViewer = nil
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(teardownViewControlsIfIdle), object: nil)
        onCodeChanged = nil
        onLanguageChanged = nil
        onDeleteBlock = nil
        onExitBelow = nil
        onNavigateOut = nil
        onFocusGained = nil
        onSelectionChanged = nil
        onComposingChanged = nil
        onHeightChanged = nil
        selectionCoordinator = nil
    }

    // MARK: - HeavyBlockViewProtocol

    func update(with block: Block) {
        if case .codeBlock(let newLang) = block.kind, newLang != language {
            language = newLang
            syncLanguagePopupSelection()
        }
        let updated = block.plainText
        guard updated != rawSource else { return }
        rawSource = updated
        lastCommittedSource = updated
        if !codeTextView.hasMarkedText() {
            applyHighlightedText(updated, preservingSelection: false)
        }
        scheduleRender(debounced: false)
        updateModeVisibility()
        needsLayout = true
    }

    func applyAppearance(palette: LeafThemePalette, preferences: EditorPreferences) {
        themePalette = palette
        editorPreferences = preferences
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.applyAppearanceColors()
            self.codeTextView.insertionPointColor = palette.caretColor
            self.codeTextView.selectedTextAttributes = [.backgroundColor: palette.selectionFill]
            if !self.codeTextView.hasMarkedText() {
                self.applyHighlightedText(self.codeTextView.string, preservingSelection: true)
            } else {
                self.updateGutter()
            }
        }
        let tokens = currentThemeTokens()
        if tokens != lastRenderedThemeTokens {
            scheduleRender(debounced: false)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.applyAppearanceColors()
            self.codeTextView.insertionPointColor = self.themePalette.caretColor
            self.codeTextView.selectedTextAttributes = [.backgroundColor: self.themePalette.selectionFill]
            if !self.codeTextView.hasMarkedText() {
                self.applyHighlightedText(self.codeTextView.string, preservingSelection: true)
            }
        }
        let tokens = currentThemeTokens()
        if tokens != lastRenderedThemeTokens {
            scheduleRender(debounced: false)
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
            utf16Length: (codeTextView.string as NSString).length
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
        let totalLen = (codeTextView.string as NSString).length
        guard totalLen > 0,
              let lm = codeTextView.layoutManager,
              let tc = codeTextView.textContainer else {
            return NSRect(x: codeTextView.frame.minX, y: editHeaderStripHeight + editorVerticalPadding, width: max(20, codeTextView.frame.width), height: codeLineHeight)
        }
        lm.ensureLayout(for: tc)
        let lower = max(0, min(range.lowerBound, totalLen))
        let upper = max(lower, min(range.upperBound, totalLen))
        let charRange = NSRange(location: lower, length: max(1, min(upper - lower, totalLen - lower)))
        let glyphRange = lm.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
        let origin = codeTextView.textContainerOrigin
        var rectInText = lm.boundingRect(forGlyphRange: glyphRange, in: tc).offsetBy(dx: origin.x, dy: origin.y)
        rectInText.size.width = max(4, rectInText.width)
        rectInText.size.height = max(codeLineHeight, rectInText.height)
        return convert(rectInText, from: codeTextView)
    }

    func nearestUTF16Offset(atViewPoint point: NSPoint) -> Int {
        let totalLen = (codeTextView.string as NSString).length
        guard totalLen > 0 else { return 0 }
        if !isEditingSource {
            return point.y >= bounds.midY ? totalLen : 0
        }
        let pointInText = codeTextView.convert(point, from: self)
        let idx = codeTextView.characterIndexForInsertion(at: pointInText)
        return max(0, min(idx, totalLen))
    }

    func focusFromAbove() {
        setEditingSource(true, focusEditor: true, notifyHeight: true)
        codeTextView.setSelectedRange(NSRange(location: 0, length: 0))
    }

    func focusFromBelow() {
        setEditingSource(true, focusEditor: true, notifyHeight: true)
        let len = (codeTextView.string as NSString).length
        codeTextView.setSelectedRange(NSRange(location: len, length: 0))
    }

    func restoreSelection(utf16Range: Range<Int>, makeFirstResponder: Bool) {
        if window != nil && (makeFirstResponder || !utf16Range.isEmpty) && !isEditingSource {
            setEditingSource(true, focusEditor: false, notifyHeight: true)
        }
        let len = (codeTextView.string as NSString).length
        let lower = max(0, min(utf16Range.lowerBound, len))
        let upper = max(lower, min(utf16Range.upperBound, len))
        isApplyingHighlight = true
        defer { isApplyingHighlight = false }
        if makeFirstResponder {
            window?.makeFirstResponder(codeTextView)
        }
        codeTextView.setSelectedRange(NSRange(location: lower, length: upper - lower))
    }

    func selectDiagram() {
        isDiagramSelected = true
        window?.makeFirstResponder(diagramSurfaceView)
        updateViewControlsVisibility()
        applyAppearanceColors()
        onFocusGained?(blockID)
    }

    func setEditingSource(_ editing: Bool, focusEditor: Bool = false, notifyHeight: Bool = true) {
        let changed = isEditingSource != editing
        isEditingSource = editing
        if editing {
            isDiagramSelected = false
        }
        updateModeVisibility()
        updateViewControlsVisibility()
        applyAppearanceColors()
        if focusEditor && editing {
            window?.makeFirstResponder(codeTextView)
        }
        needsLayout = true
        if changed && notifyHeight {
            onHeightChanged?(true)
        }
    }

    func selectLanguage(_ identifier: String) {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        language = trimmed
        syncLanguagePopupSelection()
        onLanguageChanged?(blockID, trimmed)
    }

    func setShowLineNumbers(_ visible: Bool) {
        guard showLineNumbers != visible else { return }
        showLineNumbers = visible
        editHeader?.lineNumbersButton.state = visible ? .on : .off
        editHeader?.lineNumbersButton.contentTintColor = visible ? themePalette.accent : themePalette.secondaryText
        updateGutter()
        needsLayout = true
        onHeightChanged?(true)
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
        updateViewControlsVisibility()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        updateViewControlsVisibility()
    }

    // MARK: - Layout & Sizing

    private func computeEditorBoxHeight(forWidth width: CGFloat) -> CGFloat {
        let gutterWidth: CGFloat = showLineNumbers ? 40 : 4
        let textWidth = max(120, width - gutterWidth - 20)
        codeTextView.textContainer?.containerSize = NSSize(width: textWidth, height: CGFloat.greatestFiniteMagnitude)
        if let lm = codeTextView.layoutManager, let tc = codeTextView.textContainer {
            lm.ensureLayout(for: tc)
            let usedHeight = lm.usedRect(for: tc).height
            return max(codeLineHeight + editorVerticalPadding * 2, ceil(max(usedHeight, codeLineHeight)) + editorVerticalPadding * 2)
        }
        return 56
    }

    private func resolvedDiagramDisplaySize(forWidth maxWidth: CGFloat) -> CGSize? {
        guard let output = lastValidOutput else { return nil }
        let clampedMaxWidth = max(120, maxWidth)
        let natural = output.logicalSize
        guard natural.width > 0 && natural.height > 0 else { return nil }
        // Small diagrams keep natural size (centered, never stretched); wide diagrams scale proportionally to fit reading width.
        let fitScale = min(1.0, clampedMaxWidth / natural.width)
        return CGSize(
            width: max(16, floor(natural.width * fitScale)),
            height: max(16, floor(natural.height * fitScale))
        )
    }

    private func computeErrorBannerHeight(forWidth width: CGFloat) -> CGFloat {
        guard let msg = latestErrorMessage, !msg.isEmpty else { return 0 }
        let textWidth = max(100, width - 24)
        let attr = NSAttributedString(
            string: msg,
            attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .regular)]
        )
        let rect = attr.boundingRect(
            with: NSSize(width: textWidth, height: 120),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        return max(30, ceil(rect.height) + 14)
    }

    private var isSourceEmpty: Bool {
        rawSource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func computePreviewAreaHeight(forWidth width: CGFloat) -> CGFloat {
        let innerWidth = max(120, width - 12)
        if isSourceEmpty {
            return isEditingSource ? 0 : 54
        }

        let diagramSize = resolvedDiagramDisplaySize(forWidth: innerWidth)
        let errorHeight = computeErrorBannerHeight(forWidth: innerWidth)

        if let diagramSize {
            var h = previewVerticalInset * 2 + diagramSize.height
            if errorHeight > 0 {
                h += 8 + errorHeight
            }
            return ceil(h)
        }

        if errorHeight > 0 {
            return ceil(previewVerticalInset * 2 + max(42, errorHeight))
        }

        // Initial loading state before first render returns.
        return 76
    }

    func computeRequiredHeight(forWidth width: CGFloat) -> CGFloat {
        let targetWidth = max(120, width)
        let previewHeight = computePreviewAreaHeight(forWidth: targetWidth)
        if !isEditingSource {
            return max(48, previewHeight)
        }
        let editorSectionHeight = editHeaderStripHeight + computeEditorBoxHeight(forWidth: targetWidth)
        if previewHeight > 0 {
            return ceil(editorSectionHeight + editorPreviewGap + previewHeight)
        }
        return ceil(editorSectionHeight)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if isEditingSource {
            let localPoint = convert(point, from: superview)
            if localPoint.y < editHeaderStripHeight {
                if let editHeader, editHeader.bar.frame.contains(localPoint) {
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
        var currentY: CGFloat = 0

        if isEditingSource {
            let editorHeight = computeEditorBoxHeight(forWidth: w)
            layoutEditHeader()
            editorBox.frame = NSRect(x: 0, y: editHeaderStripHeight, width: w, height: editorHeight)

            let gutterWidth: CGFloat = showLineNumbers ? 40 : 4
            gutterField.isHidden = !showLineNumbers
            if showLineNumbers {
                gutterField.frame = NSRect(
                    x: 4,
                    y: editorVerticalPadding,
                    width: gutterWidth - 12,
                    height: max(20, editorHeight - editorVerticalPadding * 2)
                )
            }
            codeTextView.frame = NSRect(
                x: gutterWidth,
                y: 0,
                width: max(120, w - gutterWidth - 4),
                height: editorHeight
            )
            codeTextView.textContainer?.containerSize = NSSize(
                width: max(120, codeTextView.frame.width - 16),
                height: CGFloat.greatestFiniteMagnitude
            )
            currentY = editHeaderStripHeight + editorHeight + editorPreviewGap
        }

        let previewHeight = max(0, bounds.height - currentY)
        diagramSurfaceView.frame = NSRect(x: 0, y: currentY, width: w, height: previewHeight)

        let innerWidth = max(120, w - 12)
        let errorHeight = computeErrorBannerHeight(forWidth: innerWidth)

        if isSourceEmpty {
            imageLayer.isHidden = true
            errorBanner.isHidden = true
            placeholderLabel.isHidden = isEditingSource
            if !isEditingSource {
                placeholderLabel.sizeToFit()
                let lw = min(w - 24, ceil(placeholderLabel.frame.width))
                let lh = ceil(placeholderLabel.frame.height)
                placeholderLabel.frame = NSRect(
                    x: floor((w - lw) / 2),
                    y: floor((previewHeight - lh) / 2),
                    width: lw,
                    height: lh
                )
            }
        } else if let displaySize = resolvedDiagramDisplaySize(forWidth: innerWidth) {
            placeholderLabel.isHidden = true
            imageLayer.isHidden = false
            let imgX = floor((w - displaySize.width) / 2)
            let imgY = previewVerticalInset
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageLayer.frame = CGRect(x: imgX, y: imgY, width: displaySize.width, height: displaySize.height)
            imageLayer.opacity = (latestErrorMessage != nil) ? 0.42 : 1.0
            CATransaction.commit()

            if errorHeight > 0 {
                errorBanner.isHidden = false
                errorBanner.frame = NSRect(
                    x: 6,
                    y: imgY + displaySize.height + 8,
                    width: innerWidth,
                    height: errorHeight
                )
                errorLabel.frame = NSRect(x: 10, y: 6, width: max(60, innerWidth - 20), height: max(16, errorHeight - 12))
            } else {
                errorBanner.isHidden = true
            }
        } else if errorHeight > 0 {
            imageLayer.isHidden = true
            placeholderLabel.isHidden = true
            errorBanner.isHidden = false
            errorBanner.frame = NSRect(
                x: 6,
                y: previewVerticalInset,
                width: innerWidth,
                height: max(42, errorHeight)
            )
            errorLabel.frame = NSRect(x: 10, y: 8, width: max(60, innerWidth - 20), height: max(20, errorBanner.frame.height - 16))
        } else {
            imageLayer.isHidden = true
            errorBanner.isHidden = true
            placeholderLabel.isHidden = false
            placeholderLabel.stringValue = "正在渲染 Mermaid 图表…"
            placeholderLabel.sizeToFit()
            let lw = min(w - 24, ceil(placeholderLabel.frame.width))
            let lh = ceil(placeholderLabel.frame.height)
            placeholderLabel.frame = NSRect(
                x: floor((w - lw) / 2),
                y: floor((previewHeight - lh) / 2),
                width: lw,
                height: lh
            )
        }

        layoutViewControls()
    }

    // MARK: - NSTextViewDelegate

    func textDidChange(_ notification: Notification) {
        guard !isApplyingHighlight else { return }
        if codeTextView.selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            return
        }
        let code = codeTextView.string
        if codeTextView.hasMarkedText() {
            updateGutter()
            onHeightChanged?(true)
            return
        }
        commitSourceIfChanged(code)
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !isApplyingHighlight && !codeTextView.isSettingMarkedText && !codeTextView.hasMarkedText() else { return }
        if codeTextView.selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            return
        }
        onSelectionChanged?(blockID, codeTextView.selectedRange())
    }

    private func commitSourceIfChanged(_ code: String) {
        rawSource = code
        applyHighlightedText(code, preservingSelection: true)
        if code != lastCommittedSource {
            lastCommittedSource = code
            onCodeChanged?(blockID, code)
        }
        onSelectionChanged?(blockID, codeTextView.selectedRange())
        scheduleRender(debounced: true)
        onHeightChanged?(true)
    }

    // MARK: - Rendering Pipeline

    private func currentThemeTokens() -> MermaidThemeTokens {
        MermaidThemeTokens.from(palette: themePalette, appearance: effectiveAppearance)
    }

    func scheduleRender(debounced: Bool) {
        renderTask?.cancel()
        renderGeneration &+= 1
        let generation = renderGeneration
        let sourceSnapshot = rawSource
        let trimmed = sourceSnapshot.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.isEmpty {
            lastValidOutput = nil
            latestErrorMessage = nil
            isRendering = false
            placeholderLabel.stringValue = "双击或按回车编写 Mermaid 图表"
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageLayer.contents = nil
            CATransaction.commit()
            needsLayout = true
            onHeightChanged?(true)
            return
        }

        let tokens = currentThemeTokens()
        let scale = backingScaleProvider?() ?? window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let preferredWidth = max(480, bounds.width > 120 ? bounds.width : CGFloat(editorPreferences.maxReadingWidth))

        if lastRenderedSource == trimmed && lastRenderedThemeTokens == tokens && lastValidOutput != nil && latestErrorMessage == nil {
            return
        }

        isRendering = true
        let delay = debounced ? debounceDelay : nil
        renderTask = Task { @MainActor [weak self] in
            if let delay {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
            }
            guard let self, !Task.isCancelled, self.renderGeneration == generation else { return }

            do {
                let output = try await self.renderer.render(
                    source: trimmed,
                    theme: tokens,
                    scale: scale,
                    preferredWidth: preferredWidth
                )
                guard !Task.isCancelled, self.renderGeneration == generation else { return }
                self.lastValidOutput = output
                self.lastRenderedSource = trimmed
                self.lastRenderedThemeTokens = tokens
                self.latestErrorMessage = nil
                self.isRendering = false
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.imageLayer.contents = output.image
                self.imageLayer.contentsScale = output.scale
                self.imageLayer.opacity = 1.0
                CATransaction.commit()
                self.updateViewControlsEnabledState()
                self.applyAppearanceColors()
                self.needsLayout = true
                self.onHeightChanged?(false)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.renderGeneration == generation else { return }
                self.isRendering = false
                self.latestErrorMessage = error.localizedDescription
                self.errorLabel.stringValue = error.localizedDescription
                self.applyAppearanceColors()
                self.needsLayout = true
                self.onHeightChanged?(false)
            }
        }
    }

    // MARK: - Subview Setup

    private func setupSubviews() {
        // Edit mode container
        editorBox.wantsLayer = true
        editorBox.layer?.cornerRadius = 3
        editorBox.layer?.borderWidth = 1
        addSubview(editorBox)

        gutterField.font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
        gutterField.textColor = NSColor.tertiaryLabelColor
        gutterField.alignment = .right
        gutterField.isSelectable = false
        gutterField.maximumNumberOfLines = 0
        editorBox.addSubview(gutterField)

        codeTextView.delegate = self
        codeTextView.isRichText = false
        codeTextView.isEditable = true
        codeTextView.isSelectable = true
        codeTextView.allowsUndo = false
        codeTextView.drawsBackground = false
        codeTextView.isVerticallyResizable = false
        codeTextView.isHorizontallyResizable = false
        codeTextView.isAutomaticQuoteSubstitutionEnabled = false
        codeTextView.isAutomaticDashSubstitutionEnabled = false
        codeTextView.isAutomaticTextReplacementEnabled = false
        codeTextView.isAutomaticSpellingCorrectionEnabled = false
        codeTextView.textContainerInset = NSSize(width: 8, height: editorVerticalPadding)
        codeTextView.onCommandEnter = { [weak self] in
            guard let self else { return }
            self.setEditingSource(false, focusEditor: false, notifyHeight: true)
            self.onExitBelow?(self.blockID)
        }
        codeTextView.onDeleteEmptyBlock = { [weak self] in
            guard let self else { return }
            self.onDeleteBlock?(self.blockID)
        }
        codeTextView.onNavigateOut = { [weak self] direction in
            guard let self else { return false }
            self.setEditingSource(false, focusEditor: false, notifyHeight: true)
            return self.onNavigateOut?(self.blockID, direction) ?? false
        }
        codeTextView.onFocusGained = { [weak self] in
            guard let self else { return }
            self.onFocusGained?(self.blockID)
        }
        codeTextView.onFocusLost = { [weak self] in
            guard let self else { return }
            // Defer one runloop tick so clicking the language popup / line-numbers / Done button doesn't tear down before firing.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isEditingSource else { return }
                let firstResponderView = self.window?.firstResponder as? NSView
                if !self.isFocusInsideEditArea(firstResponderView) && self.findMatchRanges.isEmpty {
                    self.setEditingSource(false, focusEditor: false, notifyHeight: true)
                }
            }
        }
        codeTextView.onComposingChanged = { [weak self] composing in
            self?.onComposingChanged?(composing)
        }
        codeTextView.onCompositionCommitted = { [weak self] in
            guard let self, !self.isApplyingHighlight else { return }
            self.commitSourceIfChanged(self.codeTextView.string)
        }
        editorBox.addSubview(codeTextView)

        // Diagram surface (preview + view-mode responder)
        diagramSurfaceView.wantsLayer = true
        diagramSurfaceView.layer?.cornerRadius = 4
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.magnificationFilter = .trilinear
        imageLayer.minificationFilter = .trilinear
        diagramSurfaceView.layer?.addSublayer(imageLayer)

        placeholderLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        placeholderLabel.alignment = .center
        placeholderLabel.isSelectable = false
        diagramSurfaceView.addSubview(placeholderLabel)

        errorBanner.wantsLayer = true
        errorBanner.layer?.cornerRadius = 4
        errorBanner.layer?.borderWidth = 1
        errorBanner.isHidden = true
        errorLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        errorLabel.isSelectable = true
        errorLabel.maximumNumberOfLines = 4
        errorBanner.addSubview(errorLabel)
        diagramSurfaceView.addSubview(errorBanner)

        diagramSurfaceView.onSingleClick = { [weak self] in
            guard let self, !self.isEditingSource else { return }
            self.selectDiagram()
        }
        diagramSurfaceView.onDoubleClick = { [weak self] in
            guard let self, !self.isEditingSource else { return }
            self.setEditingSource(true, focusEditor: true, notifyHeight: true)
        }
        diagramSurfaceView.onBecomeSelected = { [weak self] in
            guard let self else { return }
            self.isDiagramSelected = true
            self.updateViewControlsVisibility()
            self.applyAppearanceColors()
            self.onFocusGained?(self.blockID)
        }
        diagramSurfaceView.onResignSelected = { [weak self] in
            guard let self else { return }
            self.isDiagramSelected = false
            self.updateViewControlsVisibility()
            self.applyAppearanceColors()
        }
        diagramSurfaceView.onRequestEdit = { [weak self] in
            self?.setEditingSource(true, focusEditor: true, notifyHeight: true)
        }
        diagramSurfaceView.onDeleteBlock = { [weak self] in
            guard let self else { return }
            self.onDeleteBlock?(self.blockID)
        }
        diagramSurfaceView.onExitBelow = { [weak self] in
            guard let self else { return }
            self.onExitBelow?(self.blockID)
        }
        diagramSurfaceView.onNavigateOut = { [weak self] direction in
            guard let self else { return false }
            return self.onNavigateOut?(self.blockID, direction) ?? false
        }
        diagramSurfaceView.contextMenuProvider = { [weak self] in
            self?.makeContextMenu()
        }
        addSubview(diagramSurfaceView)
    }

    override func cancelOperation(_ sender: Any?) {
        if isEditingSource {
            setEditingSource(false, focusEditor: false, notifyHeight: true)
            selectDiagram()
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isEditingSource && event.isEscape && window?.firstResponder === codeTextView && !codeTextView.hasMarkedText() {
            setEditingSource(false, focusEditor: false, notifyHeight: true)
            selectDiagram()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private func isFocusInsideEditArea(_ view: NSView?) -> Bool {
        guard let view else { return false }
        if view.isDescendant(of: editorBox) {
            return true
        }
        if let editHeader {
            for control in [editHeader.bar, editHeader.languagePopup, editHeader.lineNumbersButton, editHeader.doneButton] as [NSView] {
                if view.isDescendant(of: control) {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - Lazy Edit Header Controls

    private func ensureEditHeader() -> MermaidEditHeaderControls {
        if let editHeader {
            return editHeader
        }
        let controls = MermaidEditHeaderControls()
        editHeader = controls

        controls.bar.wantsLayer = true
        controls.bar.layer?.cornerRadius = 5
        controls.bar.layer?.borderWidth = 0.75
        addSubview(controls.bar)

        controls.languagePopup.isBordered = false
        controls.languagePopup.controlSize = .small
        controls.languagePopup.font = NSFont.monospacedSystemFont(ofSize: 11.0, weight: .regular)
        controls.languagePopup.menu?.removeAllItems()
        for lang in SyntaxLanguage.allCases {
            let item = NSMenuItem(title: lang.displayName, action: nil, keyEquivalent: "")
            item.representedObject = lang.canonicalIdentifier
            controls.languagePopup.menu?.addItem(item)
        }
        syncLanguagePopupSelection()
        controls.languagePopup.target = self
        controls.languagePopup.action = #selector(languagePopupChanged(_:))
        addSubview(controls.languagePopup)

        controls.lineNumbersButton.setButtonType(.pushOnPushOff)
        controls.lineNumbersButton.bezelStyle = .recessed
        controls.lineNumbersButton.controlSize = .small
        controls.lineNumbersButton.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        controls.lineNumbersButton.toolTip = "切换行号"
        controls.lineNumbersButton.state = showLineNumbers ? .on : .off
        controls.lineNumbersButton.target = self
        controls.lineNumbersButton.action = #selector(lineNumbersToggled(_:))
        addSubview(controls.lineNumbersButton)

        controls.doneButton.bezelStyle = .recessed
        controls.doneButton.controlSize = .small
        controls.doneButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        controls.doneButton.toolTip = "完成编辑 (Esc)"
        controls.doneButton.target = self
        controls.doneButton.action = #selector(doneEditingClicked)
        addSubview(controls.doneButton)

        applyAppearanceColors()
        layoutEditHeader()
        return controls
    }

    private func teardownEditHeader() {
        guard let editHeader else { return }
        for view in [editHeader.bar, editHeader.languagePopup, editHeader.lineNumbersButton, editHeader.doneButton] as [NSView] {
            view.removeFromSuperview()
        }
        self.editHeader = nil
    }

    private func layoutEditHeader() {
        guard let editHeader else { return }
        let w = bounds.width
        let barHeight: CGFloat = 22
        editHeader.doneButton.sizeToFit()
        let doneWidth = max(36, ceil(editHeader.doneButton.frame.width) + 8)
        editHeader.doneButton.frame = NSRect(x: max(4, w - doneWidth - 4), y: 0, width: doneWidth, height: barHeight)

        let popupWidth: CGFloat = 100
        editHeader.languagePopup.frame = NSRect(
            x: max(4, editHeader.doneButton.frame.minX - popupWidth - 4),
            y: 0,
            width: popupWidth,
            height: barHeight
        )

        editHeader.lineNumbersButton.sizeToFit()
        let lnWidth = max(22, ceil(editHeader.lineNumbersButton.frame.width) + 6)
        editHeader.lineNumbersButton.frame = NSRect(
            x: max(4, editHeader.languagePopup.frame.minX - lnWidth - 4),
            y: 0,
            width: lnWidth,
            height: barHeight
        )

        let pillMinX = max(0, editHeader.lineNumbersButton.frame.minX - 4)
        let pillWidth = min(w - pillMinX, editHeader.doneButton.frame.maxX - pillMinX + 4)
        editHeader.bar.frame = NSRect(x: pillMinX, y: 0, width: pillWidth, height: barHeight)
    }

    private func syncLanguagePopupSelection() {
        guard let popup = editHeader?.languagePopup else { return }
        let resolved = SyntaxLanguage.resolve(language)
        if let match = popup.itemArray.first(where: { ($0.representedObject as? String) == resolved.canonicalIdentifier }) {
            popup.select(match)
        }
    }

    // MARK: - Lazy View-Mode Hover Controls

    private func ensureViewControls() -> MermaidViewHoverControls {
        if let viewControls {
            return viewControls
        }
        let controls = MermaidViewHoverControls()
        viewControls = controls

        controls.pill.wantsLayer = true
        controls.pill.layer?.cornerRadius = 6
        controls.pill.layer?.borderWidth = 0.75
        addSubview(controls.pill)

        configureHoverIconButton(controls.editButton, symbol: "pencil", toolTip: "编辑 Mermaid 源码", action: #selector(editButtonClicked))
        configureHoverIconButton(controls.zoomButton, symbol: "arrow.up.left.and.arrow.down.right", toolTip: "放大查看", action: #selector(zoomButtonClicked))
        configureHoverIconButton(controls.exportButton, symbol: "square.and.arrow.up", toolTip: "复制或导出图表", action: #selector(exportButtonClicked(_:)))

        controls.pill.addSubview(controls.editButton)
        controls.pill.addSubview(controls.zoomButton)
        controls.pill.addSubview(controls.exportButton)

        updateViewControlsEnabledState()
        applyAppearanceColors()
        layoutViewControls()
        return controls
    }

    private func configureHoverIconButton(_ button: NSButton, symbol: String, toolTip: String, action: Selector) {
        button.bezelStyle = .recessed
        button.isBordered = false
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: toolTip)
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .medium)
        button.toolTip = toolTip
        button.target = self
        button.action = action
    }

    private func layoutViewControls() {
        guard let viewControls else { return }
        let btnSize: CGFloat = 24
        let gap: CGFloat = 2
        let padX: CGFloat = 4
        let pillW = padX * 2 + btnSize * 3 + gap * 2
        let pillH: CGFloat = 26
        let topY = diagramSurfaceView.frame.minY + 6
        viewControls.pill.frame = NSRect(x: max(6, bounds.width - pillW - 6), y: topY, width: pillW, height: pillH)
        viewControls.editButton.frame = NSRect(x: padX, y: 1, width: btnSize, height: btnSize)
        viewControls.zoomButton.frame = NSRect(x: padX + btnSize + gap, y: 1, width: btnSize, height: btnSize)
        viewControls.exportButton.frame = NSRect(x: padX + (btnSize + gap) * 2, y: 1, width: btnSize, height: btnSize)
    }

    private func updateViewControlsVisibility() {
        let shouldShow = !isEditingSource && (isHovered || isDiagramSelected)
        if shouldShow {
            NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(teardownViewControlsIfIdle), object: nil)
            let controls = ensureViewControls()
            controls.pill.isHidden = false
            controls.pill.alphaValue = 1.0
            updateViewControlsEnabledState()
            layoutViewControls()
        } else if let viewControls {
            viewControls.pill.isHidden = true
            viewControls.pill.alphaValue = 0.0
            perform(#selector(teardownViewControlsIfIdle), with: nil, afterDelay: 1.0, inModes: [.default])
        }
    }

    private func updateViewControlsEnabledState() {
        guard let viewControls else { return }
        let hasOutput = lastValidOutput != nil
        viewControls.zoomButton.isEnabled = hasOutput
        viewControls.zoomButton.alphaValue = hasOutput ? 1.0 : 0.4
    }

    @objc private func teardownViewControlsIfIdle() {
        guard isEditingSource || !(isHovered || isDiagramSelected), let viewControls else { return }
        viewControls.pill.removeFromSuperview()
        self.viewControls = nil
    }

    // MARK: - Mode & Appearance

    private func updateModeVisibility() {
        editorBox.isHidden = !isEditingSource
        if isEditingSource {
            _ = ensureEditHeader()
            if let viewControls {
                viewControls.pill.isHidden = true
            }
        } else {
            teardownEditHeader()
        }
        diagramSurfaceView.isHidden = isEditingSource && isSourceEmpty
    }

    private func applyAppearanceColors() {
        let isCrossSelected = crossBlockSelectionHighlight != .none

        editorBox.layer?.backgroundColor = themePalette.codeBlockBackground.cgColor
        editorBox.layer?.borderColor = (isCrossSelected ? themePalette.accent : themePalette.codeBlockBorder).cgColor
        editorBox.layer?.borderWidth = isCrossSelected ? 1.5 : 1.0

        if let editHeader {
            editHeader.bar.layer?.backgroundColor = themePalette.codeBlockBackground.withAlphaComponent(0.94).cgColor
            editHeader.bar.layer?.borderColor = themePalette.codeBlockBorder.cgColor
            editHeader.lineNumbersButton.contentTintColor = showLineNumbers ? themePalette.accent : themePalette.secondaryText
            editHeader.doneButton.contentTintColor = themePalette.accent
        }

        if isCrossSelected {
            diagramSurfaceView.layer?.borderWidth = 1.5
            diagramSurfaceView.layer?.borderColor = themePalette.accent.cgColor
            diagramSurfaceView.layer?.backgroundColor = themePalette.selectionFill.withAlphaComponent(0.28).cgColor
        } else if !isEditingSource && isDiagramSelected {
            diagramSurfaceView.layer?.borderWidth = 1.5
            diagramSurfaceView.layer?.borderColor = themePalette.accent.cgColor
            diagramSurfaceView.layer?.backgroundColor = NSColor.clear.cgColor
        } else if !isEditingSource && isSourceEmpty {
            diagramSurfaceView.layer?.borderWidth = 1.0
            diagramSurfaceView.layer?.borderColor = themePalette.codeBlockBorder.cgColor
            diagramSurfaceView.layer?.backgroundColor = themePalette.codeBlockBackground.withAlphaComponent(0.55).cgColor
        } else {
            diagramSurfaceView.layer?.borderWidth = 0
            diagramSurfaceView.layer?.borderColor = NSColor.clear.cgColor
            diagramSurfaceView.layer?.backgroundColor = NSColor.clear.cgColor
        }

        placeholderLabel.textColor = themePalette.secondaryText

        let errorTint = NSColor.systemRed
        errorBanner.layer?.backgroundColor = errorTint.withAlphaComponent(0.08).cgColor
        errorBanner.layer?.borderColor = errorTint.withAlphaComponent(0.35).cgColor
        errorLabel.textColor = themePalette.primaryText

        if let viewControls {
            viewControls.pill.layer?.backgroundColor = themePalette.elevatedSurfaceBackground.cgColor
            viewControls.pill.layer?.borderColor = themePalette.codeBlockBorder.cgColor
            viewControls.editButton.contentTintColor = themePalette.primaryText
            viewControls.zoomButton.contentTintColor = themePalette.primaryText
            viewControls.exportButton.contentTintColor = themePalette.primaryText
        }
    }

    // MARK: - Syntax Highlighting & Overlays

    private func applyHighlightedText(_ code: String, preservingSelection: Bool) {
        isApplyingHighlight = true
        defer { isApplyingHighlight = false }

        let savedSelection = codeTextView.selectedRange()
        let attributed = makeHighlightedAttributedString(for: code)
        codeTextView.textStorage?.setAttributedString(attributed)
        codeTextView.typingAttributes = baseCodeAttributes()

        if preservingSelection {
            let totalLen = (code as NSString).length
            let loc = max(0, min(savedSelection.location, totalLen))
            let len = max(0, min(savedSelection.length, totalLen - loc))
            codeTextView.setSelectedRange(NSRange(location: loc, length: len))
        }
        applyTemporaryOverlayAttributes()
        updateGutter()
    }

    private func baseCodeAttributes() -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = codeLineHeight
        style.maximumLineHeight = codeLineHeight
        return [
            .font: codeFont,
            .foregroundColor: themePalette.primaryText,
            .paragraphStyle: style
        ]
    }

    private func makeHighlightedAttributedString(for code: String) -> NSAttributedString {
        let baseAttrs = baseCodeAttributes()
        let output = NSMutableAttributedString(string: code, attributes: baseAttrs)
        let spans = SyntaxHighlighter.highlight(code: code, language: .mermaid)
        let totalLen = output.length

        for span in spans {
            let range = NSRange(location: span.utf16Range.lowerBound, length: span.utf16Range.count)
            guard NSMaxRange(range) <= totalLen else { continue }
            output.addAttribute(.foregroundColor, value: themePalette.syntaxColor(for: span.kind), range: range)
            if span.kind == .keyword {
                output.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: codeFont.pointSize, weight: .medium), range: range)
            }
        }
        return output
    }

    private func applyTemporaryOverlayAttributes() {
        guard let lm = codeTextView.layoutManager else { return }
        let totalLen = (codeTextView.string as NSString).length
        let fullRange = NSRange(location: 0, length: totalLen)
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
                lm.addTemporaryAttribute(.backgroundColor, value: themePalette.selectionFill, forCharacterRange: fullRange)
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
        codeTextView.needsDisplay = true
    }

    private func updateGutter() {
        let lineCount = max(1, codeTextView.string.split(separator: "\n", omittingEmptySubsequences: false).count)
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        style.minimumLineHeight = codeLineHeight
        style.maximumLineHeight = codeLineHeight
        let text = (1...lineCount).map(String.init).joined(separator: "\n")
        let gutterSize = max(10.5, codeFont.pointSize - 1.0)
        gutterField.attributedStringValue = NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: gutterSize, weight: .regular),
                .foregroundColor: themePalette.tertiaryText,
                .paragraphStyle: style
            ]
        )
        gutterField.isHidden = !showLineNumbers
    }

    // MARK: - Actions (Edit / Zoom / Copy / Export)

    @objc private func languagePopupChanged(_ sender: NSPopUpButton) {
        let identifier = (sender.selectedItem?.representedObject as? String) ?? ""
        selectLanguage(identifier)
    }

    @objc private func lineNumbersToggled(_ sender: NSButton) {
        setShowLineNumbers(sender.state == .on)
    }

    @objc private func doneEditingClicked() {
        setEditingSource(false, focusEditor: false, notifyHeight: true)
        selectDiagram()
    }

    @objc private func editButtonClicked() {
        setEditingSource(true, focusEditor: true, notifyHeight: true)
    }

    @objc private func zoomButtonClicked() {
        openZoomViewer()
    }

    @objc private func exportButtonClicked(_ sender: NSButton) {
        let menu = makeExportMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    func openZoomViewer() {
        guard let output = lastValidOutput else { return }
        if let presenter = zoomViewerPresenter {
            presenter(output, themePalette)
            return
        }
        activeZoomViewer?.close()
        let controller = MermaidZoomViewerController(
            output: output,
            palette: themePalette,
            parentWindow: window,
            onCopyPNG: { [weak self] in _ = self?.copyDiagramAsPNG() },
            onExportPNG: { [weak self] in self?.exportDiagramAsPNG() },
            onExportSVG: { [weak self] in self?.exportDiagramAsSVG() }
        )
        controller.onClose = { [weak self] in
            self?.activeZoomViewer = nil
        }
        activeZoomViewer = controller
        controller.present()
    }

    private func makeExportMenu() -> NSMenu {
        let menu = NSMenu()
        let hasOutput = lastValidOutput != nil

        let copyPNG = NSMenuItem(title: "复制为 PNG", action: #selector(copyPNGMenuAction), keyEquivalent: "")
        copyPNG.target = self
        copyPNG.isEnabled = hasOutput
        menu.addItem(copyPNG)

        let copySVG = NSMenuItem(title: "复制为 SVG", action: #selector(copySVGMenuAction), keyEquivalent: "")
        copySVG.target = self
        copySVG.isEnabled = hasOutput
        menu.addItem(copySVG)

        menu.addItem(.separator())

        let exportPNG = NSMenuItem(title: "导出为 PNG…", action: #selector(exportPNGMenuAction), keyEquivalent: "")
        exportPNG.target = self
        exportPNG.isEnabled = hasOutput
        menu.addItem(exportPNG)

        let exportSVG = NSMenuItem(title: "导出为 SVG…", action: #selector(exportSVGMenuAction), keyEquivalent: "")
        exportSVG.target = self
        exportSVG.isEnabled = hasOutput
        menu.addItem(exportSVG)

        menu.addItem(.separator())

        let copySource = NSMenuItem(title: "复制 Mermaid 源码", action: #selector(copySourceMenuAction), keyEquivalent: "")
        copySource.target = self
        menu.addItem(copySource)

        return menu
    }

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        let editItem = NSMenuItem(title: "编辑 Mermaid 源码", action: #selector(editButtonClicked), keyEquivalent: "")
        editItem.target = self
        menu.addItem(editItem)

        let zoomItem = NSMenuItem(title: "放大查看", action: #selector(zoomButtonClicked), keyEquivalent: "")
        zoomItem.target = self
        zoomItem.isEnabled = lastValidOutput != nil
        menu.addItem(zoomItem)

        menu.addItem(.separator())
        for item in makeExportMenu().items {
            item.menu?.removeItem(item)
            menu.addItem(item)
        }
        return menu
    }

    @discardableResult
    func copyDiagramAsPNG(to pasteboard: NSPasteboard = .general) -> Bool {
        guard let pngData = makeExportPNGData() else { return false }
        pasteboard.clearContents()
        pasteboard.setData(pngData, forType: .png)
        if let image = NSImage(data: pngData), let tiff = image.tiffRepresentation {
            pasteboard.setData(tiff, forType: .tiff)
        }
        return true
    }

    @discardableResult
    func copyDiagramAsSVG(to pasteboard: NSPasteboard = .general) -> Bool {
        guard let svg = makeExportSVGString() else { return false }
        pasteboard.clearContents()
        pasteboard.setString(svg, forType: .string)
        if let svgData = svg.data(using: .utf8) {
            pasteboard.setData(svgData, forType: NSPasteboard.PasteboardType("public.svg-image"))
        }
        return true
    }

    func makeExportPNGData() -> Data? {
        guard let output = lastValidOutput else { return nil }
        var resolvedBG = themePalette.canvasBackground
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolvedBG = self.themePalette.canvasBackground.usingColorSpace(.sRGB) ?? self.themePalette.canvasBackground
        }
        return renderer.exportPNGData(from: output, backgroundColor: resolvedBG, padding: 16)
    }

    func makeExportSVGString() -> String? {
        guard let output = lastValidOutput else { return nil }
        return renderer.sanitizedSVG(from: output.svg)
    }

    func exportDiagramAsPNG() {
        guard let data = makeExportPNGData() else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "diagram.png"
        panel.canCreateDirectories = true
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            try? data.write(to: url, options: .atomic)
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            completion(panel.runModal())
        }
    }

    func exportDiagramAsSVG() {
        guard let svg = makeExportSVGString(), let data = svg.data(using: .utf8) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.svg]
        panel.nameFieldStringValue = "diagram.svg"
        panel.canCreateDirectories = true
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            try? data.write(to: url, options: .atomic)
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            completion(panel.runModal())
        }
    }

    @objc private func copyPNGMenuAction() { _ = copyDiagramAsPNG() }
    @objc private func copySVGMenuAction() { _ = copyDiagramAsSVG() }
    @objc private func exportPNGMenuAction() { exportDiagramAsPNG() }
    @objc private func exportSVGMenuAction() { exportDiagramAsSVG() }
    @objc private func copySourceMenuAction() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(rawSource, forType: .string)
    }
}

// MARK: - Diagram Surface Responder View (Option 2: single-click select, double-click/Enter edit)

final class MermaidDiagramSurfaceView: NSView {
    var onSingleClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    var onBecomeSelected: (() -> Void)?
    var onResignSelected: (() -> Void)?
    var onRequestEdit: (() -> Void)?
    var onDeleteBlock: (() -> Void)?
    var onExitBelow: (() -> Void)?
    var onNavigateOut: ((CanvasNavigationDirection) -> Bool)?
    var contextMenuProvider: (() -> NSMenu?)?
    weak var selectionCoordinator: (any CanvasSelectionCoordinating)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            onBecomeSelected?()
        }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok {
            onResignSelected?()
        }
        return ok
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        if event.clickCount == 1 && selectionCoordinator?.handleMouseDownForDragSelection(event) == true {
            return
        }
        onSingleClick?()
    }

    override func mouseDragged(with event: NSEvent) {
        if let coordinator = selectionCoordinator {
            coordinator.handleMouseDraggedForDragSelection(event)
            return
        }
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if let coordinator = selectionCoordinator {
            let wasSimpleClick = coordinator.handleMouseUpForDragSelection(event)
            if wasSimpleClick && !coordinator.hasCanvasCrossSegmentSelection {
                onSingleClick?()
            }
            return
        }
        super.mouseUp(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuProvider?()
    }

    override func keyDown(with event: NSEvent) {
        if event.isCommandReturn {
            onExitBelow?()
            return
        }
        interpretKeyEvents([event])
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.isCommandReturn && window?.firstResponder === self {
            onExitBelow?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func insertNewline(_ sender: Any?) {
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.insertParagraphBreakOverCrossBlockSelection()
            return
        }
        onRequestEdit?()
    }

    override func insertText(_ insertString: Any) {
        guard selectionCoordinator?.hasCanvasCrossSegmentSelection == true else { return }
        if let text = insertString as? String, !text.isEmpty {
            selectionCoordinator?.replaceCrossBlockSelection(with: text)
        } else if let attributed = insertString as? NSAttributedString, !attributed.string.isEmpty {
            selectionCoordinator?.replaceCrossBlockSelection(with: attributed.string)
        }
    }

    override func deleteBackward(_ sender: Any?) {
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.deleteCrossBlockSelection()
            return
        }
        onDeleteBlock?()
    }

    override func deleteForward(_ sender: Any?) {
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.deleteCrossBlockSelection()
            return
        }
        onDeleteBlock?()
    }

    override func selectAll(_ sender: Any?) {
        selectionCoordinator?.selectAllDocument()
    }

    @objc func copy(_ sender: Any?) {
        _ = selectionCoordinator?.copySelectionToClipboard()
    }

    @objc func cut(_ sender: Any?) {
        _ = selectionCoordinator?.cutSelectionToClipboard()
    }

    @objc func paste(_ sender: Any?) {
        _ = selectionCoordinator?.pasteFromClipboard(asPlainText: false)
    }

    override func moveUp(_ sender: Any?) {
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.collapseCrossBlockSelection(toStart: true)
            return
        }
        _ = onNavigateOut?(.up)
    }

    override func moveDown(_ sender: Any?) {
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.collapseCrossBlockSelection(toStart: false)
            return
        }
        _ = onNavigateOut?(.down)
    }

    override func moveLeft(_ sender: Any?) {
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.collapseCrossBlockSelection(toStart: true)
            return
        }
        _ = onNavigateOut?(.up)
    }

    override func moveRight(_ sender: Any?) {
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.collapseCrossBlockSelection(toStart: false)
            return
        }
        _ = onNavigateOut?(.down)
    }

    override func moveUpAndModifySelection(_ sender: Any?) {
        selectionCoordinator?.extendSelectionVertically(.up)
    }

    override func moveDownAndModifySelection(_ sender: Any?) {
        selectionCoordinator?.extendSelectionVertically(.down)
    }
}

@MainActor
private final class MermaidEditHeaderControls {
    let bar = NSView()
    let languagePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let lineNumbersButton = NSButton(title: "#", target: nil, action: nil)
    let doneButton = NSButton(title: "完成", target: nil, action: nil)
}

@MainActor
private final class MermaidViewHoverControls {
    let pill = NSView()
    let editButton = NSButton()
    let zoomButton = NSButton()
    let exportButton = NSButton()
}
