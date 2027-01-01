import AppKit
import LeafCore
import QuartzCore

private final class FlippedTableContainerView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Inline Code Pill Layout Manager for Table Cells

/// Supplies the palette used to draw inline code pills; adopted by both the lightweight cell host and the cell editor.
@MainActor
protocol TableCellPaletteProviding: AnyObject, Sendable {
    var themePalette: LeafThemePalette { get }
}

private final class TableCellLayoutManager: NSLayoutManager {
    weak var ownerCellView: (any TableCellPaletteProviding)?

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage, storage.length > 0,
              let container = textContainers.first,
              let context = NSGraphicsContext.current?.cgContext else {
            return
        }

        let charRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        guard charRange.length > 0 else { return }

        let owner = ownerCellView
        let palette = MainActor.assumeIsolated {
            owner?.themePalette ?? LeafTheme.palette(for: .system)
        }

        context.saveGState()
        context.setFillColor(palette.inlineCodeFill.cgColor)
        context.setStrokeColor(palette.inlineCodeBorder.cgColor)
        context.setLineWidth(0.75)

        storage.enumerateAttribute(.leafInlineCode, in: charRange, options: []) { value, range, _ in
            guard (value as? Bool) == true, range.length > 0 else { return }
            let glyphRange = self.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { return }

            let codeFont = (storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)
                ?? NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
            self.enumerateEnclosingRects(
                forGlyphRange: glyphRange,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                in: container
            ) { rect, _ in
                let probedGlyph = self.glyphIndex(
                    for: NSPoint(x: rect.minX + 1.0, y: rect.midY),
                    in: container
                )
                let clampedGlyph = max(glyphRange.location, min(probedGlyph, NSMaxRange(glyphRange) - 1))
                let lineFrag = self.lineFragmentRect(forGlyphAt: clampedGlyph, effectiveRange: nil)
                let baseOff = self.typesetter.baselineOffset(in: self, glyphIndex: clampedGlyph)
                let baselineY = origin.y + lineFrag.maxY - baseOff
                let padY = max(2.0, (codeFont.capHeight * 0.36 * 2.0).rounded() / 2.0)
                let pillTop = baselineY - max(codeFont.ascender + 0.5, codeFont.capHeight + padY)
                let pillBottom = baselineY + max(-codeFont.descender + 1.0, padY)
                let pillRect = CGRect(
                    x: origin.x + rect.minX - 2.0,
                    y: pillTop,
                    width: rect.width + 4.0,
                    height: max(12.0, pillBottom - pillTop)
                )
                let path = CGPath(roundedRect: pillRect, cornerWidth: 3.0, cornerHeight: 3.0, transform: nil)
                context.addPath(path)
                context.drawPath(using: .fillStroke)
            }
        }

        context.restoreGState()
    }
}

// MARK: - Table Cell Text View (Rich Inline Runs + IME Protection)

final class TableCellTextView: NSTextView, TableCellPaletteProviding {
    /// Padding between the cell edge and its text, shared with `TableCellHostView` so both measure and draw identically.
    static let cellTextInset = NSSize(width: 13, height: 8)

    var rowIndex: Int {
        didSet {
            if rowIndex != oldValue {
                needsDisplay = true
            }
        }
    }
    var columnIndex: Int
    private(set) var isHeader: Bool
    private(set) var columnAlignment: TableColumnAlignment
    private(set) var currentCell: TableCell
    private(set) var themePalette: LeafThemePalette
    private(set) var editorPreferences: EditorPreferences
    private(set) var findMatchRanges: [Range<Int>] = []
    private(set) var activeFindMatchRange: Range<Int>?

    private var modelSyncDepth = 0
    private var isSyncingModel: Bool { modelSyncDepth > 0 }
    private var isSettingMarkedText = false
    private var preMarkedRange: NSRange?
    /// Set once this editor has received a single click. When the first click of a double or triple click
    /// landed on the display-only `TableCellHostView`, this view's gesture recognizers saw only the later
    /// clicks and AppKit would just place the caret, so `mouseDown` selects the word or paragraph itself.
    private var hasReceivedPrimaryClick = false
    private var inputTrigger = CaretInputTriggerTracker()

    var coordinate: TableCellCoordinate {
        TableCellCoordinate(row: rowIndex, column: columnIndex)
    }

    var onReplaceText: ((TableCellTextView, Range<Int>, String) -> Int)?
    var onDeleteBackward: ((TableCellTextView, Int) -> Int)?
    var onComposingChanged: ((Bool) -> Void)?
    var onSelectionChanged: ((TableCellTextView, NSRange) -> Void)?
    var onTypingStyleQuery: ((TableCellTextView) -> TypingStyle)?
    var onFocusChanged: ((TableCellTextView, Bool) -> Void)?
    var onTab: ((TableCellTextView) -> Void)?
    var onBacktab: ((TableCellTextView) -> Void)?
    var onEnter: ((TableCellTextView) -> Void)?
    var onCommandEnter: (() -> Void)?
    var onMoveUp: ((TableCellTextView) -> Bool)?
    var onMoveDown: ((TableCellTextView) -> Bool)?
    var onMoveLeft: ((TableCellTextView) -> Bool)?
    var onMoveRight: ((TableCellTextView) -> Bool)?
    var onResolveLinkAtOffset: ((TableCellTextView, Int) -> InlineLink?)?
    var onOpenLinkPopover: ((TableCellTextView, InlineLink, NSRect) -> Void)?
    var onRequestLinkPopover: ((TableCellTextView) -> Void)?
    weak var selectionCoordinator: (any CanvasSelectionCoordinating)?

    init(
        rowIndex: Int,
        columnIndex: Int,
        isHeader: Bool,
        alignment: TableColumnAlignment,
        cell: TableCell,
        palette: LeafThemePalette = LeafTheme.palette(for: .system),
        preferences: EditorPreferences = .default
    ) {
        self.rowIndex = rowIndex
        self.columnIndex = columnIndex
        self.isHeader = isHeader
        self.columnAlignment = alignment
        self.currentCell = cell
        self.themePalette = palette
        self.editorPreferences = preferences

        let storage = NSTextStorage()
        let layoutManager = TableCellLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 140, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)

        super.init(frame: NSRect(x: 0, y: 0, width: 140, height: 34), textContainer: container)
        layoutManager.ownerCellView = self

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
        textContainerInset = TableCellTextView.cellTextInset
        insertionPointColor = palette.caretColor
        selectedTextAttributes = [.backgroundColor: palette.selectionFill]

        apply(cell: cell, isHeader: isHeader, alignment: alignment, caretOffset: nil, force: true)
    }

    func applyAppearance(palette: LeafThemePalette, preferences: EditorPreferences) {
        themePalette = palette
        editorPreferences = preferences
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.insertionPointColor = palette.caretColor
            self.selectedTextAttributes = [.backgroundColor: palette.selectionFill]
            if !self.hasMarkedText() {
                self.apply(
                    cell: self.currentCell,
                    isHeader: self.isHeader,
                    alignment: self.columnAlignment,
                    caretOffset: nil,
                    force: true
                )
            } else {
                self.needsDisplay = true
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func apply(
        cell: TableCell,
        isHeader: Bool,
        alignment: TableColumnAlignment,
        caretOffset: Int?,
        force: Bool = false
    ) {
        let contentUnchanged = !force
            && cell == currentCell
            && self.isHeader == isHeader
            && self.columnAlignment == alignment
            && !hasMarkedText()
            && string == cell.plainText

        self.currentCell = cell
        self.isHeader = isHeader
        self.columnAlignment = alignment
        super.alignment = Self.nsTextAlignment(for: alignment)

        if contentUnchanged {
            if let caretOffset {
                let len = (string as NSString).length
                let clamped = max(0, min(caretOffset, len))
                modelSyncDepth += 1
                setSelectedRange(NSRange(location: clamped, length: 0))
                modelSyncDepth -= 1
                updateTypingAttributes()
            }
            return
        }

        let savedSelection = selectedRange()
        let attributed = Self.renderAttributedString(
            for: cell,
            isHeader: isHeader,
            alignment: alignment,
            preferences: editorPreferences,
            palette: themePalette
        )

        modelSyncDepth += 1
        defer { modelSyncDepth -= 1 }

        if hasMarkedText() {
            super.unmarkText()
            onComposingChanged?(false)
        }
        textStorage?.setAttributedString(attributed)

        let totalLen = (cell.plainText as NSString).length
        if let caretOffset {
            let clamped = max(0, min(caretOffset, totalLen))
            setSelectedRange(NSRange(location: clamped, length: 0))
        } else {
            let loc = max(0, min(savedSelection.location, totalLen))
            let len = max(0, min(savedSelection.length, totalLen - loc))
            setSelectedRange(NSRange(location: loc, length: len))
        }
        updateTypingAttributes()
        applyFindHighlightTemporaryAttributes()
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
        applyFindHighlightTemporaryAttributes()
    }

    private func applyFindHighlightTemporaryAttributes() {
        guard let lm = layoutManager else { return }
        FindHighlightStyle.applyTemporaryHighlights(
            FindHighlightSet(ranges: findMatchRanges, activeRange: activeFindMatchRange),
            to: lm,
            utf16Length: (string as NSString).length,
            clearExisting: true,
            matchColor: themePalette.findMatchFill,
            activeColor: themePalette.findActiveFill
        )
        needsDisplay = true
    }

    func computeRequiredHeight(forWidth width: CGFloat) -> CGFloat {
        let textWidth = max(36, width - textContainerInset.width * 2)
        if let tc = textContainer, abs(tc.containerSize.width - textWidth) > 0.5 {
            tc.containerSize = NSSize(width: textWidth, height: CGFloat.greatestFiniteMagnitude)
        }
        guard let lm = layoutManager, let tc = textContainer else {
            return 34
        }
        lm.ensureLayout(for: tc)
        let usedHeight = lm.usedRect(for: tc).height
        return max(34, ceil(usedHeight) + textContainerInset.height * 2)
    }

    func boundingRect(forUTF16Range range: Range<Int>) -> NSRect {
        let origin = textContainerOrigin
        guard let lm = layoutManager, let tc = textContainer else {
            return NSRect(x: origin.x, y: origin.y, width: 4, height: 18)
        }
        lm.ensureLayout(for: tc)
        let totalLen = (string as NSString).length
        let start = max(0, min(range.lowerBound, totalLen))
        let end = max(start, min(range.upperBound, totalLen))
        let charRange = NSRange(location: start, length: end - start)
        if charRange.length == 0 {
            if totalLen == 0 {
                return NSRect(x: origin.x, y: origin.y, width: 2, height: 18)
            }
            let probeIndex = min(start, totalLen - 1)
            let glyphIndex = lm.glyphIndexForCharacter(at: probeIndex)
            var rect = lm.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: tc)
            rect = rect.offsetBy(dx: origin.x, dy: origin.y)
            rect.size.width = max(2, rect.width)
            return rect
        }
        let glyphRange = lm.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
        var rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc).offsetBy(dx: origin.x, dy: origin.y)
        rect.size.width = max(2, rect.width)
        rect.size.height = max(16, rect.height)
        return rect
    }

    // MARK: - Focus & Selection

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            onFocusChanged?(self, true)
            updateTypingAttributes()
        }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok {
            onFocusChanged?(self, false)
        }
        return ok
    }

    override func setSelectedRanges(
        _ ranges: [NSValue],
        affinity: NSSelectionAffinity,
        stillSelecting stillSelectingFlag: Bool
    ) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
        guard !isSyncingModel && !isSettingMarkedText && !hasMarkedText() else { return }
        let range = selectedRange()
        onSelectionChanged?(self, range)
        updateTypingAttributes()
        if !stillSelectingFlag && window?.firstResponder === self {
            let rect = boundingRect(forUTF16Range: range.location..<range.location)
            let trigger = inputTrigger.resolvedTrigger(isCollapsed: range.length == 0)
            selectionCoordinator?.ensureVisible(rect: rect, in: self, trigger: trigger)
        }
    }

    // MARK: - Mouse & Link Popover

    override func mouseDown(with event: NSEvent) {
        inputTrigger.beginPointer()
        defer { inputTrigger.endPointer() }
        let viewPoint = convert(event.locationInWindow, from: nil)
        if event.clickCount == 1 {
            hasReceivedPrimaryClick = true
        } else if !hasReceivedPrimaryClick && !hasMarkedText() {
            hasReceivedPrimaryClick = true
            selectForMultiClick(clickCount: event.clickCount, atViewPoint: viewPoint)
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

    func nearestUTF16Offset(atViewPoint point: NSPoint) -> Int {
        let totalLen = (string as NSString).length
        guard totalLen > 0 else { return 0 }
        let idx = characterIndexForInsertion(at: point)
        return max(0, min(idx, totalLen))
    }

    /// Word selection for a double click, paragraph selection for a triple click, matching NSTextView.
    private func selectForMultiClick(clickCount: Int, atViewPoint point: NSPoint) {
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        let totalLen = (string as NSString).length
        guard totalLen > 0, let lm = layoutManager, let tc = textContainer else { return }
        lm.ensureLayout(for: tc)
        let origin = textContainerOrigin
        // The character whose glyph is under the pointer, not the insertion point after it.
        let index = lm.characterIndex(
            for: NSPoint(x: point.x - origin.x, y: point.y - origin.y),
            in: tc,
            fractionOfDistanceBetweenInsertionPoints: nil
        )
        let probe = NSRange(location: max(0, min(index, totalLen - 1)), length: 0)
        let granularity: NSSelectionGranularity = clickCount >= 3 ? .selectByParagraph : .selectByWord
        setSelectedRange(selectionRange(forProposedRange: probe, granularity: granularity))
    }

    func setSilentSelectedRange(_ range: NSRange) {
        let totalLen = (string as NSString).length
        let loc = max(0, min(range.location, totalLen))
        let len = max(0, min(range.length, totalLen - loc))
        modelSyncDepth += 1
        setSelectedRange(NSRange(location: loc, length: len))
        modelSyncDepth -= 1
    }

    @discardableResult
    func handleLinkClick(atViewPoint point: NSPoint) -> Bool {
        guard !hasMarkedText(),
              let offset = utf16Offset(atViewPoint: point),
              let link = onResolveLinkAtOffset?(self, offset) else {
            return false
        }
        let anchorRect = boundingRect(forUTF16Range: link.utf16Range)
        onOpenLinkPopover?(self, link, anchorRect)
        return true
    }

    @objc func editLink(_ sender: Any?) {
        guard !hasMarkedText() else { return }
        onRequestLinkPopover?(self)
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

    private func utf16Offset(atViewPoint point: NSPoint) -> Int? {
        guard let lm = layoutManager, let tc = textContainer else { return nil }
        let totalLen = (string as NSString).length
        guard totalLen > 0 else { return nil }
        lm.ensureLayout(for: tc)
        let origin = textContainerOrigin
        let containerPoint = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        var fraction: CGFloat = 0
        let glyphIndex = lm.glyphIndex(for: containerPoint, in: tc, fractionOfDistanceThroughGlyph: &fraction)
        let glyphRect = lm.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: tc)
        guard glyphRect.insetBy(dx: -2, dy: -2).contains(containerPoint) else {
            return nil
        }
        let charIndex = lm.characterIndexForGlyph(at: glyphIndex)
        guard charIndex >= 0 && charIndex < totalLen else { return nil }
        return charIndex
    }

    // MARK: - IME & Text Editing Routing

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard !isSyncingModel else {
            super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
            return
        }
        if !hasMarkedText() && preMarkedRange == nil {
            preMarkedRange = replacementRange.location == NSNotFound ? self.selectedRange() : replacementRange
        }
        isSettingMarkedText = true
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        isSettingMarkedText = false
        let composing = hasMarkedText()
        onComposingChanged?(composing)
        if !composing {
            let cancelledRange = preMarkedRange
            preMarkedRange = nil
            if self.string != currentCell.plainText {
                apply(
                    cell: currentCell,
                    isHeader: isHeader,
                    alignment: columnAlignment,
                    caretOffset: cancelledRange?.location,
                    force: true
                )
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
        let remainingRange = preMarkedRange
        preMarkedRange = nil
        onComposingChanged?(false)

        if !isSyncingModel, let committedText, !committedText.isEmpty {
            if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
                selectionCoordinator?.replaceCrossBlockSelection(with: committedText)
            } else if let range = remainingRange, let onReplaceText {
                let start = max(0, range.location)
                let end = start + max(0, range.length)
                _ = onReplaceText(self, start..<end, committedText)
            }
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

        let targetRange: NSRange
        if let captured = preMarkedRange {
            preMarkedRange = nil
            targetRange = captured
        } else {
            targetRange = replacementRange.location == NSNotFound ? selectedRange() : replacementRange
        }

        onComposingChanged?(false)

        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            preMarkedRange = nil
            selectionCoordinator?.replaceCrossBlockSelection(with: text)
            return
        }

        guard let onReplaceText else {
            super.insertText(string, replacementRange: replacementRange)
            return
        }
        let start = max(0, targetRange.location)
        let end = start + max(0, targetRange.length)
        _ = onReplaceText(self, start..<end, text)
    }

    override func paste(_ sender: Any?) {
        if let coordinator = selectionCoordinator {
            _ = coordinator.pasteFromClipboard(asPlainText: false)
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

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if let result = selectionCoordinator?.validateClipboardMenuAction(item.action) {
            return result
        }
        return super.validateUserInterfaceItem(item)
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
        let offset = selectedRange().location
        if let onDeleteBackward {
            _ = onDeleteBackward(self, offset)
        } else {
            super.deleteBackward(sender)
        }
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
        guard range.location < nsText.length, let onReplaceText else { return }
        let composed = nsText.rangeOfComposedCharacterSequence(at: range.location)
        _ = onReplaceText(self, composed.location..<NSMaxRange(composed), "")
    }

    // MARK: - Keyboard Navigation

    override func keyDown(with event: NSEvent) {
        inputTrigger.beginKeyboard()
        defer { inputTrigger.endKeyboard() }
        if !hasMarkedText() && event.isCommandReturn {
            onCommandEnter?()
            return
        }
        super.keyDown(with: event)
    }

    override func doCommand(by selector: Selector) {
        inputTrigger.beginKeyboard()
        defer { inputTrigger.endKeyboard() }
        super.doCommand(by: selector)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if !hasMarkedText() && event.isCommandReturn && window?.firstResponder === self {
            onCommandEnter?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func insertTab(_ sender: Any?) {
        guard !hasMarkedText() else {
            super.insertTab(sender)
            return
        }
        onTab?(self)
    }

    override func insertBacktab(_ sender: Any?) {
        guard !hasMarkedText() else {
            super.insertBacktab(sender)
            return
        }
        onBacktab?(self)
    }

    override func insertNewline(_ sender: Any?) {
        guard !hasMarkedText() else {
            super.insertNewline(sender)
            return
        }
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.insertParagraphBreakOverCrossBlockSelection()
            return
        }
        if NSApp.currentEvent?.isCommandReturn == true {
            onCommandEnter?()
            return
        }
        onEnter?(self)
    }

    override func moveUp(_ sender: Any?) {
        inputTrigger.beginKeyboard()
        defer { inputTrigger.endKeyboard() }
        if !hasMarkedText(), selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.collapseCrossBlockSelection(toStart: true)
            return
        }
        let sel = selectedRange()
        if !hasMarkedText() && sel.length == 0 && isLayoutManagerCaretOnFirstVisualLine(at: sel.location) {
            if onMoveUp?(self) == true {
                return
            }
        }
        super.moveUp(sender)
    }

    override func moveDown(_ sender: Any?) {
        inputTrigger.beginKeyboard()
        defer { inputTrigger.endKeyboard() }
        if !hasMarkedText(), selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.collapseCrossBlockSelection(toStart: false)
            return
        }
        let sel = selectedRange()
        if !hasMarkedText() && sel.length == 0 && isLayoutManagerCaretOnLastVisualLine(at: sel.location) {
            if onMoveDown?(self) == true {
                return
            }
        }
        super.moveDown(sender)
    }

    override func moveLeft(_ sender: Any?) {
        inputTrigger.beginKeyboard()
        defer { inputTrigger.endKeyboard() }
        if !hasMarkedText(), selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.collapseCrossBlockSelection(toStart: true)
            return
        }
        let sel = selectedRange()
        if !hasMarkedText() && sel.length == 0 && sel.location == 0 {
            if onMoveLeft?(self) == true {
                return
            }
        }
        super.moveLeft(sender)
    }

    override func moveRight(_ sender: Any?) {
        inputTrigger.beginKeyboard()
        defer { inputTrigger.endKeyboard() }
        if !hasMarkedText(), selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.collapseCrossBlockSelection(toStart: false)
            return
        }
        let sel = selectedRange()
        if !hasMarkedText() && sel.length == 0 && sel.location >= (string as NSString).length {
            if onMoveRight?(self) == true {
                return
            }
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
        let sel = selectedRange()
        if isLayoutManagerCaretOnFirstVisualLine(at: sel.location) {
            selectionCoordinator?.extendSelectionVertically(.up)
            return
        }
        super.moveUpAndModifySelection(sender)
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
        let sel = selectedRange()
        if isLayoutManagerCaretOnLastVisualLine(at: NSMaxRange(sel)) {
            selectionCoordinator?.extendSelectionVertically(.down)
            return
        }
        super.moveDownAndModifySelection(sender)
    }

    // MARK: - Helpers

    private func deleteSelectedRangeIfNonEmpty() -> Int? {
        let range = selectedRange()
        guard range.length > 0, let onReplaceText else { return nil }
        return onReplaceText(self, range.location..<NSMaxRange(range), "")
    }

    private func updateTypingAttributes() {
        var attrs = Self.baseAttributes(
            isHeader: isHeader,
            alignment: columnAlignment,
            preferences: editorPreferences,
            palette: themePalette
        )
        let activeStyle = onTypingStyleQuery?(self) ?? .plain
        FlowTextView.applyInlineAttributes(
            style: activeStyle.style,
            linkDestination: activeStyle.linkDestination,
            palette: themePalette,
            to: &attrs
        )
        typingAttributes = attrs
    }

    private static func nsTextAlignment(for alignment: TableColumnAlignment) -> NSTextAlignment {
        switch alignment {
        case .left:
            return .left
        case .center:
            return .center
        case .right:
            return .right
        }
    }

    private static func baseAttributes(
        isHeader: Bool,
        alignment: TableColumnAlignment,
        preferences: EditorPreferences = .default,
        palette: LeafThemePalette = LeafTheme.palette(for: .system)
    ) -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.alignment = nsTextAlignment(for: alignment)
        style.lineHeightMultiple = 1.15
        let font = isHeader
            ? LeafTypography.bodyFont(family: preferences.bodyFontFamily, size: CGFloat(preferences.tableHeaderFontSize), weight: .bold)
            : LeafTypography.bodyFont(family: preferences.bodyFontFamily, size: CGFloat(preferences.tableBodyFontSize), weight: .regular)
        return [
            .font: font,
            .foregroundColor: palette.primaryText,
            .paragraphStyle: style
        ]
    }

    static func renderAttributedString(
        for cell: TableCell,
        isHeader: Bool,
        alignment: TableColumnAlignment,
        preferences: EditorPreferences = .default,
        palette: LeafThemePalette = LeafTheme.palette(for: .system)
    ) -> NSAttributedString {
        let base = baseAttributes(
            isHeader: isHeader,
            alignment: alignment,
            preferences: preferences,
            palette: palette
        )
        let output = NSMutableAttributedString()
        for run in cell.runs {
            guard !run.text.isEmpty else { continue }
            var attrs = base
            FlowTextView.applyInlineAttributes(
                style: run.style,
                linkDestination: run.linkDestination,
                palette: palette,
                to: &attrs
            )
            output.append(NSAttributedString(string: run.text, attributes: attrs))
        }
        return output
    }
}

// MARK: - Table Cell Host (Lightweight Display + On-Demand Editor)

/// One shared scratch TextKit 1 stack used on the main thread to measure, hit-test, and draw
/// idle `TableCellHostView`s so hundreds of tables do not retain thousands of persistent
/// `NSTextStorage` / `NSLayoutManager` / `NSTextContainer` / `NSRecursiveLock` instances.
@MainActor
private final class TableCellSharedTextEngine {
    static let shared = TableCellSharedTextEngine()

    let storage = NSTextStorage()
    let layoutManager = TableCellLayoutManager()
    let container = NSTextContainer(size: NSSize(width: 140, height: CGFloat.greatestFiniteMagnitude))

    private init() {
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
    }

    func prepare(
        for host: TableCellHostView,
        cellWidth: CGFloat,
        findRanges: [Range<Int>],
        activeFindRange: Range<Int>?
    ) {
        let textWidth = max(36, cellWidth - TableCellTextView.cellTextInset.width * 2)
        if abs(container.containerSize.width - textWidth) > 0.5 {
            container.containerSize = NSSize(width: textWidth, height: CGFloat.greatestFiniteMagnitude)
        }
        layoutManager.ownerCellView = host
        let attributed = TableCellTextView.renderAttributedString(
            for: host.currentCell,
            isHeader: host.isHeader,
            alignment: host.columnAlignment,
            preferences: host.editorPreferences,
            palette: host.themePalette
        )
        storage.setAttributedString(attributed)
        if !findRanges.isEmpty || activeFindRange != nil {
            FindHighlightStyle.applyTemporaryHighlights(
                FindHighlightSet(ranges: findRanges, activeRange: activeFindRange),
                to: layoutManager,
                utf16Length: storage.length,
                clearExisting: true,
                matchColor: host.themePalette.findMatchFill,
                activeColor: host.themePalette.findActiveFill
            )
        } else if storage.length > 0 {
            layoutManager.removeTemporaryAttribute(
                .backgroundColor,
                forCharacterRange: NSRange(location: 0, length: storage.length)
            )
        }
        layoutManager.ensureLayout(for: container)
    }
}

/// One table cell. Draws its text with a shared scratch TextKit 1 stack and only creates a
/// `TableCellTextView` editor when the cell is hovered, focused, clicked, or otherwise needs editing.
///
/// Every `NSTextView` on macOS 26 installs about 15 gesture recognizers at init, roughly 70 KB per view,
/// so giving each cell its own editor made table-heavy documents use hundreds of megabytes.
final class TableCellHostView: NSView, TableCellPaletteProviding {
    var rowIndex: Int {
        didSet { editor?.rowIndex = rowIndex }
    }
    var columnIndex: Int {
        didSet { editor?.columnIndex = columnIndex }
    }
    private(set) var isHeader: Bool
    private(set) var columnAlignment: TableColumnAlignment
    private(set) var currentCell: TableCell
    private(set) var themePalette: LeafThemePalette
    private(set) var editorPreferences: EditorPreferences
    /// The live editor, present only while the cell is being edited.
    private(set) var editor: TableCellTextView?

    private var findMatchRanges: [Range<Int>] = []
    private var activeFindMatchRange: Range<Int>?
    private var cachedHeightWidth: CGFloat?
    private var cachedHeight: CGFloat?

    var onDisplayMouseDown: ((TableCellHostView, NSEvent) -> Void)?
    var onDisplayMouseDragged: ((NSEvent) -> Void)?
    var onDisplayMouseUp: ((TableCellHostView, NSEvent) -> Void)?
    var onDisplayMenuRequest: ((TableCellHostView, NSEvent) -> NSMenu?)?
    var onPointerEntered: ((TableCellHostView) -> Void)?
    var onPointerExited: ((TableCellHostView) -> Void)?
    /// Whether the pointer is over this cell; the table keeps hovered editors alive so real clicks land on them.
    private(set) var isPointerInside = false
    private var hoverTrackingArea: NSTrackingArea?

    var coordinate: TableCellCoordinate {
        TableCellCoordinate(row: rowIndex, column: columnIndex)
    }

    override var isFlipped: Bool { true }

    init(
        rowIndex: Int,
        columnIndex: Int,
        isHeader: Bool,
        alignment: TableColumnAlignment,
        cell: TableCell,
        palette: LeafThemePalette,
        preferences: EditorPreferences
    ) {
        self.rowIndex = rowIndex
        self.columnIndex = columnIndex
        self.isHeader = isHeader
        self.columnAlignment = alignment
        self.currentCell = cell
        self.themePalette = palette
        self.editorPreferences = preferences
        super.init(frame: NSRect(x: 0, y: 0, width: 140, height: 34))

        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityValue(cell.plainText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    // MARK: Editor lifecycle

    func installEditor(_ newEditor: TableCellTextView) {
        removeEditor(force: true)
        newEditor.frame = bounds
        newEditor.autoresizingMask = [.width, .height]
        newEditor.rowIndex = rowIndex
        newEditor.columnIndex = columnIndex
        newEditor.setFindHighlights(ranges: findMatchRanges, activeRange: activeFindMatchRange)
        addSubview(newEditor)
        editor = newEditor
        needsDisplay = true
    }

    /// Drops the editor and returns to drawing the text directly.
    /// Without `force`, keeps an editor that is first responder or holds IME marked text.
    @discardableResult
    func removeEditor(force: Bool = false) -> Bool {
        guard let current = editor else { return false }
        if !force {
            if current.hasMarkedText() { return false }
            if let window = current.window, window.firstResponder === current { return false }
        }
        current.removeFromSuperview()
        editor = nil
        needsDisplay = true
        return true
    }

    // MARK: Model sync

    func apply(
        cell: TableCell,
        isHeader: Bool,
        alignment: TableColumnAlignment,
        caretOffset: Int?,
        force: Bool = false
    ) {
        let changed = force
            || cell != currentCell
            || self.isHeader != isHeader
            || columnAlignment != alignment
        currentCell = cell
        self.isHeader = isHeader
        columnAlignment = alignment

        if changed {
            cachedHeightWidth = nil
            cachedHeight = nil
            setAccessibilityValue(cell.plainText)
        }

        if let editor {
            editor.apply(cell: cell, isHeader: isHeader, alignment: alignment, caretOffset: caretOffset, force: force)
            return
        }
        if changed {
            needsDisplay = true
        }
    }

    func applyAppearance(palette: LeafThemePalette, preferences: EditorPreferences) {
        themePalette = palette
        editorPreferences = preferences
        cachedHeightWidth = nil
        cachedHeight = nil
        if let editor {
            editor.applyAppearance(palette: palette, preferences: preferences)
        } else {
            needsDisplay = true
        }
    }

    func setFindHighlights(ranges: [Range<Int>], activeRange: Range<Int>?) {
        let clamped = FindHighlightStyle.clamp(
            ranges: ranges,
            activeRange: activeRange,
            utf16Length: (currentCell.plainText as NSString).length
        )
        guard findMatchRanges != clamped.ranges || activeFindMatchRange != clamped.activeRange else { return }
        findMatchRanges = clamped.ranges
        activeFindMatchRange = clamped.activeRange
        if let editor {
            editor.setFindHighlights(ranges: ranges, activeRange: activeRange)
        } else {
            needsDisplay = true
        }
    }

    // MARK: Geometry

    private var textOrigin: NSPoint {
        NSPoint(x: TableCellTextView.cellTextInset.width, y: TableCellTextView.cellTextInset.height)
    }

    func computeRequiredHeight(forWidth width: CGFloat) -> CGFloat {
        if let editor {
            return editor.computeRequiredHeight(forWidth: width)
        }
        if let cachedWidth = cachedHeightWidth, let cachedHeight, abs(cachedWidth - width) <= 0.5 {
            return cachedHeight
        }
        guard !currentCell.plainText.isEmpty else {
            cachedHeightWidth = width
            cachedHeight = 34
            return 34
        }
        let engine = TableCellSharedTextEngine.shared
        engine.prepare(for: self, cellWidth: width, findRanges: [], activeFindRange: nil)
        let usedHeight = engine.layoutManager.usedRect(for: engine.container).height
        let height = max(34, ceil(usedHeight) + TableCellTextView.cellTextInset.height * 2)
        cachedHeightWidth = width
        cachedHeight = height
        return height
    }

    func boundingRect(forUTF16Range range: Range<Int>) -> NSRect {
        if let editor {
            return convert(editor.boundingRect(forUTF16Range: range), from: editor)
        }
        let origin = textOrigin
        let engine = TableCellSharedTextEngine.shared
        engine.prepare(for: self, cellWidth: max(40, bounds.width), findRanges: [], activeFindRange: nil)
        let lm = engine.layoutManager
        let tc = engine.container
        let totalLen = engine.storage.length
        let start = max(0, min(range.lowerBound, totalLen))
        let end = max(start, min(range.upperBound, totalLen))
        if end == start {
            if totalLen == 0 {
                return NSRect(x: origin.x, y: origin.y, width: 2, height: 18)
            }
            let glyphIndex = lm.glyphIndexForCharacter(at: min(start, totalLen - 1))
            var rect = lm.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: tc)
            rect = rect.offsetBy(dx: origin.x, dy: origin.y)
            rect.size.width = max(2, rect.width)
            return rect
        }
        let glyphRange = lm.glyphRange(forCharacterRange: NSRange(location: start, length: end - start), actualCharacterRange: nil)
        var rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc).offsetBy(dx: origin.x, dy: origin.y)
        rect.size.width = max(2, rect.width)
        rect.size.height = max(16, rect.height)
        return rect
    }

    func nearestUTF16Offset(atViewPoint point: NSPoint) -> Int {
        if let editor {
            return editor.nearestUTF16Offset(atViewPoint: convert(point, to: editor))
        }
        let totalLen = (currentCell.plainText as NSString).length
        guard totalLen > 0 else { return 0 }
        let engine = TableCellSharedTextEngine.shared
        engine.prepare(for: self, cellWidth: max(40, bounds.width), findRanges: [], activeFindRange: nil)
        let origin = textOrigin
        var fraction: CGFloat = 0
        let index = engine.layoutManager.characterIndex(
            for: NSPoint(x: point.x - origin.x, y: point.y - origin.y),
            in: engine.container,
            fractionOfDistanceBetweenInsertionPoints: &fraction
        )
        let insertion = fraction > 0.5 ? index + 1 : index
        return max(0, min(insertion, totalLen))
    }

    // MARK: Drawing & events

    override func draw(_ dirtyRect: NSRect) {
        guard editor == nil, !currentCell.plainText.isEmpty else { return }
        let engine = TableCellSharedTextEngine.shared
        engine.prepare(
            for: self,
            cellWidth: max(40, bounds.width),
            findRanges: findMatchRanges,
            activeFindRange: activeFindMatchRange
        )
        let glyphRange = engine.layoutManager.glyphRange(for: engine.container)
        engine.layoutManager.drawBackground(forGlyphRange: glyphRange, at: textOrigin)
        engine.layoutManager.drawGlyphs(forGlyphRange: glyphRange, at: textOrigin)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .iBeam)
    }

    // Hovering creates the editor before the click arrives, so every click of a double or triple click
    // reaches the same NSTextView and its gesture recognizers, as they did when each cell was an editor.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard event.trackingArea === hoverTrackingArea else {
            super.mouseEntered(with: event)
            return
        }
        pointerDidEnter(pressedMouseButtons: NSEvent.pressedMouseButtons)
    }

    override func mouseExited(with event: NSEvent) {
        guard event.trackingArea === hoverTrackingArea else {
            super.mouseExited(with: event)
            return
        }
        pointerDidExit(pressedMouseButtons: NSEvent.pressedMouseButtons)
    }

    func pointerDidEnter(pressedMouseButtons: Int) {
        isPointerInside = true
        // During a drag there is no click to prepare for.
        guard pressedMouseButtons == 0 else { return }
        onPointerEntered?(self)
    }

    func pointerDidExit(pressedMouseButtons: Int) {
        isPointerInside = false
        // Keep the editor that owns an in-progress drag until blur.
        guard pressedMouseButtons == 0 else { return }
        onPointerExited?(self)
    }

    override func mouseDown(with event: NSEvent) {
        onDisplayMouseDown?(self, event)
    }

    override func mouseDragged(with event: NSEvent) {
        onDisplayMouseDragged?(event)
    }

    override func mouseUp(with event: NSEvent) {
        onDisplayMouseUp?(self, event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        onDisplayMenuRequest?(self, event) ?? super.menu(for: event)
    }
}

// MARK: - Table Row View (Incremental Reuse Container)

final class TableRowView: NSView {
    var rowIndex: Int {
        didSet {
            if rowIndex != oldValue {
                needsDisplay = true
            }
        }
    }
    var isHeader: Bool {
        didSet {
            if isHeader != oldValue {
                needsDisplay = true
            }
        }
    }
    var isLastRow: Bool = false {
        didSet {
            if isLastRow != oldValue {
                needsDisplay = true
            }
        }
    }
    private(set) var cellHosts: [TableCellHostView] = []
    var themePalette: LeafThemePalette = LeafTheme.palette(for: .system) {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }

    init(rowIndex: Int, isHeader: Bool) {
        self.rowIndex = rowIndex
        self.isHeader = isHeader
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func appendCell(_ cellHost: TableCellHostView) {
        cellHost.rowIndex = rowIndex
        cellHost.columnIndex = cellHosts.count
        cellHosts.append(cellHost)
        addSubview(cellHost)
        needsLayout = true
        needsDisplay = true
    }

    func insertCell(_ cellHost: TableCellHostView, at column: Int) {
        let clamped = max(0, min(column, cellHosts.count))
        cellHosts.insert(cellHost, at: clamped)
        addSubview(cellHost)
        reindexCells()
        needsLayout = true
        needsDisplay = true
    }

    func removeCell(at column: Int) {
        guard column >= 0 && column < cellHosts.count else { return }
        let removed = cellHosts.remove(at: column)
        removed.removeFromSuperview()
        reindexCells()
        needsLayout = true
        needsDisplay = true
    }

    func reindexCells() {
        for (col, cellHost) in cellHosts.enumerated() {
            cellHost.rowIndex = rowIndex
            cellHost.columnIndex = col
        }
    }

    func computeRequiredHeight(forWidth width: CGFloat) -> CGFloat {
        let count = max(1, cellHosts.count)
        let colWidth = width / CGFloat(count)
        var maxHeight: CGFloat = 36
        for cellHost in cellHosts {
            maxHeight = max(maxHeight, cellHost.computeRequiredHeight(forWidth: colWidth))
        }
        return maxHeight
    }

    override func layout() {
        super.layout()
        let count = cellHosts.count
        guard count > 0 else { return }
        let totalWidth = bounds.width
        let height = bounds.height
        let colWidth = totalWidth / CGFloat(count)
        for (idx, cellHost) in cellHosts.enumerated() {
            let x = floor(CGFloat(idx) * colWidth)
            let nextX = idx == count - 1 ? totalWidth : floor(CGFloat(idx + 1) * colWidth)
            cellHost.frame = NSRect(x: x, y: 0, width: max(20, nextX - x), height: height)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        if isHeader || (rowIndex > 0 && rowIndex % 2 == 0) {
            context.setFillColor(themePalette.tableStripeBackground.cgColor)
            context.fill(bounds)
        }

        let dividerColor = themePalette.tableBorder.cgColor
        context.setFillColor(dividerColor)

        // Uniform crisp 1px horizontal bottom divider matching Typora GitHub table style
        if !isLastRow {
            context.fill(CGRect(x: 0, y: bounds.height - 1.0, width: bounds.width, height: 1.0))
        }

        // Vertical dividers between columns
        let count = cellHosts.count
        if count > 1 {
            let colWidth = bounds.width / CGFloat(count)
            for idx in 1..<count {
                let x = floor(CGFloat(idx) * colWidth)
                context.fill(CGRect(x: x, y: 0, width: 1.0, height: bounds.height))
            }
        }
    }
}

// MARK: - Table Toolbar Controls

/// Floating micro-bar controls for one table, created only while the toolbar is shown.
/// On macOS 26 each NSButton costs about 55 KB even when hidden.
@MainActor
final class TableToolbarControls {
    let view = NSView()
    let addRowButton = NSButton()
    let deleteRowButton = NSButton()
    let addColumnButton = NSButton()
    let deleteColumnButton = NSButton()
    let alignLeftButton = NSButton()
    let alignCenterButton = NSButton()
    let alignRightButton = NSButton()
    let alignmentControl = NSSegmentedControl()
    let deleteTableButton = NSButton()
    let dividerLeft = NSView()
    let dividerRight = NSView()
}

// MARK: - Interactive GFM Table Heavy Block View

final class TableBlockView: NSView, HeavyBlockViewProtocol {
    let blockID: BlockID
    private(set) var tableData: TableData
    private(set) var activeCell: TableCellCoordinate = TableCellCoordinate(row: 0, column: 0)
    private(set) var rowViews: [TableRowView] = []
    private(set) var isHovered: Bool = false
    private(set) var isFocused: Bool = false
    private(set) var isLinkPopoverPresented: Bool = false
    private(set) var isCrossBlockSelected: Bool = false

    private let gridContainer = FlippedTableContainerView()
    private let crossBlockSelectionOverlay = CALayer()
    private var toolbar: TableToolbarControls?
    /// Accessing any toolbar control creates the toolbar; internal code checks `toolbar` instead so that
    /// tables nobody hovers or focuses never allocate controls.
    var toolbarView: NSView { ensureToolbar().view }
    var addRowButton: NSButton { ensureToolbar().addRowButton }
    var deleteRowButton: NSButton { ensureToolbar().deleteRowButton }
    var addColumnButton: NSButton { ensureToolbar().addColumnButton }
    var deleteColumnButton: NSButton { ensureToolbar().deleteColumnButton }
    var alignLeftButton: NSButton { ensureToolbar().alignLeftButton }
    var alignCenterButton: NSButton { ensureToolbar().alignCenterButton }
    var alignRightButton: NSButton { ensureToolbar().alignRightButton }
    var alignmentControl: NSSegmentedControl { ensureToolbar().alignmentControl }
    var deleteTableButton: NSButton { ensureToolbar().deleteTableButton }
    var hasToolbarControls: Bool { toolbar != nil }

    private var hoverTrackingArea: NSTrackingArea?

    var onReplaceCellText: ((BlockID, TableCellCoordinate, Range<Int>, String) -> (TableCell, Int))?
    var onDeleteCellBackward: ((BlockID, TableCellCoordinate, Int) -> (TableCell, Int))?
    var onComposingChanged: ((Bool) -> Void)?
    var onCellSelectionChanged: ((BlockID, TableCellCoordinate, NSRange) -> Void)?
    var onTypingStyleQuery: ((BlockID, TableCellCoordinate, Int, Bool) -> TypingStyle)?
    var onTab: ((BlockID, TableCellCoordinate) -> (TableNavigationResult, TableData?))?
    var onBacktab: ((BlockID, TableCellCoordinate) -> TableNavigationResult)?
    var onMoveVertical: ((BlockID, TableCellCoordinate, Int) -> TableNavigationResult)?
    var onExitBelow: ((BlockID) -> Void)?
    var onNavigateOut: ((BlockID, CanvasNavigationDirection) -> Bool)?
    var onInsertRowAfter: ((BlockID, Int) -> (TableData, TableCellCoordinate)?)?
    var onDeleteRowAt: ((BlockID, Int) -> (TableData, TableCellCoordinate)?)?
    var onInsertColumnAfter: ((BlockID, Int) -> (TableData, TableCellCoordinate)?)?
    var onDeleteColumnAt: ((BlockID, Int) -> (TableData, TableCellCoordinate)?)?
    var onSetColumnAlignment: ((BlockID, Int, TableColumnAlignment) -> TableData?)?
    var onDeleteBlock: ((BlockID) -> Void)?
    var onResolveCellLink: ((BlockID, TableCellCoordinate, Int) -> InlineLink?)?
    var onOpenCellLinkPopover: ((TableCellTextView, BlockID, TableCellCoordinate, InlineLink, NSRect) -> Void)?
    var onRequestCellLinkPopover: ((TableCellTextView, BlockID, TableCellCoordinate) -> Void)?
    var onHeightChanged: ((Bool) -> Void)?
    var reduceMotionProvider: (() -> Bool)?
    weak var selectionCoordinator: (any CanvasSelectionCoordinating)? {
        didSet {
            for rowView in rowViews {
                for cellHost in rowView.cellHosts {
                    cellHost.editor?.selectionCoordinator = selectionCoordinator
                }
            }
        }
    }

    override var isFlipped: Bool { true }
    var focusableResponderView: NSView {
        cellView(at: activeCell) ?? cellView(at: TableCellCoordinate(row: 0, column: 0)) ?? self
    }

    var isToolbarVisible: Bool {
        isHovered || isFocused
    }

    let toolbarStripHeight: CGFloat = 24
    private let gridInset: CGFloat = 1
    private var themePalette: LeafThemePalette = LeafTheme.palette(for: .system)
    private var editorPreferences: EditorPreferences = .default

    init(block: Block) {
        self.blockID = block.id
        if case .table(let data) = block.kind {
            self.tableData = data
        } else {
            self.tableData = TableData(
                alignments: [.left, .left],
                headers: [TableCell(), TableCell()],
                rows: [[TableCell(), TableCell()]]
            )
        }

        super.init(frame: NSRect(x: 0, y: 0, width: 680, height: 110))
        wantsLayer = true

        setupGridContainer()
        syncRowsIncrementally(to: tableData)
        applyAppearanceColors()
        updateToolbarControls()
        updateToolbarState(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func applyAppearance(palette: LeafThemePalette, preferences: EditorPreferences) {
        themePalette = palette
        editorPreferences = preferences
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.applyAppearanceColors()
            for rowView in self.rowViews {
                rowView.themePalette = palette
                for cellHost in rowView.cellHosts {
                    cellHost.applyAppearance(palette: palette, preferences: preferences)
                }
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.applyAppearanceColors()
            for rowView in self.rowViews {
                for cellHost in rowView.cellHosts {
                    cellHost.needsDisplay = true
                    guard let cellView = cellHost.editor else { continue }
                    cellView.insertionPointColor = self.themePalette.caretColor
                    cellView.selectedTextAttributes = [.backgroundColor: self.themePalette.selectionFill]
                }
            }
        }
    }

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
        setHovered(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        setHovered(false)
    }

    func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        updateToolbarState(animated: true)
    }

    // MARK: - HeavyBlockViewProtocol

    func update(with block: Block) {
        guard case .table(let newData) = block.kind else { return }
        tableData = newData
        syncRowsIncrementally(to: newData)
        clampActiveCell()
        updateToolbarControls()
        needsLayout = true
    }

    func setCrossBlockSelection(_ highlight: BlockSelectionHighlight) {
        setCrossBlockSelected(highlight == .wholeBlock)
    }

    func setCrossBlockSelected(_ selected: Bool) {
        guard isCrossBlockSelected != selected else { return }
        isCrossBlockSelected = selected
        if selected {
            for rowView in rowViews {
                for cellView in rowView.cellHosts.compactMap(\.editor) where cellView.selectedRange().length > 0 {
                    cellView.setSilentSelectedRange(NSRange(location: cellView.selectedRange().location, length: 0))
                }
            }
        }
        applyAppearanceColors()
    }

    func setFindHighlights(_ highlightsByCell: [TableCellCoordinate: FindHighlightSet]) {
        for rowView in rowViews {
            for cellHost in rowView.cellHosts {
                let entry = highlightsByCell[cellHost.coordinate] ?? .empty
                cellHost.setFindHighlights(ranges: entry.ranges, activeRange: entry.activeRange)
            }
        }
    }

    func boundingRectInSelf(forCell coordinate: TableCellCoordinate, utf16Range: Range<Int>) -> NSRect? {
        guard let cellHost = cellHost(at: coordinate) else { return nil }
        let cellRect = cellHost.boundingRect(forUTF16Range: utf16Range)
        return convert(cellRect, from: cellHost)
    }

    func cellLocation(atTablePoint point: NSPoint) -> (coordinate: TableCellCoordinate, utf16Offset: Int)? {
        for rowView in rowViews {
            for cellHost in rowView.cellHosts {
                let rectInTable = convert(cellHost.bounds, from: cellHost)
                if rectInTable.contains(point) {
                    let pointInCell = convert(point, to: cellHost)
                    let offset = cellHost.nearestUTF16Offset(atViewPoint: pointInCell)
                    return (cellHost.coordinate, offset)
                }
            }
        }
        return nil
    }

    func computeRequiredHeight(forWidth width: CGFloat) -> CGFloat {
        let innerWidth = max(120, width - gridInset * 2)
        var gridHeight: CGFloat = 0
        for rowView in rowViews {
            gridHeight += rowView.computeRequiredHeight(forWidth: innerWidth)
        }
        return toolbarStripHeight + max(34, gridHeight) + gridInset * 2
    }

    func focusFromAbove() {
        focusCell(at: TableCellCoordinate(row: 0, column: 0), utf16Offset: 0)
    }

    func focusFromBelow() {
        let lastRow = max(0, rowViews.count - 1)
        let coord = TableCellCoordinate(row: lastRow, column: 0)
        let endOffset = (tableData.cell(at: coord)?.plainText as NSString?)?.length ?? 0
        focusCell(at: coord, utf16Offset: endOffset)
    }

    func focusCell(
        at coordinate: TableCellCoordinate,
        utf16Offset: Int? = nil,
        trigger: CaretRevealTrigger = .programmatic
    ) {
        guard let target = cellView(at: coordinate) else { return }
        activeCell = coordinate
        isFocused = true
        updateToolbarState(animated: true)
        updateToolbarControls()
        window?.makeFirstResponder(target)
        let totalLen = (target.string as NSString).length
        let offset = utf16Offset.map { max(0, min($0, totalLen)) } ?? totalLen
        target.setSelectedRange(NSRange(location: offset, length: 0))
        if trigger == .keyboard {
            let rect = target.boundingRect(forUTF16Range: offset..<offset)
            selectionCoordinator?.ensureVisible(rect: rect, in: target, trigger: .keyboard)
        }
    }

    func restoreCellSelection(
        at coordinate: TableCellCoordinate,
        utf16Range: Range<Int>,
        makeFirstResponder: Bool
    ) {
        guard let target = cellView(at: coordinate) else { return }
        activeCell = coordinate
        isFocused = makeFirstResponder
        updateToolbarState(animated: false)
        updateToolbarControls()
        if makeFirstResponder {
            window?.makeFirstResponder(target)
        }
        let totalLen = (target.string as NSString).length
        let lower = max(0, min(utf16Range.lowerBound, totalLen))
        let upper = max(lower, min(utf16Range.upperBound, totalLen))
        target.setSelectedRange(NSRange(location: lower, length: upper - lower))
    }

    /// Returns the cell's editor, creating it on demand. Use `cellHost(at:)` for read-only geometry
    /// so that measuring or hit-testing a cell does not allocate an `NSTextView`.
    func cellView(at coordinate: TableCellCoordinate) -> TableCellTextView? {
        guard let host = cellHost(at: coordinate) else { return nil }
        if let editor = host.editor {
            return editor
        }
        let editor = makeCellEditor(for: host)
        host.installEditor(editor)
        return editor
    }

    func cellHost(at coordinate: TableCellCoordinate) -> TableCellHostView? {
        guard coordinate.row >= 0 && coordinate.row < rowViews.count else { return nil }
        let rowView = rowViews[coordinate.row]
        guard coordinate.column >= 0 && coordinate.column < rowView.cellHosts.count else { return nil }
        return rowView.cellHosts[coordinate.column]
    }

    /// Number of cells that currently hold a live editor.
    var liveEditorCount: Int {
        rowViews.reduce(0) { $0 + $1.cellHosts.filter { $0.editor != nil }.count }
    }

    /// Drops editors that are neither first responder, composing, nor under the pointer,
    /// once the table no longer has focus.
    func setLinkPopoverPresented(_ presented: Bool) {
        guard isLinkPopoverPresented != presented else { return }
        isLinkPopoverPresented = presented
        if !presented {
            let stillInside = (window?.firstResponder as? NSView)?.isDescendant(of: self) ?? false
            if !stillInside {
                releaseIdleCellEditors()
            }
        }
    }

    func releaseIdleCellEditors() {
        guard !isLinkPopoverPresented else { return }
        for rowView in rowViews {
            for cellHost in rowView.cellHosts where !cellHost.isPointerInside {
                cellHost.removeEditor()
            }
        }
    }

    func refreshCell(at coordinate: TableCellCoordinate, with cell: TableCell, caretOffset: Int?) {
        tableData.setCell(cell, at: coordinate)
        guard let cellHost = cellHost(at: coordinate) else { return }
        let alignment = tableData.alignments[coordinate.column]
        cellHost.apply(
            cell: cell,
            isHeader: coordinate.row == 0,
            alignment: alignment,
            caretOffset: caretOffset,
            force: true
        )
        needsLayout = true
        onHeightChanged?(false)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        if localPoint.y < toolbarStripHeight {
            if let toolbar, !toolbar.view.isHidden && toolbar.view.alphaValue > 0.01 && toolbar.view.frame.contains(localPoint) {
                return super.hitTest(point)
            }
            return nil
        }
        return super.hitTest(point)
    }

    override func layout() {
        super.layout()
        let w = bounds.width

        // Floating minimalist top micro-bar aligned top-right
        layoutToolbar()

        // Flipped grid container below the reserved top strip (row 0 header at top, body rows downward)
        let gridWidth = max(120, w)
        let innerWidth = max(120, gridWidth - gridInset * 2)
        var y = gridInset
        for (idx, rowView) in rowViews.enumerated() {
            let rowHeight = rowView.computeRequiredHeight(forWidth: innerWidth)
            rowView.isLastRow = (idx == rowViews.count - 1)
            rowView.frame = NSRect(x: gridInset, y: y, width: innerWidth, height: rowHeight)
            rowView.layoutSubtreeIfNeeded()
            y += rowHeight
        }
        gridContainer.frame = NSRect(
            x: 0,
            y: toolbarStripHeight,
            width: gridWidth,
            height: max(34, y + gridInset)
        )
        crossBlockSelectionOverlay.frame = gridContainer.bounds
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Reliably intercept Cmd+Enter in the responder chain whenever any table cell is active
        if event.isCommandReturn,
           let first = window?.firstResponder as? NSView,
           first.isDescendant(of: self) {
            if let textView = first as? NSTextView, textView.hasMarkedText() {
                return super.performKeyEquivalent(with: event)
            }
            onExitBelow?(blockID)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - Incremental Grid Reconciliation

    private func syncRowsIncrementally(to data: TableData) {
        let targetRowCount = data.rowCount
        let targetColCount = data.columnCount

        // Remove excess trailing rows only
        while rowViews.count > targetRowCount {
            let removed = rowViews.removeLast()
            removed.removeFromSuperview()
        }

        // Append missing rows only
        while rowViews.count < targetRowCount {
            let r = rowViews.count
            let rowView = makeRowView(rowIndex: r, cells: cellsForRow(r, in: data), alignments: data.alignments)
            rowViews.append(rowView)
            gridContainer.addSubview(rowView)
        }

        // Reconcile each row's cells incrementally in place
        for r in 0..<targetRowCount {
            let rowView = rowViews[r]
            rowView.rowIndex = r
            rowView.isHeader = (r == 0)
            rowView.isLastRow = (r == targetRowCount - 1)
            let targetCells = cellsForRow(r, in: data)

            while rowView.cellHosts.count > targetColCount {
                rowView.removeCell(at: rowView.cellHosts.count - 1)
            }
            while rowView.cellHosts.count < targetColCount {
                let c = rowView.cellHosts.count
                let cellHost = makeCellHost(
                    rowIndex: r,
                    columnIndex: c,
                    isHeader: r == 0,
                    alignment: data.alignments[c],
                    cell: targetCells[c]
                )
                rowView.appendCell(cellHost)
            }

            rowView.reindexCells()
            for c in 0..<targetColCount {
                rowView.cellHosts[c].apply(
                    cell: targetCells[c],
                    isHeader: r == 0,
                    alignment: data.alignments[c],
                    caretOffset: nil
                )
            }
        }
    }

    private func cellsForRow(_ rowIndex: Int, in data: TableData) -> [TableCell] {
        rowIndex == 0 ? data.headers : data.rows[rowIndex - 1]
    }

    private func makeRowView(
        rowIndex: Int,
        cells: [TableCell],
        alignments: [TableColumnAlignment]
    ) -> TableRowView {
        let rowView = TableRowView(rowIndex: rowIndex, isHeader: rowIndex == 0)
        rowView.themePalette = themePalette
        for (col, cell) in cells.enumerated() {
            let cellHost = makeCellHost(
                rowIndex: rowIndex,
                columnIndex: col,
                isHeader: rowIndex == 0,
                alignment: alignments[col],
                cell: cell
            )
            rowView.appendCell(cellHost)
        }
        return rowView
    }

    private func makeCellHost(
        rowIndex: Int,
        columnIndex: Int,
        isHeader: Bool,
        alignment: TableColumnAlignment,
        cell: TableCell
    ) -> TableCellHostView {
        let host = TableCellHostView(
            rowIndex: rowIndex,
            columnIndex: columnIndex,
            isHeader: isHeader,
            alignment: alignment,
            cell: cell,
            palette: themePalette,
            preferences: editorPreferences
        )
        host.onDisplayMouseDown = { [weak self] host, event in
            self?.handleDisplayCellMouseDown(host, event: event)
        }
        host.onDisplayMouseDragged = { [weak self] event in
            self?.selectionCoordinator?.handleMouseDraggedForDragSelection(event)
        }
        host.onDisplayMouseUp = { [weak self] host, event in
            self?.handleDisplayCellMouseUp(host, event: event)
        }
        host.onDisplayMenuRequest = { [weak self] host, event in
            guard let self, let editor = self.cellView(at: host.coordinate) else { return nil }
            self.focusCell(at: host.coordinate, utf16Offset: host.nearestUTF16Offset(atViewPoint: host.convert(event.locationInWindow, from: nil)))
            return editor.menu(for: event)
        }
        host.onPointerEntered = { [weak self] host in
            guard let self, host.editor == nil else { return }
            _ = self.cellView(at: host.coordinate)
        }
        host.onPointerExited = { host in
            host.removeEditor()
        }
        return host
    }

    /// Mirrors `TableCellTextView.mouseDown`: single clicks start a canvas drag selection; anything the
    /// coordinator declines places the caret in a freshly created editor.
    private func handleDisplayCellMouseDown(_ host: TableCellHostView, event: NSEvent) {
        if event.clickCount == 1, selectionCoordinator?.handleMouseDownForDragSelection(event) == true {
            return
        }
        let point = host.convert(event.locationInWindow, from: nil)
        focusCell(at: host.coordinate, utf16Offset: host.nearestUTF16Offset(atViewPoint: point))
    }

    private func handleDisplayCellMouseUp(_ host: TableCellHostView, event: NSEvent) {
        guard let coordinator = selectionCoordinator else { return }
        let wasSimpleClick = coordinator.handleMouseUpForDragSelection(event)
        guard wasSimpleClick, event.clickCount == 1,
              let editor = host.editor, editor.selectedRange().length == 0 else { return }
        _ = editor.handleLinkClick(atViewPoint: editor.convert(event.locationInWindow, from: nil))
    }

    private func makeCellEditor(for host: TableCellHostView) -> TableCellTextView {
        let cellView = TableCellTextView(
            rowIndex: host.rowIndex,
            columnIndex: host.columnIndex,
            isHeader: host.isHeader,
            alignment: host.columnAlignment,
            cell: host.currentCell,
            palette: themePalette,
            preferences: editorPreferences
        )

        cellView.onReplaceText = { [weak self] view, range, replacement in
            guard let self, let handler = self.onReplaceCellText else { return range.lowerBound }
            let coord = view.coordinate
            let (updatedCell, newCaret) = handler(self.blockID, coord, range, replacement)
            self.refreshCell(at: coord, with: updatedCell, caretOffset: newCaret)
            let rect = view.boundingRect(forUTF16Range: newCaret..<newCaret)
            self.selectionCoordinator?.ensureVisible(rect: rect, in: view, trigger: .keyboard)
            return newCaret
        }

        cellView.onDeleteBackward = { [weak self] view, offset in
            guard let self, let handler = self.onDeleteCellBackward else { return offset }
            let coord = view.coordinate
            let (updatedCell, newCaret) = handler(self.blockID, coord, offset)
            self.refreshCell(at: coord, with: updatedCell, caretOffset: newCaret)
            let rect = view.boundingRect(forUTF16Range: newCaret..<newCaret)
            self.selectionCoordinator?.ensureVisible(rect: rect, in: view, trigger: .keyboard)
            return newCaret
        }

        cellView.onComposingChanged = { [weak self] composing in
            self?.onComposingChanged?(composing)
        }

        cellView.onSelectionChanged = { [weak self] view, range in
            guard let self else { return }
            self.activeCell = view.coordinate
            self.updateToolbarControls()
            self.onCellSelectionChanged?(self.blockID, view.coordinate, range)
        }

        cellView.onTypingStyleQuery = { [weak self] view in
            guard let self else { return .plain }
            let sel = view.selectedRange()
            return self.onTypingStyleQuery?(self.blockID, view.coordinate, sel.location, sel.length > 0) ?? .plain
        }

        cellView.onFocusChanged = { [weak self] view, focused in
            guard let self else { return }
            if focused {
                self.activeCell = view.coordinate
                self.isFocused = true
                self.updateToolbarControls()
                self.updateToolbarState(animated: true)
                self.onCellSelectionChanged?(self.blockID, view.coordinate, view.selectedRange())
            } else {
                // Defer focus-loss check so moving between sibling cells in the same table doesn't flicker
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    guard !self.isLinkPopoverPresented else { return }
                    let stillInside = (self.window?.firstResponder as? NSView)?.isDescendant(of: self) ?? false
                    if !stillInside && self.isFocused {
                        self.isFocused = false
                        self.updateToolbarState(animated: true)
                    }
                    if !stillInside {
                        self.releaseIdleCellEditors()
                    }
                }
            }
        }

        cellView.onTab = { [weak self] view in
            guard let self, let handler = self.onTab else { return }
            let (result, updatedTable) = handler(self.blockID, view.coordinate)
            self.handleNavigationResult(result, updatedTable: updatedTable)
        }

        cellView.onBacktab = { [weak self] view in
            guard let self, let handler = self.onBacktab else { return }
            let result = handler(self.blockID, view.coordinate)
            self.handleNavigationResult(result, updatedTable: nil)
        }

        cellView.onEnter = { [weak self] view in
            guard let self else { return }
            if view.rowIndex + 1 < self.rowViews.count {
                self.focusCell(
                    at: TableCellCoordinate(row: view.rowIndex + 1, column: view.columnIndex),
                    trigger: .keyboard
                )
            } else {
                self.onExitBelow?(self.blockID)
            }
        }

        cellView.onCommandEnter = { [weak self] in
            guard let self else { return }
            self.onExitBelow?(self.blockID)
        }

        cellView.onMoveUp = { [weak self] view in
            guard let self, let handler = self.onMoveVertical else { return false }
            let result = handler(self.blockID, view.coordinate, -1)
            return self.handleNavigationResult(result, updatedTable: nil)
        }

        cellView.onMoveDown = { [weak self] view in
            guard let self, let handler = self.onMoveVertical else { return false }
            let result = handler(self.blockID, view.coordinate, 1)
            return self.handleNavigationResult(result, updatedTable: nil)
        }

        cellView.onMoveLeft = { [weak self] view in
            guard let self else { return false }
            let coord = view.coordinate
            if coord.column > 0 {
                let prev = TableCellCoordinate(row: coord.row, column: coord.column - 1)
                let endOffset = (self.tableData.cell(at: prev)?.plainText as NSString?)?.length ?? 0
                self.focusCell(at: prev, utf16Offset: endOffset, trigger: .keyboard)
                return true
            }
            if coord.row > 0 {
                let prev = TableCellCoordinate(row: coord.row - 1, column: max(0, self.tableData.columnCount - 1))
                let endOffset = (self.tableData.cell(at: prev)?.plainText as NSString?)?.length ?? 0
                self.focusCell(at: prev, utf16Offset: endOffset, trigger: .keyboard)
                return true
            }
            return self.handleNavigationResult(.exitedAbove(nil), updatedTable: nil)
        }

        cellView.onMoveRight = { [weak self] view in
            guard let self else { return false }
            let coord = view.coordinate
            if coord.column + 1 < self.tableData.columnCount {
                let next = TableCellCoordinate(row: coord.row, column: coord.column + 1)
                self.focusCell(at: next, utf16Offset: 0, trigger: .keyboard)
                return true
            }
            if coord.row + 1 < self.tableData.rowCount {
                let next = TableCellCoordinate(row: coord.row + 1, column: 0)
                self.focusCell(at: next, utf16Offset: 0, trigger: .keyboard)
                return true
            }
            return self.handleNavigationResult(.exitedBelow(nil), updatedTable: nil)
        }

        cellView.onResolveLinkAtOffset = { [weak self] view, offset in
            guard let self else { return nil }
            return self.onResolveCellLink?(self.blockID, view.coordinate, offset)
        }

        cellView.onOpenLinkPopover = { [weak self] view, link, rect in
            guard let self else { return }
            self.onOpenCellLinkPopover?(view, self.blockID, view.coordinate, link, rect)
        }

        cellView.onRequestLinkPopover = { [weak self] view in
            guard let self else { return }
            self.onRequestCellLinkPopover?(view, self.blockID, view.coordinate)
        }
        cellView.selectionCoordinator = selectionCoordinator

        return cellView
    }

    @discardableResult
    private func handleNavigationResult(_ result: TableNavigationResult, updatedTable: TableData?) -> Bool {
        switch result {
        case .movedToCell(let coord, let didAppendRow):
            if didAppendRow, let updatedTable {
                tableData = updatedTable
                let newRowIndex = rowViews.count
                let newRowCells = cellsForRow(newRowIndex, in: updatedTable)
                let newRowView = makeRowView(
                    rowIndex: newRowIndex,
                    cells: newRowCells,
                    alignments: updatedTable.alignments
                )
                rowViews.append(newRowView)
                gridContainer.addSubview(newRowView)
                updateRowLastFlags()
                needsLayout = true
                onHeightChanged?(true)
            }
            focusCell(at: coord, utf16Offset: 0, trigger: .keyboard)
            return true
        case .exitedAbove:
            let didExit = onNavigateOut?(blockID, .up) ?? false
            if didExit {
                isFocused = false
                updateToolbarState(animated: true)
            }
            return didExit
        case .exitedBelow:
            let didExit = onNavigateOut?(blockID, .down) ?? false
            if didExit {
                isFocused = false
                updateToolbarState(animated: true)
            }
            return didExit
        }
    }

    // MARK: - Toolbar Actions (True Incremental View Splice)

    @objc func addRowAction(_ sender: Any? = nil) {
        let insertAfter = activeCell.row
        guard let (updatedTable, targetCoord) = onInsertRowAfter?(blockID, insertAfter) else { return }
        tableData = updatedTable

        let insertedRowIndex = targetCoord.row
        let newRowView = makeRowView(
            rowIndex: insertedRowIndex,
            cells: cellsForRow(insertedRowIndex, in: updatedTable),
            alignments: updatedTable.alignments
        )
        let clampedInsert = max(1, min(insertedRowIndex, rowViews.count))
        rowViews.insert(newRowView, at: clampedInsert)
        gridContainer.addSubview(newRowView)
        reindexRows()
        needsLayout = true
        onHeightChanged?(true)
        focusCell(at: targetCoord, utf16Offset: 0)
    }

    @objc func deleteRowAction(_ sender: Any? = nil) {
        let targetRow = activeCell.row
        guard targetRow >= 1,
              let (updatedTable, targetCoord) = onDeleteRowAt?(blockID, targetRow) else { return }
        tableData = updatedTable

        if targetRow < rowViews.count {
            let removed = rowViews.remove(at: targetRow)
            removed.removeFromSuperview()
        }
        reindexRows()
        needsLayout = true
        onHeightChanged?(true)
        focusCell(at: targetCoord, utf16Offset: 0)
    }

    @objc func addColumnAction(_ sender: Any? = nil) {
        let insertAfter = activeCell.column
        guard let (updatedTable, targetCoord) = onInsertColumnAfter?(blockID, insertAfter) else { return }
        tableData = updatedTable

        let insertedCol = targetCoord.column
        for (r, rowView) in rowViews.enumerated() {
            let cell = cellsForRow(r, in: updatedTable)[insertedCol]
            let cellHost = makeCellHost(
                rowIndex: r,
                columnIndex: insertedCol,
                isHeader: r == 0,
                alignment: updatedTable.alignments[insertedCol],
                cell: cell
            )
            rowView.insertCell(cellHost, at: insertedCol)
        }
        needsLayout = true
        onHeightChanged?(true)
        focusCell(at: targetCoord, utf16Offset: 0)
    }

    @objc func deleteColumnAction(_ sender: Any? = nil) {
        let targetCol = activeCell.column
        guard tableData.columnCount > 1,
              let (updatedTable, targetCoord) = onDeleteColumnAt?(blockID, targetCol) else { return }
        tableData = updatedTable

        for rowView in rowViews {
            rowView.removeCell(at: targetCol)
        }
        needsLayout = true
        onHeightChanged?(true)
        focusCell(at: targetCoord, utf16Offset: 0)
    }

    @objc func alignmentChangedAction(_ sender: Any? = nil) {
        let selected: TableColumnAlignment
        switch alignmentControl.selectedSegment {
        case 1:
            selected = .center
        case 2:
            selected = .right
        default:
            selected = .left
        }
        setActiveColumnAlignment(selected)
    }

    @objc func alignLeftAction(_ sender: Any? = nil) {
        setActiveColumnAlignment(.left)
    }

    @objc func alignCenterAction(_ sender: Any? = nil) {
        setActiveColumnAlignment(.center)
    }

    @objc func alignRightAction(_ sender: Any? = nil) {
        setActiveColumnAlignment(.right)
    }

    func setActiveColumnAlignment(_ alignment: TableColumnAlignment) {
        let col = max(0, min(activeCell.column, tableData.columnCount - 1))
        guard let updatedTable = onSetColumnAlignment?(blockID, col, alignment) else { return }
        tableData = updatedTable
        // Reuse every existing row and cell view: only update alignment in the affected column
        for (r, rowView) in rowViews.enumerated() where col < rowView.cellHosts.count {
            rowView.cellHosts[col].apply(
                cell: cellsForRow(r, in: updatedTable)[col],
                isHeader: r == 0,
                alignment: alignment,
                caretOffset: nil,
                force: true
            )
        }
        updateToolbarControls()
    }

    @objc func deleteTableAction(_ sender: Any? = nil) {
        onDeleteBlock?(blockID)
    }

    // MARK: - Setup & Styling

    private func setupGridContainer() {
        gridContainer.wantsLayer = true
        gridContainer.layer?.cornerRadius = 0
        gridContainer.layer?.borderWidth = 1
        gridContainer.layer?.masksToBounds = true
        addSubview(gridContainer)

        crossBlockSelectionOverlay.isHidden = true
        crossBlockSelectionOverlay.zPosition = 20
        gridContainer.layer?.addSublayer(crossBlockSelectionOverlay)
    }

    private func ensureToolbar() -> TableToolbarControls {
        if let toolbar {
            return toolbar
        }
        let controls = TableToolbarControls()
        toolbar = controls
        setupToolbar(controls)
        let visible = isToolbarVisible
        controls.view.alphaValue = visible ? 1.0 : 0.0
        controls.view.isHidden = !visible
        applyAppearanceColors()
        updateToolbarControls()
        layoutToolbar()
        return controls
    }

    private func teardownToolbar() {
        toolbar?.view.removeFromSuperview()
        toolbar = nil
    }

    private func layoutToolbar() {
        guard let toolbar else { return }
        let w = bounds.width
        let barHeight: CGFloat = 22
        let barWidth = min(w, 236)
        toolbar.view.frame = NSRect(x: max(0, w - barWidth), y: 0, width: barWidth, height: barHeight)
        layoutToolbarButtons(toolbar)
    }

    private func setupToolbar(_ controls: TableToolbarControls) {
        let toolbarView = controls.view
        toolbarView.wantsLayer = true
        toolbarView.layer?.cornerRadius = 5
        toolbarView.layer?.borderWidth = 0.75
        addSubview(toolbarView)

        configureIconButton(
            controls.addRowButton,
            in: toolbarView,
            symbol: "plus.rectangle.on.rectangle",
            fallbackTitle: "+R",
            toolTip: "Add Row",
            action: #selector(addRowAction(_:))
        )
        configureIconButton(
            controls.deleteRowButton,
            in: toolbarView,
            symbol: "minus.rectangle",
            fallbackTitle: "-R",
            toolTip: "Delete Row",
            action: #selector(deleteRowAction(_:))
        )
        configureIconButton(
            controls.addColumnButton,
            in: toolbarView,
            symbol: "rectangle.split.2x1",
            fallbackTitle: "+C",
            toolTip: "Add Column",
            action: #selector(addColumnAction(_:))
        )
        configureIconButton(
            controls.deleteColumnButton,
            in: toolbarView,
            symbol: "rectangle.badge.minus",
            fallbackTitle: "-C",
            toolTip: "Delete Column",
            action: #selector(deleteColumnAction(_:))
        )

        controls.dividerLeft.wantsLayer = true
        toolbarView.addSubview(controls.dividerLeft)

        configureAlignmentButton(
            controls.alignLeftButton,
            in: toolbarView,
            symbol: "text.alignleft",
            fallbackTitle: "L",
            toolTip: "Align Left",
            action: #selector(alignLeftAction(_:))
        )
        configureAlignmentButton(
            controls.alignCenterButton,
            in: toolbarView,
            symbol: "text.aligncenter",
            fallbackTitle: "C",
            toolTip: "Align Center",
            action: #selector(alignCenterAction(_:))
        )
        configureAlignmentButton(
            controls.alignRightButton,
            in: toolbarView,
            symbol: "text.alignright",
            fallbackTitle: "R",
            toolTip: "Align Right",
            action: #selector(alignRightAction(_:))
        )

        let alignmentControl = controls.alignmentControl
        alignmentControl.segmentCount = 3
        alignmentControl.trackingMode = .selectOne
        alignmentControl.controlSize = .small
        alignmentControl.target = self
        alignmentControl.action = #selector(alignmentChangedAction(_:))
        alignmentControl.isHidden = true
        toolbarView.addSubview(alignmentControl)

        controls.dividerRight.wantsLayer = true
        toolbarView.addSubview(controls.dividerRight)

        configureIconButton(
            controls.deleteTableButton,
            in: toolbarView,
            symbol: "trash",
            fallbackTitle: "×",
            toolTip: "Delete Table",
            action: #selector(deleteTableAction(_:))
        )
    }

    private func configureAlignmentButton(
        _ button: NSButton,
        in toolbarView: NSView,
        symbol: String,
        fallbackTitle: String,
        toolTip: String,
        action: Selector
    ) {
        configureIconButton(
            button,
            in: toolbarView,
            symbol: symbol,
            fallbackTitle: fallbackTitle,
            toolTip: toolTip,
            action: action
        )
        button.wantsLayer = true
        button.layer?.cornerRadius = 4
        button.layer?.masksToBounds = true
    }

    private func configureIconButton(
        _ button: NSButton,
        in toolbarView: NSView,
        symbol: String,
        fallbackTitle: String,
        toolTip: String,
        action: Selector
    ) {
        button.bezelStyle = .recessed
        button.isBordered = false
        button.controlSize = .small
        button.toolTip = toolTip
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: toolTip)?
            .withSymbolConfiguration(symbolConfig) {
            button.image = image
            button.imagePosition = .imageOnly
        } else {
            button.title = fallbackTitle
            button.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        }
        button.target = self
        button.action = action
        toolbarView.addSubview(button)
    }

    private func layoutToolbarButtons(_ controls: TableToolbarControls) {
        let h = controls.view.bounds.height
        let btnY: CGFloat = 1
        let btnH = h - 2
        let btnW: CGFloat = 24
        let tightGap: CGFloat = 2
        let dividerGap: CGFloat = 5
        let dividerH: CGFloat = 12
        let dividerY = floor((h - dividerH) / 2.0)

        var x: CGFloat = 6
        for button in [controls.addRowButton, controls.deleteRowButton, controls.addColumnButton, controls.deleteColumnButton] {
            button.frame = NSRect(x: x, y: btnY, width: btnW, height: btnH)
            x += btnW + tightGap
        }
        x -= tightGap

        x += dividerGap
        controls.dividerLeft.frame = NSRect(x: x, y: dividerY, width: 1, height: dividerH)
        x += 1 + dividerGap

        let alignStartX = x
        for button in [controls.alignLeftButton, controls.alignCenterButton, controls.alignRightButton] {
            button.frame = NSRect(x: x, y: btnY, width: btnW, height: btnH)
            x += btnW + tightGap
        }
        x -= tightGap
        controls.alignmentControl.frame = NSRect(x: alignStartX, y: btnY, width: x - alignStartX, height: btnH)

        x += dividerGap
        controls.dividerRight.frame = NSRect(x: x, y: dividerY, width: 1, height: dividerH)
        x += 1 + dividerGap

        controls.deleteTableButton.frame = NSRect(x: x, y: btnY, width: btnW, height: btnH)
    }

    private func applyAppearanceColors() {
        gridContainer.layer?.borderWidth = isCrossBlockSelected ? 2.0 : 1.0
        gridContainer.layer?.borderColor = isCrossBlockSelected
            ? themePalette.accent.cgColor
            : themePalette.tableBorder.cgColor
        gridContainer.layer?.backgroundColor = themePalette.canvasBackground.cgColor
        crossBlockSelectionOverlay.isHidden = !isCrossBlockSelected
        crossBlockSelectionOverlay.backgroundColor = themePalette.selectionFill.withAlphaComponent(0.32).cgColor
        if let toolbar {
            toolbar.view.layer?.backgroundColor = themePalette.canvasBackground.withAlphaComponent(0.96).cgColor
            toolbar.view.layer?.borderColor = themePalette.tableBorder.cgColor
            toolbar.dividerLeft.layer?.backgroundColor = themePalette.tableBorder.cgColor
            toolbar.dividerRight.layer?.backgroundColor = themePalette.tableBorder.cgColor
            for button in [toolbar.addRowButton, toolbar.deleteRowButton, toolbar.addColumnButton, toolbar.deleteColumnButton] {
                button.contentTintColor = themePalette.secondaryText
            }
            toolbar.deleteTableButton.contentTintColor = NSColor.systemRed.withAlphaComponent(0.72)
        }
        updateAlignmentButtonAppearance()
        for rowView in rowViews {
            rowView.themePalette = themePalette
            rowView.needsDisplay = true
        }
    }

    private func updateAlignmentButtonAppearance() {
        guard let toolbar else { return }
        let activeAlignment: TableColumnAlignment
        if activeCell.column >= 0 && activeCell.column < tableData.alignments.count {
            activeAlignment = tableData.alignments[activeCell.column]
        } else {
            activeAlignment = .left
        }
        let buttons: [(NSButton, TableColumnAlignment)] = [
            (toolbar.alignLeftButton, .left),
            (toolbar.alignCenterButton, .center),
            (toolbar.alignRightButton, .right)
        ]
        for (button, alignment) in buttons {
            let isSelected = (alignment == activeAlignment)
            button.layer?.backgroundColor = isSelected
                ? themePalette.taskCheckboxCheckedFill.cgColor
                : NSColor.clear.cgColor
            button.contentTintColor = isSelected
                ? themePalette.primaryText
                : themePalette.secondaryText
        }
    }

    private func updateToolbarControls() {
        clampActiveCell()
        guard let toolbar else { return }
        toolbar.deleteRowButton.isEnabled = activeCell.row > 0 && !tableData.rows.isEmpty
        toolbar.deleteColumnButton.isEnabled = tableData.columnCount > 1
        let alignment = tableData.alignments[activeCell.column]
        switch alignment {
        case .left:
            toolbar.alignmentControl.selectedSegment = 0
        case .center:
            toolbar.alignmentControl.selectedSegment = 1
        case .right:
            toolbar.alignmentControl.selectedSegment = 2
        }
        updateAlignmentButtonAppearance()
    }

    /// Shows the toolbar (creating its controls) or hides it and releases the controls once hidden.
    private func updateToolbarState(animated: Bool) {
        let visible = isToolbarVisible
        let toolbarView: NSView
        if visible {
            toolbarView = ensureToolbar().view
        } else if let existing = toolbar?.view {
            toolbarView = existing
        } else {
            return
        }
        let reduceMotion = reduceMotionProvider?() ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if visible {
            toolbarView.isHidden = false
        }
        if animated && !reduceMotion {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = EditorCanvasHost.transitionDuration
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                toolbarView.animator().alphaValue = visible ? 1.0 : 0.0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if !self.isToolbarVisible {
                        self.teardownToolbar()
                    }
                }
            })
        } else {
            toolbarView.alphaValue = visible ? 1.0 : 0.0
            toolbarView.isHidden = !visible
            if !visible {
                teardownToolbar()
            }
        }
    }

    private func clampActiveCell() {
        let maxRow = max(0, tableData.rowCount - 1)
        let maxCol = max(0, tableData.columnCount - 1)
        activeCell = TableCellCoordinate(
            row: max(0, min(activeCell.row, maxRow)),
            column: max(0, min(activeCell.column, maxCol))
        )
    }

    private func reindexRows() {
        for (r, rowView) in rowViews.enumerated() {
            rowView.rowIndex = r
            rowView.isHeader = (r == 0)
            rowView.isLastRow = (r == rowViews.count - 1)
            rowView.reindexCells()
        }
    }

    private func updateRowLastFlags() {
        for (r, rowView) in rowViews.enumerated() {
            rowView.isLastRow = (r == rowViews.count - 1)
        }
    }
}
