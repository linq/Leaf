import AppKit
import LeafCore

enum CanvasNavigationDirection {
    case up
    case down
}

enum CaretRevealTrigger {
    case keyboard
    case pointer
    case programmatic
}

/// Tracks nested keyboard and pointer input scopes on `NSTextView` subclasses so caret-reveal
/// callbacks reliably distinguish keyboard navigation from pointer clicks/drags.
struct CaretInputTriggerTracker {
    private var keyboardDepth = 0
    private var pointerDepth = 0

    mutating func beginKeyboard() { keyboardDepth += 1 }
    mutating func endKeyboard() { keyboardDepth = max(0, keyboardDepth - 1) }
    mutating func beginPointer() { pointerDepth += 1 }
    mutating func endPointer() { pointerDepth = max(0, pointerDepth - 1) }

    func resolvedTrigger(isCollapsed: Bool) -> CaretRevealTrigger {
        if pointerDepth > 0 {
            return .pointer
        }
        if keyboardDepth > 0 && isCollapsed {
            return .keyboard
        }
        return .programmatic
    }
}

extension NSEvent {
    private var primaryCommandModifiers: NSEvent.ModifierFlags {
        modifierFlags.intersection([.command, .option, .control, .shift])
    }

    var isCommandReturn: Bool {
        primaryCommandModifiers == .command && (keyCode == 36 || keyCode == 76)
    }

    var isCommandOptionT: Bool {
        primaryCommandModifiers == [.command, .option]
            && (keyCode == 17 || charactersIgnoringModifiers?.lowercased() == "t")
    }

    var isCommandControlT: Bool {
        primaryCommandModifiers == [.command, .control]
            && (keyCode == 17 || charactersIgnoringModifiers?.lowercased() == "t")
    }

    var isCommandShiftF: Bool {
        primaryCommandModifiers == [.command, .shift]
            && (keyCode == 3 || charactersIgnoringModifiers?.lowercased() == "f")
    }

    var isCommandSlash: Bool {
        primaryCommandModifiers == .command
            && (keyCode == 44 || charactersIgnoringModifiers == "/")
    }

    var isCommandZ: Bool {
        primaryCommandModifiers == .command
            && (keyCode == 6 || charactersIgnoringModifiers?.lowercased() == "z")
    }

    var isCommandShiftZ: Bool {
        primaryCommandModifiers == [.command, .shift]
            && (keyCode == 6 || charactersIgnoringModifiers?.lowercased() == "z")
    }

    var isCommandA: Bool {
        primaryCommandModifiers == .command
            && (keyCode == 0 || charactersIgnoringModifiers?.lowercased() == "a")
    }

    var isCommandShiftV: Bool {
        primaryCommandModifiers == [.command, .shift]
            && (keyCode == 9 || charactersIgnoringModifiers?.lowercased() == "v")
    }

    var isCommandF: Bool {
        primaryCommandModifiers == .command
            && (keyCode == 3 || charactersIgnoringModifiers?.lowercased() == "f")
    }

    var isCommandOptionF: Bool {
        primaryCommandModifiers == [.command, .option]
            && (keyCode == 3 || charactersIgnoringModifiers?.lowercased() == "f")
    }

    var isCommandG: Bool {
        primaryCommandModifiers == .command
            && (keyCode == 5 || charactersIgnoringModifiers?.lowercased() == "g")
    }

    var isCommandShiftG: Bool {
        primaryCommandModifiers == [.command, .shift]
            && (keyCode == 5 || charactersIgnoringModifiers?.lowercased() == "g")
    }

    var isEscape: Bool {
        primaryCommandModifiers.isEmpty && keyCode == 53
    }
}

extension NSTextView {
    func isLayoutManagerCaretOnFirstVisualLine(at utf16Offset: Int) -> Bool {
        let ns = string as NSString
        if ns.length == 0 { return true }
        let clamped = max(0, min(utf16Offset, ns.length))
        // Caret at end after a trailing newline sits on the extra empty line below line 1.
        if clamped == ns.length && ns.character(at: ns.length - 1) == 0x0A {
            return false
        }
        guard let lm = layoutManager, let tc = textContainer else {
            return !ns.substring(to: clamped).contains("\n")
        }
        lm.ensureLayout(for: tc)
        guard lm.numberOfGlyphs > 0 else { return true }
        let charIndex = min(clamped, ns.length - 1)
        let glyphIndex = lm.glyphIndexForCharacter(at: charIndex)
        var lineRange = NSRange(location: 0, length: 0)
        _ = lm.lineFragmentRect(forGlyphAt: min(glyphIndex, lm.numberOfGlyphs - 1), effectiveRange: &lineRange)
        return lineRange.location == 0
    }

    func isLayoutManagerCaretOnLastVisualLine(at utf16Offset: Int) -> Bool {
        let ns = string as NSString
        if ns.length == 0 { return true }
        let clamped = max(0, min(utf16Offset, ns.length))
        if clamped >= ns.length { return true }
        // If text ends with '\n', there is an extra trailing empty line below all characters.
        if ns.character(at: ns.length - 1) == 0x0A {
            return false
        }
        guard let lm = layoutManager, let tc = textContainer else {
            return !ns.substring(from: clamped).contains("\n")
        }
        lm.ensureLayout(for: tc)
        guard lm.numberOfGlyphs > 0 else { return true }
        let glyphIndex = lm.glyphIndexForCharacter(at: clamped)
        var lineRange = NSRange(location: 0, length: 0)
        _ = lm.lineFragmentRect(forGlyphAt: min(glyphIndex, lm.numberOfGlyphs - 1), effectiveRange: &lineRange)
        return NSMaxRange(lineRange) >= lm.numberOfGlyphs
    }

    func resolvedVerticalSelectionAnchor(
        for range: NSRange,
        existingAnchor: Int?,
        extendingUp: Bool
    ) -> Int {
        if range.length == 0 {
            return range.location
        }
        if let existingAnchor,
           existingAnchor == range.location || existingAnchor == NSMaxRange(range) {
            return existingAnchor
        }
        return extendingUp ? NSMaxRange(range) : range.location
    }
}

/// Shared coordinator protocol implemented by EditorCanvasHost to avoid repeating
/// selection/drag closure clumps across FlowTextView and Heavy Block views.
@MainActor
protocol CanvasSelectionCoordinating: AnyObject {
    var hasCanvasCrossSegmentSelection: Bool { get }
    func extendSelectionVertically(_ direction: SelectionVerticalDirection)
    func collapseCrossBlockSelection(toStart: Bool)
    func replaceCrossBlockSelection(with text: String)
    func deleteCrossBlockSelection()
    func insertParagraphBreakOverCrossBlockSelection()
    func selectAllDocument()
    @discardableResult
    func copySelectionToClipboard() -> Bool
    @discardableResult
    func cutSelectionToClipboard() -> Bool
    @discardableResult
    func pasteFromClipboard(asPlainText: Bool) -> Bool
    func validateClipboardMenuAction(_ action: Selector?) -> Bool?
    @discardableResult
    func handleMouseDownForDragSelection(_ event: NSEvent) -> Bool
    func handleMouseDraggedForDragSelection(_ event: NSEvent)
    @discardableResult
    func handleMouseUpForDragSelection(_ event: NSEvent) -> Bool
    func ensureVisible(rect: NSRect, in view: NSView, trigger: CaretRevealTrigger)
}

extension CanvasSelectionCoordinating {
    func ensureVisible(rect: NSRect, in view: NSView) {
        ensureVisible(rect: rect, in: view, trigger: .programmatic)
    }
}

@MainActor
protocol HeavyBlockViewProtocol: NSView {
    var blockID: BlockID { get }
    var focusableResponderView: NSView { get }
    func computeRequiredHeight(forWidth width: CGFloat) -> CGFloat
    func focusFromAbove()
    func focusFromBelow()
    func update(with block: Block)
    func setCrossBlockSelection(_ highlight: BlockSelectionHighlight)
    func applyAppearance(palette: LeafThemePalette, preferences: EditorPreferences)
}

// MARK: - Thematic Break Heavy Block View (`---`)

final class ThematicBreakView: NSView, HeavyBlockViewProtocol {
    let blockID: BlockID
    private var isFocused = false
    private(set) var isCrossBlockSelected = false
    private var themePalette: LeafThemePalette = LeafTheme.palette(for: .system)

    var onDeleteBlock: ((BlockID) -> Void)?
    var onExitBelow: ((BlockID) -> Void)?
    var onNavigateOut: ((BlockID, CanvasNavigationDirection) -> Bool)?
    var onFocusGained: ((BlockID) -> Void)?
    weak var selectionCoordinator: (any CanvasSelectionCoordinating)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    var focusableResponderView: NSView { self }

    init(block: Block) {
        self.blockID = block.id
        super.init(frame: NSRect(x: 0, y: 0, width: 680, height: 18))
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func computeRequiredHeight(forWidth width: CGFloat) -> CGFloat {
        18
    }

    func update(with block: Block) {
        // Thematic breaks have no editable text content.
    }

    func applyAppearance(palette: LeafThemePalette, preferences: EditorPreferences) {
        themePalette = palette
        needsDisplay = true
    }

    func setCrossBlockSelection(_ highlight: BlockSelectionHighlight) {
        setCrossBlockSelected(highlight == .wholeBlock)
    }

    func setCrossBlockSelected(_ selected: Bool) {
        guard isCrossBlockSelected != selected else { return }
        isCrossBlockSelected = selected
        needsDisplay = true
    }

    func focusFromAbove() {
        window?.makeFirstResponder(self)
        onFocusGained?(blockID)
    }

    func focusFromBelow() {
        window?.makeFirstResponder(self)
        onFocusGained?(blockID)
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            isFocused = true
            needsDisplay = true
            onFocusGained?(blockID)
        }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok {
            isFocused = false
            needsDisplay = true
        }
        return ok
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 1 && selectionCoordinator?.handleMouseDownForDragSelection(event) == true {
            return
        }
        window?.makeFirstResponder(self)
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
            _ = coordinator.handleMouseUpForDragSelection(event)
            return
        }
        super.mouseUp(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        if isCrossBlockSelected {
            let highlightRect = bounds.insetBy(dx: 0, dy: 2)
            let highlightPath = CGPath(roundedRect: highlightRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
            context.setFillColor(themePalette.selectionFill.withAlphaComponent(0.65).cgColor)
            context.addPath(highlightPath)
            context.fillPath()
        } else if isFocused {
            let highlightRect = bounds.insetBy(dx: 0, dy: 2)
            let highlightPath = CGPath(roundedRect: highlightRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
            context.setFillColor(themePalette.accent.withAlphaComponent(0.12).cgColor)
            context.addPath(highlightPath)
            context.fillPath()
        }

        let highlighted = isFocused || isCrossBlockSelected
        let lineHeight: CGFloat = 2.0
        let lineY = floor((bounds.height - lineHeight) / 2.0)
        let lineRect = CGRect(x: 0, y: lineY, width: bounds.width, height: lineHeight)
        let lineColor = highlighted
            ? themePalette.accent.withAlphaComponent(0.85)
            : themePalette.thematicBreak
        context.setFillColor(lineColor.cgColor)
        context.fill(lineRect)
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
}

// MARK: - Fenced Code Block Text View & Container

final class CodeEditorTextView: NSTextView {
    var onCommandEnter: (() -> Void)?
    var onDeleteEmptyBlock: (() -> Void)?
    var onNavigateOut: ((CanvasNavigationDirection) -> Bool)?
    var onFocusGained: (() -> Void)?
    var onFocusLost: (() -> Void)?
    var onComposingChanged: ((Bool) -> Void)?
    var onCompositionCommitted: (() -> Void)?
    var onDirectionalSelectionSync: ((Int, Int) -> Void)?
    weak var selectionCoordinator: (any CanvasSelectionCoordinating)?
    private var markedTextMutationDepth = 0
    var isSettingMarkedText: Bool { markedTextMutationDepth > 0 }
    private var verticalSelectionAnchorOffset: Int?
    private var inputTrigger = CaretInputTriggerTracker()

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            onFocusGained?()
        }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok {
            if !hasMarkedText() {
                onComposingChanged?(false)
            }
            onFocusLost?()
        }
        return ok
    }

    override func selectAll(_ sender: Any?) {
        if let coordinator = selectionCoordinator {
            if !coordinator.hasCanvasCrossSegmentSelection {
                let totalLen = (string as NSString).length
                let current = selectedRange()
                if totalLen > 0 && (current.location != 0 || current.length != totalLen) {
                    setSelectedRange(NSRange(location: 0, length: totalLen))
                    return
                }
            }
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
        super.cut(sender)
    }

    override func paste(_ sender: Any?) {
        if let coordinator = selectionCoordinator {
            _ = coordinator.pasteFromClipboard(asPlainText: false)
            return
        }
        super.paste(sender)
    }

    override func pasteAsPlainText(_ sender: Any?) {
        if let coordinator = selectionCoordinator {
            _ = coordinator.pasteFromClipboard(asPlainText: true)
            return
        }
        super.pasteAsPlainText(sender)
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

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if let result = selectionCoordinator?.validateClipboardMenuAction(item.action) {
            return result
        }
        return super.validateUserInterfaceItem(item)
    }

    override func mouseDown(with event: NSEvent) {
        inputTrigger.beginPointer()
        defer { inputTrigger.endPointer() }
        verticalSelectionAnchorOffset = nil
        if !hasMarkedText() && event.clickCount == 1 && selectionCoordinator?.handleMouseDownForDragSelection(event) == true {
            return
        }
        super.mouseDown(with: event)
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
            _ = coordinator.handleMouseUpForDragSelection(event)
            return
        }
        super.mouseUp(with: event)
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        markedTextMutationDepth += 1
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        markedTextMutationDepth -= 1
        onComposingChanged?(hasMarkedText())
    }

    override func unmarkText() {
        guard !isSettingMarkedText else {
            super.unmarkText()
            return
        }
        let wasMarked = hasMarkedText()
        let marked = markedRange()
        let committedText: String?
        if wasMarked && marked.location != NSNotFound && marked.length > 0 {
            let ns = string as NSString
            committedText = NSMaxRange(marked) <= ns.length ? ns.substring(with: marked) : nil
        } else {
            committedText = nil
        }
        markedTextMutationDepth += 1
        super.unmarkText()
        markedTextMutationDepth -= 1
        onComposingChanged?(false)
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true,
           let committedText, !committedText.isEmpty {
            selectionCoordinator?.replaceCrossBlockSelection(with: committedText)
            return
        }
        if wasMarked {
            onCompositionCommitted?()
        }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard !isSettingMarkedText else {
            super.insertText(string, replacementRange: replacementRange)
            return
        }
        // Note: during AppKit IME commit, `hasMarkedText()` is still `true` when `insertText` fires.
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            let text: String
            if let plain = string as? String {
                text = plain
            } else if let attributed = string as? NSAttributedString {
                text = attributed.string
            } else {
                return
            }
            if hasMarkedText() {
                markedTextMutationDepth += 1
                super.unmarkText()
                markedTextMutationDepth -= 1
            }
            onComposingChanged?(false)
            selectionCoordinator?.replaceCrossBlockSelection(with: text)
            return
        }
        if hasMarkedText() {
            onComposingChanged?(false)
        }
        inputTrigger.beginKeyboard()
        defer { inputTrigger.endKeyboard() }
        super.insertText(string, replacementRange: replacementRange)
        onComposingChanged?(hasMarkedText())
    }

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
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.replaceCrossBlockSelection(with: "    ")
            return
        }
        insertText("    ", replacementRange: selectedRange())
    }

    override func insertNewline(_ sender: Any?) {
        if !hasMarkedText(), selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.insertParagraphBreakOverCrossBlockSelection()
            return
        }
        super.insertNewline(sender)
    }

    override func deleteBackward(_ sender: Any?) {
        if !hasMarkedText(), selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.deleteCrossBlockSelection()
            return
        }
        if !hasMarkedText() && string.isEmpty && selectedRange().location == 0 && selectedRange().length == 0 {
            onDeleteEmptyBlock?()
            return
        }
        super.deleteBackward(sender)
    }

    override func deleteForward(_ sender: Any?) {
        if !hasMarkedText(), selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.deleteCrossBlockSelection()
            return
        }
        super.deleteForward(sender)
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

    override func setSelectedRanges(
        _ ranges: [NSValue],
        affinity: NSSelectionAffinity,
        stillSelecting stillSelectingFlag: Bool
    ) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
        guard !stillSelectingFlag && !isSettingMarkedText && !hasMarkedText() else { return }
        if window?.firstResponder === self {
            let sel = selectedRange()
            let trigger = inputTrigger.resolvedTrigger(isCollapsed: sel.length == 0)
            selectionCoordinator?.ensureVisible(rect: caretRect(at: sel.location), in: self, trigger: trigger)
        }
    }

    func caretRect(at utf16Offset: Int) -> NSRect {
        let origin = textContainerOrigin
        guard let lm = layoutManager, let tc = textContainer else {
            return NSRect(x: origin.x, y: origin.y, width: 2, height: 18)
        }
        lm.ensureLayout(for: tc)
        let nsText = string as NSString
        let totalLen = nsText.length
        let clamped = max(0, min(utf16Offset, totalLen))
        if totalLen == 0 || lm.numberOfGlyphs == 0 {
            let extra = lm.extraLineFragmentRect
            if extra.height > 1 {
                return NSRect(x: origin.x + extra.minX, y: origin.y + extra.minY, width: 2, height: extra.height)
            }
            return NSRect(x: origin.x, y: origin.y, width: 2, height: 18)
        }
        if clamped == totalLen && nsText.character(at: totalLen - 1) == 0x0A {
            let extra = lm.extraLineFragmentRect
            if extra.height > 1 {
                return NSRect(x: origin.x + extra.minX, y: origin.y + extra.minY, width: 2, height: extra.height)
            }
        }
        let charIndex = min(clamped, totalLen - 1)
        let glyphIndex = min(lm.glyphIndexForCharacter(at: charIndex), lm.numberOfGlyphs - 1)
        let lineRect = lm.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
        return NSRect(x: origin.x + lineRect.minX, y: origin.y + lineRect.minY, width: 2, height: max(16, lineRect.height))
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

    override func moveUpAndModifySelection(_ sender: Any?) {
        guard !hasMarkedText() else {
            super.moveUpAndModifySelection(sender)
            return
        }
        if selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            selectionCoordinator?.extendSelectionVertically(.up)
            return
        }
        let before = selectedRange()
        let anchor = resolvedVerticalSelectionAnchor(for: before, existingAnchor: verticalSelectionAnchorOffset, extendingUp: true)
        let focus = (anchor == before.location) ? NSMaxRange(before) : before.location
        if isCaretOnFirstVisualLine(at: focus) {
            onDirectionalSelectionSync?(anchor, focus)
            selectionCoordinator?.extendSelectionVertically(.up)
            return
        }
        verticalSelectionAnchorOffset = anchor
        super.moveUpAndModifySelection(sender)
        let after = selectedRange()
        let nextFocus = (anchor <= after.location) ? NSMaxRange(after) : after.location
        onDirectionalSelectionSync?(anchor, nextFocus)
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
        let before = selectedRange()
        let anchor = resolvedVerticalSelectionAnchor(for: before, existingAnchor: verticalSelectionAnchorOffset, extendingUp: false)
        let focus = (anchor == before.location) ? NSMaxRange(before) : before.location
        if isCaretOnLastVisualLine(at: focus) {
            onDirectionalSelectionSync?(anchor, focus)
            selectionCoordinator?.extendSelectionVertically(.down)
            return
        }
        verticalSelectionAnchorOffset = anchor
        super.moveDownAndModifySelection(sender)
        let after = selectedRange()
        let nextFocus = (anchor >= NSMaxRange(after)) ? after.location : NSMaxRange(after)
        onDirectionalSelectionSync?(anchor, nextFocus)
    }

    func isCaretOnFirstVisualLine(at utf16Offset: Int) -> Bool {
        isLayoutManagerCaretOnFirstVisualLine(at: utf16Offset)
    }

    func isCaretOnLastVisualLine(at utf16Offset: Int) -> Bool {
        isLayoutManagerCaretOnLastVisualLine(at: utf16Offset)
    }
}

private final class FlippedCodeBoxView: NSView {
    override var isFlipped: Bool { true }
}

final class CodeBlockView: NSView, HeavyBlockViewProtocol, NSTextViewDelegate {
    static let headerStripHeight: CGFloat = 24
    let headerStripHeight: CGFloat = CodeBlockView.headerStripHeight

    let blockID: BlockID
    private(set) var language: String
    private(set) var showLineNumbers: Bool = false
    private(set) var crossBlockSelectionHighlight: BlockSelectionHighlight = .none
    private(set) var findMatchRanges: [Range<Int>] = []
    private(set) var activeFindMatchRange: Range<Int>?
    private var isApplyingHighlight = false
    private var isPointerInBox = false
    private var isPointerInHeader = false
    private var isHovered: Bool { isPointerInBox || isPointerInHeader }
    private var isEditorFocused = false
    private var boxTrackingArea: NSTrackingArea?
    private var headerTrackingArea: NSTrackingArea?

    private var header: CodeBlockHeaderControls?
    /// Accessing a header control creates the header; internal code checks `header` instead so that code
    /// blocks nobody hovers or focuses never allocate controls.
    var languagePopup: NSPopUpButton { ensureHeader().languagePopup }
    var lineNumbersButton: NSButton { ensureHeader().lineNumbersButton }
    let codeBoxView: NSView = FlippedCodeBoxView()
    private let gutterField = NSTextField(labelWithString: "1")
    let codeTextView: CodeEditorTextView

    var isControlsVisible: Bool {
        guard let header else { return false }
        return !header.bar.isHidden && header.bar.alphaValue > 0.01
    }

    var onCodeChanged: ((BlockID, String) -> Void)?
    var onLanguageChanged: ((BlockID, String) -> Void)?
    var onDeleteBlock: ((BlockID) -> Void)?
    var onExitBelow: ((BlockID) -> Void)?
    var onNavigateOut: ((BlockID, CanvasNavigationDirection) -> Bool)?
    var onFocusGained: ((BlockID) -> Void)?
    var onSelectionChanged: ((BlockID, NSRange) -> Void)?
    var onComposingChanged: ((Bool) -> Void)?
    var onHeightChanged: ((Bool) -> Void)?

    override var isFlipped: Bool { true }
    var focusableResponderView: NSView { codeTextView }

    private let verticalPadding: CGFloat = 10
    private var themePalette: LeafThemePalette = LeafTheme.palette(for: .system)
    private var editorPreferences: EditorPreferences = .default
    private var codeFont: NSFont {
        NSFont.monospacedSystemFont(ofSize: CGFloat(editorPreferences.codeBlockFontSize), weight: .regular)
    }
    private var codeLineHeight: CGFloat {
        CGFloat(editorPreferences.codeBlockLineHeight)
    }
    private var lastCommittedCode: String = ""

    init(block: Block) {
        self.blockID = block.id
        if case .codeBlock(let lang) = block.kind {
            self.language = lang
        } else {
            self.language = ""
        }

        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = true
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)
        storage.addLayoutManager(layoutManager)
        self.codeTextView = CodeEditorTextView(frame: .zero, textContainer: textContainer)

        super.init(frame: NSRect(x: 0, y: 0, width: 680, height: 60 + Self.headerStripHeight))
        wantsLayer = true

        codeBoxView.wantsLayer = true
        codeBoxView.layer?.cornerRadius = 3
        codeBoxView.layer?.borderWidth = 1
        addSubview(codeBoxView)

        applyAppearanceColors()

        setupEditor(initialCode: block.plainText)
        updateControlsVisibility()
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
            self.codeTextView.insertionPointColor = palette.caretColor
            self.codeTextView.selectedTextAttributes = [.backgroundColor: palette.selectionFill]
            if !self.codeTextView.hasMarkedText() {
                self.applyHighlightedText(self.codeTextView.string, preservingSelection: true)
            } else {
                self.updateGutter()
            }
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
    }

    func update(with block: Block) {
        var needsHighlight = false
        if case .codeBlock(let newLanguage) = block.kind, newLanguage != language {
            language = newLanguage
            syncLanguagePopupSelection()
            needsHighlight = true
        }
        if codeTextView.string != block.plainText && !codeTextView.hasMarkedText() {
            lastCommittedCode = block.plainText
            applyHighlightedText(block.plainText, preservingSelection: false)
            needsHighlight = false
        }
        if needsHighlight && !codeTextView.hasMarkedText() {
            applyHighlightedText(codeTextView.string, preservingSelection: true)
        }
    }

    func selectLanguage(_ identifier: String) {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        language = trimmed
        syncLanguagePopupSelection()
        if !codeTextView.hasMarkedText() {
            applyHighlightedText(codeTextView.string, preservingSelection: true)
        }
        onLanguageChanged?(blockID, trimmed)
    }

    func setShowLineNumbers(_ visible: Bool) {
        guard showLineNumbers != visible else { return }
        showLineNumbers = visible
        header?.lineNumbersButton.state = visible ? .on : .off
        header?.lineNumbersButton.contentTintColor = showLineNumbers ? themePalette.accent : themePalette.secondaryText
        updateGutter()
        needsLayout = true
        onHeightChanged?(true)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let boxTrackingArea {
            removeTrackingArea(boxTrackingArea)
        }
        let boxRect = NSRect(
            x: 0,
            y: headerStripHeight,
            width: bounds.width,
            height: max(0, bounds.height - headerStripHeight)
        )
        let boxArea = NSTrackingArea(
            rect: boxRect,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: ["zone": "box"]
        )
        addTrackingArea(boxArea)
        boxTrackingArea = boxArea
        updateHeaderTrackingArea()
    }

    private func updateHeaderTrackingArea() {
        if let headerTrackingArea {
            removeTrackingArea(headerTrackingArea)
            self.headerTrackingArea = nil
        }
        guard let header, !header.bar.isHidden && header.bar.alphaValue > 0.01 else { return }
        let headerRect = NSRect(
            x: header.bar.frame.minX,
            y: 0,
            width: header.bar.frame.width,
            height: headerStripHeight + 2
        )
        let area = NSTrackingArea(
            rect: headerRect,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: ["zone": "header"]
        )
        addTrackingArea(area)
        headerTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if let zone = event.trackingArea?.userInfo?["zone"] as? String {
            if zone == "header" {
                isPointerInHeader = true
            } else {
                isPointerInBox = true
            }
        } else {
            isPointerInBox = true
        }
        updateControlsVisibility()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if let zone = event.trackingArea?.userInfo?["zone"] as? String {
            if zone == "header" {
                isPointerInHeader = false
            } else {
                isPointerInBox = false
            }
        } else {
            isPointerInBox = false
            isPointerInHeader = false
        }
        updateControlsVisibility()
    }

    private func updateControlsVisibility() {
        let shouldShow = isHovered || isEditorFocused
        if shouldShow {
            NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(teardownHeaderIfIdle), object: nil)
            let controls = ensureHeader()
            layoutHeader()
            setHeaderVisible(true, on: controls)
        } else if let header {
            setHeaderVisible(false, on: header)
            // Release the controls a moment later, outside menu tracking, so an open language menu is never torn down.
            perform(#selector(teardownHeaderIfIdle), with: nil, afterDelay: 1.0, inModes: [.default])
        }
    }

    private func setHeaderVisible(_ visible: Bool, on header: CodeBlockHeaderControls) {
        for view in [header.bar, header.languagePopup, header.lineNumbersButton] as [NSView] {
            view.isHidden = !visible
            view.alphaValue = visible ? 1.0 : 0.0
        }
        updateHeaderTrackingArea()
    }

    @objc private func teardownHeaderIfIdle() {
        guard !(isHovered || isEditorFocused), let header else { return }
        for view in [header.bar, header.languagePopup, header.lineNumbersButton] as [NSView] {
            view.removeFromSuperview()
        }
        self.header = nil
        updateHeaderTrackingArea()
    }

    private func ensureHeader() -> CodeBlockHeaderControls {
        if let header {
            return header
        }
        let controls = CodeBlockHeaderControls()
        header = controls
        setupHeader(controls)
        layoutHeader()
        setHeaderVisible(isHovered || isEditorFocused, on: controls)
        return controls
    }

    private func layoutHeader() {
        guard let header else { return }
        let w = bounds.width
        let barHeight: CGFloat = 22
        let popupWidth: CGFloat = 108
        header.languagePopup.frame = NSRect(x: max(4, w - popupWidth - 4), y: 0, width: popupWidth, height: barHeight)

        header.lineNumbersButton.sizeToFit()
        let lnWidth = max(22, ceil(header.lineNumbersButton.frame.width) + 6)
        header.lineNumbersButton.frame = NSRect(
            x: max(4, header.languagePopup.frame.minX - lnWidth - 4),
            y: 0,
            width: lnWidth,
            height: barHeight
        )

        let pillMinX = max(0, header.lineNumbersButton.frame.minX - 4)
        let pillWidth = min(w - pillMinX, header.languagePopup.frame.maxX - pillMinX + 4)
        header.bar.frame = NSRect(x: pillMinX, y: 0, width: pillWidth, height: barHeight)
        updateHeaderTrackingArea()
    }

    func computeRequiredHeight(forWidth width: CGFloat) -> CGFloat {
        let gutterWidth: CGFloat = showLineNumbers ? 40 : 4
        let textWidth = max(120, width - gutterWidth - 20)
        codeTextView.textContainer?.containerSize = NSSize(width: textWidth, height: CGFloat.greatestFiniteMagnitude)
        if let lm = codeTextView.layoutManager, let tc = codeTextView.textContainer {
            lm.ensureLayout(for: tc)
            let usedHeight = lm.usedRect(for: tc).height
            let boxHeight = max(codeLineHeight + verticalPadding * 2, ceil(max(usedHeight, codeLineHeight)) + verticalPadding * 2)
            return headerStripHeight + boxHeight
        }
        return headerStripHeight + 52
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        if localPoint.y < headerStripHeight {
            if let header, !header.bar.isHidden && header.bar.alphaValue > 0.01 && header.bar.frame.contains(localPoint) {
                return super.hitTest(point)
            }
            return nil
        }
        return super.hitTest(point)
    }

    override func layout() {
        super.layout()
        let w = bounds.width

        // Floating lightweight language selector + line numbers toggle above top-right border
        layoutHeader()

        let gutterWidth: CGFloat = showLineNumbers ? 40 : 4
        let boxHeight = max(32, bounds.height - headerStripHeight)
        codeBoxView.frame = NSRect(x: 0, y: headerStripHeight, width: w, height: boxHeight)
        gutterField.isHidden = !showLineNumbers
        if showLineNumbers {
            gutterField.frame = NSRect(x: 4, y: verticalPadding, width: gutterWidth - 12, height: max(20, boxHeight - verticalPadding * 2))
        }
        codeTextView.frame = NSRect(x: gutterWidth, y: 0, width: max(120, w - gutterWidth - 4), height: boxHeight)
        codeTextView.textContainer?.containerSize = NSSize(width: max(120, codeTextView.frame.width - 16), height: CGFloat.greatestFiniteMagnitude)
    }

    func focusFromAbove() {
        window?.makeFirstResponder(codeTextView)
        codeTextView.setSelectedRange(NSRange(location: 0, length: 0))
    }

    func focusFromBelow() {
        window?.makeFirstResponder(codeTextView)
        let len = (codeTextView.string as NSString).length
        codeTextView.setSelectedRange(NSRange(location: len, length: 0))
    }

    func focus(at utf16Offset: Int) {
        window?.makeFirstResponder(codeTextView)
        let len = (codeTextView.string as NSString).length
        let clamped = max(0, min(utf16Offset, len))
        codeTextView.setSelectedRange(NSRange(location: clamped, length: 0))
    }

    func restoreSelection(utf16Range: Range<Int>, makeFirstResponder: Bool) {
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

    func setCrossBlockSelection(_ highlight: BlockSelectionHighlight) {
        guard crossBlockSelectionHighlight != highlight else { return }
        crossBlockSelectionHighlight = highlight
        applyCrossBlockSelectionAppearance()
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
        applyTemporaryOverlayAttributes()
    }

    func boundingRectInSelf(forUTF16Range range: Range<Int>) -> NSRect {
        let totalLen = (codeTextView.string as NSString).length
        guard totalLen > 0,
              let lm = codeTextView.layoutManager,
              let tc = codeTextView.textContainer else {
            return NSRect(x: codeTextView.frame.minX, y: headerStripHeight + verticalPadding, width: max(20, codeTextView.frame.width), height: codeLineHeight)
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

    func nearestUTF16Offset(atViewPoint pointInCodeBlock: NSPoint) -> Int {
        let pointInText = codeTextView.convert(pointInCodeBlock, from: self)
        let totalLen = (codeTextView.string as NSString).length
        guard totalLen > 0 else { return 0 }
        let idx = codeTextView.characterIndexForInsertion(at: pointInText)
        return max(0, min(idx, totalLen))
    }

    private func applyCrossBlockSelectionAppearance() {
        applyAppearanceColors()
        applyTemporaryOverlayAttributes()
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
            if codeTextView.selectedRange().length > 0 {
                isApplyingHighlight = true
                codeTextView.setSelectedRange(NSRange(location: codeTextView.selectedRange().location, length: 0))
                isApplyingHighlight = false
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
            if codeTextView.selectedRange().length > 0 {
                isApplyingHighlight = true
                codeTextView.setSelectedRange(NSRange(location: codeTextView.selectedRange().location, length: 0))
                isApplyingHighlight = false
            }
        }
        codeTextView.needsDisplay = true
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
        commitCodeIfChanged(code)
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !isApplyingHighlight && !codeTextView.isSettingMarkedText && !codeTextView.hasMarkedText() else { return }
        if codeTextView.selectionCoordinator?.hasCanvasCrossSegmentSelection == true {
            return
        }
        onSelectionChanged?(blockID, codeTextView.selectedRange())
    }

    private func commitCodeIfChanged(_ code: String) {
        applyHighlightedText(code, preservingSelection: true)
        if code != lastCommittedCode {
            lastCommittedCode = code
            onCodeChanged?(blockID, code)
        }
        onSelectionChanged?(blockID, codeTextView.selectedRange())
        onHeightChanged?(true)
    }

    // MARK: - Setup & Syntax Highlighting

    private func applyAppearanceColors() {
        let isHighlighted = crossBlockSelectionHighlight != .none
        codeBoxView.layer?.borderWidth = isHighlighted ? 1.5 : 1.0
        codeBoxView.layer?.borderColor = isHighlighted
            ? themePalette.accent.cgColor
            : themePalette.codeBlockBorder.cgColor
        codeBoxView.layer?.backgroundColor = themePalette.codeBlockBackground.cgColor
        if let header {
            header.bar.layer?.backgroundColor = themePalette.codeBlockBackground.withAlphaComponent(0.96).cgColor
            header.bar.layer?.borderColor = themePalette.codeBlockBorder.cgColor
            header.lineNumbersButton.contentTintColor = showLineNumbers ? themePalette.accent : themePalette.secondaryText
        }
    }

    private func setupHeader(_ controls: CodeBlockHeaderControls) {
        let headerBar = controls.bar
        let languagePopup = controls.languagePopup
        let lineNumbersButton = controls.lineNumbersButton
        headerBar.wantsLayer = true
        headerBar.layer?.cornerRadius = 5
        headerBar.layer?.borderWidth = 0.75
        headerBar.layer?.backgroundColor = themePalette.codeBlockBackground.withAlphaComponent(0.96).cgColor
        headerBar.layer?.borderColor = themePalette.codeBlockBorder.cgColor
        addSubview(headerBar)

        languagePopup.isBordered = false
        languagePopup.controlSize = .small
        languagePopup.font = NSFont.monospacedSystemFont(ofSize: 11.0, weight: .regular)
        languagePopup.menu?.removeAllItems()
        for lang in SyntaxLanguage.allCases {
            let item = NSMenuItem(title: lang.displayName, action: nil, keyEquivalent: "")
            item.representedObject = lang.canonicalIdentifier
            languagePopup.menu?.addItem(item)
        }
        syncLanguagePopupSelection()
        languagePopup.target = self
        languagePopup.action = #selector(languagePopupChanged(_:))
        addSubview(languagePopup)

        lineNumbersButton.setButtonType(.pushOnPushOff)
        lineNumbersButton.bezelStyle = .recessed
        lineNumbersButton.controlSize = .small
        lineNumbersButton.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        lineNumbersButton.toolTip = "Toggle Line Numbers"
        lineNumbersButton.state = showLineNumbers ? .on : .off
        lineNumbersButton.target = self
        lineNumbersButton.action = #selector(lineNumbersToggled(_:))
        addSubview(lineNumbersButton)
        lineNumbersButton.contentTintColor = showLineNumbers ? themePalette.accent : themePalette.secondaryText
    }

    private func syncLanguagePopupSelection() {
        guard let languagePopup = header?.languagePopup else { return }
        let resolved = SyntaxLanguage.resolve(language)
        if resolved != .plainText || language.isEmpty {
            if let match = languagePopup.itemArray.first(where: { ($0.representedObject as? String) == resolved.canonicalIdentifier }) {
                languagePopup.select(match)
                return
            }
        }
        // Preserve custom unknown language info strings in the menu.
        if let existing = languagePopup.itemArray.first(where: { ($0.representedObject as? String) == language }) {
            languagePopup.select(existing)
        } else {
            let custom = NSMenuItem(title: language, action: nil, keyEquivalent: "")
            custom.representedObject = language
            languagePopup.menu?.addItem(custom)
            languagePopup.select(custom)
        }
    }

    private func setupEditor(initialCode: String) {
        gutterField.font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
        gutterField.textColor = NSColor.tertiaryLabelColor
        gutterField.alignment = .right
        gutterField.isSelectable = false
        gutterField.maximumNumberOfLines = 0
        codeBoxView.addSubview(gutterField)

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
        codeTextView.textContainerInset = NSSize(width: 8, height: verticalPadding)
        codeTextView.insertionPointColor = .labelColor
        codeTextView.onCommandEnter = { [weak self] in
            guard let self else { return }
            self.onExitBelow?(self.blockID)
        }
        codeTextView.onDeleteEmptyBlock = { [weak self] in
            guard let self else { return }
            self.onDeleteBlock?(self.blockID)
        }
        codeTextView.onNavigateOut = { [weak self] direction in
            guard let self else { return false }
            return self.onNavigateOut?(self.blockID, direction) ?? false
        }
        codeTextView.onFocusGained = { [weak self] in
            guard let self else { return }
            self.isEditorFocused = true
            self.updateControlsVisibility()
            self.onFocusGained?(self.blockID)
        }
        codeTextView.onFocusLost = { [weak self] in
            guard let self else { return }
            self.isEditorFocused = false
            self.updateControlsVisibility()
        }
        codeTextView.onComposingChanged = { [weak self] composing in
            self?.onComposingChanged?(composing)
        }
        codeTextView.onCompositionCommitted = { [weak self] in
            guard let self, !self.isApplyingHighlight else { return }
            self.commitCodeIfChanged(self.codeTextView.string)
        }
        codeBoxView.addSubview(codeTextView)

        lastCommittedCode = initialCode
        applyHighlightedText(initialCode, preservingSelection: false)
    }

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
        let spans = SyntaxHighlighter.highlight(code: code, language: language)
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

    @objc private func languagePopupChanged(_ sender: NSPopUpButton) {
        let identifier = (sender.selectedItem?.representedObject as? String) ?? ""
        selectLanguage(identifier)
    }

    @objc private func lineNumbersToggled(_ sender: NSButton) {
        setShowLineNumbers(sender.state == .on)
    }
}

/// Hover/focus header controls for one code block, created only while shown.
/// On macOS 26 each NSPopUpButton or NSButton costs about 50 KB even when hidden.
@MainActor
final class CodeBlockHeaderControls {
    let bar = NSView()
    let languagePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let lineNumbersButton = NSButton(title: "#", target: nil, action: nil)
}
