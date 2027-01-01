import AppKit
import CoreText
import LeafCore

// MARK: - Block Descriptor & Decoration Geometry

extension NSAttributedString.Key {
    static let leafBlockDescriptor = NSAttributedString.Key("dev.leaf.blockDescriptor")
    static let leafInlineCode = NSAttributedString.Key("dev.leaf.inlineCode")
    static let leafInlineCodeTrailingKern = NSAttributedString.Key("dev.leaf.inlineCodeTrailingKern")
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
        case headingUnderline(CGRect)
        case blockquoteBars([CGRect])
        case unorderedBullet(CGRect, depth: Int)
        case orderedNumber(rect: CGRect, text: NSAttributedString, baseline: CGPoint)
        case taskCheckbox(box: CGRect, hitRect: CGRect, checked: Bool)

        var rects: [CGRect] {
            switch self {
            case .none:
                return []
            case .headingUnderline(let rect):
                return [rect]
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
        let needsGutter = hasGutterDecoration()
        let hasCodePill = hasInlineCodeAttribute()
        let needsHeadingRule = hasHeadingUnderline()
        guard needsGutter || hasCodePill || needsHeadingRule else {
            return bounds
        }
        // Only expand fragment backing surfaces for fragments that actually draw left-gutter decorations,
        // H1/H2 full-column bottom borders, or inline code pill padding.
        let leftAllowance: CGFloat = needsGutter
            ? max(96.0, layoutFragmentFrame.origin.x + 24.0)
            : (hasCodePill ? 6.0 : 0.0)
        var rightAllowance: CGFloat = hasCodePill ? 10.0 : 0.0
        if needsHeadingRule {
            let containerWidth = resolvedContainerWidth()
            let neededMaxX = max(bounds.maxX, containerWidth - layoutFragmentFrame.origin.x)
            rightAllowance = max(rightAllowance, neededMaxX - bounds.maxX + 2.0)
        }
        let bottomAllowance: CGFloat = needsHeadingRule ? 10.0 : 4.0
        let minBottom = max(bounds.maxY, layoutFragmentFrame.height) + bottomAllowance
        bounds.origin.x -= leftAllowance
        bounds.size.width += leftAllowance + rightAllowance
        bounds.size.height = max(bounds.size.height + bottomAllowance, minBottom - bounds.origin.y)
        return bounds
    }

    private func hasHeadingUnderline() -> Bool {
        if let kind = resolvedDescriptor()?.kind, case .heading(let level) = kind, level == 1 || level == 2 {
            return true
        }
        return false
    }

    private func resolvedContainerWidth() -> CGFloat {
        let owner = ownerTextView
        let fallbackWidth = layoutFragmentFrame.width
        return MainActor.assumeIsolated {
            owner?.textContainer?.size.width ?? owner?.bounds.width ?? fallbackWidth
        }
    }

    static func orderedMarkerFont(for preferences: EditorPreferences) -> NSFont {
        let numberFontSize = max(12.0, CGFloat(preferences.fontSize) - 0.5)
        return NSFont.monospacedDigitSystemFont(ofSize: numberFontSize, weight: .regular)
    }

    private func hasGutterDecoration() -> Bool {
        if let kind = resolvedDescriptor()?.kind, Self.kindDrawsGutterDecoration(kind) {
            return true
        }
        if let trailingKind = trailingExtraLineDescriptor()?.kind, Self.kindDrawsGutterDecoration(trailingKind) {
            return true
        }
        return false
    }

    private static func kindDrawsGutterDecoration(_ kind: BlockKind) -> Bool {
        switch kind {
        case .blockquote, .listItem:
            return true
        default:
            return false
        }
    }

    private func hasInlineCodeAttribute() -> Bool {
        guard let paragraph = textElement as? NSTextParagraph else { return false }
        let attr = paragraph.attributedString
        guard attr.length > 0 else { return false }
        var found = false
        attr.enumerateAttribute(
            .leafInlineCode,
            in: NSRange(location: 0, length: attr.length),
            options: []
        ) { value, range, stop in
            if (value as? Bool) == true, range.length > 0 {
                found = true
                stop.pointee = true
            }
        }
        return found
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

    private func resolvedParagraphFocusAlpha(for blockID: BlockID?) -> CGFloat {
        guard let blockID, let owner = ownerTextView else { return 1.0 }
        return MainActor.assumeIsolated {
            owner.effectiveParagraphFocusAlpha(for: blockID)
        }
    }

    override func draw(at point: CGPoint, in context: CGContext) {
        let appearance = resolvedAppearanceContext()
        let entries = buildEntries(origin: point)
        let primaryBlockID = resolvedDescriptor()?.blockID
        let contentAlpha = resolvedParagraphFocusAlpha(for: primaryBlockID)
        let trailingDescriptor = trailingExtraLineDescriptor()
        let trailingAlpha = trailingDescriptor.map { resolvedParagraphFocusAlpha(for: $0.blockID) } ?? contentAlpha
        let layerRect = renderingSurfaceBounds.offsetBy(dx: point.x, dy: point.y)

        func drawWithAlpha(_ alpha: CGFloat, _ body: () -> Void) {
            guard alpha < 0.999 else {
                body()
                return
            }
            context.saveGState()
            context.setAlpha(alpha)
            context.beginTransparencyLayer(in: layerRect, auxiliaryInfo: nil)
            body()
            context.endTransparencyLayer()
            context.restoreGState()
        }

        let primaryEntries = trailingDescriptor != nil ? Array(entries.dropLast()) : entries
        let trailingEntry = trailingDescriptor != nil ? entries.last : nil

        drawWithAlpha(contentAlpha) {
            for entry in primaryEntries {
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
                context.setLineWidth(1.0)
                for rect in codePills {
                    let path = CGPath(roundedRect: rect, cornerWidth: 3.0, cornerHeight: 3.0, transform: nil)
                    context.addPath(path)
                    context.drawPath(using: .fillStroke)
                }
                context.restoreGState()
            }

            super.draw(at: point, in: context)
        }

        if let trailingEntry {
            drawWithAlpha(trailingAlpha) {
                context.saveGState()
                draw(trailingEntry.decoration, palette: appearance.palette, in: context)
                context.restoreGState()
            }
        }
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

                // `NSTextLineFragment.locationForCharacter(at:)` expects paragraph-relative UTF-16 indices.
                let startX = line.locationForCharacter(at: overlapStart).x
                var endX = line.locationForCharacter(at: overlapEnd).x
                if overlapEnd == lineEnd && endX <= startX + 0.5 {
                    endX = line.typographicBounds.width
                }
                // Exclude trailing spacing kern added after inline code so the pill hugs the code glyphs
                // and keeps clear air between the border and adjacent prose or punctuation.
                if overlapEnd == codeEnd, overlapEnd > overlapStart,
                   let trailingKern = attr.attribute(.leafInlineCodeTrailingKern, at: overlapEnd - 1, effectiveRange: nil) as? CGFloat,
                   trailingKern > 0 {
                    endX = max(startX + 1.0, endX - trailingKern)
                }
                let minX = min(startX, endX)
                let width = abs(endX - startX)
                guard width > 0.5 else { continue }

                let lineBounds = line.typographicBounds
                let baselineY = origin.y + lineBounds.minY + line.glyphOrigin.y
                let codeFont = (attr.attribute(.font, at: overlapStart, effectiveRange: nil) as? NSFont)
                    ?? NSFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
                // Anchor the pill to the actual glyph baseline rather than `typographicBounds` so
                // extra `lineHeightMultiple` top leading never shifts the pill upward off-center.
                let padY = max(2.0, (codeFont.capHeight * 0.32 * 2.0).rounded() / 2.0)
                let pillTop = baselineY - max(codeFont.ascender + 0.5, codeFont.capHeight + padY)
                let pillBottom = baselineY + max(-codeFont.descender + 1.0, padY)
                let pillRect = CGRect(
                    x: origin.x + lineBounds.minX + minX - 2.0,
                    y: pillTop,
                    width: width + 4.0,
                    height: max(12.0, pillBottom - pillTop)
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

    private func lineBodyFont(for line: NSTextLineFragment) -> NSFont {
        if let paragraph = textElement as? NSTextParagraph,
           paragraph.attributedString.length > 0 {
            let idx = min(max(0, line.characterRange.location), paragraph.attributedString.length - 1)
            if let font = paragraph.attributedString.attribute(.font, at: idx, effectiveRange: nil) as? NSFont {
                return font
            }
        }
        let appearance = resolvedAppearanceContext()
        return LeafTypography.bodyFont(
            family: appearance.preferences.bodyFontFamily,
            size: CGFloat(appearance.preferences.fontSize),
            weight: .regular
        )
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
        // Anchor decorations to the line's actual glyph baseline rather than `typographicBounds.midY`
        // so extra top leading from `lineHeightMultiple` never lifts markers above the text.
        let firstBaselineY = origin.y + firstBounds.minY + firstLine.glyphOrigin.y
        let lastBaselineY = origin.y + lastBounds.minY + lastLine.glyphOrigin.y
        let bodyFont = lineBodyFont(for: firstLine)
        let visualCenterY = firstBaselineY - bodyFont.capHeight * 0.5

        switch kind {
        case .paragraph, .thematicBreak, .codeBlock, .table, .image, .htmlComment, .htmlBlock, .rawMarkdown:
            return .none

        case .heading(let level):
            guard level == 1 || level == 2 else { return .none }
            let containerZeroX = origin.x - layoutFragmentFrame.origin.x
            let ruleWidth = max(lastBounds.width, resolvedContainerWidth())
            let ruleY = floor(lastBaselineY - bodyFont.descender + (level == 1 ? 6.0 : 5.0))
            return .headingUnderline(CGRect(x: containerZeroX, y: ruleY, width: ruleWidth, height: 1.0))

        case .blockquote(let depth):
            let clamped = max(1, min(depth, 6))
            let barTop = firstBaselineY - bodyFont.ascender - 1.0
            let barBottom = lastBaselineY - bodyFont.descender + 1.0
            let barHeight = max(14, barBottom - barTop)
            let rects = (0..<clamped).map { level -> CGRect in
                let x = textLeftX - CGFloat(clamped - level) * 18.0 + 4.0
                return CGRect(x: x, y: barTop, width: 3.5, height: barHeight)
            }
            return .blockquoteBars(rects)

        case .listItem(let listKind, let depth):
            switch listKind {
            case .unordered:
                let radius: CGFloat = 2.6
                let centerX = textLeftX - 13.0
                let dotRect = CGRect(
                    x: centerX - radius,
                    y: visualCenterY - radius,
                    width: radius * 2,
                    height: radius * 2
                )
                return .unorderedBullet(dotRect, depth: depth)

            case .ordered(let number):
                let appearance = resolvedAppearanceContext()
                let numberFont = Self.orderedMarkerFont(for: appearance.preferences)
                let str = NSAttributedString(
                    string: "\(number).",
                    attributes: [
                        .font: numberFont,
                        .foregroundColor: appearance.palette.primaryText
                    ]
                )
                let size = str.size()
                let width = ceil(size.width)
                let height = ceil(numberFont.ascender - numberFont.descender)
                let x = textLeftX - 8.0 - width
                let rect = CGRect(x: x, y: firstBaselineY - numberFont.ascender, width: width, height: height)
                let baseline = CGPoint(x: x, y: firstBaselineY)
                return .orderedNumber(rect: rect, text: str, baseline: baseline)

            case .task(let checked):
                let boxSize: CGFloat = 13.0
                let boxX = textLeftX - 20.0
                let boxRect = CGRect(x: boxX, y: visualCenterY - boxSize / 2.0, width: boxSize, height: boxSize)
                let hitRect = CGRect(x: boxX - 2.5, y: visualCenterY - 9.0, width: 18.0, height: 18.0)
                return .taskCheckbox(box: boxRect, hitRect: hitRect, checked: checked)
            }
        }
    }

    private func draw(_ decoration: RenderedDecoration, palette: LeafThemePalette, in context: CGContext) {
        switch decoration {
        case .none:
            break

        case .headingUnderline(let rect):
            context.setFillColor(palette.headingRule.cgColor)
            context.fill(rect)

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
            context.setFillColor(palette.primaryText.cgColor)
            context.setStrokeColor(palette.primaryText.cgColor)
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
            let path = CGPath(roundedRect: rect, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
            if checked {
                context.setFillColor(palette.taskCheckboxCheckedFill.cgColor)
                context.addPath(path)
                context.fillPath()

                context.setStrokeColor(palette.primaryText.cgColor)
                context.setLineWidth(1.45)
                context.setLineCap(.round)
                context.setLineJoin(.round)
                context.beginPath()
                context.move(to: CGPoint(x: rect.minX + 3.0, y: rect.midY + 0.3))
                context.addLine(to: CGPoint(x: rect.minX + 5.4, y: rect.maxY - 3.2))
                context.addLine(to: CGPoint(x: rect.maxX - 2.8, y: rect.minY + 3.3))
                context.strokePath()
            } else {
                context.setStrokeColor(palette.secondaryText.withAlphaComponent(0.78).cgColor)
                context.setLineWidth(1.15)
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
    private(set) var paragraphFocusEnabled: Bool = false
    private(set) var paragraphFocusActiveBlockIDs: Set<BlockID> = []
    private var paragraphFocusDisplayAlphas: [BlockID: CGFloat] = [:]
    private var paragraphFocusStartAlphas: [BlockID: CGFloat] = [:]
    private var paragraphFocusTargetAlphas: [BlockID: CGFloat] = [:]
    private let paragraphFocusAnimator = EaseOutAnimationDriver()
    let smoothCaret = SmoothCaretController()
    var reduceMotionProvider: (() -> Bool)?
    private var modelSyncDepth = 0
    private var isSyncingModel: Bool { modelSyncDepth > 0 }
    private var isSettingMarkedText = false
    private var preMarkedSelection: DocumentSelection?
    private var verticalSelectionAnchorOffset: Int?
    private var inputTrigger = CaretInputTriggerTracker()
    private var windowKeyObservers: [NotificationToken] = []
    private var cachedRequiredHeightWidth: CGFloat?
    private var cachedRequiredHeight: CGFloat?
    private var hasCompletedInitialLayout = false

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
    var onHeightChanged: (() -> Void)?
    var onSelectionChanged: ((DocumentSelection) -> Void)?
    var onTypingStyleQuery: (() -> TypingStyle)?
    var onResolveLinkAtPosition: ((DocumentPosition) -> InlineLink?)?
    var onOpenLinkPopover: ((InlineLink, NSRect) -> Void)?
    var onRequestLinkPopover: (() -> Void)?
    var onNavigateOut: ((CanvasNavigationDirection) -> Bool)?
    var onFocusGained: ((UUID) -> Void)?
    var onPasteFromPasteboard: ((NSPasteboard) -> Bool)?
    var onHandleImageDrop: ((any NSDraggingInfo) -> Bool)?
    var onHandleMarkdownFileDrop: ((any NSDraggingInfo) -> Bool)?
    weak var selectionCoordinator: (any CanvasSelectionCoordinating)?

    init(
        segment: FlowSegment,
        palette: LeafThemePalette = LeafTheme.palette(for: .system),
        preferences: EditorPreferences = .default,
        initialWidth: CGFloat = 680
    ) {
        self.segmentID = segment.id
        self.currentSegment = segment
        self.themePalette = palette
        self.editorPreferences = preferences

        let resolvedWidth = max(120, initialWidth)
        let contentStorage = NSTextContentStorage()
        let layoutManager = NSTextLayoutManager()
        let container = NSTextContainer(size: NSSize(width: resolvedWidth, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layoutManager.textContainer = container
        contentStorage.addTextLayoutManager(layoutManager)

        super.init(frame: NSRect(x: 0, y: 0, width: resolvedWidth, height: 40), textContainer: container)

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
        textContainerInset = NSSize(width: 0, height: 2)
        insertionPointColor = palette.caretColor
        selectedTextAttributes = [.backgroundColor: palette.selectionFill]
        smoothCaret.attach(to: self)

        apply(segment: segment, caretPosition: nil, deferLayout: true)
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
                    self.hasCompletedInitialLayout = true
                }
                self.cachedRequiredHeightWidth = nil
                self.cachedRequiredHeight = nil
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
            isFocused: isFocused && crossBlockSelectedRange == nil,
            hasMarkedText: hasMarkedText(),
            selectedRange: range,
            caretColor: resolvedCaretColor,
            animated: animated
        ) { [weak self] in
            guard let self else { return nil }
            return self.caretRect(
                forSegmentUTF16Offset: range.location,
                useUpstreamAffinity: self.selectionAffinity == .upstream
            )
        }

        insertionPointColor = hideNative ? .clear : resolvedCaretColor
        setNativeInsertionIndicatorHidden(hideNative)
    }

    private func setNativeInsertionIndicatorHidden(_ hidden: Bool) {
        for subview in subviews where subview is NSTextInsertionIndicator {
            subview.isHidden = hidden
        }
    }

    func caretRect(forSegmentUTF16Offset utf16Offset: Int, useUpstreamAffinity: Bool = false) -> CGRect? {
        guard let layoutManager = textLayoutManager else { return nil }
        let docRange = layoutManager.documentRange
        layoutManager.ensureLayout(for: docRange)

        let nsText = string as NSString
        let totalLen = nsText.length
        let clamped = max(0, min(utf16Offset, totalLen))
        let origin = textContainerOrigin
        let font = caretFont(forSegmentUTF16Offset: clamped, nsText: nsText)
        let topAboveBaseline = min(font.ascender, font.capHeight + max(2.2, font.pointSize * 0.13))
        let bottomBelowBaseline = max(-font.descender, font.pointSize * 0.22)
        let tightHeight = max(14.0, topAboveBaseline + bottomBelowBaseline)

        if let loc = layoutManager.location(docRange.location, offsetBy: clamped),
           let textRange = NSTextRange(location: loc, end: loc) {
            var resolved: CGRect?
            let segmentOptions: NSTextLayoutManager.SegmentOptions = useUpstreamAffinity ? [.upstreamAffinity] : []
            layoutManager.enumerateTextSegments(in: textRange, type: .selection, options: segmentOptions) { _, frame, _, _ in
                if frame.height > 1 {
                    resolved = frame.offsetBy(dx: origin.x, dy: origin.y)
                    return false
                }
                return true
            }

            if let segmentRect = resolved {
                if let baselineY = resolvedLineBaselineY(
                    for: loc,
                    targetMidY: segmentRect.midY,
                    layoutManager: layoutManager,
                    textOrigin: origin
                ) {
                    return CGRect(
                        x: segmentRect.minX,
                        y: baselineY - topAboveBaseline,
                        width: 2.0,
                        height: tightHeight
                    )
                }
                let centeredTop = segmentRect.midY - tightHeight / 2.0
                return CGRect(x: segmentRect.minX, y: centeredTop, width: 2.0, height: tightHeight)
            }
        }

        return CGRect(x: origin.x, y: origin.y, width: 2.0, height: tightHeight)
    }

    private func caretFont(forSegmentUTF16Offset clamped: Int, nsText: NSString) -> NSFont {
        let blockBaseFont: NSFont? = {
            guard let pos = currentSegment.documentPosition(forSegmentUTF16Offset: clamped),
                  let block = currentSegment.blocks.first(where: { $0.id == pos.blockID }) else {
                return nil
            }
            return Self.baseAttributes(
                for: block.kind,
                blockID: block.id,
                preferences: editorPreferences,
                palette: themePalette
            )[.font] as? NSFont
        }()

        let totalLen = nsText.length
        var sampleIndex: Int?
        if clamped < totalLen && nsText.character(at: clamped) != 0x0A {
            sampleIndex = clamped
        } else if clamped > 0 && nsText.character(at: clamped - 1) != 0x0A {
            sampleIndex = clamped - 1
        }

        let attrFont: NSFont? = sampleIndex.flatMap { idx in
            let attr = attributedString()
            guard idx >= 0 && idx < attr.length else { return nil }
            return attr.attribute(.font, at: idx, effectiveRange: nil) as? NSFont
        }

        if let blockBaseFont, let attrFont {
            return attrFont.pointSize >= blockBaseFont.pointSize ? attrFont : blockBaseFont
        }
        return blockBaseFont
            ?? attrFont
            ?? (typingAttributes[.font] as? NSFont)
            ?? LeafTypography.bodyFont(family: editorPreferences.bodyFontFamily, size: CGFloat(editorPreferences.fontSize))
    }

    private func resolvedLineBaselineY(
        for location: NSTextLocation,
        targetMidY: CGFloat,
        layoutManager: NSTextLayoutManager,
        textOrigin: NSPoint
    ) -> CGFloat? {
        var fragment = layoutManager.textLayoutFragment(for: location)
        if fragment == nil {
            layoutManager.enumerateTextLayoutFragments(
                from: layoutManager.documentRange.location,
                options: [.ensuresLayout]
            ) { frag in
                fragment = frag
                return true
            }
        }
        guard let fragment, !fragment.textLineFragments.isEmpty else {
            return nil
        }

        let fragOrigin = fragment.layoutFragmentFrame.origin
        var chosenLine = fragment.textLineFragments[0]
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for line in fragment.textLineFragments {
            let lineBounds = line.typographicBounds.offsetBy(
                dx: textOrigin.x + fragOrigin.x,
                dy: textOrigin.y + fragOrigin.y
            )
            let dist: CGFloat
            if targetMidY < lineBounds.minY {
                dist = lineBounds.minY - targetMidY
            } else if targetMidY > lineBounds.maxY {
                dist = targetMidY - lineBounds.maxY
            } else {
                dist = 0
            }
            if dist < bestDistance {
                bestDistance = dist
                chosenLine = line
                if dist == 0 { break }
            }
        }

        return textOrigin.y + fragOrigin.y + chosenLine.typographicBounds.minY + chosenLine.glyphOrigin.y
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    /// Breaks TextKit 2 delegate back-references and releases all document text/callbacks
    /// when a FlowTextView is permanently unmounted or its window closes.
    func teardownForRemoval() {
        paragraphFocusAnimator.stop()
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
        onHeightChanged = nil
        onSelectionChanged = nil
        onTypingStyleQuery = nil
        onResolveLinkAtPosition = nil
        onOpenLinkPopover = nil
        onRequestLinkPopover = nil
        onNavigateOut = nil
        onFocusGained = nil
        onPasteFromPasteboard = nil
        onHandleImageDrop = nil
        onHandleMarkdownFileDrop = nil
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
        case .paragraph, .heading, .thematicBreak, .codeBlock, .table, .image, .htmlComment, .htmlBlock, .rawMarkdown:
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
            return CGFloat(visualDepth + 1) * 30.0 + extraOrderedIndent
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

    /// Computes top Y positions (in view coordinates) for multiple blocks in a single layout pass.
    func blockTopOffsets(for blockIDs: Set<BlockID>) -> [BlockID: CGFloat] {
        guard !blockIDs.isEmpty, let layoutManager = textLayoutManager else { return [:] }
        let docRange = layoutManager.documentRange
        layoutManager.ensureLayout(for: docRange)
        let originY = textContainerOrigin.y
        var result: [BlockID: CGFloat] = [:]
        result.reserveCapacity(blockIDs.count)

        for block in currentSegment.blocks where blockIDs.contains(block.id) {
            guard let offset = currentSegment.segmentUTF16Offset(for: DocumentPosition(blockID: block.id, utf16Offset: 0)),
                  let startLoc = layoutManager.location(docRange.location, offsetBy: offset) else {
                continue
            }
            if let fragment = layoutManager.textLayoutFragment(for: startLoc) {
                result[block.id] = fragment.layoutFragmentFrame.minY + originY
            } else {
                result[block.id] = originY
            }
        }
        return result
    }

    func blockBoundingRect(for blockID: BlockID) -> NSRect? {
        guard let block = currentSegment.blocks.first(where: { $0.id == blockID }) else {
            return nil
        }
        let startPos = DocumentPosition(blockID: blockID, utf16Offset: 0)
        let endPos = DocumentPosition(blockID: blockID, utf16Offset: (block.plainText as NSString).length)
        guard let startOffset = currentSegment.segmentUTF16Offset(for: startPos),
              let endOffset = currentSegment.segmentUTF16Offset(for: endPos) else {
            return nil
        }
        guard let layoutManager = textLayoutManager else { return nil }
        let docRange = layoutManager.documentRange
        layoutManager.ensureLayout(for: docRange)
        let origin = textContainerOrigin

        if let startLoc = layoutManager.location(docRange.location, offsetBy: startOffset),
           let fragment = layoutManager.textLayoutFragment(for: startLoc) {
            if startOffset == endOffset {
                return fragment.layoutFragmentFrame.offsetBy(dx: origin.x, dy: origin.y)
            }
            if let endLoc = layoutManager.location(docRange.location, offsetBy: endOffset),
               layoutManager.textLayoutFragment(for: endLoc) === fragment {
                return fragment.layoutFragmentFrame.offsetBy(dx: origin.x, dy: origin.y)
            }
        }
        return boundingRect(for: DocumentSelection(anchor: startPos, focus: endPos))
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
            let pointInLine = CGPoint(
                x: localPoint.x - line.typographicBounds.minX,
                y: localPoint.y - line.typographicBounds.minY
            )
            let charIdxInFragment = line.characterIndex(for: pointInLine)
            let lineRange = line.characterRange
            guard charIdxInFragment >= lineRange.location && charIdxInFragment < NSMaxRange(lineRange) else {
                continue
            }

            let fragmentStart = layoutManager.offset(from: docRange.location, to: fragment.rangeInElement.location)
            let segmentOffset = fragmentStart + charIdxInFragment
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
            let fragmentStart: Int
            let fragmentEnd: Int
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
            let fragmentEnd = layoutManager.offset(from: docRange.location, to: fragment.rangeInElement.endLocation)
            let fragOrigin = fragment.layoutFragmentFrame.origin
            for line in fragment.textLineFragments {
                let globalStart = fragmentStart + line.characterRange.location
                let globalEnd = globalStart + line.characterRange.length
                let boundsInContainer = line.typographicBounds.offsetBy(dx: fragOrigin.x, dy: fragOrigin.y)
                candidates.append(
                    LineCandidate(
                        fragmentStart: fragmentStart,
                        fragmentEnd: fragmentEnd,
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
        // On soft-wrapped lines ending with a space before the next visual line, keep end-of-line
        // clicks on the clicked visual line instead of jumping down to the next line's start.
        let isSoftWrappedLine = chosen.globalEnd < min(chosen.fragmentEnd, totalLen)
        let visualLineEnd: Int
        if isSoftWrappedLine,
           lineContentEnd > chosen.globalStart,
           nsText.character(at: lineContentEnd - 1) == 0x20 {
            visualLineEnd = lineContentEnd - 1
        } else {
            visualLineEnd = lineContentEnd
        }
        let lineContentLength = max(0, visualLineEnd - chosen.globalStart)

        if lineContentLength == 0 {
            return currentSegment.documentPosition(forSegmentUTF16Offset: chosen.globalStart)
        }

        let localX = containerPoint.x - chosen.fragmentOrigin.x
        let lineBounds = chosen.line.typographicBounds
        if localX <= lineBounds.minX {
            return currentSegment.documentPosition(forSegmentUTF16Offset: chosen.globalStart)
        }
        if localX >= lineBounds.maxX {
            return currentSegment.documentPosition(forSegmentUTF16Offset: visualLineEnd)
        }

        let pointInLine = CGPoint(
            x: localX - lineBounds.minX,
            y: lineBounds.height / 2.0
        )
        // NSTextLineFragment.characterIndex(for:) returns a paragraph-relative UTF-16 index
        // inside `chosen.line.characterRange`.
        let lineRange = chosen.line.characterRange
        let rawCharIdx = chosen.line.characterIndex(for: pointInLine)
        let clampedInLineRange = max(
            lineRange.location,
            min(rawCharIdx, lineRange.location + lineContentLength)
        )
        var segmentOffset = chosen.fragmentStart + clampedInLineRange
        if segmentOffset < visualLineEnd {
            let fraction = chosen.line.fractionOfDistanceThroughGlyph(for: pointInLine)
            if fraction > 0.5 {
                let composed = nsText.rangeOfComposedCharacterSequence(at: segmentOffset)
                segmentOffset = min(visualLineEnd, NSMaxRange(composed))
            }
        }

        segmentOffset = max(0, min(segmentOffset, totalLen))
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
        syncSmoothCaret(animated: false)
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

    // MARK: - Paragraph Focus Dimming

    func effectiveParagraphFocusAlpha(for blockID: BlockID) -> CGFloat {
        if let display = paragraphFocusDisplayAlphas[blockID] {
            return display
        }
        guard paragraphFocusEnabled else { return 1.0 }
        return paragraphFocusActiveBlockIDs.contains(blockID) ? 1.0 : EditorCanvasHost.paragraphFocusDimmedAlpha
    }

    func setParagraphFocus(
        enabled: Bool,
        activeBlockIDs: Set<BlockID>,
        animated: Bool,
        duration: TimeInterval = LeafMotion.standardDuration
    ) {
        let previousEnabled = paragraphFocusEnabled
        paragraphFocusEnabled = enabled
        paragraphFocusActiveBlockIDs = activeBlockIDs

        var startAlphas: [BlockID: CGFloat] = [:]
        var targetAlphas: [BlockID: CGFloat] = [:]
        var hasChange = (previousEnabled != enabled)

        for block in currentSegment.blocks {
            let current = paragraphFocusDisplayAlphas[block.id] ?? (previousEnabled ? (paragraphFocusTargetAlphas[block.id] ?? 1.0) : 1.0)
            let target: CGFloat = (!enabled || activeBlockIDs.contains(block.id)) ? 1.0 : EditorCanvasHost.paragraphFocusDimmedAlpha
            startAlphas[block.id] = current
            targetAlphas[block.id] = target
            if abs(current - target) > 0.005 {
                hasChange = true
            }
        }

        guard hasChange else {
            if !enabled {
                paragraphFocusAnimator.stop()
                paragraphFocusDisplayAlphas.removeAll()
                paragraphFocusTargetAlphas.removeAll()
            }
            return
        }

        if animated && duration > 0 {
            paragraphFocusStartAlphas = startAlphas
            paragraphFocusTargetAlphas = targetAlphas
            paragraphFocusDisplayAlphas = startAlphas
            paragraphFocusAnimator.start(
                duration: duration,
                onFrame: { [weak self] eased in
                    guard let self else { return }
                    for (blockID, target) in self.paragraphFocusTargetAlphas {
                        let start = self.paragraphFocusStartAlphas[blockID] ?? 1.0
                        self.paragraphFocusDisplayAlphas[blockID] = start + (target - start) * eased
                    }
                    self.invalidateParagraphFocusRendering()
                },
                onComplete: { [weak self] in
                    guard let self else { return }
                    if self.paragraphFocusEnabled {
                        self.paragraphFocusDisplayAlphas = self.paragraphFocusTargetAlphas
                    } else {
                        self.paragraphFocusDisplayAlphas.removeAll()
                    }
                    self.invalidateParagraphFocusRendering()
                }
            )
            invalidateParagraphFocusRendering()
        } else {
            paragraphFocusAnimator.stop()
            paragraphFocusTargetAlphas = targetAlphas
            if enabled {
                paragraphFocusDisplayAlphas = targetAlphas
            } else {
                paragraphFocusDisplayAlphas.removeAll()
            }
            invalidateParagraphFocusRendering()
        }
    }

    private func invalidateParagraphFocusRendering() {
        if let layoutManager = textLayoutManager {
            layoutManager.invalidateRenderingAttributes(for: layoutManager.documentRange)
        }
        needsDisplay = true
        for subview in subviews {
            subview.needsDisplay = true
            subview.layer?.setNeedsDisplay()
            subview.layer?.sublayers?.forEach { $0.setNeedsDisplay() }
        }
        layer?.setNeedsDisplay()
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

    func apply(segment: FlowSegment, caretPosition: DocumentPosition?, deferLayout: Bool = false) {
        currentSegment = segment
        if paragraphFocusEnabled {
            var updatedAlphas: [BlockID: CGFloat] = [:]
            for block in segment.blocks {
                let target: CGFloat = paragraphFocusActiveBlockIDs.contains(block.id) ? 1.0 : EditorCanvasHost.paragraphFocusDimmedAlpha
                updatedAlphas[block.id] = paragraphFocusDisplayAlphas[block.id] ?? target
            }
            paragraphFocusDisplayAlphas = updatedAlphas
        }
        cachedRequiredHeightWidth = nil
        cachedRequiredHeight = nil

        modelSyncDepth += 1
        defer { modelSyncDepth -= 1 }
        verticalSelectionAnchorOffset = nil

        if hasMarkedText() {
            super.unmarkText()
            onComposingChanged?(false)
        }
        autoreleasepool {
            let attributed = Self.renderAttributedString(
                for: segment,
                preferences: editorPreferences,
                palette: themePalette
            )
            if let storage = textContentStorage {
                storage.performEditingTransaction {
                    storage.textStorage?.setAttributedString(attributed)
                }
            } else {
                textStorage?.setAttributedString(attributed)
            }
        }

        if let caretPosition, let utf16Offset = segment.segmentUTF16Offset(for: caretPosition) {
            setSelectedRange(NSRange(location: utf16Offset, length: 0))
            updateTypingAttributes(for: caretPosition.blockID, in: segment)
        } else if let firstBlock = segment.blocks.first {
            updateTypingAttributes(for: firstBlock.id, in: segment)
        }

        if let layoutManager = textLayoutManager {
            layoutManager.invalidateLayout(for: layoutManager.documentRange)
            if !deferLayout {
                layoutManager.ensureLayout(for: layoutManager.documentRange)
                layoutManager.textViewportLayoutController.layoutViewport()
                hasCompletedInitialLayout = true
            } else {
                hasCompletedInitialLayout = false
            }
        }
        invalidateIntrinsicContentSize()
        syncSmoothCaret(animated: !deferLayout)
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
        if let cachedWidth = cachedRequiredHeightWidth,
           let cachedHeight = cachedRequiredHeight,
           abs(cachedWidth - targetWidth) <= 0.5,
           !hasMarkedText() {
            return cachedHeight
        }
        if let container = textContainer, abs(container.size.width - targetWidth) > 0.5 {
            container.size = NSSize(width: targetWidth, height: .greatestFiniteMagnitude)
            hasCompletedInitialLayout = false
        }
        guard let layoutManager = textLayoutManager else {
            return 40
        }
        let range = layoutManager.documentRange
        let measuredHeight: CGFloat = autoreleasepool {
            layoutManager.ensureLayout(for: range)
            hasCompletedInitialLayout = true
            var maxY: CGFloat = 0
            layoutManager.enumerateTextLayoutFragments(
                from: range.location,
                options: [.ensuresLayout]
            ) { fragment in
                maxY = max(maxY, fragment.layoutFragmentFrame.maxY)
                return true
            }
            let minLineHeight: CGFloat = max(
                36.0,
                ceil(CGFloat(editorPreferences.fontSize) * CGFloat(editorPreferences.lineHeightMultiple) * 1.4)
            )
            return max(minLineHeight, ceil(maxY)) + textContainerInset.height * 2
        }
        if !hasMarkedText() {
            cachedRequiredHeightWidth = targetWidth
            cachedRequiredHeight = measuredHeight
        }
        return measuredHeight
    }

    func refreshViewportLayout() {
        guard let layoutManager = textLayoutManager else { return }
        if !hasCompletedInitialLayout {
            layoutManager.ensureLayout(for: layoutManager.documentRange)
            hasCompletedInitialLayout = true
        }
        layoutManager.textViewportLayoutController.layoutViewport()
        syncSmoothCaret(animated: false)
        needsDisplay = true
    }

    // A window can display the caret before it needs a text input session.
    // Activate the native context before AppKit interprets the first keystroke.
    var defersInputContext = false

    override var inputContext: NSTextInputContext? {
        defersInputContext ? nil : super.inputContext
    }

    private func prepareForInput() {
        guard defersInputContext else { return }
        defersInputContext = false
        if window?.firstResponder === self, window?.isKeyWindow == true {
            inputContext?.activate()
        }
    }

    override func keyDown(with event: NSEvent) {
        prepareForInput()
        inputTrigger.beginKeyboard()
        defer { inputTrigger.endKeyboard() }
        super.keyDown(with: event)
    }

    override func doCommand(by selector: Selector) {
        inputTrigger.beginKeyboard()
        defer { inputTrigger.endKeyboard() }
        super.doCommand(by: selector)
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
            defersInputContext = false
            smoothCaret.deactivate()
            insertionPointColor = themePalette.caretColor
            setNativeInsertionIndicatorHidden(false)
        }
        return ok
    }

    func focusAtStart() {
        modelSyncDepth += 1
        verticalSelectionAnchorOffset = nil
        setSelectedRange(NSRange(location: 0, length: 0))
        if let firstBlock = currentSegment.blocks.first {
            updateTypingAttributes(for: firstBlock.id, in: currentSegment)
        }
        modelSyncDepth -= 1
        window?.makeFirstResponder(self)
        syncSmoothCaret(animated: false)
        scrollCaretIntoVisibleCanvas(at: 0)
    }

    func focusAtEnd() {
        let len = (string as NSString).length
        modelSyncDepth += 1
        verticalSelectionAnchorOffset = nil
        setSelectedRange(NSRange(location: len, length: 0))
        if let lastBlock = currentSegment.blocks.last {
            updateTypingAttributes(for: lastBlock.id, in: currentSegment)
        }
        modelSyncDepth -= 1
        window?.makeFirstResponder(self)
        syncSmoothCaret(animated: false)
        scrollCaretIntoVisibleCanvas(at: len)
    }

    func focus(at position: DocumentPosition) {
        let offset = currentSegment.segmentUTF16Offset(for: position) ?? 0
        modelSyncDepth += 1
        verticalSelectionAnchorOffset = nil
        setSelectedRange(NSRange(location: offset, length: 0))
        updateTypingAttributes(for: position.blockID, in: currentSegment)
        modelSyncDepth -= 1
        window?.makeFirstResponder(self)
        syncSmoothCaret(animated: false)
        scrollCaretIntoVisibleCanvas(at: offset)
    }

    private func scrollCaretIntoVisibleCanvas(
        at utf16Offset: Int? = nil,
        trigger: CaretRevealTrigger = .programmatic
    ) {
        guard let coordinator = selectionCoordinator else { return }
        let offset = utf16Offset ?? selectedRange().location
        let useUpstream = utf16Offset == nil && selectionAffinity == .upstream
        guard let rect = caretRect(forSegmentUTF16Offset: offset, useUpstreamAffinity: useUpstream) else { return }
        coordinator.ensureVisible(rect: rect, in: self, trigger: trigger)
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
        verticalSelectionAnchorOffset = nil
        if makeFirstResponder {
            window?.makeFirstResponder(self)
        }
        setSelectedRange(targetRange)
        updateTypingAttributes(for: selection.focus.blockID, in: currentSegment)
        modelSyncDepth -= 1
        syncSmoothCaret(animated: false)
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
        inputTrigger.beginKeyboard()
        defer { inputTrigger.endKeyboard() }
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
        inputTrigger.beginKeyboard()
        defer { inputTrigger.endKeyboard() }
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
        inputTrigger.beginKeyboard()
        defer { inputTrigger.endKeyboard() }
        verticalSelectionAnchorOffset = nil
        if !hasMarkedText(), selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.collapseCrossBlockSelection(toStart: true)
            return
        }
        let sel = selectedRange()
        if !hasMarkedText() && sel.length == 0 && sel.location == 0 {
            if onNavigateOut?(.up) == true {
                return
            }
        }
        super.moveLeft(sender)
    }

    override func moveRight(_ sender: Any?) {
        inputTrigger.beginKeyboard()
        defer { inputTrigger.endKeyboard() }
        verticalSelectionAnchorOffset = nil
        if !hasMarkedText(), selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.collapseCrossBlockSelection(toStart: false)
            return
        }
        let sel = selectedRange()
        if !hasMarkedText() && sel.length == 0 && sel.location >= (string as NSString).length {
            if onNavigateOut?(.down) == true {
                return
            }
        }
        super.moveRight(sender)
    }

    override func moveWordLeft(_ sender: Any?) {
        inputTrigger.beginKeyboard()
        defer { inputTrigger.endKeyboard() }
        super.moveWordLeft(sender)
    }

    override func moveWordRight(_ sender: Any?) {
        inputTrigger.beginKeyboard()
        defer { inputTrigger.endKeyboard() }
        super.moveWordRight(sender)
    }

    override func moveToBeginningOfLine(_ sender: Any?) {
        inputTrigger.beginKeyboard()
        defer { inputTrigger.endKeyboard() }
        super.moveToBeginningOfLine(sender)
    }

    override func moveToEndOfLine(_ sender: Any?) {
        inputTrigger.beginKeyboard()
        defer { inputTrigger.endKeyboard() }
        super.moveToEndOfLine(sender)
    }

    override func moveToBeginningOfParagraph(_ sender: Any?) {
        inputTrigger.beginKeyboard()
        defer { inputTrigger.endKeyboard() }
        super.moveToBeginningOfParagraph(sender)
    }

    override func moveToEndOfParagraph(_ sender: Any?) {
        inputTrigger.beginKeyboard()
        defer { inputTrigger.endKeyboard() }
        super.moveToEndOfParagraph(sender)
    }

    override func moveToBeginningOfDocument(_ sender: Any?) {
        inputTrigger.beginKeyboard()
        defer { inputTrigger.endKeyboard() }
        super.moveToBeginningOfDocument(sender)
    }

    override func moveToEndOfDocument(_ sender: Any?) {
        inputTrigger.beginKeyboard()
        defer { inputTrigger.endKeyboard() }
        super.moveToEndOfDocument(sender)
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
        scrollCaretIntoVisibleCanvas(at: nextFocus)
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
        scrollCaretIntoVisibleCanvas(at: nextFocus)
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
        prepareForInput()
        inputTrigger.beginPointer()
        defer { inputTrigger.endPointer() }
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
        inputTrigger.beginPointer()
        defer { inputTrigger.endPointer() }
        if !hasMarkedText(), let coordinator = selectionCoordinator {
            coordinator.handleMouseDraggedForDragSelection(event)
            return
        }
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        inputTrigger.beginPointer()
        defer { inputTrigger.endPointer() }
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
        prepareForInput()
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
            if let layoutManager = textLayoutManager {
                layoutManager.ensureLayout(for: layoutManager.documentRange)
                layoutManager.textViewportLayoutController.layoutViewport()
            }
            invalidateIntrinsicContentSize()
            onHeightChanged?()
            syncSmoothCaret(animated: false)
            needsDisplay = true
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
            onHeightChanged?()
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
            onHeightChanged?()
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

    override func setSelectedRanges(
        _ ranges: [NSValue],
        affinity: NSSelectionAffinity,
        stillSelecting stillSelectingFlag: Bool
    ) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
        guard !isSyncingModel && !isSettingMarkedText && !hasMarkedText() else { return }
        let primaryRange = selectedRange()
        if let selection = documentSelection(forSegmentRange: primaryRange) {
            onSelectionChanged?(selection)
            updateTypingAttributes(for: selection.focus.blockID, in: currentSegment)
        }
        syncSmoothCaret(animated: !stillSelectingFlag)
        if !stillSelectingFlag && primaryRange.length == 0 && window?.firstResponder === self {
            let trigger = inputTrigger.resolvedTrigger(isCollapsed: true)
            scrollCaretIntoVisibleCanvas(trigger: trigger)
        }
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
        if MarkdownFileDrop.containsMarkdownFile(sender.draggingPasteboard) {
            return .copy
        }
        if ImagePasteboard.containsImage(sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if MarkdownFileDrop.containsMarkdownFile(sender.draggingPasteboard) {
            return .copy
        }
        if ImagePasteboard.containsImage(sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if MarkdownFileDrop.containsMarkdownFile(sender.draggingPasteboard) {
            return onHandleMarkdownFileDrop?(sender) ?? false
        }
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
        if style.contains(.htmlComment) {
            attrs[.foregroundColor] = palette.htmlComment
        }
        if let destination = linkDestination {
            attrs[.leafLinkDestination] = destination
            attrs[.foregroundColor] = palette.link
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            attrs[.underlineColor] = palette.link.withAlphaComponent(0.55)
        }
    }

    private static let inlineCodeSideMargin: CGFloat = 2.5

    internal static func collapsedParagraphSpacing(from previous: BlockKind, to next: BlockKind?) -> CGFloat {
        guard let next else {
            if case .heading(let level) = previous, level == 1 || level == 2 {
                return 8
            }
            return 0
        }
        switch (previous, next) {
        case (.listItem, .listItem):
            return 2
        case (.blockquote, .blockquote):
            return 6
        case (.heading(let level), _):
            if level == 1 { return 14 }
            if level == 2 { return 13 }
            return 10
        case (_, .heading):
            return 16
        case (.listItem, _):
            return 12
        case (.blockquote, _):
            return 12
        case (.paragraph, _):
            return 12
        default:
            return 10
        }
    }

    private static func renderAttributedString(
        for segment: FlowSegment,
        preferences: EditorPreferences = .default,
        palette: LeafThemePalette = LeafTheme.palette(for: .system)
    ) -> NSAttributedString {
        let output = NSMutableAttributedString()
        for (index, block) in segment.blocks.enumerated() {
            let nextKind: BlockKind? = index + 1 < segment.blocks.count ? segment.blocks[index + 1].kind : nil
            let base = baseAttributes(
                for: block.kind,
                blockID: block.id,
                preferences: preferences,
                palette: palette,
                spacingBeforeOverride: 0,
                spacingAfterOverride: collapsedParagraphSpacing(from: block.kind, to: nextKind)
            )
            if block.runs.isEmpty || (block.runs.count == 1 && block.runs[0].text.isEmpty) {
                if index < segment.blocks.count - 1 {
                    output.append(NSAttributedString(string: "\n", attributes: base))
                }
                continue
            }

            let blockStart = output.length
            var codeRanges: [NSRange] = []

            for run in block.runs {
                var attrs = base
                applyInlineAttributes(
                    style: run.style,
                    linkDestination: run.linkDestination,
                    palette: palette,
                    to: &attrs
                )
                let runStart = output.length
                output.append(NSAttributedString(string: run.text, attributes: attrs))
                let runLength = output.length - runStart
                if run.style.contains(.code), runLength > 0 {
                    if let last = codeRanges.last, NSMaxRange(last) == runStart {
                        codeRanges[codeRanges.count - 1] = NSRange(location: last.location, length: last.length + runLength)
                    } else {
                        codeRanges.append(NSRange(location: runStart, length: runLength))
                    }
                }
            }

            let blockEnd = output.length
            if !codeRanges.isEmpty {
                let nsText: NSString = output.mutableString
                for range in codeRanges {
                    if range.location > blockStart {
                        let prevCharRange = nsText.rangeOfComposedCharacterSequence(at: range.location - 1)
                        output.addAttribute(.kern, value: inlineCodeSideMargin, range: prevCharRange)
                    }
                    let rangeEnd = NSMaxRange(range)
                    if rangeEnd < blockEnd {
                        let lastCodeCharRange = nsText.rangeOfComposedCharacterSequence(at: rangeEnd - 1)
                        output.addAttribute(.kern, value: inlineCodeSideMargin, range: lastCodeCharRange)
                        output.addAttribute(.leafInlineCodeTrailingKern, value: inlineCodeSideMargin, range: lastCodeCharRange)
                    }
                }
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
        palette: LeafThemePalette = LeafTheme.palette(for: .system),
        spacingBeforeOverride: CGFloat? = nil,
        spacingAfterOverride: CGFloat? = nil
    ) -> [NSAttributedString.Key: Any] {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineHeightMultiple = CGFloat(preferences.lineHeightMultiple)
        let descriptor = FlowBlockDescriptor(blockID: blockID, kind: kind)
        let indent = headIndent(for: kind)
        paragraphStyle.firstLineHeadIndent = indent
        paragraphStyle.headIndent = indent
        let bodySize = CGFloat(preferences.fontSize)
        let bodyFont = LeafTypography.bodyFont(family: preferences.bodyFontFamily, size: bodySize, weight: .regular)

        func applySpacing(defaultBefore: CGFloat, defaultAfter: CGFloat) {
            paragraphStyle.paragraphSpacingBefore = spacingBeforeOverride ?? defaultBefore
            paragraphStyle.paragraphSpacing = spacingAfterOverride ?? defaultAfter
        }

        switch kind {
        case .paragraph, .thematicBreak, .codeBlock, .table, .image, .htmlBlock:
            applySpacing(defaultBefore: 0, defaultAfter: 12)
            return [
                .font: bodyFont,
                .foregroundColor: palette.primaryText,
                .paragraphStyle: paragraphStyle,
                .leafBlockDescriptor: descriptor
            ]
        case .heading(let level):
            let spec: (weight: NSFont.Weight, spacingBefore: CGFloat, spacingAfter: CGFloat)
            switch level {
            case 1: spec = (.bold, 16, 14)
            case 2: spec = (.bold, 16, 13)
            case 3: spec = (.bold, 16, 10)
            case 4: spec = (.bold, 14, 10)
            case 5: spec = (.semibold, 12, 8)
            default: spec = (.semibold, 12, 8)
            }
            let headingSize = CGFloat(preferences.headingFontSize(level: level))
            paragraphStyle.lineHeightMultiple = CGFloat(preferences.headingLineHeightMultiple)
            applySpacing(defaultBefore: spec.spacingBefore, defaultAfter: spec.spacingAfter)
            return [
                .font: LeafTypography.bodyFont(family: preferences.bodyFontFamily, size: headingSize, weight: spec.weight),
                .foregroundColor: level >= 6 ? palette.secondaryText : palette.primaryText,
                .paragraphStyle: paragraphStyle,
                .leafBlockDescriptor: descriptor
            ]
        case .blockquote:
            applySpacing(defaultBefore: 0, defaultAfter: 8)
            return [
                .font: bodyFont,
                .foregroundColor: palette.secondaryText,
                .paragraphStyle: paragraphStyle,
                .leafBlockDescriptor: descriptor
            ]
        case .listItem:
            applySpacing(defaultBefore: 0, defaultAfter: 2)

            return [
                .font: bodyFont,
                .foregroundColor: palette.primaryText,
                .paragraphStyle: paragraphStyle,
                .leafBlockDescriptor: descriptor
            ]
        case .htmlComment:
            paragraphStyle.lineHeightMultiple = 1.35
            applySpacing(defaultBefore: 0, defaultAfter: 10)
            return [
                .font: NSFont.monospacedSystemFont(ofSize: CGFloat(preferences.codeBlockFontSize), weight: .regular),
                .foregroundColor: palette.htmlComment,
                .paragraphStyle: paragraphStyle,
                .leafBlockDescriptor: descriptor
            ]
        case .rawMarkdown:
            paragraphStyle.lineHeightMultiple = 1.35
            applySpacing(defaultBefore: 0, defaultAfter: 10)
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
