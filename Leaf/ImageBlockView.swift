import AppKit
import CoreGraphics
import LeafCore
import QuartzCore

enum ImageLoadState: Equatable {
    case idle
    case loading
    case loaded(decodedPixelSize: CGSize, intrinsicPixelSize: CGSize)
    case failed(String)
}

/// Standalone native AppKit Heavy Block view rendering local and remote images via ImageIO downsampling,
/// with selection ring, floating edge context micro-bar, error placeholder, and keyboard traversal.
final class ImageBlockView: NSView, HeavyBlockViewProtocol {
    let blockID: BlockID
    private(set) var imageData: ImageData
    private(set) var loadState: ImageLoadState = .idle
    private(set) var decodedImage: DecodedImage?
    private(set) var intrinsicPixelSize: CGSize?
    private(set) var isNearViewport: Bool = true
    private(set) var isSelected: Bool = false
    private(set) var isCrossBlockSelected: Bool = false
    private(set) var isPopoverPresented: Bool = false

    private let pipeline: ImageAssetPipeline
    private let assetStore: any AssetStore
    private let documentURLProvider: () -> URL?
    var backingScaleProvider: (() -> CGFloat)?
    var reduceMotionProvider: (() -> Bool)?

    var onUpdateImage: ((BlockID, ImageData) -> Void)?
    var onDeleteBlock: ((BlockID) -> Void)?
    var onExitBelow: ((BlockID) -> Void)?
    var onNavigateOut: ((BlockID, CanvasNavigationDirection) -> Bool)?
    var onFocusGained: ((BlockID) -> Void)?
    var onHeightChanged: ((Bool) -> Void)?
    var onRequestEditPopover: ((ImageBlockView, NSRect) -> Void)?
    weak var selectionCoordinator: (any CanvasSelectionCoordinating)?

    private var loadTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private var lastContentWidth: CGFloat = 680
    private var lastRequestedPixelWidth: Int = 0
    private var lastRequestedPixelHeight: Int = 0
    private var themePalette: LeafThemePalette = LeafTheme.palette(for: .system)

    private let imageFrameView = NSView()
    private let imageLayer = CALayer()
    private let crossBlockSelectionOverlay = CALayer()
    private let spinner = NSProgressIndicator()
    private let statusIconView = NSImageView()
    private let statusTitleLabel = NSTextField(labelWithString: "")
    private let statusDetailLabel = NSTextField(labelWithString: "")
    private let retryButton = NSButton(title: "Retry", target: nil, action: nil)
    private let captionLabel = NSTextField(labelWithString: "")

    let microBar = NSView()
    private var scaleButtons: [(scale: Double, button: NSButton)] = []
    private lazy var editButton = NSButton()
    private lazy var deleteButton = NSButton()

    private static let verticalInset: CGFloat = 8
    private static let defaultLoadingHeight: CGFloat = 176
    private static let defaultFailedHeight: CGFloat = 128
    static let maxRenderedImageHeight: CGFloat = 560
    private static let captionHeight: CGFloat = 20
    private static let captionGap: CGFloat = 6

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    var focusableResponderView: NSView { self }

    var renderedCGImage: CGImage? {
        decodedImage?.cgImage
    }

    var isMicroBarVisible: Bool {
        !microBar.isHidden && microBar.alphaValue > 0.01
    }

    init(
        block: Block,
        pipeline: ImageAssetPipeline,
        assetStore: any AssetStore,
        documentURLProvider: @escaping () -> URL?
    ) {
        self.blockID = block.id
        if case .image(let data) = block.kind {
            self.imageData = data
        } else {
            self.imageData = ImageData(source: "")
        }
        self.pipeline = pipeline
        self.assetStore = assetStore
        self.documentURLProvider = documentURLProvider

        super.init(frame: NSRect(x: 0, y: 0, width: 680, height: Self.defaultLoadingHeight + Self.verticalInset * 2))
        wantsLayer = true

        setupSubviews()
        microBar.isHidden = true
        updateCaption()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    deinit {
        loadTask?.cancel()
    }

    override func removeFromSuperview() {
        cancelPendingLoad()
        super.removeFromSuperview()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            reloadImageIfNeeded(forContentWidth: bounds.width > 0 ? bounds.width : lastContentWidth)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        reloadImageIfNeeded(forContentWidth: bounds.width > 0 ? bounds.width : lastContentWidth)
    }

    func applyAppearance(palette: LeafThemePalette, preferences: EditorPreferences) {
        themePalette = palette
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.applyAppearanceColors()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.applyAppearanceColors()
        }
    }

    // MARK: - HeavyBlockViewProtocol

    func update(with block: Block) {
        guard case .image(let updated) = block.kind else { return }
        let sourceChanged = updated.source != imageData.source
        let scaleChanged = abs(updated.scale - imageData.scale) > 0.0001
        let altChanged = updated.altText != imageData.altText

        imageData = updated

        if altChanged {
            updateCaption()
        }
        if scaleChanged {
            updateMicroBarSelectionState()
        }
        if sourceChanged {
            decodedImage = nil
            intrinsicPixelSize = nil
            imageLayer.contents = nil
            loadState = .idle
            lastRequestedPixelWidth = 0
            lastRequestedPixelHeight = 0
        }
        if sourceChanged || scaleChanged {
            reloadImageIfNeeded(forContentWidth: bounds.width > 0 ? bounds.width : lastContentWidth)
            needsLayout = true
            onHeightChanged?(true)
        } else if altChanged {
            needsLayout = true
            onHeightChanged?(false)
        }
    }

    func computeRequiredHeight(forWidth width: CGFloat) -> CGFloat {
        let effectiveWidth = max(120, width)
        lastContentWidth = effectiveWidth
        let imageSize = computeImageFrameSize(forContentWidth: effectiveWidth)
        let extraCaption: CGFloat = imageData.altText.isEmpty ? 0 : (Self.captionGap + Self.captionHeight)
        return ceil(imageSize.height + extraCaption + Self.verticalInset * 2)
    }

    func focusFromAbove() {
        selectImage()
    }

    func focusFromBelow() {
        selectImage()
    }

    // MARK: - Public Interaction Entrypoints

    func selectImage() {
        window?.makeFirstResponder(self)
        setSelected(true, animated: true)
        onFocusGained?(blockID)
    }

    func setPopoverPresented(_ presented: Bool) {
        isPopoverPresented = presented
        updateMicroBarVisibility(animated: true)
        applyAppearanceColors()
    }

    func setCrossBlockSelection(_ highlight: BlockSelectionHighlight) {
        setCrossBlockSelected(highlight == .wholeBlock)
    }

    func setCrossBlockSelected(_ selected: Bool) {
        guard isCrossBlockSelected != selected else { return }
        isCrossBlockSelected = selected
        updateMicroBarVisibility(animated: false)
        applyAppearanceColors()
    }

    func applyScalePreset(_ scale: Double) {
        let clamped = ImageData.clampedScale(scale)
        guard abs(clamped - imageData.scale) > 0.0001 else { return }
        var updated = imageData
        updated.scale = clamped
        onUpdateImage?(blockID, updated)
    }

    func openPropertiesPopover() {
        let anchor = microBar.isHidden ? imageFrameView.frame : microBar.frame
        onRequestEditPopover?(self, anchor)
    }

    func retryLoad() {
        pipeline.cache.removeEntries(forSource: imageData.source)
        decodedImage = nil
        intrinsicPixelSize = nil
        imageLayer.contents = nil
        loadState = .idle
        lastRequestedPixelWidth = 0
        lastRequestedPixelHeight = 0
        reloadImageIfNeeded(forContentWidth: bounds.width > 0 ? bounds.width : lastContentWidth, force: true)
    }

    /// Attaches or releases the Core Animation bitmap contents based on viewport proximity so off-screen
    /// images never force Core Animation backing uploads or pin bitmaps evicted from the LRU cache.
    func setNearViewport(_ near: Bool) {
        guard isNearViewport != near else { return }
        isNearViewport = near
        if near {
            restoreImageLayerIfLoaded()
        } else {
            decodedImage = nil
            imageLayer.contents = nil
        }
    }

    func teardownForRemoval() {
        cancelPendingLoad()
        decodedImage = nil
        intrinsicPixelSize = nil
        imageLayer.contents = nil
        onUpdateImage = nil
        onDeleteBlock = nil
        onExitBelow = nil
        onNavigateOut = nil
        onFocusGained = nil
        onHeightChanged = nil
        onRequestEditPopover = nil
        backingScaleProvider = nil
        reduceMotionProvider = nil
        selectionCoordinator = nil
    }

    func cancelPendingLoad() {
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        if loadState == .loading {
            transitionLoadState(to: .idle)
        }
    }

    // MARK: - Layout

    override func layout() {
        super.layout()
        let contentWidth = max(120, bounds.width)
        lastContentWidth = contentWidth

        let imageSize = computeImageFrameSize(forContentWidth: contentWidth)
        let imageX = floor((contentWidth - imageSize.width) / 2.0)
        let imageY = Self.verticalInset
        let imageFrame = NSRect(x: imageX, y: imageY, width: imageSize.width, height: imageSize.height)
        imageFrameView.frame = imageFrame
        imageLayer.frame = imageFrameView.bounds
        crossBlockSelectionOverlay.frame = imageFrameView.bounds

        layoutStatusOverlays(in: imageFrame.size)
        layoutCaption(below: imageFrame, contentWidth: contentWidth)
        if microBar.superview != nil {
            layoutMicroBar(relativeTo: imageFrame, contentWidth: contentWidth)
        }

        reloadImageIfNeeded(forContentWidth: contentWidth)
    }

    private func computeImageFrameSize(forContentWidth contentWidth: CGFloat) -> CGSize {
        let scale = CGFloat(ImageData.clampedScale(imageData.scale))
        let maxScaledWidth = max(80, floor(contentWidth * scale))

        if let intrinsic = decodedImage?.intrinsicPixelSize ?? intrinsicPixelSize {
            let backingScale = resolvedBackingScale()
            if intrinsic.width > 0 && intrinsic.height > 0 {
                let naturalPointsWidth = intrinsic.width / max(1.0, backingScale)
                let targetWidth = min(maxScaledWidth, max(80, floor(naturalPointsWidth * scale)))
                let aspect = intrinsic.width / intrinsic.height
                let rawHeight = targetWidth / max(0.05, aspect)
                if rawHeight > Self.maxRenderedImageHeight {
                    let clampedHeight = Self.maxRenderedImageHeight
                    let adjustedWidth = max(80, floor(clampedHeight * aspect))
                    return CGSize(width: min(targetWidth, adjustedWidth), height: clampedHeight)
                }
                return CGSize(width: targetWidth, height: max(48, ceil(rawHeight)))
            }
        }

        switch loadState {
        case .failed:
            return CGSize(width: min(contentWidth, max(240, maxScaledWidth)), height: Self.defaultFailedHeight)
        case .idle, .loading, .loaded:
            return CGSize(width: max(180, maxScaledWidth), height: Self.defaultLoadingHeight)
        }
    }

    private func layoutStatusOverlays(in frameSize: CGSize) {
        let spinnerSize: CGFloat = 20
        spinner.frame = NSRect(
            x: floor((frameSize.width - spinnerSize) / 2),
            y: floor((frameSize.height - spinnerSize) / 2),
            width: spinnerSize,
            height: spinnerSize
        )

        let iconSize: CGFloat = 24
        let topY = max(14, floor((frameSize.height - 86) / 2))
        statusIconView.frame = NSRect(
            x: floor((frameSize.width - iconSize) / 2),
            y: topY,
            width: iconSize,
            height: iconSize
        )
        let labelWidth = max(80, frameSize.width - 28)
        statusTitleLabel.frame = NSRect(x: 14, y: topY + iconSize + 6, width: labelWidth, height: 18)
        statusDetailLabel.frame = NSRect(x: 14, y: topY + iconSize + 25, width: labelWidth, height: 16)

        retryButton.sizeToFit()
        let retryWidth = max(62, retryButton.frame.width + 10)
        retryButton.frame = NSRect(
            x: floor((frameSize.width - retryWidth) / 2),
            y: topY + iconSize + 46,
            width: retryWidth,
            height: 22
        )
    }

    private func layoutCaption(below imageFrame: NSRect, contentWidth: CGFloat) {
        if imageData.altText.isEmpty {
            captionLabel.isHidden = true
        } else {
            captionLabel.isHidden = false
            captionLabel.frame = NSRect(
                x: 8,
                y: imageFrame.maxY + Self.captionGap,
                width: max(80, contentWidth - 16),
                height: Self.captionHeight
            )
        }
    }

    private func layoutMicroBar(relativeTo imageFrame: NSRect, contentWidth: CGFloat) {
        let barHeight: CGFloat = 28
        var cursorX: CGFloat = 6
        let buttonHeight: CGFloat = 22
        let buttonY = floor((barHeight - buttonHeight) / 2)

        for entry in scaleButtons {
            let width: CGFloat = 38
            entry.button.frame = NSRect(x: cursorX, y: buttonY, width: width, height: buttonHeight)
            cursorX += width + 2
        }

        cursorX += 4
        editButton.frame = NSRect(x: cursorX, y: buttonY, width: 26, height: buttonHeight)
        cursorX += 28
        deleteButton.frame = NSRect(x: cursorX, y: buttonY, width: 26, height: buttonHeight)
        cursorX += 30

        let barWidth = cursorX
        let desiredX = imageFrame.maxX - barWidth - 8
        let clampedX = max(4, min(desiredX, contentWidth - barWidth - 4))
        let barY = imageFrame.minY + 8
        microBar.frame = NSRect(x: clampedX, y: barY, width: barWidth, height: barHeight)
    }

    // MARK: - ImageIO Async Loading & Cancellation

    private func resolvedBackingScale() -> CGFloat {
        if let override = backingScaleProvider?() {
            return max(1.0, override)
        }
        return max(1.0, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
    }

    private func targetPixelBounds(forContentWidth contentWidth: CGFloat) -> (width: Int, height: Int) {
        let scale = CGFloat(ImageData.clampedScale(imageData.scale))
        let displayPointWidth = max(80, floor(contentWidth * scale))
        let backingScale = resolvedBackingScale()
        let pixelWidth = max(1, Int(ceil(displayPointWidth * backingScale)))
        let pixelHeight = max(1, Int(ceil(Self.maxRenderedImageHeight * backingScale)))
        return (pixelWidth, pixelHeight)
    }

    private func reloadImageIfNeeded(forContentWidth contentWidth: CGFloat, force: Bool = false) {
        let pixelBounds = targetPixelBounds(forContentWidth: contentWidth)
        let source = imageData.source.trimmingCharacters(in: .whitespacesAndNewlines)

        if source.isEmpty {
            cancelPendingLoad()
            lastRequestedPixelWidth = pixelBounds.width
            lastRequestedPixelHeight = pixelBounds.height
            decodedImage = nil
            intrinsicPixelSize = nil
            imageLayer.contents = nil
            transitionLoadState(to: .failed(ImageAssetError.emptySource.localizedDescription))
            return
        }

        if !force
            && pixelBounds.width == lastRequestedPixelWidth
            && pixelBounds.height == lastRequestedPixelHeight {
            switch loadState {
            case .loading, .loaded, .failed:
                return
            case .idle:
                break
            }
        }

        lastRequestedPixelWidth = pixelBounds.width
        lastRequestedPixelHeight = pixelBounds.height
        let docURL = documentURLProvider()
        let backingScale = resolvedBackingScale()

        // Synchronous zero-flicker cache fast path.
        if let cached = pipeline.cachedImage(
            source: source,
            documentURL: docURL,
            targetPixelWidth: pixelBounds.width,
            maxPixelHeight: pixelBounds.height,
            backingScale: backingScale
        ) {
            cancelPendingLoad()
            applyLoadedImage(cached)
            return
        }

        cancelPendingLoad()
        let generation = loadGeneration
        transitionLoadState(to: .loading)

        let pipeline = self.pipeline
        let assetStore = self.assetStore

        loadTask = Task { @MainActor [weak self] in
            do {
                let decoded = try await pipeline.loadImage(
                    source: source,
                    assetStore: assetStore,
                    documentURL: docURL,
                    targetPixelWidth: pixelBounds.width,
                    maxPixelHeight: pixelBounds.height,
                    backingScale: backingScale
                )
                guard let self, !Task.isCancelled, self.loadGeneration == generation else { return }
                self.loadTask = nil
                self.applyLoadedImage(decoded)
            } catch is CancellationError {
                guard let self, self.loadGeneration == generation else { return }
                self.loadTask = nil
                if self.loadState == .loading {
                    self.transitionLoadState(to: .idle)
                }
            } catch {
                guard let self, !Task.isCancelled, self.loadGeneration == generation else { return }
                self.loadTask = nil
                self.decodedImage = nil
                self.intrinsicPixelSize = nil
                self.imageLayer.contents = nil
                self.transitionLoadState(to: .failed(error.localizedDescription))
                self.needsLayout = true
                self.onHeightChanged?(false)
            }
        }
    }

    private func restoreImageLayerIfLoaded() {
        guard case .loaded = loadState, imageLayer.contents == nil else { return }
        let source = imageData.source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else { return }
        let width = bounds.width > 0 ? bounds.width : lastContentWidth
        let pixelBounds = targetPixelBounds(forContentWidth: width)
        if let cached = pipeline.cachedImage(
            source: source,
            documentURL: documentURLProvider(),
            targetPixelWidth: pixelBounds.width,
            maxPixelHeight: pixelBounds.height,
            backingScale: resolvedBackingScale()
        ) {
            decodedImage = cached
            imageLayer.contents = cached.cgImage
        } else {
            loadState = .idle
            reloadImageIfNeeded(forContentWidth: width, force: true)
        }
    }

    private func applyLoadedImage(_ decoded: DecodedImage) {
        let previousHeight = bounds.height
        intrinsicPixelSize = decoded.intrinsicPixelSize
        if isNearViewport {
            decodedImage = decoded
            imageLayer.contents = decoded.cgImage
        } else {
            decodedImage = nil
            imageLayer.contents = nil
        }
        transitionLoadState(to: .loaded(
            decodedPixelSize: decoded.decodedPixelSize,
            intrinsicPixelSize: decoded.intrinsicPixelSize
        ))
        needsLayout = true
        let nextHeight = computeRequiredHeight(forWidth: lastContentWidth)
        if abs(nextHeight - previousHeight) > 1.0 {
            onHeightChanged?(isNearViewport)
        }
    }

    private func transitionLoadState(to newState: ImageLoadState) {
        loadState = newState
        switch newState {
        case .idle:
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            statusIconView.isHidden = true
            statusTitleLabel.isHidden = true
            statusDetailLabel.isHidden = true
            retryButton.isHidden = true

        case .loading:
            spinner.isHidden = false
            spinner.startAnimation(nil)
            statusIconView.isHidden = true
            statusTitleLabel.isHidden = true
            statusDetailLabel.isHidden = true
            retryButton.isHidden = true

        case .loaded:
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            statusIconView.isHidden = true
            statusTitleLabel.isHidden = true
            statusDetailLabel.isHidden = true
            retryButton.isHidden = true

        case .failed(let message):
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            statusIconView.image = NSImage(
                systemSymbolName: "photo.badge.exclamationmark",
                accessibilityDescription: "Image failed to load"
            )
            statusIconView.isHidden = false
            statusTitleLabel.isHidden = false
            statusDetailLabel.isHidden = false
            retryButton.isHidden = false
            statusTitleLabel.stringValue = imageData.altText.isEmpty
                ? (imageData.source.isEmpty ? "Missing Image" : imageData.source)
                : imageData.altText
            statusDetailLabel.stringValue = message
        }
        applyAppearanceColors()
    }

    // MARK: - Responder & Keyboard Traversal

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            setSelected(true, animated: true)
            onFocusGained?(blockID)
        }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok {
            setSelected(false, animated: true)
        }
        return ok
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if !microBar.isHidden && microBar.frame.contains(point) {
            super.mouseDown(with: event)
            return
        }
        if event.clickCount == 1 && selectionCoordinator?.handleMouseDownForDragSelection(event) == true {
            return
        }
        selectImage()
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
            if wasSimpleClick && !isCrossBlockSelected {
                selectImage()
            }
            return
        }
        super.mouseUp(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.isCommandReturn {
            onExitBelow?(blockID)
            return
        }
        interpretKeyEvents([event])
    }

    override func insertText(_ insertString: Any) {
        guard selectionCoordinator?.hasCanvasCrossSegmentSelection == true else { return }
        if let text = insertString as? String, !text.isEmpty {
            selectionCoordinator?.replaceCrossBlockSelection(with: text)
        } else if let attributed = insertString as? NSAttributedString, !attributed.string.isEmpty {
            selectionCoordinator?.replaceCrossBlockSelection(with: attributed.string)
        }
    }

    override func selectAll(_ sender: Any?) {
        selectionCoordinator?.selectAllDocument()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.isCommandReturn, window?.firstResponder === self {
            onExitBelow?(blockID)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func moveUp(_ sender: Any?) {
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.collapseCrossBlockSelection(toStart: true)
            return
        }
        _ = onNavigateOut?(blockID, .up)
    }

    override func moveDown(_ sender: Any?) {
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.collapseCrossBlockSelection(toStart: false)
            return
        }
        _ = onNavigateOut?(blockID, .down)
    }

    override func moveLeft(_ sender: Any?) {
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.collapseCrossBlockSelection(toStart: true)
            return
        }
        _ = onNavigateOut?(blockID, .up)
    }

    override func moveRight(_ sender: Any?) {
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.collapseCrossBlockSelection(toStart: false)
            return
        }
        _ = onNavigateOut?(blockID, .down)
    }

    override func moveUpAndModifySelection(_ sender: Any?) {
        selectionCoordinator?.extendSelectionVertically(.up)
    }

    override func moveDownAndModifySelection(_ sender: Any?) {
        selectionCoordinator?.extendSelectionVertically(.down)
    }

    override func insertNewline(_ sender: Any?) {
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.insertParagraphBreakOverCrossBlockSelection()
            return
        }
        onExitBelow?(blockID)
    }

    override func deleteBackward(_ sender: Any?) {
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.deleteCrossBlockSelection()
            return
        }
        onDeleteBlock?(blockID)
    }

    override func deleteForward(_ sender: Any?) {
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.deleteCrossBlockSelection()
            return
        }
        onDeleteBlock?(blockID)
    }

    // MARK: - Setup & Styling

    private func setupSubviews() {
        imageFrameView.wantsLayer = true
        imageFrameView.layer?.cornerRadius = 8
        imageFrameView.layer?.masksToBounds = true
        imageFrameView.layer?.borderWidth = 1
        addSubview(imageFrameView)

        imageLayer.contentsGravity = .resizeAspect
        imageFrameView.layer?.addSublayer(imageLayer)

        crossBlockSelectionOverlay.isHidden = true
        crossBlockSelectionOverlay.zPosition = 10
        imageFrameView.layer?.addSublayer(crossBlockSelectionOverlay)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        imageFrameView.addSubview(spinner)

        statusIconView.contentTintColor = .secondaryLabelColor
        statusIconView.isHidden = true
        imageFrameView.addSubview(statusIconView)

        statusTitleLabel.alignment = .center
        statusTitleLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        statusTitleLabel.textColor = .labelColor
        statusTitleLabel.lineBreakMode = .byTruncatingMiddle
        statusTitleLabel.isHidden = true
        imageFrameView.addSubview(statusTitleLabel)

        statusDetailLabel.alignment = .center
        statusDetailLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        statusDetailLabel.textColor = .secondaryLabelColor
        statusDetailLabel.lineBreakMode = .byTruncatingTail
        statusDetailLabel.isHidden = true
        imageFrameView.addSubview(statusDetailLabel)

        retryButton.bezelStyle = .rounded
        retryButton.controlSize = .small
        retryButton.target = self
        retryButton.action = #selector(retryClicked)
        retryButton.isHidden = true
        imageFrameView.addSubview(retryButton)

        captionLabel.alignment = .center
        captionLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        captionLabel.textColor = .secondaryLabelColor
        captionLabel.lineBreakMode = .byTruncatingTail
        addSubview(captionLabel)

        applyAppearanceColors()
    }

    private func setupMicroBar() {
        microBar.wantsLayer = true
        microBar.layer?.cornerRadius = 7
        microBar.layer?.borderWidth = 1
        microBar.isHidden = true
        microBar.alphaValue = 0

        for preset in ImageData.scalePresets {
            let label = ImageData.scalePercentLabel(for: preset)
            let button = NSButton(title: label, target: self, action: #selector(scalePresetClicked(_:)))
            button.isBordered = false
            button.wantsLayer = true
            button.layer?.cornerRadius = 4.5
            button.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            button.tag = Int((preset * 100).rounded())
            button.toolTip = "Scale to \(label)"
            microBar.addSubview(button)
            scaleButtons.append((preset, button))
        }

        configureIconButton(
            editButton,
            symbolName: "slider.horizontal.3",
            tooltip: "Edit Image Alt, Path, and Scale",
            action: #selector(editPropertiesClicked)
        )
        microBar.addSubview(editButton)

        configureIconButton(
            deleteButton,
            symbolName: "trash",
            tooltip: "Delete Image",
            action: #selector(deleteImageClicked),
            tintColor: .systemRed
        )
        microBar.addSubview(deleteButton)

        addSubview(microBar)
        applyAppearanceColors()
    }

    private func configureIconButton(
        _ button: NSButton,
        symbolName: String,
        tooltip: String,
        action: Selector,
        tintColor: NSColor = .labelColor
    ) {
        button.title = ""
        button.isBordered = false
        button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip)
        button.imagePosition = .imageOnly
        button.contentTintColor = tintColor
        button.toolTip = tooltip
        button.target = self
        button.action = action
    }

    private func updateCaption() {
        captionLabel.stringValue = imageData.altText
        captionLabel.isHidden = imageData.altText.isEmpty
    }

    private func setSelected(_ selected: Bool, animated: Bool) {
        isSelected = selected
        applyAppearanceColors()
        updateMicroBarVisibility(animated: animated)
    }

    private func updateMicroBarSelectionState() {
        for (preset, button) in scaleButtons {
            let active = ImageData.matchesPreset(imageData.scale, preset: preset)
            button.contentTintColor = active ? themePalette.accent : themePalette.secondaryText
            button.layer?.backgroundColor = active
                ? themePalette.accent.withAlphaComponent(0.16).cgColor
                : NSColor.clear.cgColor
        }
    }

    private func updateMicroBarVisibility(animated: Bool) {
        let shouldShow = (isSelected || isPopoverPresented) && !isCrossBlockSelected
        // Scrolling mounts image views even if their controls are never used.
        if microBar.superview == nil {
            guard shouldShow else { return }
            setupMicroBar()
            layoutMicroBar(relativeTo: imageFrameView.frame, contentWidth: max(120, bounds.width))
        }
        let reduceMotion = reduceMotionProvider?() ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if shouldShow {
            microBar.isHidden = false
            if animated && !reduceMotion {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = LeafMotion.compactDuration
                    microBar.animator().alphaValue = 1.0
                }
            } else {
                microBar.alphaValue = 1.0
            }
        } else {
            if animated && !reduceMotion {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = LeafMotion.dismissDuration
                    microBar.animator().alphaValue = 0.0
                }, completionHandler: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, (!self.isSelected && !self.isPopoverPresented) || self.isCrossBlockSelected else { return }
                        self.microBar.isHidden = true
                    }
                })
            } else {
                microBar.alphaValue = 0.0
                microBar.isHidden = true
            }
        }
    }

    private func applyAppearanceColors() {
        let highlighted = isSelected || isPopoverPresented || isCrossBlockSelected
        switch loadState {
        case .loaded:
            imageFrameView.layer?.backgroundColor = NSColor.clear.cgColor
        case .idle, .loading, .failed:
            imageFrameView.layer?.backgroundColor = themePalette.surfaceBackground.cgColor
        }
        imageFrameView.layer?.borderWidth = highlighted ? 2.0 : 1.0
        imageFrameView.layer?.borderColor = highlighted
            ? themePalette.accent.cgColor
            : themePalette.subtleBorder.cgColor
        crossBlockSelectionOverlay.isHidden = !isCrossBlockSelected
        crossBlockSelectionOverlay.backgroundColor = themePalette.selectionFill.withAlphaComponent(0.35).cgColor

        statusIconView.contentTintColor = themePalette.secondaryText
        statusTitleLabel.textColor = themePalette.primaryText
        statusDetailLabel.textColor = themePalette.secondaryText
        captionLabel.textColor = themePalette.secondaryText
        guard microBar.superview != nil else { return }
        editButton.contentTintColor = themePalette.primaryText

        microBar.layer?.backgroundColor = themePalette.elevatedSurfaceBackground.cgColor
        microBar.layer?.borderColor = themePalette.border.cgColor
        updateMicroBarSelectionState()
    }

    // MARK: - Actions

    @objc private func scalePresetClicked(_ sender: NSButton) {
        let scale = Double(sender.tag) / 100.0
        applyScalePreset(scale)
    }

    @objc private func editPropertiesClicked() {
        openPropertiesPopover()
    }

    @objc private func deleteImageClicked() {
        onDeleteBlock?(blockID)
    }

    @objc private func retryClicked() {
        retryLoad()
    }
}
