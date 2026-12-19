import AppKit
import LeafCore
import QuartzCore

private final class FlippedTableContainerView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Inline Code Pill Layout Manager for Table Cells

private final class TableCellLayoutManager: NSLayoutManager {
    weak var ownerCellView: TableCellTextView?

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

final class TableCellTextView: NSTextView {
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
        textContainerInset = NSSize(width: 13, height: 8)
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

    override func setSelectedRange(
        _ charRange: NSRange,
        affinity: NSSelectionAffinity,
        stillSelecting stillSelectingFlag: Bool
    ) {
        super.setSelectedRange(charRange, affinity: affinity, stillSelecting: stillSelectingFlag)
        guard !isSyncingModel && !isSettingMarkedText && !hasMarkedText() else { return }
        onSelectionChanged?(self, charRange)
        updateTypingAttributes()
    }

    // MARK: - Mouse & Link Popover

    override func mouseDown(with event: NSEvent) {
        let viewPoint = convert(event.locationInWindow, from: nil)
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

    func nearestUTF16Offset(atViewPoint point: NSPoint) -> Int {
        let totalLen = (string as NSString).length
        guard totalLen > 0 else { return 0 }
        let idx = characterIndexForInsertion(at: point)
        return max(0, min(idx, totalLen))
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
        if !hasMarkedText() && event.isCommandReturn {
            onCommandEnter?()
            return
        }
        super.keyDown(with: event)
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
        if !hasMarkedText(), selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.collapseCrossBlockSelection(toStart: true)
            return
        }
        super.moveLeft(sender)
    }

    override func moveRight(_ sender: Any?) {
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

    private static func renderAttributedString(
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
    private(set) var cellViews: [TableCellTextView] = []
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

    func appendCell(_ cellView: TableCellTextView) {
        cellView.rowIndex = rowIndex
        cellView.columnIndex = cellViews.count
        cellViews.append(cellView)
        addSubview(cellView)
        needsLayout = true
        needsDisplay = true
    }

    func insertCell(_ cellView: TableCellTextView, at column: Int) {
        let clamped = max(0, min(column, cellViews.count))
        cellViews.insert(cellView, at: clamped)
        addSubview(cellView)
        reindexCells()
        needsLayout = true
        needsDisplay = true
    }

    func removeCell(at column: Int) {
        guard column >= 0 && column < cellViews.count else { return }
        let removed = cellViews.remove(at: column)
        removed.removeFromSuperview()
        reindexCells()
        needsLayout = true
        needsDisplay = true
    }

    func reindexCells() {
        for (col, cellView) in cellViews.enumerated() {
            cellView.rowIndex = rowIndex
            cellView.columnIndex = col
        }
    }

    func computeRequiredHeight(forWidth width: CGFloat) -> CGFloat {
        let count = max(1, cellViews.count)
        let colWidth = width / CGFloat(count)
        var maxHeight: CGFloat = 36
        for cellView in cellViews {
            maxHeight = max(maxHeight, cellView.computeRequiredHeight(forWidth: colWidth))
        }
        return maxHeight
    }

    override func layout() {
        super.layout()
        let count = cellViews.count
        guard count > 0 else { return }
        let totalWidth = bounds.width
        let height = bounds.height
        let colWidth = totalWidth / CGFloat(count)
        for (idx, cellView) in cellViews.enumerated() {
            let x = floor(CGFloat(idx) * colWidth)
            let nextX = idx == count - 1 ? totalWidth : floor(CGFloat(idx + 1) * colWidth)
            cellView.frame = NSRect(x: x, y: 0, width: max(20, nextX - x), height: height)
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
        let count = cellViews.count
        if count > 1 {
            let colWidth = bounds.width / CGFloat(count)
            for idx in 1..<count {
                let x = floor(CGFloat(idx) * colWidth)
                context.fill(CGRect(x: x, y: 0, width: 1.0, height: bounds.height))
            }
        }
    }
}

// MARK: - Interactive GFM Table Heavy Block View

final class TableBlockView: NSView, HeavyBlockViewProtocol {
    let blockID: BlockID
    private(set) var tableData: TableData
    private(set) var activeCell: TableCellCoordinate = TableCellCoordinate(row: 0, column: 0)
    private(set) var rowViews: [TableRowView] = []
    private(set) var isHovered: Bool = false
    private(set) var isFocused: Bool = false
    private(set) var isCrossBlockSelected: Bool = false

    private let gridContainer = FlippedTableContainerView()
    private let crossBlockSelectionOverlay = CALayer()
    let toolbarView = NSView()
    let addRowButton = NSButton()
    let deleteRowButton = NSButton()
    let addColumnButton = NSButton()
    let deleteColumnButton = NSButton()
    let alignLeftButton = NSButton()
    let alignCenterButton = NSButton()
    let alignRightButton = NSButton()
    let alignmentControl = NSSegmentedControl()
    let deleteTableButton = NSButton()
    private let toolbarDividerLeft = NSView()
    private let toolbarDividerRight = NSView()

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
                for cellView in rowView.cellViews {
                    cellView.selectionCoordinator = selectionCoordinator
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
        setupToolbar()
        syncRowsIncrementally(to: tableData)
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
                for cellView in rowView.cellViews {
                    cellView.applyAppearance(palette: palette, preferences: preferences)
                }
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.applyAppearanceColors()
            for rowView in self.rowViews {
                for cellView in rowView.cellViews {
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
                for cellView in rowView.cellViews where cellView.selectedRange().length > 0 {
                    cellView.setSilentSelectedRange(NSRange(location: cellView.selectedRange().location, length: 0))
                }
            }
        }
        applyAppearanceColors()
    }

    func setFindHighlights(_ highlightsByCell: [TableCellCoordinate: FindHighlightSet]) {
        for rowView in rowViews {
            for cellView in rowView.cellViews {
                let entry = highlightsByCell[cellView.coordinate] ?? .empty
                cellView.setFindHighlights(ranges: entry.ranges, activeRange: entry.activeRange)
            }
        }
    }

    func boundingRectInSelf(forCell coordinate: TableCellCoordinate, utf16Range: Range<Int>) -> NSRect? {
        guard let cellView = cellView(at: coordinate) else { return nil }
        let cellRect = cellView.boundingRect(forUTF16Range: utf16Range)
        return convert(cellRect, from: cellView)
    }

    func cellLocation(atTablePoint point: NSPoint) -> (coordinate: TableCellCoordinate, utf16Offset: Int)? {
        for rowView in rowViews {
            for cellView in rowView.cellViews {
                let rectInTable = convert(cellView.bounds, from: cellView)
                if rectInTable.contains(point) {
                    let pointInCell = convert(point, to: cellView)
                    let offset = cellView.nearestUTF16Offset(atViewPoint: pointInCell)
                    return (cellView.coordinate, offset)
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

    func focusCell(at coordinate: TableCellCoordinate, utf16Offset: Int? = nil) {
        guard let target = cellView(at: coordinate) else { return }
        activeCell = coordinate
        isFocused = true
        updateToolbarState(animated: true)
        updateToolbarControls()
        window?.makeFirstResponder(target)
        let totalLen = (target.string as NSString).length
        let offset = utf16Offset.map { max(0, min($0, totalLen)) } ?? totalLen
        target.setSelectedRange(NSRange(location: offset, length: 0))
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

    func cellView(at coordinate: TableCellCoordinate) -> TableCellTextView? {
        guard coordinate.row >= 0 && coordinate.row < rowViews.count else { return nil }
        let rowView = rowViews[coordinate.row]
        guard coordinate.column >= 0 && coordinate.column < rowView.cellViews.count else { return nil }
        return rowView.cellViews[coordinate.column]
    }

    func refreshCell(at coordinate: TableCellCoordinate, with cell: TableCell, caretOffset: Int?) {
        tableData.setCell(cell, at: coordinate)
        guard let cellView = cellView(at: coordinate) else { return }
        let alignment = tableData.alignments[coordinate.column]
        cellView.apply(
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
            if !toolbarView.isHidden && toolbarView.alphaValue > 0.01 && toolbarView.frame.contains(localPoint) {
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
        let barHeight: CGFloat = 22
        let barWidth = min(w, 236)
        toolbarView.frame = NSRect(x: max(0, w - barWidth), y: 0, width: barWidth, height: barHeight)
        layoutToolbarButtons()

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

            while rowView.cellViews.count > targetColCount {
                rowView.removeCell(at: rowView.cellViews.count - 1)
            }
            while rowView.cellViews.count < targetColCount {
                let c = rowView.cellViews.count
                let cellView = makeCellView(
                    rowIndex: r,
                    columnIndex: c,
                    isHeader: r == 0,
                    alignment: data.alignments[c],
                    cell: targetCells[c]
                )
                rowView.appendCell(cellView)
            }

            rowView.reindexCells()
            for c in 0..<targetColCount {
                rowView.cellViews[c].apply(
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
            let cellView = makeCellView(
                rowIndex: rowIndex,
                columnIndex: col,
                isHeader: rowIndex == 0,
                alignment: alignments[col],
                cell: cell
            )
            rowView.appendCell(cellView)
        }
        return rowView
    }

    private func makeCellView(
        rowIndex: Int,
        columnIndex: Int,
        isHeader: Bool,
        alignment: TableColumnAlignment,
        cell: TableCell
    ) -> TableCellTextView {
        let cellView = TableCellTextView(
            rowIndex: rowIndex,
            columnIndex: columnIndex,
            isHeader: isHeader,
            alignment: alignment,
            cell: cell,
            palette: themePalette,
            preferences: editorPreferences
        )

        cellView.onReplaceText = { [weak self] view, range, replacement in
            guard let self, let handler = self.onReplaceCellText else { return range.lowerBound }
            let coord = view.coordinate
            let (updatedCell, newCaret) = handler(self.blockID, coord, range, replacement)
            self.refreshCell(at: coord, with: updatedCell, caretOffset: newCaret)
            return newCaret
        }

        cellView.onDeleteBackward = { [weak self] view, offset in
            guard let self, let handler = self.onDeleteCellBackward else { return offset }
            let coord = view.coordinate
            let (updatedCell, newCaret) = handler(self.blockID, coord, offset)
            self.refreshCell(at: coord, with: updatedCell, caretOffset: newCaret)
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
                    let stillInside = (self.window?.firstResponder as? NSView)?.isDescendant(of: self) ?? false
                    if !stillInside && self.isFocused {
                        self.isFocused = false
                        self.updateToolbarState(animated: true)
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
                self.focusCell(at: TableCellCoordinate(row: view.rowIndex + 1, column: view.columnIndex))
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
            focusCell(at: coord, utf16Offset: 0)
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
            let cellView = makeCellView(
                rowIndex: r,
                columnIndex: insertedCol,
                isHeader: r == 0,
                alignment: updatedTable.alignments[insertedCol],
                cell: cell
            )
            rowView.insertCell(cellView, at: insertedCol)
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
        for (r, rowView) in rowViews.enumerated() where col < rowView.cellViews.count {
            rowView.cellViews[col].apply(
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

    private func setupToolbar() {
        toolbarView.wantsLayer = true
        toolbarView.layer?.cornerRadius = 5
        toolbarView.layer?.borderWidth = 0.75
        addSubview(toolbarView)

        configureIconButton(
            addRowButton,
            symbol: "plus.rectangle.on.rectangle",
            fallbackTitle: "+R",
            toolTip: "Add Row",
            action: #selector(addRowAction(_:))
        )
        configureIconButton(
            deleteRowButton,
            symbol: "minus.rectangle",
            fallbackTitle: "-R",
            toolTip: "Delete Row",
            action: #selector(deleteRowAction(_:))
        )
        configureIconButton(
            addColumnButton,
            symbol: "rectangle.split.2x1",
            fallbackTitle: "+C",
            toolTip: "Add Column",
            action: #selector(addColumnAction(_:))
        )
        configureIconButton(
            deleteColumnButton,
            symbol: "rectangle.badge.minus",
            fallbackTitle: "-C",
            toolTip: "Delete Column",
            action: #selector(deleteColumnAction(_:))
        )

        toolbarDividerLeft.wantsLayer = true
        toolbarView.addSubview(toolbarDividerLeft)

        configureAlignmentButton(
            alignLeftButton,
            symbol: "text.alignleft",
            fallbackTitle: "L",
            toolTip: "Align Left",
            action: #selector(alignLeftAction(_:))
        )
        configureAlignmentButton(
            alignCenterButton,
            symbol: "text.aligncenter",
            fallbackTitle: "C",
            toolTip: "Align Center",
            action: #selector(alignCenterAction(_:))
        )
        configureAlignmentButton(
            alignRightButton,
            symbol: "text.alignright",
            fallbackTitle: "R",
            toolTip: "Align Right",
            action: #selector(alignRightAction(_:))
        )

        alignmentControl.segmentCount = 3
        alignmentControl.trackingMode = .selectOne
        alignmentControl.controlSize = .small
        alignmentControl.target = self
        alignmentControl.action = #selector(alignmentChangedAction(_:))
        alignmentControl.isHidden = true
        toolbarView.addSubview(alignmentControl)

        toolbarDividerRight.wantsLayer = true
        toolbarView.addSubview(toolbarDividerRight)

        configureIconButton(
            deleteTableButton,
            symbol: "trash",
            fallbackTitle: "×",
            toolTip: "Delete Table",
            action: #selector(deleteTableAction(_:))
        )

        applyAppearanceColors()
    }

    private func configureAlignmentButton(
        _ button: NSButton,
        symbol: String,
        fallbackTitle: String,
        toolTip: String,
        action: Selector
    ) {
        configureIconButton(
            button,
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

    private func layoutToolbarButtons() {
        let h = toolbarView.bounds.height
        let btnY: CGFloat = 1
        let btnH = h - 2
        let btnW: CGFloat = 24
        let tightGap: CGFloat = 2
        let dividerGap: CGFloat = 5
        let dividerH: CGFloat = 12
        let dividerY = floor((h - dividerH) / 2.0)

        var x: CGFloat = 6
        for button in [addRowButton, deleteRowButton, addColumnButton, deleteColumnButton] {
            button.frame = NSRect(x: x, y: btnY, width: btnW, height: btnH)
            x += btnW + tightGap
        }
        x -= tightGap

        x += dividerGap
        toolbarDividerLeft.frame = NSRect(x: x, y: dividerY, width: 1, height: dividerH)
        x += 1 + dividerGap

        let alignStartX = x
        for button in [alignLeftButton, alignCenterButton, alignRightButton] {
            button.frame = NSRect(x: x, y: btnY, width: btnW, height: btnH)
            x += btnW + tightGap
        }
        x -= tightGap
        alignmentControl.frame = NSRect(x: alignStartX, y: btnY, width: x - alignStartX, height: btnH)

        x += dividerGap
        toolbarDividerRight.frame = NSRect(x: x, y: dividerY, width: 1, height: dividerH)
        x += 1 + dividerGap

        deleteTableButton.frame = NSRect(x: x, y: btnY, width: btnW, height: btnH)
    }

    private func applyAppearanceColors() {
        gridContainer.layer?.borderWidth = isCrossBlockSelected ? 2.0 : 1.0
        gridContainer.layer?.borderColor = isCrossBlockSelected
            ? themePalette.accent.cgColor
            : themePalette.tableBorder.cgColor
        gridContainer.layer?.backgroundColor = themePalette.canvasBackground.cgColor
        crossBlockSelectionOverlay.isHidden = !isCrossBlockSelected
        crossBlockSelectionOverlay.backgroundColor = themePalette.selectionFill.withAlphaComponent(0.32).cgColor
        toolbarView.layer?.backgroundColor = themePalette.canvasBackground.withAlphaComponent(0.96).cgColor
        toolbarView.layer?.borderColor = themePalette.tableBorder.cgColor
        toolbarDividerLeft.layer?.backgroundColor = themePalette.tableBorder.cgColor
        toolbarDividerRight.layer?.backgroundColor = themePalette.tableBorder.cgColor
        for button in [addRowButton, deleteRowButton, addColumnButton, deleteColumnButton] {
            button.contentTintColor = themePalette.secondaryText
        }
        deleteTableButton.contentTintColor = NSColor.systemRed.withAlphaComponent(0.72)
        updateAlignmentButtonAppearance()
        for rowView in rowViews {
            rowView.themePalette = themePalette
            rowView.needsDisplay = true
        }
    }

    private func updateAlignmentButtonAppearance() {
        let activeAlignment: TableColumnAlignment
        if activeCell.column >= 0 && activeCell.column < tableData.alignments.count {
            activeAlignment = tableData.alignments[activeCell.column]
        } else {
            activeAlignment = .left
        }
        let buttons: [(NSButton, TableColumnAlignment)] = [
            (alignLeftButton, .left),
            (alignCenterButton, .center),
            (alignRightButton, .right)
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
        deleteRowButton.isEnabled = activeCell.row > 0 && !tableData.rows.isEmpty
        deleteColumnButton.isEnabled = tableData.columnCount > 1
        let alignment = tableData.alignments[activeCell.column]
        switch alignment {
        case .left:
            alignmentControl.selectedSegment = 0
        case .center:
            alignmentControl.selectedSegment = 1
        case .right:
            alignmentControl.selectedSegment = 2
        }
        updateAlignmentButtonAppearance()
    }

    private func updateToolbarState(animated: Bool) {
        let visible = isToolbarVisible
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
                        self.toolbarView.isHidden = true
                    }
                }
            })
        } else {
            toolbarView.alphaValue = visible ? 1.0 : 0.0
            toolbarView.isHidden = !visible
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
