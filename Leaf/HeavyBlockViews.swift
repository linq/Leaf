import AppKit
import LeafCore

enum CanvasNavigationDirection {
    case up
    case down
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

    var isCommandSlash: Bool {
        primaryCommandModifiers == .command
            && (keyCode == 44 || charactersIgnoringModifiers == "/")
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
}

@MainActor
protocol HeavyBlockViewProtocol: NSView {
    var blockID: BlockID { get }
    var focusableResponderView: NSView { get }
    func computeRequiredHeight(forWidth width: CGFloat) -> CGFloat
    func focusFromAbove()
    func focusFromBelow()
    func update(with block: Block)
}

// MARK: - Thematic Break Heavy Block View (`---`)

final class ThematicBreakView: NSView, HeavyBlockViewProtocol {
    let blockID: BlockID
    private var isFocused = false

    var onDeleteBlock: ((BlockID) -> Void)?
    var onExitBelow: ((BlockID) -> Void)?
    var onNavigateOut: ((BlockID, CanvasNavigationDirection) -> Bool)?
    var onFocusGained: ((BlockID) -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    var focusableResponderView: NSView { self }

    init(block: Block) {
        self.blockID = block.id
        super.init(frame: NSRect(x: 0, y: 0, width: 680, height: 28))
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func computeRequiredHeight(forWidth width: CGFloat) -> CGFloat {
        28
    }

    func update(with block: Block) {
        // Thematic breaks have no editable text content.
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
        window?.makeFirstResponder(self)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        if isFocused {
            let highlightRect = bounds.insetBy(dx: 0, dy: 4)
            let highlightPath = CGPath(roundedRect: highlightRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
            context.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.10).cgColor)
            context.addPath(highlightPath)
            context.fillPath()
        }

        let lineHeight: CGFloat = isFocused ? 2.0 : 1.0
        let lineY = floor((bounds.height - lineHeight) / 2.0)
        let lineRect = CGRect(x: 0, y: lineY, width: bounds.width, height: lineHeight)
        let lineColor = isFocused
            ? NSColor.controlAccentColor.withAlphaComponent(0.75)
            : NSColor.separatorColor
        context.setFillColor(lineColor.cgColor)
        let linePath = CGPath(roundedRect: lineRect, cornerWidth: lineHeight / 2.0, cornerHeight: lineHeight / 2.0, transform: nil)
        context.addPath(linePath)
        context.fillPath()
    }

    override func keyDown(with event: NSEvent) {
        if event.isCommandReturn {
            onExitBelow?(blockID)
            return
        }
        interpretKeyEvents([event])
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.isCommandReturn, window?.firstResponder === self {
            onExitBelow?(blockID)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func moveUp(_ sender: Any?) {
        _ = onNavigateOut?(blockID, .up)
    }

    override func moveDown(_ sender: Any?) {
        _ = onNavigateOut?(blockID, .down)
    }

    override func insertNewline(_ sender: Any?) {
        onExitBelow?(blockID)
    }

    override func deleteBackward(_ sender: Any?) {
        onDeleteBlock?(blockID)
    }

    override func deleteForward(_ sender: Any?) {
        onDeleteBlock?(blockID)
    }
}

// MARK: - Fenced Code Block Text View & Container

final class CodeEditorTextView: NSTextView {
    var onCommandEnter: (() -> Void)?
    var onDeleteEmptyBlock: (() -> Void)?
    var onNavigateOut: ((CanvasNavigationDirection) -> Bool)?
    var onFocusGained: (() -> Void)?
    var onComposingChanged: ((Bool) -> Void)?
    var onCompositionCommitted: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            onFocusGained?()
        }
        return ok
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        onComposingChanged?(hasMarkedText())
    }

    override func unmarkText() {
        let wasMarked = hasMarkedText()
        super.unmarkText()
        onComposingChanged?(false)
        if wasMarked {
            onCompositionCommitted?()
        }
    }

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
        insertText("    ", replacementRange: selectedRange())
    }

    override func deleteBackward(_ sender: Any?) {
        if !hasMarkedText() && string.isEmpty && selectedRange().location == 0 && selectedRange().length == 0 {
            onDeleteEmptyBlock?()
            return
        }
        super.deleteBackward(sender)
    }

    override func moveUp(_ sender: Any?) {
        let sel = selectedRange()
        if !hasMarkedText() && sel.length == 0 && isCaretOnFirstVisualLine(at: sel.location) {
            if onNavigateOut?(.up) == true {
                return
            }
        }
        super.moveUp(sender)
    }

    override func moveDown(_ sender: Any?) {
        let sel = selectedRange()
        if !hasMarkedText() && sel.length == 0 && isCaretOnLastVisualLine(at: sel.location) {
            if onNavigateOut?(.down) == true {
                return
            }
        }
        super.moveDown(sender)
    }

    func isCaretOnFirstVisualLine(at utf16Offset: Int) -> Bool {
        isLayoutManagerCaretOnFirstVisualLine(at: utf16Offset)
    }

    func isCaretOnLastVisualLine(at utf16Offset: Int) -> Bool {
        isLayoutManagerCaretOnLastVisualLine(at: utf16Offset)
    }
}

final class CodeBlockView: NSView, HeavyBlockViewProtocol, NSTextViewDelegate {
    let blockID: BlockID
    private(set) var language: String
    private(set) var showLineNumbers: Bool = true
    private var isApplyingHighlight = false

    private let headerBar = NSView()
    let languagePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let lineNumbersButton = NSButton(title: "#", target: nil, action: nil)
    private let gutterField = NSTextField(labelWithString: "1")
    let codeTextView: CodeEditorTextView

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

    private let headerHeight: CGFloat = 30
    private let codeFont = NSFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
    private let codeLineHeight: CGFloat = 20.0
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

        super.init(frame: NSRect(x: 0, y: 0, width: 680, height: 84))
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        applyAppearanceColors()

        setupHeader()
        setupEditor(initialCode: block.plainText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.applyAppearanceColors()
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
        lineNumbersButton.state = visible ? .on : .off
        updateGutter()
        needsLayout = true
        onHeightChanged?(true)
    }

    func computeRequiredHeight(forWidth width: CGFloat) -> CGFloat {
        let gutterWidth: CGFloat = showLineNumbers ? 40 : 12
        let textWidth = max(120, width - gutterWidth - 16)
        codeTextView.textContainer?.containerSize = NSSize(width: textWidth, height: CGFloat.greatestFiniteMagnitude)
        if let lm = codeTextView.layoutManager, let tc = codeTextView.textContainer {
            lm.ensureLayout(for: tc)
            let usedHeight = lm.usedRect(for: tc).height
            return max(headerHeight + codeLineHeight + 24, headerHeight + ceil(max(usedHeight, codeLineHeight)) + 20)
        }
        return 84
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        headerBar.frame = NSRect(x: 0, y: 0, width: w, height: headerHeight)

        // Top-right lightweight language selector + line numbers toggle
        let popupWidth: CGFloat = 114
        languagePopup.frame = NSRect(x: max(8, w - popupWidth - 8), y: 4, width: popupWidth, height: 22)

        lineNumbersButton.sizeToFit()
        let lnWidth = max(24, lineNumbersButton.frame.width + 8)
        lineNumbersButton.frame = NSRect(x: max(8, languagePopup.frame.minX - lnWidth - 6), y: 4, width: lnWidth, height: 22)

        let gutterWidth: CGFloat = showLineNumbers ? 40 : 12
        let editorHeight = max(36, bounds.height - headerHeight)
        gutterField.isHidden = !showLineNumbers
        if showLineNumbers {
            gutterField.frame = NSRect(x: 4, y: headerHeight + 10, width: gutterWidth - 12, height: max(20, editorHeight - 16))
        }
        codeTextView.frame = NSRect(x: gutterWidth, y: headerHeight, width: max(120, w - gutterWidth - 4), height: editorHeight)
        codeTextView.textContainer?.containerSize = NSSize(width: max(120, codeTextView.frame.width - 12), height: CGFloat.greatestFiniteMagnitude)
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

    // MARK: - NSTextViewDelegate

    func textDidChange(_ notification: Notification) {
        guard !isApplyingHighlight else { return }
        let code = codeTextView.string
        if codeTextView.hasMarkedText() {
            updateGutter()
            onHeightChanged?(true)
            return
        }
        commitCodeIfChanged(code)
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !isApplyingHighlight && !codeTextView.hasMarkedText() else { return }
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
        layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
        layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.68).cgColor
        headerBar.layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.14).cgColor
    }

    private func setupHeader() {
        headerBar.wantsLayer = true
        headerBar.layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.14).cgColor
        addSubview(headerBar)

        languagePopup.isBordered = false
        languagePopup.controlSize = .small
        languagePopup.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium)
        languagePopup.menu?.removeAllItems()
        for lang in SyntaxLanguage.allCases {
            let item = NSMenuItem(title: lang.displayName, action: nil, keyEquivalent: "")
            item.representedObject = lang.canonicalIdentifier
            languagePopup.menu?.addItem(item)
        }
        syncLanguagePopupSelection()
        languagePopup.target = self
        languagePopup.action = #selector(languagePopupChanged)
        headerBar.addSubview(languagePopup)

        lineNumbersButton.setButtonType(.pushOnPushOff)
        lineNumbersButton.bezelStyle = .recessed
        lineNumbersButton.controlSize = .small
        lineNumbersButton.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        lineNumbersButton.toolTip = "Toggle Line Numbers"
        lineNumbersButton.state = showLineNumbers ? .on : .off
        lineNumbersButton.target = self
        lineNumbersButton.action = #selector(lineNumbersToggled)
        headerBar.addSubview(lineNumbersButton)
    }

    private func syncLanguagePopupSelection() {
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
        addSubview(gutterField)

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
        codeTextView.textContainerInset = NSSize(width: 6, height: 10)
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
            self.onFocusGained?(self.blockID)
        }
        codeTextView.onComposingChanged = { [weak self] composing in
            self?.onComposingChanged?(composing)
        }
        codeTextView.onCompositionCommitted = { [weak self] in
            guard let self, !self.isApplyingHighlight else { return }
            self.commitCodeIfChanged(self.codeTextView.string)
        }
        addSubview(codeTextView)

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
        updateGutter()
    }

    private func baseCodeAttributes() -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = codeLineHeight
        style.maximumLineHeight = codeLineHeight
        return [
            .font: codeFont,
            .foregroundColor: NSColor.labelColor,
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
            output.addAttribute(.foregroundColor, value: SyntaxTokenColors.color(for: span.kind), range: range)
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
        gutterField.attributedStringValue = NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .regular),
                .foregroundColor: NSColor.tertiaryLabelColor,
                .paragraphStyle: style
            ]
        )
        gutterField.isHidden = !showLineNumbers
    }

    static func color(for kind: SyntaxTokenKind) -> NSColor {
        SyntaxTokenColors.color(for: kind)
    }

    @objc private func languagePopupChanged() {
        let identifier = (languagePopup.selectedItem?.representedObject as? String) ?? ""
        selectLanguage(identifier)
    }

    @objc private func lineNumbersToggled() {
        setShowLineNumbers(lineNumbersButton.state == .on)
    }
}

enum SyntaxTokenColors {
    static func color(for kind: SyntaxTokenKind) -> NSColor {
        switch kind {
        case .keyword:
            return .systemPink
        case .type:
            return .systemTeal
        case .string:
            return .systemRed
        case .number:
            return .systemBlue
        case .comment:
            return .tertiaryLabelColor
        case .attribute:
            return .systemOrange
        case .property:
            return .systemIndigo
        }
    }
}
