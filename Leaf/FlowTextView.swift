import AppKit
import CoreText
import LeafCore

// MARK: - Block Descriptor & Decoration Geometry

private extension NSAttributedString.Key {
    static let leafBlockDescriptor = NSAttributedString.Key("dev.leaf.blockDescriptor")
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
        // Expand leftward so gutter decorations drawn left of layoutFragmentFrame.origin.x are never clipped.
        let leftAllowance = max(96.0, layoutFragmentFrame.origin.x + 24.0)
        bounds.origin.x -= leftAllowance
        bounds.size.width += leftAllowance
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

    override func draw(at point: CGPoint, in context: CGContext) {
        for entry in buildEntries(origin: point) {
            context.saveGState()
            draw(entry.decoration, in: context)
            context.restoreGState()
        }

        super.draw(at: point, in: context)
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
        case .paragraph, .heading, .rawMarkdown:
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
                let str = NSAttributedString(
                    string: "\(number).",
                    attributes: [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 14.5, weight: .regular),
                        .foregroundColor: NSColor.secondaryLabelColor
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

    private func draw(_ decoration: RenderedDecoration, in context: CGContext) {
        switch decoration {
        case .none:
            break

        case .blockquoteBars(let rects):
            let count = rects.count
            for (level, rect) in rects.enumerated() {
                let path = CGPath(roundedRect: rect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)
                let alpha: CGFloat = level == count - 1 ? 0.55 : 0.28
                context.setFillColor(NSColor.controlAccentColor.withAlphaComponent(alpha).cgColor)
                context.addPath(path)
                context.fillPath()
            }

        case .unorderedBullet(let rect, let depth):
            context.setFillColor(NSColor.secondaryLabelColor.cgColor)
            context.setStrokeColor(NSColor.secondaryLabelColor.cgColor)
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
                context.setFillColor(NSColor.controlAccentColor.cgColor)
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
                context.setStrokeColor(NSColor.secondaryLabelColor.withAlphaComponent(0.65).cgColor)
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
    private var isSyncingModel = false
    private var isSettingMarkedText = false
    private var preMarkedSelection: DocumentSelection?

    var onReplaceText: ((DocumentSelection, String) -> DocumentPosition)?
    var onInsertParagraphBreak: ((DocumentPosition) -> DocumentPosition)?
    var onDeleteBackward: ((DocumentPosition) -> DocumentPosition)?
    var onIndentBlock: ((BlockID) -> Bool)?
    var onOutdentBlock: ((BlockID) -> Bool)?
    var onToggleTaskItem: ((BlockID) -> Bool)?
    var onComposingChanged: ((Bool) -> Void)?
    var onSelectionChanged: ((DocumentSelection) -> Void)?

    init(segment: FlowSegment) {
        self.segmentID = segment.id
        self.currentSegment = segment

        let contentStorage = NSTextContentStorage()
        let layoutManager = NSTextLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 680, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layoutManager.textContainer = container
        contentStorage.addTextLayoutManager(layoutManager)

        super.init(frame: NSRect(x: 0, y: 0, width: 680, height: 40), textContainer: container)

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
        insertionPointColor = .labelColor

        apply(segment: segment, caretPosition: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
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
        case .paragraph, .heading, .rawMarkdown:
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

    func apply(segment: FlowSegment, caretPosition: DocumentPosition?) {
        currentSegment = segment
        let attributed = Self.renderAttributedString(for: segment)

        isSyncingModel = true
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
        isSyncingModel = false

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
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        guard let layoutManager = textLayoutManager else {
            return NSSize(width: NSView.noIntrinsicMetric, height: 40)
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
        return NSSize(
            width: NSView.noIntrinsicMetric,
            height: max(minLineHeight, ceil(maxY)) + textContainerInset.height * 2
        )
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

    // MARK: - Task Checkbox Click Handling

    override func mouseDown(with event: NSEvent) {
        let viewPoint = convert(event.locationInWindow, from: nil)
        if handleTaskCheckboxClick(atViewPoint: viewPoint) {
            return
        }
        super.mouseDown(with: event)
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

    // MARK: - Editing Routing (TextKit 2 -> EditorSession)

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if !hasMarkedText() && preMarkedSelection == nil {
            let baseRange = replacementRange.location == NSNotFound ? self.selectedRange() : replacementRange
            preMarkedSelection = documentSelection(forSegmentRange: baseRange)
        }
        isSettingMarkedText = true
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        isSettingMarkedText = false
        let composing = hasMarkedText()
        onComposingChanged?(composing)
        if !composing {
            preMarkedSelection = nil
        }
    }

    override func unmarkText() {
        super.unmarkText()
        preMarkedSelection = nil
        onComposingChanged?(false)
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
            updateTypingAttributes(for: selection.focus.blockID, in: currentSegment)
            onSelectionChanged?(selection)
        }
    }

    override func paste(_ sender: Any?) {
        guard let plain = NSPasteboard.general.string(forType: .string), !plain.isEmpty else {
            return
        }
        insertText(plain, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    override func cut(_ sender: Any?) {
        let range = selectedRange()
        guard range.length > 0 else { return }
        copy(sender)
        _ = deleteSelectedRangeIfNonEmpty()
    }

    override func deleteForward(_ sender: Any?) {
        guard !isSyncingModel else {
            super.deleteForward(sender)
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
        guard !isSyncingModel else {
            super.insertNewline(sender)
            return
        }
        if let collapsed = deleteSelectedRangeIfNonEmpty() {
            _ = onInsertParagraphBreak?(collapsed)
            return
        }
        guard let pos = currentSegment.documentPosition(forSegmentUTF16Offset: selectedRange().location),
              let onInsertParagraphBreak else {
            super.insertNewline(sender)
            return
        }
        _ = onInsertParagraphBreak(pos)
    }

    override func deleteBackward(_ sender: Any?) {
        guard !isSyncingModel else {
            super.deleteBackward(sender)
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
        typingAttributes = Self.baseAttributes(for: block.kind, blockID: block.id)
    }

    private static func renderAttributedString(for segment: FlowSegment) -> NSAttributedString {
        let output = NSMutableAttributedString()
        for (index, block) in segment.blocks.enumerated() {
            let base = baseAttributes(for: block.kind, blockID: block.id)
            if block.runs.isEmpty || (block.runs.count == 1 && block.runs[0].text.isEmpty) {
                if index < segment.blocks.count - 1 {
                    output.append(NSAttributedString(string: "\n", attributes: base))
                }
                continue
            }

            for run in block.runs {
                var attrs = base
                if let baseFont = base[.font] as? NSFont {
                    attrs[.font] = styledFont(from: baseFont, style: run.style)
                }
                if run.style.contains(.strikethrough) {
                    attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                }
                if run.linkDestination != nil {
                    attrs[.foregroundColor] = NSColor.linkColor
                    attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                }
                output.append(NSAttributedString(string: run.text, attributes: attrs))
            }

            if index < segment.blocks.count - 1 {
                output.append(NSAttributedString(string: "\n", attributes: base))
            }
        }
        return output
    }

    private static func baseAttributes(for kind: BlockKind, blockID: BlockID) -> [NSAttributedString.Key: Any] {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineHeightMultiple = 1.45
        let descriptor = FlowBlockDescriptor(blockID: blockID, kind: kind)
        let indent = headIndent(for: kind)
        paragraphStyle.firstLineHeadIndent = indent
        paragraphStyle.headIndent = indent

        switch kind {
        case .paragraph:
            paragraphStyle.paragraphSpacing = 12
            return [
                .font: NSFont.systemFont(ofSize: 16, weight: .regular),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraphStyle,
                .leafBlockDescriptor: descriptor
            ]
        case .heading(let level):
            let spec: (size: CGFloat, weight: NSFont.Weight, spacingBefore: CGFloat, spacingAfter: CGFloat)
            switch level {
            case 1: spec = (30, .bold, 20, 12)
            case 2: spec = (24, .bold, 18, 10)
            case 3: spec = (20, .semibold, 16, 8)
            case 4: spec = (18, .semibold, 14, 6)
            case 5: spec = (16, .semibold, 12, 6)
            default: spec = (15, .medium, 10, 6)
            }
            paragraphStyle.lineHeightMultiple = 1.25
            paragraphStyle.paragraphSpacingBefore = spec.spacingBefore
            paragraphStyle.paragraphSpacing = spec.spacingAfter
            return [
                .font: NSFont.systemFont(ofSize: spec.size, weight: spec.weight),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraphStyle,
                .leafBlockDescriptor: descriptor
            ]
        case .blockquote:
            paragraphStyle.paragraphSpacingBefore = 3
            paragraphStyle.paragraphSpacing = 8
            return [
                .font: NSFont.systemFont(ofSize: 16, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraphStyle,
                .leafBlockDescriptor: descriptor
            ]
        case .listItem(let listKind, _):
            paragraphStyle.paragraphSpacingBefore = 2
            paragraphStyle.paragraphSpacing = 6

            var attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 16, weight: .regular),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraphStyle,
                .leafBlockDescriptor: descriptor
            ]
            if case .task(let checked) = listKind, checked {
                attrs[.foregroundColor] = NSColor.tertiaryLabelColor
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            return attrs
        case .rawMarkdown:
            paragraphStyle.lineHeightMultiple = 1.35
            paragraphStyle.paragraphSpacing = 12
            return [
                .font: NSFont.monospacedSystemFont(ofSize: 13.5, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraphStyle,
                .leafBlockDescriptor: descriptor
            ]
        }
    }

    private static func styledFont(from base: NSFont, style: InlineStyle) -> NSFont {
        if style.contains(.code) {
            return NSFont.monospacedSystemFont(ofSize: max(12, base.pointSize - 1.5), weight: .regular)
        }
        var traits: NSFontTraitMask = []
        if style.contains(.bold) {
            traits.insert(.boldFontMask)
        }
        if style.contains(.italic) {
            traits.insert(.italicFontMask)
        }
        if traits.isEmpty {
            return base
        }
        return NSFontManager.shared.convert(base, toHaveTrait: traits)
    }
}
