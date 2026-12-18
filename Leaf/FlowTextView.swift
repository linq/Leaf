import AppKit
import LeafCore

/// TextKit 2 editing surface for a single contiguous Flow Segment.
final class FlowTextView: NSTextView {
    let segmentID: UUID
    private(set) var currentSegment: FlowSegment
    private var isSyncingModel = false
    private var isSettingMarkedText = false
    private var preMarkedSelection: DocumentSelection?

    var onReplaceText: ((DocumentSelection, String) -> DocumentPosition)?
    var onInsertParagraphBreak: ((DocumentPosition) -> DocumentPosition)?
    var onDeleteBackward: ((DocumentPosition) -> DocumentPosition)?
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

    func apply(segment: FlowSegment, caretPosition: DocumentPosition?) {
        currentSegment = segment
        let attributed = Self.renderAttributedString(for: segment)

        isSyncingModel = true
        if hasMarkedText() {
            super.unmarkText()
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

        textLayoutManager?.textViewportLayoutController.layoutViewport()
        invalidateIntrinsicContentSize()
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

    // MARK: - Editing Routing (TextKit 2 -> EditorSession)

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if !hasMarkedText() && preMarkedSelection == nil {
            let baseRange = replacementRange.location == NSNotFound ? self.selectedRange() : replacementRange
            preMarkedSelection = documentSelection(forSegmentRange: baseRange)
        }
        isSettingMarkedText = true
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        isSettingMarkedText = false
        if !hasMarkedText() {
            preMarkedSelection = nil
        }
    }

    override func unmarkText() {
        super.unmarkText()
        preMarkedSelection = nil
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
        typingAttributes = Self.baseAttributes(for: block.kind)
    }

    private static func renderAttributedString(for segment: FlowSegment) -> NSAttributedString {
        let output = NSMutableAttributedString()
        for (index, block) in segment.blocks.enumerated() {
            let base = baseAttributes(for: block.kind)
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

    private static func baseAttributes(for kind: BlockKind) -> [NSAttributedString.Key: Any] {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineHeightMultiple = 1.45

        switch kind {
        case .paragraph:
            paragraphStyle.paragraphSpacing = 12
            return [
                .font: NSFont.systemFont(ofSize: 16, weight: .regular),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraphStyle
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
                .paragraphStyle: paragraphStyle
            ]
        case .rawMarkdown:
            paragraphStyle.lineHeightMultiple = 1.35
            paragraphStyle.paragraphSpacing = 12
            return [
                .font: NSFont.monospacedSystemFont(ofSize: 13.5, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraphStyle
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
