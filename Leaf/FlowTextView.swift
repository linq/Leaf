import AppKit
import CoreText
import LeafCore

// MARK: - Block Descriptor & Decoration Geometry

extension NSAttributedString.Key {
    static let leafBlockDescriptor = NSAttributedString.Key("dev.leaf.blockDescriptor")
    static let leafInlineCode = NSAttributedString.Key("dev.leaf.inlineCode")
    static let leafLinkDestination = NSAttributedString.Key("dev.leaf.linkDestination")
}

final class FlowBlockDescriptor: NSObject, Sendable {
    let blockID: BlockID
    let kind: BlockKind

    init(blockID: BlockID, kind: BlockKind) {
        self.blockID = blockID
        self.kind = kind
    }
}

struct BlockDecorationGeometry {
    let blockID: BlockID
    let kind: BlockKind
    let fragmentFrame: CGRect
    let renderingSurfaceBounds: CGRect
    let firstLineTextMinX: CGFloat
    let firstLineBounds: CGRect
    let lastLineBounds: CGRect
    let decorationRects: [CGRect]
    let taskCheckboxHitRect: CGRect?
}

// MARK: - Custom TextKit 2 Layout Fragment (Blockquotes, Nested Lists, Task Checkboxes)

final class LeafTextLayoutFragment: NSTextLayoutFragment {
    private enum RenderedDecoration {
        case none
        case blockquoteBars([CGRect])
        case unorderedBullet(CGRect, depth: Int)
        case orderedNumber(rect: CGRect, text: NSAttributedString, baseline: CGPoint)
        case taskCheckbox(box: CGRect, hitRect: CGRect, checked: Bool)

        var rects: [CGRect] {
            switch self {
            case .none:
                return []
            case .blockquoteBars(let rects):
                return rects
            case .unorderedBullet(let rect, _):
                return [rect]
            case .orderedNumber(let rect, _, _):
                return [rect]
            case .taskCheckbox(let box, _, _):
                return [box]
            }
        }

        var checkboxHitRect: CGRect? {
            if case .taskCheckbox(_, let hitRect, _) = self {
                return hitRect
            }
            return nil
        }
    }

    private struct FragmentEntry {
        let descriptor: FlowBlockDescriptor
        let firstLine: NSTextLineFragment
        let lastLine: NSTextLineFragment
        let effectiveTextLeftX: CGFloat
        let decoration: RenderedDecoration
    }

    weak var ownerTextView: FlowTextView?

    override var renderingSurfaceBounds: CGRect {
        var bounds = super.renderingSurfaceBounds
        // Expand leftward so gutter decorations drawn left of layoutFragmentFrame.origin.x are never clipped,
        // and slightly rightward so trailing inline code pill padding is never clipped.
        let leftAllowance = max(96.0, layoutFragmentFrame.origin.x + 24.0)
        let rightAllowance: CGFloat = 10.0
        bounds.origin.x -= leftAllowance
        bounds.size.width += leftAllowance + rightAllowance
        return bounds
    }

    func resolvedDescriptor() -> FlowBlockDescriptor? {
        if let paragraph = textElement as? NSTextParagraph {
            let attr = paragraph.attributedString
            if attr.length > 0,
               let descriptor = attr.attribute(.leafBlockDescriptor, at: 0, effectiveRange: nil) as? FlowBlockDescriptor {
                return descriptor
            }
        }
        let owner = ownerTextView
        return MainActor.assumeIsolated {
            owner?.trailingEmptyBlockDescriptor()
        }
    }

    func decorationGeometries(textContainerOrigin: CGPoint) -> [BlockDecorationGeometry] {
        let viewOrigin = CGPoint(
            x: layoutFragmentFrame.origin.x + textContainerOrigin.x,
            y: layoutFragmentFrame.origin.y + textContainerOrigin.y
        )
        return buildEntries(origin: viewOrigin).map { entry in
            let firstBounds = entry.firstLine.typographicBounds.offsetBy(dx: viewOrigin.x, dy: viewOrigin.y)
            let lastBounds = entry.lastLine.typographicBounds.offsetBy(dx: viewOrigin.x, dy: viewOrigin.y)
            return BlockDecorationGeometry(
                blockID: entry.descriptor.blockID,
                kind: entry.descriptor.kind,
                fragmentFrame: layoutFragmentFrame,
                renderingSurfaceBounds: renderingSurfaceBounds,
                firstLineTextMinX: entry.effectiveTextLeftX,
                firstLineBounds: firstBounds,
                lastLineBounds: lastBounds,
                decorationRects: entry.decoration.rects,
                taskCheckboxHitRect: entry.decoration.checkboxHitRect
            )
        }
    }

    private func resolvedAppearanceContext() -> (palette: LeafThemePalette, preferences: EditorPreferences) {
        let owner = ownerTextView
        return MainActor.assumeIsolated {
            (
                owner?.themePalette ?? LeafTheme.palette(for: .system),
                owner?.editorPreferences ?? .default
            )
        }
    }

    override func draw(at point: CGPoint, in context: CGContext) {
        let appearance = resolvedAppearanceContext()
        for entry in buildEntries(origin: point) {
            context.saveGState()
            draw(entry.decoration, palette: appearance.palette, in: context)
            context.restoreGState()
        }

        let codePills = inlineCodePillRects(origin: point)
        if !codePills.isEmpty {
            context.saveGState()
            let fillColor = appearance.palette.inlineCodeFill.cgColor
            let strokeColor = appearance.palette.inlineCodeBorder.cgColor
            context.setFillColor(fillColor)
            context.setStrokeColor(strokeColor)
            context.setLineWidth(0.75)
            for rect in codePills {
                let path = CGPath(roundedRect: rect, cornerWidth: 4.5, cornerHeight: 4.5, transform: nil)
                context.addPath(path)
                context.drawPath(using: .fillStroke)
            }
            context.restoreGState()
        }

        super.draw(at: point, in: context)
    }

    func inlineCodePillRects(origin: CGPoint) -> [CGRect] {
        guard let paragraph = textElement as? NSTextParagraph else { return [] }
        let attr = paragraph.attributedString
        guard attr.length > 0 else { return [] }

        var rects: [CGRect] = []
        attr.enumerateAttribute(
            .leafInlineCode,
            in: NSRange(location: 0, length: attr.length),
            options: []
        ) { value, range, _ in
            guard (value as? Bool) == true, range.length > 0 else { return }
            let codeEnd = NSMaxRange(range)
            for line in textLineFragments {
                let lineRange = line.characterRange
                guard lineRange.length > 0 else { continue }
                let lineEnd = NSMaxRange(lineRange)
                let overlapStart = max(range.location, lineRange.location)
                let overlapEnd = min(codeEnd, lineEnd)
                guard overlapStart < overlapEnd else { continue }

                let localStart = overlapStart - lineRange.location
                let localEnd = overlapEnd - lineRange.location
                let startX = line.locationForCharacter(at: localStart).x
                var endX = line.locationForCharacter(at: localEnd).x
                if localEnd == lineRange.length && endX <= startX + 0.5 {
                    endX = line.typographicBounds.maxX
                }
                let minX = min(startX, endX)
                let width = abs(endX - startX)
                guard width > 0.5 else { continue }

                let lineBounds = line.typographicBounds
                let verticalInset = min(2.0, lineBounds.height * 0.1)
                let pillRect = CGRect(
                    x: origin.x + minX - 3.0,
                    y: origin.y + lineBounds.minY + verticalInset,
                    width: width + 6.0,
                    height: max(12.0, lineBounds.height - verticalInset * 2.0)
                )
                rects.append(pillRect)
            }
        }
        return rects
    }

    private func buildEntries(origin: CGPoint) -> [FragmentEntry] {
        guard let descriptor = resolvedDescriptor(), !textLineFragments.isEmpty else {
            return []
        }

        let trailingDescriptor = trailingExtraLineDescriptor()
        let contentLinesEnd = trailingDescriptor != nil ? textLineFragments.count - 1 : textLineFragments.count
        var entries: [FragmentEntry] = []

        if contentLinesEnd > 0 {
            let firstContent = textLineFragments[0]
            let lastContent = textLineFragments[contentLinesEnd - 1]
            let textLeftX = resolvedTextLeftX(for: descriptor.kind, line: firstContent, origin: origin)
            let decoration = computeDecoration(
                for: descriptor.kind,
                origin: origin,
                textLeftX: textLeftX,
                firstLine: firstContent,
                lastLine: lastContent
            )
            entries.append(
                FragmentEntry(
                    descriptor: descriptor,
                    firstLine: firstContent,
                    lastLine: lastContent,
                    effectiveTextLeftX: textLeftX,
                    decoration: decoration
                )
            )
        }

        if let trailingDescriptor, let extraLine = textLineFragments.last {
            let textLeftX = resolvedTextLeftX(for: trailingDescriptor.kind, line: extraLine, origin: origin)
            let decoration = computeDecoration(
                for: trailingDescriptor.kind,
                origin: origin,
                textLeftX: textLeftX,
                firstLine: extraLine,
                lastLine: extraLine
            )
            entries.append(
                FragmentEntry(
                    descriptor: trailingDescriptor,
                    firstLine: extraLine,
                    lastLine: extraLine,
                    effectiveTextLeftX: textLeftX,
                    decoration: decoration
                )
            )
        }

        return entries
    }

    /// Ensures empty trailing lines (which inherit the preceding fragment's `layoutFragmentFrame.origin.x`
    /// in TextKit 2) still anchor decorations at the block's expected `headIndent` inside `FlowTextView.bounds`
    /// instead of negative X coordinates.
    private func resolvedTextLeftX(
        for kind: BlockKind,
        line: NSTextLineFragment,
        origin: CGPoint
    ) -> CGFloat {
        let naturalX = origin.x + line.typographicBounds.minX
        if line.characterRange.length == 0 {
            let expectedIndent = FlowTextView.headIndent(for: kind)
            let containerZeroX = origin.x - layoutFragmentFrame.origin.x
            return max(naturalX, containerZeroX + expectedIndent)
        }
        return naturalX
    }

    /// In TextKit 2, a trailing empty paragraph after a final newline is represented as an extra
    /// zero-length `NSTextLineFragment` inside the preceding paragraph's `NSTextLayoutFragment`.
    private func trailingExtraLineDescriptor() -> FlowBlockDescriptor? {
        guard textLineFragments.count >= 2,
              let extraLine = textLineFragments.last,
              extraLine.characterRange.length == 0,
              let paragraph = textElement as? NSTextParagraph,
              paragraph.attributedString.length > 0 else {
            return nil
        }
        let owner = ownerTextView
        return MainActor.assumeIsolated {
            owner?.trailingEmptyBlockDescriptor()
        }
    }

    private func computeDecoration(
        for kind: BlockKind,
        origin: CGPoint,
        textLeftX: CGFloat,
        firstLine: NSTextLineFragment,
        lastLine: NSTextLineFragment
    ) -> RenderedDecoration {
        let firstBounds = firstLine.typographicBounds
        let lastBounds = lastLine.typographicBounds

        switch kind {
        case .paragraph, .heading, .thematicBreak, .codeBlock, .table, .image, .rawMarkdown:
            return .none

        case .blockquote(let depth):
            let clamped = max(1, min(depth, 6))
            let barTop = origin.y + firstBounds.minY + 2
            let barBottom = origin.y + lastBounds.maxY - 2
            let barHeight = max(14, barBottom - barTop)
            let rects = (0..<clamped).map { level -> CGRect in
                let x = textLeftX - CGFloat(clamped - level) * 18.0 + 4.0
                return CGRect(x: x, y: barTop, width: 3.0, height: barHeight)
            }
            return .blockquoteBars(rects)

        case .listItem(let listKind, let depth):
            let centerY = origin.y + firstBounds.midY

            switch listKind {
            case .unordered:
                let radius: CGFloat = 2.8
                let centerX = textLeftX - 13.0
                let dotRect = CGRect(
                    x: centerX - radius,
                    y: centerY - radius,
                    width: radius * 2,
                    height: radius * 2
                )
                return .unorderedBullet(dotRect, depth: depth)

            case .ordered(let number):
                let appearance = resolvedAppearanceContext()
                let numberFontSize = max(11.5, CGFloat(appearance.preferences.fontSize) - 1.5)
                let str = NSAttributedString(
                    string: "\(number).",
                    attributes: [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: numberFontSize, weight: .regular),
                        .foregroundColor: appearance.palette.secondaryText
                    ]
                )
                let size = str.size()
                let width = ceil(size.width)
                let height = ceil(size.height)
                let x = textLeftX - 7.0 - width
                let rect = CGRect(x: x, y: centerY - height / 2.0, width: width, height: height)
                let baseline = CGPoint(x: x, y: centerY + size.height * 0.30)
                return .orderedNumber(rect: rect, text: str, baseline: baseline)

            case .task(let checked):
                let boxSize: CGFloat = 14.0
                let boxX = textLeftX - 20.0
                let boxRect = CGRect(x: boxX, y: centerY - boxSize / 2.0, width: boxSize, height: boxSize)
                let hitRect = CGRect(x: boxX - 2.0, y: centerY - 9.0, width: 18.0, height: 18.0)
                return .taskCheckbox(box: boxRect, hitRect: hitRect, checked: checked)
            }
        }
    }

    private func draw(_ decoration: RenderedDecoration, palette: LeafThemePalette, in context: CGContext) {
        switch decoration {
        case .none:
            break

        case .blockquoteBars(let rects):
            let count = rects.count
            for (level, rect) in rects.enumerated() {
                let path = CGPath(roundedRect: rect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)
                let color = level == count - 1 ? palette.blockquoteBarPrimary : palette.blockquoteBarNested
                context.setFillColor(color.cgColor)
                context.addPath(path)
                context.fillPath()
            }

        case .unorderedBullet(let rect, let depth):
            context.setFillColor(palette.secondaryText.cgColor)
            context.setStrokeColor(palette.secondaryText.cgColor)
            context.setLineWidth(1.2)
            switch depth % 3 {
            case 0:
                context.fillEllipse(in: rect)
            case 1:
                context.strokeEllipse(in: rect)
            default:
                let path = CGPath(roundedRect: rect, cornerWidth: 1.2, cornerHeight: 1.2, transform: nil)
                context.addPath(path)
                context.fillPath()
            }

        case .orderedNumber(_, let text, let baseline):
            let line = CTLineCreateWithAttributedString(text)
            context.saveGState()
            context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            context.textPosition = baseline
            CTLineDraw(line, context)
            context.restoreGState()

        case .taskCheckbox(let rect, _, let checked):
            let path = CGPath(roundedRect: rect, cornerWidth: 3.5, cornerHeight: 3.5, transform: nil)
            if checked {
                context.setFillColor(palette.accent.cgColor)
                context.addPath(path)
                context.fillPath()

                context.setStrokeColor(NSColor.white.cgColor)
                context.setLineWidth(1.7)
                context.setLineCap(.round)
                context.setLineJoin(.round)
                context.beginPath()
                context.move(to: CGPoint(x: rect.minX + 3.2, y: rect.midY + 0.2))
                context.addLine(to: CGPoint(x: rect.minX + 5.8, y: rect.maxY - 3.4))
                context.addLine(to: CGPoint(x: rect.maxX - 3.0, y: rect.minY + 3.6))
                context.strokePath()
            } else {
                context.setStrokeColor(palette.secondaryText.withAlphaComponent(0.65).cgColor)
                context.setLineWidth(1.3)
                context.addPath(path)
                context.strokePath()
            }
        }
    }
}

// MARK: - FlowTextView (TextKit 2 Editing Surface)

/// TextKit 2 editing surface for a single contiguous Flow Segment.
final class FlowTextView: NSTextView, NSTextLayoutManagerDelegate {
    let segmentID: UUID
    private(set) var currentSegment: FlowSegment
    private(set) var themePalette: LeafThemePalette
    private(set) var editorPreferences: EditorPreferences
    private(set) var crossBlockSelectedRange: Range<Int>?
    private(set) var findMatchRanges: [Range<Int>] = []
    private(set) var activeFindMatchRange: Range<Int>?
    let smoothCaret = SmoothCaretController()
    var reduceMotionProvider: (() -> Bool)?
    private var modelSyncDepth = 0
    private var isSyncingModel: Bool { modelSyncDepth > 0 }
    private var isSettingMarkedText = false
    private var preMarkedSelection: DocumentSelection?
    private var verticalSelectionAnchorOffset: Int?
    private var windowKeyObservers: [NotificationToken] = []

    var isSmoothCaretActive: Bool { smoothCaret.isActive }
    var lastCaretAnimationUsedAnimation: Bool { smoothCaret.lastMoveUsedAnimation }
    var lastCaretAnimationDuration: TimeInterval { smoothCaret.lastMoveDuration }

    var onReplaceText: ((DocumentSelection, String) -> DocumentPosition)?
    var onInsertParagraphBreak: ((DocumentPosition) -> DocumentPosition)?
    var onReplaceSelectionWithParagraphBreak: ((DocumentSelection) -> DocumentPosition?)?
    var onDeleteBackward: ((DocumentPosition) -> DocumentPosition)?
    var onIndentBlock: ((BlockID) -> Bool)?
    var onOutdentBlock: ((BlockID) -> Bool)?
    var onToggleTaskItem: ((BlockID) -> Bool)?
    var onComposingChanged: ((Bool) -> Void)?
    var onSelectionChanged: ((DocumentSelection) -> Void)?
    var onTypingStyleQuery: (() -> TypingStyle)?
    var onResolveLinkAtPosition: ((DocumentPosition) -> InlineLink?)?
    var onOpenLinkPopover: ((InlineLink, NSRect) -> Void)?
    var onRequestLinkPopover: (() -> Void)?
    var onNavigateOut: ((CanvasNavigationDirection) -> Bool)?
    var onFocusGained: ((UUID) -> Void)?
    var onPasteFromPasteboard: ((NSPasteboard) -> Bool)?
    var onHandleImageDrop: ((any NSDraggingInfo) -> Bool)?
    weak var selectionCoordinator: (any CanvasSelectionCoordinating)?

    init(
        segment: FlowSegment,
        palette: LeafThemePalette = LeafTheme.palette(for: .system),
        preferences: EditorPreferences = .default
    ) {
        self.segmentID = segment.id
        self.currentSegment = segment
        self.themePalette = palette
        self.editorPreferences = preferences

        let contentStorage = NSTextContentStorage()
        let layoutManager = NSTextLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 680, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layoutManager.textContainer = container
        contentStorage.addTextLayoutManager(layoutManager)

        super.init(frame: NSRect(x: 0, y: 0, width: 680, height: 40), textContainer: container)

        wantsLayer = true
        layoutManager.delegate = self

        isRichText = true
        isEditable = true
        isSelectable = true
        allowsUndo = false
        drawsBackground = false
        isVerticallyResizable = false
        isHorizontallyResizable = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        textContainerInset = NSSize(width: 0, height: 4)
        insertionPointColor = palette.caretColor
        selectedTextAttributes = [.backgroundColor: palette.selectionFill]
        smoothCaret.attach(to: self)

        apply(segment: segment, caretPosition: nil)
    }

    func applyAppearance(palette: LeafThemePalette, preferences: EditorPreferences) {
        let needsTextRerender = palette.preset != themePalette.preset
            || preferences.bodyFontFamily != editorPreferences.bodyFontFamily
            || preferences.fontSize != editorPreferences.fontSize
            || preferences.lineHeightMultiple != editorPreferences.lineHeightMultiple

        themePalette = palette
        editorPreferences = preferences

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.selectedTextAttributes = [.backgroundColor: palette.selectionFill]
            if needsTextRerender && !self.hasMarkedText() {
                let savedRange = self.selectedRange()
                let attributed = Self.renderAttributedString(
                    for: self.currentSegment,
                    preferences: preferences,
                    palette: palette
                )
                self.modelSyncDepth += 1
                if let storage = self.textContentStorage {
                    storage.performEditingTransaction {
                        storage.textStorage?.setAttributedString(attributed)
                    }
                } else {
                    self.textStorage?.setAttributedString(attributed)
                }
                let totalLen = (self.string as NSString).length
                let loc = max(0, min(savedRange.location, totalLen))
                let len = max(0, min(savedRange.length, totalLen - loc))
                self.setSelectedRange(NSRange(location: loc, length: len))
                if let pos = self.currentSegment.documentPosition(forSegmentUTF16Offset: loc) {
                    self.updateTypingAttributes(for: pos.blockID, in: self.currentSegment)
                } else if let firstBlock = self.currentSegment.blocks.first {
                    self.updateTypingAttributes(for: firstBlock.id, in: self.currentSegment)
                }
                self.modelSyncDepth -= 1

                if let layoutManager = self.textLayoutManager {
                    layoutManager.invalidateLayout(for: layoutManager.documentRange)
                    layoutManager.ensureLayout(for: layoutManager.documentRange)
                    layoutManager.textViewportLayoutController.layoutViewport()
                }
                self.invalidateIntrinsicContentSize()
            }
            self.syncSmoothCaret(animated: false)
            self.needsDisplay = true
        }
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.selectedTextAttributes = [.backgroundColor: self.themePalette.selectionFill]
            self.syncSmoothCaret(animated: false)
            self.needsDisplay = true
        }
    }

    override func drawInsertionPoint(in rect: NSRect, color: NSColor, turnedOn flag: Bool) {
        if smoothCaret.isActive {
            return
        }
        super.drawInsertionPoint(in: rect, color: color, turnedOn: flag)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowKeyObservers.removeAll()
        if let window {
            windowKeyObservers = [
                NotificationToken(name: NSWindow.didBecomeKeyNotification, object: window, queue: nil) { [weak self] _ in
                    MainActor.assumeIsolated { self?.syncSmoothCaret(animated: false) }
                },
                NotificationToken(name: NSWindow.didResignKeyNotification, object: window, queue: nil) { [weak self] _ in
                    MainActor.assumeIsolated { self?.syncSmoothCaret(animated: false) }
                }
            ]
        }
        syncSmoothCaret(animated: false)
    }

    func syncSmoothCaret(animated: Bool) {
        let isFocused: Bool = {
            guard let window, window.firstResponder === self else { return false }
            return !window.isVisible || window.isKeyWindow
        }()
        let reduceMotion = reduceMotionProvider?() ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let range = selectedRange()

        var resolvedCaretColor = themePalette.caretColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolvedCaretColor = self.themePalette.caretColor
        }

        let hideNative = smoothCaret.update(
            enabled: editorPreferences.smoothCaretEnabled,
            reduceMotion: reduceMotion,
            isFocused: isFocused,
            hasMarkedText: hasMarkedText(),
            selectedRange: range,
            caretColor: resolvedCaretColor,
            animated: animated
        ) { [weak self] in
            self?.caretRect(forSegmentUTF16Offset: range.location)
        }

        insertionPointColor = hideNative ? .clear : resolvedCaretColor
        setNativeInsertionIndicatorHidden(hideNative)
    }

    private func setNativeInsertionIndicatorHidden(_ hidden: Bool) {
        for subview in subviews where subview is NSTextInsertionIndicator {
            subview.isHidden = hidden
        }
    }

    func caretRect(forSegmentUTF16Offset utf16Offset: Int) -> CGRect? {
        guard let layoutManager = textLayoutManager else { return nil }
        let docRange = layoutManager.documentRange
        layoutManager.ensureLayout(for: docRange)

        let totalLen = (string as NSString).length
        let clamped = max(0, min(utf16Offset, totalLen))
        let origin = textContainerOrigin

        if let loc = layoutManager.location(docRange.location, offsetBy: clamped),
           let textRange = NSTextRange(location: loc, end: loc) {
            var resolved: CGRect?
            layoutManager.enumerateTextSegments(in: textRange, type: .selection, options: []) { _, frame, _, _ in
                if frame.height > 1 {
                    resolved = frame.offsetBy(dx: origin.x, dy: origin.y)
                    return false
                }
                return true
            }
            if var rect = resolved {
                rect.size.width = 2.0
                return rect
            }
        }

        let fallbackFont = (typingAttributes[.font] as? NSFont)
            ?? LeafTypography.bodyFont(family: editorPreferences.bodyFontFamily, size: CGFloat(editorPreferences.fontSize))
        let fallbackHeight = max(18, ceil(fallbackFont.ascender - fallbackFont.descender + fallbackFont.leading))
        return CGRect(x: origin.x, y: origin.y, width: 2.0, height: fallbackHeight)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    /// Breaks TextKit 2 delegate back-references and releases all document text/callbacks
    /// when a FlowTextView is permanently unmounted or its window closes.
    func teardownForRemoval() {
        windowKeyObservers.removeAll()
        smoothCaret.deactivate(resetMetrics: true)
        smoothCaret.caretLayer.removeFromSuperlayer()

        modelSyncDepth += 1
        if let storage = textContentStorage {
            storage.performEditingTransaction {
                storage.textStorage?.setAttributedString(NSAttributedString())
            }
        } else {
            textStorage?.setAttributedString(NSAttributedString())
        }
        currentSegment = FlowSegment(id: segmentID, blocks: [])
        modelSyncDepth -= 1

        onReplaceText = nil
        onInsertParagraphBreak = nil
        onReplaceSelectionWithParagraphBreak = nil
        onDeleteBackward = nil
        onIndentBlock = nil
        onOutdentBlock = nil
        onToggleTaskItem = nil
        onComposingChanged = nil
        onSelectionChanged = nil
        onTypingStyleQuery = nil
        onResolveLinkAtPosition = nil
        onOpenLinkPopover = nil
        onRequestLinkPopover = nil
        onNavigateOut = nil
        onFocusGained = nil
        onPasteFromPasteboard = nil
        onHandleImageDrop = nil
        reduceMotionProvider = nil
        selectionCoordinator = nil

        if let layoutManager = textLayoutManager {
            layoutManager.delegate = nil
            layoutManager.textViewportLayoutController.delegate = nil
            textContentStorage?.removeTextLayoutManager(layoutManager)
        }
        textContainer?.textView = nil
    }

    // MARK: - NSTextLayoutManagerDelegate

    nonisolated func textLayoutManager(
        _ textLayoutManager: NSTextLayoutManager,
        textLayoutFragmentFor location: NSTextLocation,
        in textElement: NSTextElement
    ) -> NSTextLayoutFragment {
        let fragment = LeafTextLayoutFragment(textElement: textElement, range: textElement.elementRange)
        fragment.ownerTextView = self
        return fragment
    }

    nonisolated static func headIndent(for kind: BlockKind) -> CGFloat {
        switch kind {
        case .paragraph, .heading, .thematicBreak, .codeBlock, .table, .image, .rawMarkdown:
            return 0
        case .blockquote(let depth):
            let visualDepth = max(1, min(depth, 6))
            return CGFloat(visualDepth) * 18.0 + 4.0
        case .listItem(let listKind, let depth):
            let visualDepth = max(0, min(depth, 6))
            let extraOrderedIndent: CGFloat
            if case .ordered(let number) = listKind {
                extraOrderedIndent = number >= 100 ? 14.0 : (number >= 10 ? 6.0 : 0.0)
            } else {
                extraOrderedIndent = 0.0
            }
            return CGFloat(visualDepth + 1) * 24.0 + extraOrderedIndent
        }
    }

    func trailingEmptyBlockDescriptor() -> FlowBlockDescriptor? {
        guard let last = currentSegment.blocks.last, last.plainText.isEmpty else {
            return nil
        }
        return FlowBlockDescriptor(blockID: last.id, kind: last.kind)
    }

    func blockDecorationGeometries() -> [BlockDecorationGeometry] {
        guard let layoutManager = textLayoutManager else { return [] }
        let range = layoutManager.documentRange
        layoutManager.ensureLayout(for: range)
        let origin = textContainerOrigin
        var result: [BlockDecorationGeometry] = []
        layoutManager.enumerateTextLayoutFragments(
            from: range.location,
            options: [.ensuresLayout]
        ) { fragment in
            if let leafFragment = fragment as? LeafTextLayoutFragment {
                result.append(contentsOf: leafFragment.decorationGeometries(textContainerOrigin: origin))
            }
            return true
        }
        return result
    }

    func inlineCodePillRects() -> [CGRect] {
        guard let layoutManager = textLayoutManager else { return [] }
        let range = layoutManager.documentRange
        layoutManager.ensureLayout(for: range)
        let origin = textContainerOrigin
        var rects: [CGRect] = []
        layoutManager.enumerateTextLayoutFragments(
            from: range.location,
            options: [.ensuresLayout]
        ) { fragment in
            if let leafFragment = fragment as? LeafTextLayoutFragment {
                let fragmentOrigin = CGPoint(
                    x: fragment.layoutFragmentFrame.origin.x + origin.x,
                    y: fragment.layoutFragmentFrame.origin.y + origin.y
                )
                rects.append(contentsOf: leafFragment.inlineCodePillRects(origin: fragmentOrigin))
            }
            return true
        }
        return rects
    }

    func boundingRect(for selection: DocumentSelection) -> NSRect {
        guard let layoutManager = textLayoutManager else {
            return NSRect(x: textContainerOrigin.x, y: textContainerOrigin.y, width: 4, height: 20)
        }
        let docRange = layoutManager.documentRange
        layoutManager.ensureLayout(for: docRange)

        let anchorOffset = currentSegment.segmentUTF16Offset(for: selection.anchor) ?? selectedRange().location
        let focusOffset = currentSegment.segmentUTF16Offset(for: selection.focus) ?? anchorOffset
        let startOffset = max(0, min(anchorOffset, focusOffset))
        let endOffset = max(startOffset, max(anchorOffset, focusOffset))

        let origin = textContainerOrigin
        if let startLoc = layoutManager.location(docRange.location, offsetBy: startOffset),
           let endLoc = layoutManager.location(docRange.location, offsetBy: endOffset),
           let textRange = NSTextRange(location: startLoc, end: endLoc) {
            var combined: CGRect?
            layoutManager.enumerateTextSegments(
                in: textRange,
                type: startOffset == endOffset ? .selection : .standard,
                options: []
            ) { _, frame, _, _ in
                let viewRect = frame.offsetBy(dx: origin.x, dy: origin.y)
                if let existing = combined {
                    combined = existing.union(viewRect)
                } else {
                    combined = viewRect
                }
                return true
            }
            if var rect = combined {
                if rect.width < 2 {
                    rect.size.width = 2
                }
                if rect.height < 16 {
                    rect.size.height = 18
                }
                return rect
            }
        }
        return NSRect(x: origin.x, y: origin.y, width: 2, height: 20)
    }

    func documentPosition(atViewPoint point: NSPoint) -> DocumentPosition? {
        guard let layoutManager = textLayoutManager else { return nil }
        let docRange = layoutManager.documentRange
        layoutManager.ensureLayout(for: docRange)
        let origin = textContainerOrigin
        let containerPoint = CGPoint(x: point.x - origin.x, y: point.y - origin.y)

        guard let fragment = layoutManager.textLayoutFragment(for: containerPoint) else {
            return nil
        }
        let localPoint = CGPoint(
            x: containerPoint.x - fragment.layoutFragmentFrame.minX,
            y: containerPoint.y - fragment.layoutFragmentFrame.minY
        )

        for line in fragment.textLineFragments {
            guard line.characterRange.length > 0 else { continue }
            guard line.typographicBounds.contains(localPoint) else { continue }
            let localCharIdx = line.characterIndex(for: localPoint)
            guard localCharIdx >= 0 && localCharIdx < line.characterRange.length else { continue }

            let fragmentStart = layoutManager.offset(from: docRange.location, to: fragment.rangeInElement.location)
            let segmentOffset = fragmentStart + line.characterRange.location + localCharIdx
            return currentSegment.documentPosition(forSegmentUTF16Offset: segmentOffset)
        }
        return nil
    }

    /// Resolves the nearest UTF-16 DocumentPosition within this Flow Segment for drag-selection and caret placement
    /// using TextKit 2 geometry without triggering TextKit 1 fallback.
    func nearestDocumentPosition(atViewPoint point: NSPoint) -> DocumentPosition? {
        guard !currentSegment.blocks.isEmpty else { return nil }
        guard let layoutManager = textLayoutManager else {
            return currentSegment.documentPosition(forSegmentUTF16Offset: 0)
        }
        let docRange = layoutManager.documentRange
        layoutManager.ensureLayout(for: docRange)

        let origin = textContainerOrigin
        let containerPoint = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
        let nsText = string as NSString
        let totalLen = nsText.length

        struct LineCandidate {
            let globalStart: Int
            let globalEnd: Int
            let line: NSTextLineFragment
            let boundsInContainer: CGRect
            let fragmentOrigin: CGPoint
        }

        var candidates: [LineCandidate] = []
        layoutManager.enumerateTextLayoutFragments(
            from: docRange.location,
            options: [.ensuresLayout]
        ) { fragment in
            let fragmentStart = layoutManager.offset(from: docRange.location, to: fragment.rangeInElement.location)
            let fragOrigin = fragment.layoutFragmentFrame.origin
            for line in fragment.textLineFragments {
                let globalStart = fragmentStart + line.characterRange.location
                let globalEnd = globalStart + line.characterRange.length
                let boundsInContainer = line.typographicBounds.offsetBy(dx: fragOrigin.x, dy: fragOrigin.y)
                candidates.append(
                    LineCandidate(
                        globalStart: globalStart,
                        globalEnd: globalEnd,
                        line: line,
                        boundsInContainer: boundsInContainer,
                        fragmentOrigin: fragOrigin
                    )
                )
            }
            return true
        }

        guard !candidates.isEmpty else {
            return currentSegment.documentPosition(forSegmentUTF16Offset: 0)
        }

        // Choose the line vertically closest to containerPoint.y
        var chosen = candidates[0]
        var bestVerticalDistance = CGFloat.greatestFiniteMagnitude
        for candidate in candidates {
            let rect = candidate.boundsInContainer
            let dist: CGFloat
            if containerPoint.y < rect.minY {
                dist = rect.minY - containerPoint.y
            } else if containerPoint.y > rect.maxY {
                dist = containerPoint.y - rect.maxY
            } else {
                dist = 0
            }
            if dist < bestVerticalDistance {
                bestVerticalDistance = dist
                chosen = candidate
                if dist == 0 { break }
            }
        }

        // Compute content end (excluding trailing newline delimiter between blocks)
        var lineContentEnd = min(chosen.globalEnd, totalLen)
        if lineContentEnd > chosen.globalStart
            && lineContentEnd <= totalLen
            && nsText.character(at: lineContentEnd - 1) == 0x0A {
            lineContentEnd -= 1
        }
        let lineContentLength = max(0, lineContentEnd - chosen.globalStart)

        if lineContentLength == 0 {
            return currentSegment.documentPosition(forSegmentUTF16Offset: chosen.globalStart)
        }

        let localX = containerPoint.x - chosen.fragmentOrigin.x
        let lineBounds = chosen.line.typographicBounds
        if localX <= lineBounds.minX {
            return currentSegment.documentPosition(forSegmentUTF16Offset: chosen.globalStart)
        }
        if localX >= lineBounds.maxX {
            return currentSegment.documentPosition(forSegmentUTF16Offset: lineContentEnd)
        }

        let localPoint = CGPoint(x: localX, y: lineBounds.midY)
        let rawCharIdx = chosen.line.characterIndex(for: localPoint)
        var resolvedLocal = max(0, min(rawCharIdx, lineContentLength))
        if resolvedLocal < lineContentLength {
            let charOriginX = chosen.line.locationForCharacter(at: resolvedLocal).x
            let nextOriginX: CGFloat
            if resolvedLocal + 1 < chosen.line.characterRange.length {
                nextOriginX = chosen.line.locationForCharacter(at: resolvedLocal + 1).x
            } else {
                nextOriginX = lineBounds.maxX
            }
            let midpoint = (charOriginX + nextOriginX) / 2.0
            if localX > midpoint {
                resolvedLocal += 1
            }
        }

        let segmentOffset = max(0, min(chosen.globalStart + resolvedLocal, totalLen))
        return currentSegment.documentPosition(forSegmentUTF16Offset: segmentOffset)
    }

    func setCrossBlockSelectedRange(_ range: Range<Int>?) {
        let clamped: Range<Int>?
        if let range {
            let totalLen = (string as NSString).length
            let lower = max(0, min(range.lowerBound, totalLen))
            let upper = max(lower, min(range.upperBound, totalLen))
            clamped = lower..<upper
        } else {
            clamped = nil
        }

        if crossBlockSelectedRange == clamped {
            return
        }
        crossBlockSelectedRange = clamped
        verticalSelectionAnchorOffset = nil

        if clamped != nil && selectedRange().length > 0 {
            modelSyncDepth += 1
            setSelectedRange(NSRange(location: selectedRange().location, length: 0))
            modelSyncDepth -= 1
        }
        needsDisplay = true
    }

    func setFindHighlights(ranges: [Range<Int>], activeRange: Range<Int>?) {
        let clamped = FindHighlightStyle.clamp(
            ranges: ranges,
            activeRange: activeRange,
            utf16Length: (string as NSString).length
        )
        if findMatchRanges == clamped.ranges && activeFindMatchRange == clamped.activeRange {
            return
        }
        findMatchRanges = clamped.ranges
        activeFindMatchRange = clamped.activeRange
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if let range = crossBlockSelectedRange {
            drawCrossBlockSelectionHighlight(for: range)
        }
        if !findMatchRanges.isEmpty {
            drawFindMatchHighlights()
        }
        super.draw(dirtyRect)
    }

    private func drawFindMatchHighlights() {
        guard let layoutManager = textLayoutManager,
              let context = NSGraphicsContext.current?.cgContext else {
            return
        }
        let docRange = layoutManager.documentRange
        layoutManager.ensureLayout(for: docRange)

        let totalLen = (string as NSString).length
        let origin = textContainerOrigin
        let normalFill = themePalette.findMatchFill.cgColor
        let activeFill = themePalette.findActiveFill.cgColor
        let activeStroke = themePalette.findActiveStroke.cgColor

        context.saveGState()
        for range in findMatchRanges {
            let start = max(0, min(range.lowerBound, totalLen))
            let end = max(start, min(range.upperBound, totalLen))
            guard end > start,
                  let startLoc = layoutManager.location(docRange.location, offsetBy: start),
                  let endLoc = layoutManager.location(docRange.location, offsetBy: end),
                  let textRange = NSTextRange(location: startLoc, end: endLoc) else {
                continue
            }

            let isActive = (activeFindMatchRange == range)
            context.setFillColor(isActive ? activeFill : normalFill)
            if isActive {
                context.setStrokeColor(activeStroke)
                context.setLineWidth(1.0)
            }

            layoutManager.enumerateTextSegments(
                in: textRange,
                type: .selection,
                options: []
            ) { _, frame, _, _ in
                var rect = frame.offsetBy(dx: origin.x, dy: origin.y)
                if rect.width < 2 { rect.size.width = 2 }
                guard rect.height > 0 else { return true }
                let highlightRect = rect.insetBy(dx: -1.0, dy: 0.5)
                let path = CGPath(roundedRect: highlightRect, cornerWidth: 3.0, cornerHeight: 3.0, transform: nil)
                context.addPath(path)
                if isActive {
                    context.drawPath(using: .fillStroke)
                } else {
                    context.fillPath()
                }
                return true
            }
        }
        context.restoreGState()
    }

    private func drawCrossBlockSelectionHighlight(for range: Range<Int>) {
        guard let layoutManager = textLayoutManager,
              let context = NSGraphicsContext.current?.cgContext else {
            return
        }
        let docRange = layoutManager.documentRange
        layoutManager.ensureLayout(for: docRange)

        let totalLen = (string as NSString).length
        let start = max(0, min(range.lowerBound, totalLen))
        let end = max(start, min(range.upperBound, totalLen))
        guard let startLoc = layoutManager.location(docRange.location, offsetBy: start),
              let endLoc = layoutManager.location(docRange.location, offsetBy: end),
              let textRange = NSTextRange(location: startLoc, end: endLoc) else {
            return
        }

        let origin = textContainerOrigin
        context.saveGState()
        context.setFillColor(themePalette.selectionFill.cgColor)

        var drewAnyRect = false
        layoutManager.enumerateTextSegments(
            in: textRange,
            type: .selection,
            options: []
        ) { _, frame, _, _ in
            var rect = frame.offsetBy(dx: origin.x, dy: origin.y)
            if rect.width < 4 {
                rect.size.width = 6
            }
            if rect.height > 0 {
                context.fill(rect)
                drewAnyRect = true
            }
            return true
        }

        if !drewAnyRect {
            let fallbackRect = CGRect(
                x: origin.x,
                y: origin.y,
                width: max(8, bounds.width - origin.x * 2),
                height: max(18, bounds.height - origin.y * 2)
            )
            context.fill(fallbackRect)
        }
        context.restoreGState()
    }

    func apply(segment: FlowSegment, caretPosition: DocumentPosition?) {
        currentSegment = segment
        let attributed = Self.renderAttributedString(
            for: segment,
            preferences: editorPreferences,
            palette: themePalette
        )

        modelSyncDepth += 1
        defer { modelSyncDepth -= 1 }
        verticalSelectionAnchorOffset = nil

        if hasMarkedText() {
            super.unmarkText()
            onComposingChanged?(false)
        }
        if let storage = textContentStorage {
            storage.performEditingTransaction {
                storage.textStorage?.setAttributedString(attributed)
            }
        } else {
            textStorage?.setAttributedString(attributed)
        }

        if let caretPosition, let utf16Offset = segment.segmentUTF16Offset(for: caretPosition) {
            setSelectedRange(NSRange(location: utf16Offset, length: 0))
            updateTypingAttributes(for: caretPosition.blockID, in: segment)
        } else if let firstBlock = segment.blocks.first {
            updateTypingAttributes(for: firstBlock.id, in: segment)
        }

        if let layoutManager = textLayoutManager {
            layoutManager.invalidateLayout(for: layoutManager.documentRange)
            layoutManager.ensureLayout(for: layoutManager.documentRange)
            layoutManager.textViewportLayoutController.layoutViewport()
        }
        invalidateIntrinsicContentSize()
        syncSmoothCaret(animated: true)
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        NSSize(
            width: NSView.noIntrinsicMetric,
            height: computeRequiredHeight(forWidth: textContainer?.size.width ?? max(120, bounds.width))
        )
    }

    func computeRequiredHeight(forWidth width: CGFloat) -> CGFloat {
        let targetWidth = max(120, width)
        if let container = textContainer, abs(container.size.width - targetWidth) > 0.5 {
            container.size = NSSize(width: targetWidth, height: .greatestFiniteMagnitude)
        }
        guard let layoutManager = textLayoutManager else {
            return 40
        }
        let range = layoutManager.documentRange
        layoutManager.ensureLayout(for: range)
        var maxY: CGFloat = 0
        layoutManager.enumerateTextLayoutFragments(
            from: range.location,
            options: [.ensuresLayout]
        ) { fragment in
            maxY = max(maxY, fragment.layoutFragmentFrame.maxY)
            return true
        }
        let minLineHeight: CGFloat = 28
        return max(minLineHeight, ceil(maxY)) + textContainerInset.height * 2
    }

    func refreshViewportLayout() {
        guard let layoutManager = textLayoutManager else { return }
        layoutManager.ensureLayout(for: layoutManager.documentRange)
        layoutManager.textViewportLayoutController.layoutViewport()
        syncSmoothCaret(animated: false)
        needsDisplay = true
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            onFocusGained?(segmentID)
            syncSmoothCaret(animated: false)
        }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok {
            smoothCaret.deactivate()
            insertionPointColor = themePalette.caretColor
            setNativeInsertionIndicatorHidden(false)
        }
        return ok
    }

    func focusAtStart() {
        window?.makeFirstResponder(self)
        setSelectedRange(NSRange(location: 0, length: 0))
    }

    func focusAtEnd() {
        window?.makeFirstResponder(self)
        let len = (string as NSString).length
        setSelectedRange(NSRange(location: len, length: 0))
    }

    func focus(at position: DocumentPosition) {
        window?.makeFirstResponder(self)
        if let offset = currentSegment.segmentUTF16Offset(for: position) {
            setSelectedRange(NSRange(location: offset, length: 0))
        } else {
            setSelectedRange(NSRange(location: 0, length: 0))
        }
    }

    func restoreSelection(_ selection: DocumentSelection, makeFirstResponder: Bool) {
        let startOffset = currentSegment.segmentUTF16Offset(for: selection.anchor)
        let endOffset = currentSegment.segmentUTF16Offset(for: selection.focus)
        let targetRange: NSRange
        if let a = startOffset, let f = endOffset {
            targetRange = NSRange(location: min(a, f), length: abs(f - a))
        } else if let f = endOffset {
            targetRange = NSRange(location: f, length: 0)
        } else {
            targetRange = NSRange(location: 0, length: 0)
        }

        modelSyncDepth += 1
        defer { modelSyncDepth -= 1 }
        verticalSelectionAnchorOffset = nil
        if makeFirstResponder {
            window?.makeFirstResponder(self)
        }
        setSelectedRange(targetRange)
        updateTypingAttributes(for: selection.focus.blockID, in: currentSegment)
    }

    override func selectAll(_ sender: Any?) {
        if let coordinator = selectionCoordinator {
            coordinator.selectAllDocument()
            return
        }
        super.selectAll(sender)
    }

    override func copy(_ sender: Any?) {
        if let coordinator = selectionCoordinator {
            _ = coordinator.copySelectionToClipboard()
            return
        }
        super.copy(sender)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if let result = selectionCoordinator?.validateClipboardMenuAction(item.action) {
            return result
        }
        return super.validateUserInterfaceItem(item)
    }

    override func moveUp(_ sender: Any?) {
        verticalSelectionAnchorOffset = nil
        if !hasMarkedText(), selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.collapseCrossBlockSelection(toStart: true)
            return
        }
        let sel = selectedRange()
        if !hasMarkedText() && sel.length == 0 && isCaretOnFirstVisualLine(at: sel.location) {
            if onNavigateOut?(.up) == true {
                return
            }
        }
        super.moveUp(sender)
    }

    override func moveDown(_ sender: Any?) {
        verticalSelectionAnchorOffset = nil
        if !hasMarkedText(), selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.collapseCrossBlockSelection(toStart: false)
            return
        }
        let sel = selectedRange()
        if !hasMarkedText() && sel.length == 0 && isCaretOnLastVisualLine(at: sel.location) {
            if onNavigateOut?(.down) == true {
                return
            }
        }
        super.moveDown(sender)
    }

    override func moveLeft(_ sender: Any?) {
        verticalSelectionAnchorOffset = nil
        if !hasMarkedText(), selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.collapseCrossBlockSelection(toStart: true)
            return
        }
        super.moveLeft(sender)
    }

    override func moveRight(_ sender: Any?) {
        verticalSelectionAnchorOffset = nil
        if !hasMarkedText(), selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.collapseCrossBlockSelection(toStart: false)
            return
        }
        super.moveRight(sender)
    }

    override func moveUpAndModifySelection(_ sender: Any?) {
        guard !hasMarkedText() else {
            super.moveUpAndModifySelection(sender)
            return
        }
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.extendSelectionVertically(.up)
            return
        }
        let beforeRange = selectedRange()
        let anchorOffset = resolvedVerticalSelectionAnchor(for: beforeRange, existingAnchor: verticalSelectionAnchorOffset, extendingUp: true)
        let focusOffset = (anchorOffset == beforeRange.location) ? NSMaxRange(beforeRange) : beforeRange.location
        if isCaretOnFirstVisualLine(at: focusOffset) {
            syncDirectionalSelection(anchorOffset: anchorOffset, focusOffset: focusOffset)
            selectionCoordinator?.extendSelectionVertically(.up)
            return
        }
        verticalSelectionAnchorOffset = anchorOffset
        super.moveUpAndModifySelection(sender)
        let afterRange = selectedRange()
        let nextFocus = (anchorOffset <= afterRange.location) ? NSMaxRange(afterRange) : afterRange.location
        syncDirectionalSelection(anchorOffset: anchorOffset, focusOffset: nextFocus)
    }

    override func moveDownAndModifySelection(_ sender: Any?) {
        guard !hasMarkedText() else {
            super.moveDownAndModifySelection(sender)
            return
        }
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.extendSelectionVertically(.down)
            return
        }
        let beforeRange = selectedRange()
        let anchorOffset = resolvedVerticalSelectionAnchor(for: beforeRange, existingAnchor: verticalSelectionAnchorOffset, extendingUp: false)
        let focusOffset = (anchorOffset == beforeRange.location) ? NSMaxRange(beforeRange) : beforeRange.location
        if isCaretOnLastVisualLine(at: focusOffset) {
            syncDirectionalSelection(anchorOffset: anchorOffset, focusOffset: focusOffset)
            selectionCoordinator?.extendSelectionVertically(.down)
            return
        }
        verticalSelectionAnchorOffset = anchorOffset
        super.moveDownAndModifySelection(sender)
        let afterRange = selectedRange()
        let nextFocus = (anchorOffset >= NSMaxRange(afterRange)) ? afterRange.location : NSMaxRange(afterRange)
        syncDirectionalSelection(anchorOffset: anchorOffset, focusOffset: nextFocus)
    }

    private func syncDirectionalSelection(anchorOffset: Int, focusOffset: Int) {
        guard let anchor = currentSegment.documentPosition(forSegmentUTF16Offset: anchorOffset),
              let focus = currentSegment.documentPosition(forSegmentUTF16Offset: focusOffset) else {
            return
        }
        onSelectionChanged?(DocumentSelection(anchor: anchor, focus: focus))
    }

    func isCaretOnFirstVisualLine(at utf16Offset: Int) -> Bool {
        let ns = string as NSString
        if ns.length == 0 { return true }
        let clamped = max(0, min(utf16Offset, ns.length))
        let lines = visualLineUTF16Ranges()
        guard let first = lines.first else {
            return !ns.substring(to: clamped).contains("\n")
        }
        if lines.count <= 1 {
            return true
        }
        if first.length > 0 && NSMaxRange(first) <= ns.length && ns.character(at: NSMaxRange(first) - 1) == 0x0A {
            return clamped < NSMaxRange(first)
        }
        if clamped < NSMaxRange(first) {
            return true
        }
        return clamped == NSMaxRange(first) && selectionAffinity == .upstream
    }

    func isCaretOnLastVisualLine(at utf16Offset: Int) -> Bool {
        let ns = string as NSString
        if ns.length == 0 { return true }
        let clamped = max(0, min(utf16Offset, ns.length))
        let lines = visualLineUTF16Ranges()
        guard let last = lines.last else {
            return !ns.substring(from: clamped).contains("\n")
        }
        if lines.count <= 1 {
            return true
        }
        if last.length == 0 {
            return clamped == ns.length
        }
        if clamped > last.location {
            return true
        }
        if clamped == last.location {
            let precededByNewline = last.location > 0 && ns.character(at: last.location - 1) == 0x0A
            return precededByNewline || selectionAffinity == .downstream
        }
        return false
    }

    private func visualLineUTF16Ranges() -> [NSRange] {
        guard let layoutManager = textLayoutManager else { return [] }
        let docRange = layoutManager.documentRange
        layoutManager.ensureLayout(for: docRange)
        var ranges: [NSRange] = []
        layoutManager.enumerateTextLayoutFragments(
            from: docRange.location,
            options: [.ensuresLayout]
        ) { fragment in
            let fragmentStart = layoutManager.offset(from: docRange.location, to: fragment.rangeInElement.location)
            for line in fragment.textLineFragments {
                ranges.append(
                    NSRange(
                        location: fragmentStart + line.characterRange.location,
                        length: line.characterRange.length
                    )
                )
            }
            return true
        }
        return ranges
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(frame.width - newSize.width) > 0.5
        super.setFrameSize(newSize)
        if widthChanged {
            textContainer?.size = NSSize(width: max(120, newSize.width), height: .greatestFiniteMagnitude)
            textLayoutManager?.textViewportLayoutController.layoutViewport()
            invalidateIntrinsicContentSize()
        }
    }

    // MARK: - Task Checkbox & Link Click Handling

    override func mouseDown(with event: NSEvent) {
        verticalSelectionAnchorOffset = nil
        let viewPoint = convert(event.locationInWindow, from: nil)
        if handleTaskCheckboxClick(atViewPoint: viewPoint) {
            return
        }
        if !hasMarkedText() && event.clickCount == 1 && selectionCoordinator?.handleMouseDownForDragSelection(event) == true {
            return
        }
        super.mouseDown(with: event)
        if event.clickCount == 1 && selectedRange().length == 0 {
            _ = handleLinkClick(atViewPoint: viewPoint)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if !hasMarkedText(), let coordinator = selectionCoordinator {
            coordinator.handleMouseDraggedForDragSelection(event)
            return
        }
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if !hasMarkedText(), let coordinator = selectionCoordinator {
            let wasSimpleClick = coordinator.handleMouseUpForDragSelection(event)
            if wasSimpleClick && event.clickCount == 1 && selectedRange().length == 0 {
                let viewPoint = convert(event.locationInWindow, from: nil)
                _ = handleLinkClick(atViewPoint: viewPoint)
            }
            return
        }
        super.mouseUp(with: event)
    }

    @discardableResult
    func handleTaskCheckboxClick(atViewPoint point: NSPoint) -> Bool {
        for geometry in blockDecorationGeometries() {
            if let hitRect = geometry.taskCheckboxHitRect, hitRect.contains(point) {
                return onToggleTaskItem?(geometry.blockID) ?? false
            }
        }
        return false
    }

    @discardableResult
    func handleLinkClick(atViewPoint point: NSPoint) -> Bool {
        guard !hasMarkedText(),
              let position = documentPosition(atViewPoint: point),
              let link = onResolveLinkAtPosition?(position) else {
            return false
        }
        let anchorRect = boundingRect(for: link.selection)
        onOpenLinkPopover?(link, anchorRect)
        return true
    }

    @objc func editLink(_ sender: Any?) {
        guard !hasMarkedText() else { return }
        onRequestLinkPopover?()
    }

    // MARK: - Editing Routing (TextKit 2 -> EditorSession)

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard !isSyncingModel else {
            super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
            return
        }
        if !hasMarkedText() && preMarkedSelection == nil {
            let baseRange = replacementRange.location == NSNotFound ? self.selectedRange() : replacementRange
            preMarkedSelection = documentSelection(forSegmentRange: baseRange)
        }
        isSettingMarkedText = true
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        isSettingMarkedText = false
        let composing = hasMarkedText()
        onComposingChanged?(composing)
        if composing {
            syncSmoothCaret(animated: false)
        } else {
            let cancelledSelection = preMarkedSelection
            preMarkedSelection = nil
            // If composition was cancelled after temporarily replacing a non-empty selection in text storage,
            // resync the TextKit 2 buffer from the unmodified FlowSegment so offsets never desync.
            if self.string != currentSegment.plainText {
                apply(segment: currentSegment, caretPosition: cancelledSelection?.focus)
            } else {
                syncSmoothCaret(animated: false)
            }
        }
    }

    override func unmarkText() {
        guard !isSettingMarkedText else {
            super.unmarkText()
            return
        }
        let wasMarked = hasMarkedText()
        let marked = markedRange()
        let committedText: String?
        if !isSyncingModel && wasMarked && marked.location != NSNotFound && marked.length > 0 {
            let nsString = string as NSString
            if NSMaxRange(marked) <= nsString.length {
                committedText = nsString.substring(with: marked)
            } else {
                committedText = nil
            }
        } else {
            committedText = nil
        }

        super.unmarkText()
        let remainingSelection = preMarkedSelection
        preMarkedSelection = nil
        onComposingChanged?(false)

        if !isSyncingModel, let committedText, !committedText.isEmpty {
            if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
                selectionCoordinator?.replaceCrossBlockSelection(with: committedText)
            } else if let selection = remainingSelection, let onReplaceText {
                _ = onReplaceText(selection, committedText)
            } else {
                syncSmoothCaret(animated: false)
            }
        } else {
            syncSmoothCaret(animated: false)
        }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard !isSyncingModel && !isSettingMarkedText else {
            super.insertText(string, replacementRange: replacementRange)
            return
        }

        let text: String
        if let plain = string as? String {
            text = plain
        } else if let attributed = string as? NSAttributedString {
            text = attributed.string
        } else {
            return
        }

        let selection: DocumentSelection?
        if let captured = preMarkedSelection {
            preMarkedSelection = nil
            selection = captured
        } else {
            let targetRange = replacementRange.location == NSNotFound ? selectedRange() : replacementRange
            selection = documentSelection(forSegmentRange: targetRange)
        }

        onComposingChanged?(false)

        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            preMarkedSelection = nil
            selectionCoordinator?.replaceCrossBlockSelection(with: text)
            return
        }

        guard let selection, let onReplaceText else {
            super.insertText(string, replacementRange: replacementRange)
            return
        }

        _ = onReplaceText(selection, text)
    }

    override func setSelectedRange(_ charRange: NSRange, affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool) {
        super.setSelectedRange(charRange, affinity: affinity, stillSelecting: stillSelectingFlag)
        guard !isSyncingModel && !isSettingMarkedText && !hasMarkedText() else { return }
        if let selection = documentSelection(forSegmentRange: charRange) {
            onSelectionChanged?(selection)
            updateTypingAttributes(for: selection.focus.blockID, in: currentSegment)
        }
        syncSmoothCaret(animated: !stillSelectingFlag)
    }

    override func paste(_ sender: Any?) {
        if let coordinator = selectionCoordinator {
            _ = coordinator.pasteFromClipboard(asPlainText: false)
            return
        }
        if onPasteFromPasteboard?(NSPasteboard.general) == true {
            return
        }
        guard let plain = NSPasteboard.general.string(forType: .string), !plain.isEmpty else {
            return
        }
        insertText(plain, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    override func pasteAsPlainText(_ sender: Any?) {
        if let coordinator = selectionCoordinator {
            _ = coordinator.pasteFromClipboard(asPlainText: true)
            return
        }
        guard let plain = NSPasteboard.general.string(forType: .string), !plain.isEmpty else {
            return
        }
        insertText(plain, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if ImagePasteboard.containsImage(sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if ImagePasteboard.containsImage(sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if ImagePasteboard.containsImage(sender.draggingPasteboard) {
            return onHandleImageDrop?(sender) ?? false
        }
        return super.performDragOperation(sender)
    }

    override func cut(_ sender: Any?) {
        if let coordinator = selectionCoordinator {
            _ = coordinator.cutSelectionToClipboard()
            return
        }
        let range = selectedRange()
        guard range.length > 0 else { return }
        copy(sender)
        _ = deleteSelectedRangeIfNonEmpty()
    }

    override func deleteForward(_ sender: Any?) {
        guard !isSyncingModel && !hasMarkedText() else {
            super.deleteForward(sender)
            return
        }
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.deleteCrossBlockSelection()
            return
        }
        if deleteSelectedRangeIfNonEmpty() != nil { return }
        let range = selectedRange()
        let nsText = string as NSString
        guard range.location < nsText.length else { return }
        let composed = nsText.rangeOfComposedCharacterSequence(at: range.location)
        if let selection = documentSelection(forSegmentRange: composed), let onReplaceText {
            _ = onReplaceText(selection, "")
        }
    }

    override func insertNewline(_ sender: Any?) {
        guard !isSyncingModel && !hasMarkedText() else {
            super.insertNewline(sender)
            return
        }
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.insertParagraphBreakOverCrossBlockSelection()
            return
        }
        let range = selectedRange()
        if range.length > 0,
           let selection = documentSelection(forSegmentRange: range),
           let onReplaceSelectionWithParagraphBreak {
            _ = onReplaceSelectionWithParagraphBreak(selection)
            return
        }
        if let collapsed = deleteSelectedRangeIfNonEmpty() {
            _ = onInsertParagraphBreak?(collapsed)
            return
        }
        guard let pos = currentSegment.documentPosition(forSegmentUTF16Offset: range.location),
              let onInsertParagraphBreak else {
            super.insertNewline(sender)
            return
        }
        _ = onInsertParagraphBreak(pos)
    }

    override func deleteBackward(_ sender: Any?) {
        guard !isSyncingModel && !hasMarkedText() else {
            super.deleteBackward(sender)
            return
        }
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.deleteCrossBlockSelection()
            return
        }
        if deleteSelectedRangeIfNonEmpty() != nil { return }
        guard let pos = currentSegment.documentPosition(forSegmentUTF16Offset: selectedRange().location),
              let onDeleteBackward else {
            super.deleteBackward(sender)
            return
        }
        _ = onDeleteBackward(pos)
    }

    override func insertTab(_ sender: Any?) {
        guard !isSyncingModel && !hasMarkedText() else {
            super.insertTab(sender)
            return
        }
        if let pos = currentSegment.documentPosition(forSegmentUTF16Offset: selectedRange().location),
           onIndentBlock?(pos.blockID) == true {
            return
        }
        super.insertTab(sender)
    }

    override func insertBacktab(_ sender: Any?) {
        guard !isSyncingModel && !hasMarkedText() else {
            super.insertBacktab(sender)
            return
        }
        if let pos = currentSegment.documentPosition(forSegmentUTF16Offset: selectedRange().location),
           onOutdentBlock?(pos.blockID) == true {
            return
        }
        super.insertBacktab(sender)
    }

    // MARK: - Helpers

    private func deleteSelectedRangeIfNonEmpty() -> DocumentPosition? {
        let range = selectedRange()
        guard range.length > 0,
              let selection = documentSelection(forSegmentRange: range),
              let onReplaceText else {
            return nil
        }
        return onReplaceText(selection, "")
    }

    private func documentSelection(forSegmentRange range: NSRange) -> DocumentSelection? {
        guard let start = currentSegment.documentPosition(forSegmentUTF16Offset: range.location),
              let end = currentSegment.documentPosition(forSegmentUTF16Offset: range.location + range.length) else {
            return nil
        }
        return DocumentSelection(anchor: start, focus: end)
    }

    private func updateTypingAttributes(for blockID: BlockID, in segment: FlowSegment) {
        guard let block = segment.blocks.first(where: { $0.id == blockID }) else { return }
        var attrs = Self.baseAttributes(
            for: block.kind,
            blockID: block.id,
            preferences: editorPreferences,
            palette: themePalette
        )
        let activeStyle = onTypingStyleQuery?() ?? .plain
        Self.applyInlineAttributes(
            style: activeStyle.style,
            linkDestination: activeStyle.linkDestination,
            palette: themePalette,
            to: &attrs
        )
        typingAttributes = attrs
    }

    static func applyInlineAttributes(
        style: InlineStyle,
        linkDestination: String?,
        palette: LeafThemePalette = LeafTheme.palette(for: .system),
        to attrs: inout [NSAttributedString.Key: Any]
    ) {
        if let baseFont = attrs[.font] as? NSFont {
            attrs[.font] = styledFont(from: baseFont, style: style)
        }
        if style.contains(.strikethrough) {
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        if style.contains(.code) {
            attrs[.leafInlineCode] = true
        }
        if let destination = linkDestination {
            attrs[.leafLinkDestination] = destination
            attrs[.foregroundColor] = palette.link
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
    }

    private static func renderAttributedString(
        for segment: FlowSegment,
        preferences: EditorPreferences = .default,
        palette: LeafThemePalette = LeafTheme.palette(for: .system)
    ) -> NSAttributedString {
        let output = NSMutableAttributedString()
        for (index, block) in segment.blocks.enumerated() {
            let base = baseAttributes(
                for: block.kind,
                blockID: block.id,
                preferences: preferences,
                palette: palette
            )
            if block.runs.isEmpty || (block.runs.count == 1 && block.runs[0].text.isEmpty) {
                if index < segment.blocks.count - 1 {
                    output.append(NSAttributedString(string: "\n", attributes: base))
                }
                continue
            }

            for run in block.runs {
                var attrs = base
                applyInlineAttributes(
                    style: run.style,
                    linkDestination: run.linkDestination,
                    palette: palette,
                    to: &attrs
                )
                output.append(NSAttributedString(string: run.text, attributes: attrs))
            }

            if index < segment.blocks.count - 1 {
                output.append(NSAttributedString(string: "\n", attributes: base))
            }
        }
        return output
    }

    private static func baseAttributes(
        for kind: BlockKind,
        blockID: BlockID,
        preferences: EditorPreferences = .default,
        palette: LeafThemePalette = LeafTheme.palette(for: .system)
    ) -> [NSAttributedString.Key: Any] {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineHeightMultiple = CGFloat(preferences.lineHeightMultiple)
        let descriptor = FlowBlockDescriptor(blockID: blockID, kind: kind)
        let indent = headIndent(for: kind)
        paragraphStyle.firstLineHeadIndent = indent
        paragraphStyle.headIndent = indent
        let bodySize = CGFloat(preferences.fontSize)
        let bodyFont = LeafTypography.bodyFont(family: preferences.bodyFontFamily, size: bodySize, weight: .regular)

        switch kind {
        case .paragraph, .thematicBreak, .codeBlock, .table, .image:
            paragraphStyle.paragraphSpacing = 12
            return [
                .font: bodyFont,
                .foregroundColor: palette.primaryText,
                .paragraphStyle: paragraphStyle,
                .leafBlockDescriptor: descriptor
            ]
        case .heading(let level):
            let spec: (weight: NSFont.Weight, spacingBefore: CGFloat, spacingAfter: CGFloat)
            switch level {
            case 1: spec = (.bold, 20, 12)
            case 2: spec = (.bold, 18, 10)
            case 3: spec = (.semibold, 16, 8)
            case 4: spec = (.semibold, 14, 6)
            case 5: spec = (.semibold, 12, 6)
            default: spec = (.medium, 10, 6)
            }
            let headingSize = CGFloat(preferences.headingFontSize(level: level))
            paragraphStyle.lineHeightMultiple = CGFloat(preferences.headingLineHeightMultiple)
            paragraphStyle.paragraphSpacingBefore = spec.spacingBefore
            paragraphStyle.paragraphSpacing = spec.spacingAfter
            return [
                .font: LeafTypography.bodyFont(family: preferences.bodyFontFamily, size: headingSize, weight: spec.weight),
                .foregroundColor: palette.primaryText,
                .paragraphStyle: paragraphStyle,
                .leafBlockDescriptor: descriptor
            ]
        case .blockquote:
            paragraphStyle.paragraphSpacingBefore = 3
            paragraphStyle.paragraphSpacing = 8
            return [
                .font: bodyFont,
                .foregroundColor: palette.secondaryText,
                .paragraphStyle: paragraphStyle,
                .leafBlockDescriptor: descriptor
            ]
        case .listItem(let listKind, _):
            paragraphStyle.paragraphSpacingBefore = 2
            paragraphStyle.paragraphSpacing = 6

            var attrs: [NSAttributedString.Key: Any] = [
                .font: bodyFont,
                .foregroundColor: palette.primaryText,
                .paragraphStyle: paragraphStyle,
                .leafBlockDescriptor: descriptor
            ]
            if case .task(let checked) = listKind, checked {
                attrs[.foregroundColor] = palette.tertiaryText
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            return attrs
        case .rawMarkdown:
            paragraphStyle.lineHeightMultiple = 1.35
            paragraphStyle.paragraphSpacing = 12
            return [
                .font: NSFont.monospacedSystemFont(ofSize: CGFloat(preferences.codeBlockFontSize), weight: .regular),
                .foregroundColor: palette.secondaryText,
                .paragraphStyle: paragraphStyle,
                .leafBlockDescriptor: descriptor
            ]
        }
    }

    static func styledFont(from base: NSFont, style: InlineStyle) -> NSFont {
        LeafTypography.styledFont(from: base, style: style)
    }
}
