import AppKit
import LeafCore

// MARK: - Inline Text Field Helpers

/// Single-line borderless text field used for inline Front Matter property values and key renaming.
final class FrontMatterInlineTextField: NSTextField, NSTextFieldDelegate {
    var onCommit: ((String) -> Void)?
    var onCancel: (() -> Void)?
    var onDeleteBackwardWhenEmpty: (() -> Void)?
    /// When `true`, Enter and focus loss always invoke `onCommit` even if text is unchanged (e.g. key rename).
    var alwaysCommitOnEndEditing: Bool = false

    private var committedValue: String = ""
    private var suppressEndEditingCommit: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        lineBreakMode = .byTruncatingTail
        usesSingleLineMode = true
        cell?.isScrollable = true
        delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func setCommittedText(_ text: String) {
        committedValue = text
        if stringValue != text {
            stringValue = text
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commitCurrentValue()
            window?.makeFirstResponder(nil)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            suppressEndEditingCommit = true
            stringValue = committedValue
            onCancel?()
            window?.makeFirstResponder(nil)
            suppressEndEditingCommit = false
            return true
        }
        if commandSelector == #selector(NSResponder.deleteBackward(_:)),
           textView.string.isEmpty {
            onDeleteBackwardWhenEmpty?()
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard !suppressEndEditingCommit else { return }
        commitCurrentValue()
    }

    func commitCurrentValue() {
        let current = stringValue
        if alwaysCommitOnEndEditing || current != committedValue {
            onCommit?(current)
        }
    }
}

// MARK: - Raw YAML Multiline TextView

final class FrontMatterRawYAMLTextView: NSTextView {
    var onCancelEscape: (() -> Void)?
    var onCommitShortcut: (() -> Void)?
    var onFocusLost: (() -> Void)?

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        configure()
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    private func configure() {
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        drawsBackground = false
        textContainerInset = NSSize(width: 8, height: 8)
        textContainer?.lineFragmentPadding = 0
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
    }

    override func cancelOperation(_ sender: Any?) {
        onCancelEscape?()
    }

    override func keyDown(with event: NSEvent) {
        if event.isEscape && !hasMarkedText() {
            onCancelEscape?()
            return
        }
        if event.isCommandReturn && !hasMarkedText() {
            onCommitShortcut?()
            return
        }
        super.keyDown(with: event)
    }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result {
            onFocusLost?()
        }
        return result
    }
}

// MARK: - Tag Chip & Wrapping List View

final class FrontMatterTagChipView: NSView {
    override var isFlipped: Bool { true }

    let text: String
    let label = NSTextField(labelWithString: "")
    let removeButton = NSButton()
    var onRemove: (() -> Void)?

    private static let horizontalPadding: CGFloat = 7
    private static let buttonWidth: CGFloat = 14
    private static let interSpacing: CGFloat = 3
    static let chipHeight: CGFloat = 20

    init(text: String, palette: LeafThemePalette) {
        self.text = text
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.borderWidth = 1

        label.stringValue = text
        label.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)

        removeButton.isBordered = false
        removeButton.bezelStyle = .inline
        removeButton.title = ""
        removeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Remove item")
        removeButton.imageScaling = .scaleProportionallyDown
        removeButton.target = self
        removeButton.action = #selector(removeClicked)
        addSubview(removeButton)

        applyAppearance(palette: palette)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func applyAppearance(palette: LeafThemePalette) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = palette.inlineCodeFill.cgColor
            self.layer?.borderColor = palette.inlineCodeBorder.cgColor
            self.label.textColor = palette.primaryText
            self.removeButton.contentTintColor = palette.tertiaryText
        }
    }

    func fittingWidth(maxWidth: CGFloat) -> CGFloat {
        let measured = (text as NSString).size(withAttributes: [.font: label.font ?? NSFont.systemFont(ofSize: 11.5)]).width
        let ideal = ceil(measured) + Self.horizontalPadding * 2 + Self.interSpacing + Self.buttonWidth
        return min(max(36, ideal), max(44, maxWidth))
    }

    override func layout() {
        super.layout()
        let labelWidth = max(12, bounds.width - Self.horizontalPadding * 2 - Self.interSpacing - Self.buttonWidth)
        label.frame = NSRect(
            x: Self.horizontalPadding,
            y: floor((bounds.height - 15) / 2),
            width: labelWidth,
            height: 15
        )
        removeButton.frame = NSRect(
            x: bounds.width - Self.horizontalPadding - Self.buttonWidth + 2,
            y: floor((bounds.height - 12) / 2),
            width: 12,
            height: 12
        )
    }

    @objc private func removeClicked() {
        onRemove?()
    }
}

final class FrontMatterTagListView: NSView {
    override var isFlipped: Bool { true }

    private(set) var chips: [FrontMatterTagChipView] = []
    let addField = FrontMatterInlineTextField()

    var onAppendItem: ((String) -> Void)?
    var onRemoveItem: ((Int) -> Void)?

    private var items: [String] = []
    private var palette: LeafThemePalette

    private static let chipSpacing: CGFloat = 5
    private static let lineSpacing: CGFloat = 4
    private static let minInputWidth: CGFloat = 76
    private static let rowHeight: CGFloat = FrontMatterTagChipView.chipHeight

    init(items: [String], palette: LeafThemePalette) {
        self.items = items
        self.palette = palette
        super.init(frame: .zero)

        addField.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        addField.placeholderString = "Add…"
        addField.onCommit = { [weak self] raw in
            guard let self else { return }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            self.addField.setCommittedText("")
            guard !trimmed.isEmpty else { return }
            self.onAppendItem?(trimmed)
        }
        addField.onDeleteBackwardWhenEmpty = { [weak self] in
            guard let self, !self.items.isEmpty else { return }
            self.onRemoveItem?(self.items.count - 1)
        }
        addSubview(addField)

        rebuildChips()
        applyAppearance(palette: palette)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func update(items: [String], palette: LeafThemePalette) {
        self.palette = palette
        if self.items != items {
            self.items = items
            rebuildChips()
        }
        applyAppearance(palette: palette)
        needsLayout = true
    }

    func applyAppearance(palette: LeafThemePalette) {
        self.palette = palette
        for chip in chips {
            chip.applyAppearance(palette: palette)
        }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.addField.textColor = palette.primaryText
        }
    }

    private func rebuildChips() {
        for chip in chips {
            chip.removeFromSuperview()
        }
        chips = items.enumerated().map { index, item in
            let chip = FrontMatterTagChipView(text: item, palette: palette)
            chip.onRemove = { [weak self] in
                self?.onRemoveItem?(index)
            }
            addSubview(chip)
            return chip
        }
    }

    private func computeFlowFrames(forWidth width: CGFloat) -> (chipFrames: [NSRect], addFieldFrame: NSRect, totalHeight: CGFloat) {
        let usableWidth = max(Self.minInputWidth, width)
        var chipFrames: [NSRect] = []
        chipFrames.reserveCapacity(chips.count)
        var x: CGFloat = 0
        var y: CGFloat = 0
        for chip in chips {
            let chipWidth = chip.fittingWidth(maxWidth: usableWidth)
            if x > 0 && x + chipWidth > usableWidth {
                x = 0
                y += Self.rowHeight + Self.lineSpacing
            }
            chipFrames.append(NSRect(x: x, y: y, width: chipWidth, height: Self.rowHeight))
            x += chipWidth + Self.chipSpacing
        }
        if x > 0 && x + Self.minInputWidth > usableWidth {
            x = 0
            y += Self.rowHeight + Self.lineSpacing
        }
        let addFrame = NSRect(
            x: x,
            y: y + 1,
            width: max(Self.minInputWidth, usableWidth - x),
            height: Self.rowHeight - 2
        )
        return (chipFrames, addFrame, y + Self.rowHeight)
    }

    func requiredHeight(forWidth width: CGFloat) -> CGFloat {
        computeFlowFrames(forWidth: width).totalHeight
    }

    override func layout() {
        super.layout()
        let flow = computeFlowFrames(forWidth: bounds.width)
        for (chip, frame) in zip(chips, flow.chipFrames) {
            chip.frame = frame
        }
        addField.frame = flow.addFieldFrame
    }
}

// MARK: - Single Property Row

final class FrontMatterRowView: NSView {
    override var isFlipped: Bool { true }

    static let keyColumnWidth: CGFloat = 148
    static let columnGap: CGFloat = 10
    static let minRowHeight: CGFloat = 28
    static let verticalPadding: CGFloat = 4

    private(set) var property: FrontMatterProperty
    private var palette: LeafThemePalette

    let typeIconView = NSImageView()
    let keyButton = NSButton()
    let keyRenameField = FrontMatterInlineTextField()
    private(set) var isRenamingKey: Bool = false

    private(set) var textValueField: FrontMatterInlineTextField?
    private(set) var checkboxButton: NSButton?
    private(set) var tagListView: FrontMatterTagListView?
    private(set) var rawValueContainer: NSView?
    private(set) var rawValueLabel: NSTextField?

    var onUpdateValue: ((FrontMatterValue) -> Void)?
    var onAppendListItem: ((String) -> Void)?
    var onRemoveListItem: ((Int) -> Void)?
    var onRenameKey: ((String) -> Void)?
    var onChangeType: ((FrontMatterValueKind) -> Void)?
    var onDelete: (() -> Void)?

    init(property: FrontMatterProperty, palette: LeafThemePalette) {
        self.property = property
        self.palette = palette
        super.init(frame: .zero)

        typeIconView.imageScaling = .scaleProportionallyDown
        addSubview(typeIconView)

        keyButton.isBordered = false
        keyButton.alignment = .left
        keyButton.lineBreakMode = .byTruncatingTail
        keyButton.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        keyButton.target = self
        keyButton.action = #selector(showKeyContextMenu)
        addSubview(keyButton)

        keyRenameField.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        keyRenameField.isHidden = true
        keyRenameField.isBordered = true
        keyRenameField.bezelStyle = .roundedBezel
        keyRenameField.drawsBackground = true
        keyRenameField.alwaysCommitOnEndEditing = true
        keyRenameField.onCommit = { [weak self] newKey in
            self?.finishKeyRename(commit: true, proposedKey: newKey)
        }
        keyRenameField.onCancel = { [weak self] in
            self?.finishKeyRename(commit: false, proposedKey: nil)
        }
        addSubview(keyRenameField)

        rebuildValueControl()
        applyAppearance(palette: palette)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func update(property: FrontMatterProperty, palette: LeafThemePalette) {
        let kindChanged = self.property.value.kind != property.value.kind
        self.property = property
        self.palette = palette

        keyButton.title = property.key
        keyRenameField.setCommittedText(property.key)
        typeIconView.image = NSImage(
            systemSymbolName: Self.symbolName(for: property.value.kind),
            accessibilityDescription: property.value.kind.displayName
        )

        if kindChanged {
            rebuildValueControl()
        } else {
            syncExistingValueControl()
        }
        applyAppearance(palette: palette)
        needsLayout = true
    }

    func beginKeyRename() {
        isRenamingKey = true
        keyButton.isHidden = true
        keyRenameField.isHidden = false
        keyRenameField.setCommittedText(property.key)
        window?.makeFirstResponder(keyRenameField)
    }

    func buildKeyMenu() -> NSMenu {
        let menu = NSMenu(title: property.key)
        let renameItem = NSMenuItem(title: "Rename…", action: #selector(menuRenameClicked), keyEquivalent: "")
        renameItem.target = self
        menu.addItem(renameItem)

        if !property.isComplex && !property.isBuiltInListKey {
            let typeMenuItem = NSMenuItem(title: "Type", action: nil, keyEquivalent: "")
            let typeSubmenu = NSMenu(title: "Type")
            for kind in FrontMatterValueKind.editableKinds {
                let item = NSMenuItem(title: kind.displayName, action: #selector(menuChangeTypeClicked(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = kind
                item.state = (property.value.kind == kind) ? .on : .off
                typeSubmenu.addItem(item)
            }
            typeMenuItem.submenu = typeSubmenu
            menu.addItem(typeMenuItem)
        }

        menu.addItem(.separator())
        let deleteItem = NSMenuItem(title: "Delete Property", action: #selector(menuDeleteClicked), keyEquivalent: "")
        deleteItem.target = self
        menu.addItem(deleteItem)
        return menu
    }

    func applyAppearance(palette: LeafThemePalette) {
        self.palette = palette
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.typeIconView.contentTintColor = palette.tertiaryText
            self.keyButton.contentTintColor = palette.secondaryText
            self.keyButton.attributedTitle = NSAttributedString(
                string: self.property.key,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
                    .foregroundColor: palette.secondaryText
                ]
            )
            self.keyRenameField.textColor = palette.primaryText
            self.textValueField?.textColor = palette.primaryText
            self.tagListView?.applyAppearance(palette: palette)
            self.rawValueContainer?.layer?.backgroundColor = palette.codeBlockBackground.cgColor
            self.rawValueContainer?.layer?.borderColor = palette.subtleBorder.cgColor
            self.rawValueLabel?.textColor = palette.tertiaryText
        }
    }

    func requiredHeight(forWidth width: CGFloat) -> CGFloat {
        let valueWidth = max(80, width - Self.keyColumnWidth - Self.columnGap)
        switch property.value {
        case .list:
            let contentHeight = tagListView?.requiredHeight(forWidth: valueWidth) ?? 20
            return max(Self.minRowHeight, contentHeight + Self.verticalPadding * 2)
        case .rawYAML(let raw):
            let monoFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
            let rect = (raw as NSString).boundingRect(
                with: NSSize(width: max(60, valueWidth - 14), height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: monoFont]
            )
            return max(Self.minRowHeight, ceil(rect.height) + 12 + Self.verticalPadding * 2)
        case .text, .number, .checkbox, .date, .dateTime:
            return Self.minRowHeight
        }
    }

    override func layout() {
        super.layout()
        let iconSize: CGFloat = 13
        let topCenterY = Self.minRowHeight / 2
        typeIconView.frame = NSRect(x: 0, y: floor(topCenterY - iconSize / 2), width: iconSize, height: iconSize)

        let keyX: CGFloat = iconSize + 6
        let keyWidth = max(40, Self.keyColumnWidth - keyX)
        keyButton.frame = NSRect(x: keyX, y: floor(topCenterY - 10), width: keyWidth, height: 20)
        keyRenameField.frame = NSRect(x: keyX - 2, y: floor(topCenterY - 11), width: keyWidth + 2, height: 22)

        let valueX = Self.keyColumnWidth + Self.columnGap
        let valueWidth = max(80, bounds.width - valueX)

        if let field = textValueField {
            field.frame = NSRect(x: valueX, y: floor(topCenterY - 9), width: valueWidth, height: 18)
        } else if let checkbox = checkboxButton {
            checkbox.frame = NSRect(x: valueX, y: floor(topCenterY - 9), width: 20, height: 18)
        } else if let tagList = tagListView {
            let h = tagList.requiredHeight(forWidth: valueWidth)
            tagList.frame = NSRect(x: valueX, y: Self.verticalPadding, width: valueWidth, height: h)
        } else if let container = rawValueContainer, let label = rawValueLabel {
            let containerHeight = max(22, bounds.height - Self.verticalPadding * 2)
            container.frame = NSRect(x: valueX, y: Self.verticalPadding, width: valueWidth, height: containerHeight)
            label.frame = NSRect(x: 7, y: 5, width: max(40, valueWidth - 14), height: max(12, containerHeight - 10))
        }
    }

    // MARK: - Control Builders & Actions

    private func clearValueControls() {
        textValueField?.removeFromSuperview()
        textValueField = nil
        checkboxButton?.removeFromSuperview()
        checkboxButton = nil
        tagListView?.removeFromSuperview()
        tagListView = nil
        rawValueContainer?.removeFromSuperview()
        rawValueContainer = nil
        rawValueLabel = nil
    }

    private func rebuildValueControl() {
        clearValueControls()
        typeIconView.image = NSImage(
            systemSymbolName: Self.symbolName(for: property.value.kind),
            accessibilityDescription: property.value.kind.displayName
        )
        keyButton.title = property.key
        keyRenameField.setCommittedText(property.key)

        switch property.value {
        case .text(let value):
            let field = makeValueField(text: value, placeholder: "Empty") { [weak self] next in
                self?.onUpdateValue?(.text(next))
            }
            textValueField = field
            addSubview(field)

        case .number(let num):
            let formatted = FrontMatterValue.formatNumber(num)
            let field = makeValueField(text: formatted, placeholder: "0") { [weak self] next in
                guard let self else { return }
                let trimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
                if let parsed = Double(trimmed), parsed.isFinite {
                    self.onUpdateValue?(.number(parsed))
                } else if case .number(let latest) = self.property.value {
                    self.textValueField?.setCommittedText(FrontMatterValue.formatNumber(latest))
                }
            }
            textValueField = field
            addSubview(field)

        case .checkbox(let checked):
            let button = NSButton(checkboxWithTitle: "", target: self, action: #selector(checkboxToggled(_:)))
            button.state = checked ? .on : .off
            checkboxButton = button
            addSubview(button)

        case .date(let dateStr):
            let field = makeValueField(text: dateStr, placeholder: "YYYY-MM-DD") { [weak self] next in
                guard let self else { return }
                let trimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
                if FrontMatterValue.isValidISODate(trimmed) {
                    self.onUpdateValue?(.date(trimmed))
                } else if case .date(let latest) = self.property.value {
                    self.textValueField?.setCommittedText(latest)
                }
            }
            textValueField = field
            addSubview(field)

        case .dateTime(let dateTimeStr):
            let field = makeValueField(text: dateTimeStr, placeholder: "YYYY-MM-DDTHH:MM:SS") { [weak self] next in
                guard let self else { return }
                let trimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
                if FrontMatterValue.isValidISODateTime(trimmed) {
                    self.onUpdateValue?(.dateTime(trimmed))
                } else if case .dateTime(let latest) = self.property.value {
                    self.textValueField?.setCommittedText(latest)
                }
            }
            textValueField = field
            addSubview(field)

        case .list(let items):
            let listView = FrontMatterTagListView(items: items, palette: palette)
            listView.onAppendItem = { [weak self] item in
                self?.onAppendListItem?(item)
            }
            listView.onRemoveItem = { [weak self] index in
                self?.onRemoveListItem?(index)
            }
            tagListView = listView
            addSubview(listView)

        case .rawYAML(let raw):
            let container = NSView()
            container.wantsLayer = true
            container.layer?.cornerRadius = 5
            container.layer?.borderWidth = 1

            let label = NSTextField(wrappingLabelWithString: raw)
            label.isEditable = false
            label.isSelectable = true
            label.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
            label.maximumNumberOfLines = 0
            container.addSubview(label)

            rawValueContainer = container
            rawValueLabel = label
            addSubview(container)
        }
    }

    private func syncExistingValueControl() {
        switch property.value {
        case .text(let value):
            textValueField?.setCommittedText(value)
        case .number(let num):
            textValueField?.setCommittedText(FrontMatterValue.formatNumber(num))
        case .checkbox(let checked):
            checkboxButton?.state = checked ? .on : .off
        case .date(let dateStr):
            textValueField?.setCommittedText(dateStr)
        case .dateTime(let dateTimeStr):
            textValueField?.setCommittedText(dateTimeStr)
        case .list(let items):
            tagListView?.update(items: items, palette: palette)
        case .rawYAML(let raw):
            rawValueLabel?.stringValue = raw
        }
    }

    private func makeValueField(
        text: String,
        placeholder: String,
        onCommit: @escaping (String) -> Void
    ) -> FrontMatterInlineTextField {
        let field = FrontMatterInlineTextField()
        field.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        field.placeholderString = placeholder
        field.setCommittedText(text)
        field.onCommit = onCommit
        return field
    }

    private func finishKeyRename(commit: Bool, proposedKey: String?) {
        guard isRenamingKey else { return }
        isRenamingKey = false
        keyRenameField.isHidden = true
        keyButton.isHidden = false
        if commit, let proposedKey {
            let trimmed = proposedKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && trimmed != property.key {
                onRenameKey?(trimmed)
                return
            }
        }
        keyRenameField.setCommittedText(property.key)
    }

    @objc private func showKeyContextMenu() {
        let menu = buildKeyMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: keyButton.bounds.height + 2), in: keyButton)
    }

    @objc private func menuRenameClicked() {
        beginKeyRename()
    }

    @objc private func menuChangeTypeClicked(_ sender: NSMenuItem) {
        guard let kind = sender.representedObject as? FrontMatterValueKind else {
            return
        }
        onChangeType?(kind)
    }

    @objc private func menuDeleteClicked() {
        onDelete?()
    }

    @objc private func checkboxToggled(_ sender: NSButton) {
        onUpdateValue?(.checkbox(sender.state == .on))
    }

    private static func symbolName(for kind: FrontMatterValueKind) -> String {
        switch kind {
        case .text: return "text.alignleft"
        case .list: return "list.bullet"
        case .number: return "number"
        case .checkbox: return "checkmark.square"
        case .date: return "calendar"
        case .dateTime: return "calendar.badge.clock"
        case .rawYAML: return "curlybraces"
        }
    }
}

// MARK: - Top-Level Collapsible Front Matter Properties View

final class FrontMatterPropertiesView: NSView {
    override var isFlipped: Bool { true }

    static let horizontalPadding: CGFloat = 12
    static let verticalPadding: CGFloat = 6
    static let headerHeight: CGFloat = 28
    static let rowGap: CGFloat = 2
    static let rawFooterHeight: CGFloat = 28

    let collapseButton = NSButton()
    let addButton = NSButton()
    let sourceToggleButton = NSButton()
    let headerDivider = NSView()

    let rawYAMLScrollView = NSScrollView()
    let rawYAMLTextView = FrontMatterRawYAMLTextView()
    let rawYAMLErrorLabel = NSTextField(labelWithString: "")
    let rawYAMLCancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    let rawYAMLCommitButton = NSButton(title: "Done", target: nil, action: nil)

    private(set) var rowViews: [FrontMatterRowView] = []
    private(set) var document: FrontMatterDocument?
    private(set) var isCollapsed: Bool = false
    private(set) var isRawYAMLEditing: Bool = false
    private(set) var hasRawYAMLValidationError: Bool = false

    var onToggleCollapsed: (() -> Void)?
    var onAddProperty: (() -> Void)?
    var onUpdateProperty: ((String, FrontMatterValue) -> Void)?
    var onAppendListItem: ((String, String) -> Void)?
    var onRemoveListItem: ((String, Int) -> Void)?
    var onRenameProperty: ((String, String) -> Void)?
    var onChangePropertyType: ((String, FrontMatterValueKind) -> Void)?
    var onDeleteProperty: ((String) -> Void)?
    var onReplaceRawYAML: ((String) -> Bool)?
    var onHeightChanged: ((Bool) -> Void)?

    private var themePalette: LeafThemePalette = LeafTheme.palette(for: .system)
    private var isCancellingRawYAML: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        setupHeader()
        setupRawYAMLEditor()
        applyAppearance(palette: themePalette)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func mouseDown(with event: NSEvent) {
        // Absorb clicks on card padding so documentContainer does not start a body drag selection.
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearanceColors()
    }

    func applyAppearance(palette: LeafThemePalette) {
        themePalette = palette
        applyAppearanceColors()
    }

    private func applyAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = self.themePalette.surfaceBackground.cgColor
            self.layer?.borderColor = self.themePalette.subtleBorder.cgColor
            self.headerDivider.layer?.backgroundColor = self.themePalette.subtleBorder.cgColor
            self.collapseButton.contentTintColor = self.themePalette.secondaryText
            self.addButton.contentTintColor = self.themePalette.secondaryText
            self.sourceToggleButton.contentTintColor = self.isRawYAMLEditing
                ? self.themePalette.accent
                : self.themePalette.secondaryText
            self.rawYAMLScrollView.layer?.backgroundColor = self.themePalette.codeBlockBackground.cgColor
            self.rawYAMLScrollView.layer?.borderColor = self.themePalette.codeBlockBorder.cgColor
            self.rawYAMLTextView.textColor = self.themePalette.primaryText
            self.rawYAMLTextView.insertionPointColor = self.themePalette.caretColor
            self.rawYAMLErrorLabel.textColor = .systemRed
            self.updateHeaderTitle()
        }
        for row in rowViews {
            row.applyAppearance(palette: themePalette)
        }
    }

    func update(document: FrontMatterDocument?, isCollapsed: Bool) {
        self.document = document
        self.isCollapsed = isCollapsed

        if document == nil {
            isRawYAMLEditing = false
            hasRawYAMLValidationError = false
        }

        syncRowViews(with: document?.properties ?? [])
        updateHeaderTitle()
        updateVisibility()
        needsLayout = true
    }

    func beginRenamingProperty(key: String) {
        guard !isCollapsed, !isRawYAMLEditing else { return }
        rowViews.first(where: { $0.property.key == key })?.beginKeyRename()
    }

    func rowView(forKey key: String) -> FrontMatterRowView? {
        rowViews.first(where: { $0.property.key == key })
    }

    // MARK: - Raw YAML Source Mode

    func toggleRawYAMLEditing() {
        if isRawYAMLEditing {
            _ = commitRawYAMLEditing()
        } else {
            beginRawYAMLEditing()
        }
    }

    func beginRawYAMLEditing() {
        guard let document else { return }
        if isCollapsed {
            isCollapsed = false
            onToggleCollapsed?()
        }
        isRawYAMLEditing = true
        hasRawYAMLValidationError = false
        rawYAMLErrorLabel.stringValue = ""
        rawYAMLTextView.string = document.rawYAML
        updateVisibility()
        applyAppearanceColors()
        onHeightChanged?(true)
        window?.makeFirstResponder(rawYAMLTextView)
    }

    @discardableResult
    func commitRawYAMLEditing() -> Bool {
        guard isRawYAMLEditing else { return true }
        let draft = rawYAMLTextView.string
        let accepted = onReplaceRawYAML?(draft) ?? false
        if accepted {
            isRawYAMLEditing = false
            hasRawYAMLValidationError = false
            rawYAMLErrorLabel.stringValue = ""
            updateVisibility()
            applyAppearanceColors()
            onHeightChanged?(true)
            return true
        }
        hasRawYAMLValidationError = true
        rawYAMLErrorLabel.stringValue = "Invalid YAML front matter"
        rawYAMLErrorLabel.isHidden = false
        return false
    }

    func cancelRawYAMLEditing() {
        guard isRawYAMLEditing else { return }
        isCancellingRawYAML = true
        defer { isCancellingRawYAML = false }
        isRawYAMLEditing = false
        hasRawYAMLValidationError = false
        rawYAMLErrorLabel.stringValue = ""
        rawYAMLTextView.string = document?.rawYAML ?? ""
        updateVisibility()
        applyAppearanceColors()
        onHeightChanged?(true)
    }

    func exitRawYAMLEditingWithoutCommit() {
        guard isRawYAMLEditing else { return }
        isCancellingRawYAML = true
        defer { isCancellingRawYAML = false }
        isRawYAMLEditing = false
        hasRawYAMLValidationError = false
        rawYAMLErrorLabel.stringValue = ""
        updateVisibility()
        applyAppearanceColors()
    }

    // MARK: - Height Calculation & Layout

    func computeRequiredHeight(forWidth width: CGFloat) -> CGFloat {
        guard document != nil else { return 0 }
        let baseHeader = Self.verticalPadding * 2 + Self.headerHeight
        if isCollapsed {
            return baseHeader
        }
        let innerWidth = max(160, width - Self.horizontalPadding * 2)
        if isRawYAMLEditing {
            let editorHeight = rawYAMLEditorHeight()
            return baseHeader + 1 + 8 + editorHeight + 6 + Self.rawFooterHeight + Self.verticalPadding
        }
        var rowsHeight: CGFloat = 0
        for (idx, row) in rowViews.enumerated() {
            rowsHeight += row.requiredHeight(forWidth: innerWidth)
            if idx + 1 < rowViews.count {
                rowsHeight += Self.rowGap
            }
        }
        return baseHeader + 1 + 6 + rowsHeight + Self.verticalPadding
    }

    private func rawYAMLEditorHeight() -> CGFloat {
        let lineCount = max(3, rawYAMLTextView.string.split(separator: "\n", omittingEmptySubsequences: false).count + 1)
        let ideal = CGFloat(lineCount) * 18 + 16
        return min(240, max(76, ideal))
    }

    override func layout() {
        super.layout()
        let innerWidth = max(160, bounds.width - Self.horizontalPadding * 2)
        let buttonSize: CGFloat = 22
        let headerY = Self.verticalPadding

        sourceToggleButton.frame = NSRect(
            x: bounds.width - Self.horizontalPadding - buttonSize,
            y: headerY + floor((Self.headerHeight - buttonSize) / 2),
            width: buttonSize,
            height: buttonSize
        )
        addButton.frame = NSRect(
            x: sourceToggleButton.frame.minX - 4 - buttonSize,
            y: headerY + floor((Self.headerHeight - buttonSize) / 2),
            width: buttonSize,
            height: buttonSize
        )
        collapseButton.frame = NSRect(
            x: Self.horizontalPadding,
            y: headerY,
            width: max(80, addButton.frame.minX - Self.horizontalPadding - 8),
            height: Self.headerHeight
        )

        let dividerY = headerY + Self.headerHeight + 2
        headerDivider.frame = NSRect(x: Self.horizontalPadding, y: dividerY, width: innerWidth, height: 1)

        guard !isCollapsed else { return }

        if isRawYAMLEditing {
            let editorY = dividerY + 9
            let editorH = rawYAMLEditorHeight()
            rawYAMLScrollView.frame = NSRect(x: Self.horizontalPadding, y: editorY, width: innerWidth, height: editorH)
            let clipWidth = max(120, rawYAMLScrollView.contentSize.width)
            rawYAMLTextView.frame = NSRect(
                x: 0,
                y: 0,
                width: clipWidth,
                height: max(editorH, rawYAMLTextView.frame.height)
            )
            rawYAMLTextView.textContainer?.containerSize = NSSize(width: clipWidth - 16, height: .greatestFiniteMagnitude)

            let footerY = editorY + editorH + 6
            let commitWidth: CGFloat = 56
            let cancelWidth: CGFloat = 62
            rawYAMLCommitButton.frame = NSRect(
                x: bounds.width - Self.horizontalPadding - commitWidth,
                y: footerY + 2,
                width: commitWidth,
                height: 22
            )
            rawYAMLCancelButton.frame = NSRect(
                x: rawYAMLCommitButton.frame.minX - 6 - cancelWidth,
                y: footerY + 2,
                width: cancelWidth,
                height: 22
            )
            rawYAMLErrorLabel.frame = NSRect(
                x: Self.horizontalPadding,
                y: footerY + 5,
                width: max(40, rawYAMLCancelButton.frame.minX - Self.horizontalPadding - 8),
                height: 16
            )
            return
        }

        var y = dividerY + 7
        for (idx, row) in rowViews.enumerated() {
            let h = row.requiredHeight(forWidth: innerWidth)
            row.frame = NSRect(x: Self.horizontalPadding, y: y, width: innerWidth, height: h)
            y += h
            if idx + 1 < rowViews.count {
                y += Self.rowGap
            }
        }
    }

    // MARK: - Private Setup & Sync

    private func setupHeader() {
        collapseButton.isBordered = false
        collapseButton.alignment = .left
        collapseButton.imagePosition = .imageLeading
        collapseButton.target = self
        collapseButton.action = #selector(collapseClicked)
        addSubview(collapseButton)

        addButton.isBordered = false
        addButton.title = ""
        addButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "Add Property")
        addButton.toolTip = "Add Property"
        addButton.target = self
        addButton.action = #selector(addClicked)
        addSubview(addButton)

        sourceToggleButton.isBordered = false
        sourceToggleButton.title = ""
        sourceToggleButton.image = NSImage(systemSymbolName: "curlybraces", accessibilityDescription: "Edit Raw YAML")
        sourceToggleButton.toolTip = "Edit Raw YAML"
        sourceToggleButton.target = self
        sourceToggleButton.action = #selector(sourceToggleClicked)
        addSubview(sourceToggleButton)

        headerDivider.wantsLayer = true
        addSubview(headerDivider)
    }

    private func setupRawYAMLEditor() {
        rawYAMLScrollView.drawsBackground = false
        rawYAMLScrollView.hasVerticalScroller = true
        rawYAMLScrollView.autohidesScrollers = true
        rawYAMLScrollView.borderType = .noBorder
        rawYAMLScrollView.wantsLayer = true
        rawYAMLScrollView.layer?.cornerRadius = 6
        rawYAMLScrollView.layer?.borderWidth = 1

        rawYAMLTextView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        rawYAMLTextView.onCancelEscape = { [weak self] in
            self?.cancelRawYAMLEditing()
        }
        rawYAMLTextView.onCommitShortcut = { [weak self] in
            _ = self?.commitRawYAMLEditing()
        }
        rawYAMLTextView.onFocusLost = { [weak self] in
            guard let self, self.isRawYAMLEditing, !self.isCancellingRawYAML else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isRawYAMLEditing, !self.isCancellingRawYAML else { return }
                if let responder = self.window?.firstResponder as? NSView,
                   (responder === self.rawYAMLCancelButton || responder === self.rawYAMLCommitButton || responder === self.rawYAMLTextView) {
                    return
                }
                _ = self.commitRawYAMLEditing()
            }
        }
        rawYAMLScrollView.documentView = rawYAMLTextView
        addSubview(rawYAMLScrollView)

        rawYAMLErrorLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        rawYAMLErrorLabel.lineBreakMode = .byTruncatingTail
        addSubview(rawYAMLErrorLabel)

        rawYAMLCancelButton.bezelStyle = .rounded
        rawYAMLCancelButton.controlSize = .small
        rawYAMLCancelButton.target = self
        rawYAMLCancelButton.action = #selector(rawYAMLCancelClicked)
        addSubview(rawYAMLCancelButton)

        rawYAMLCommitButton.bezelStyle = .rounded
        rawYAMLCommitButton.controlSize = .small
        rawYAMLCommitButton.keyEquivalent = "\r"
        rawYAMLCommitButton.keyEquivalentModifierMask = [.command]
        rawYAMLCommitButton.target = self
        rawYAMLCommitButton.action = #selector(rawYAMLCommitClicked)
        addSubview(rawYAMLCommitButton)
    }

    private func syncRowViews(with properties: [FrontMatterProperty]) {
        var existingByID: [UUID: FrontMatterRowView] = [:]
        for row in rowViews {
            existingByID[row.property.id] = row
        }

        var nextRows: [FrontMatterRowView] = []
        nextRows.reserveCapacity(properties.count)
        let nextIDs = Set(properties.map(\.id))

        for row in rowViews where !nextIDs.contains(row.property.id) {
            row.removeFromSuperview()
        }

        for property in properties {
            let row: FrontMatterRowView
            if let reused = existingByID[property.id] {
                row = reused
                row.update(property: property, palette: themePalette)
            } else {
                row = FrontMatterRowView(property: property, palette: themePalette)
                addSubview(row)
            }
            let propKey = property.key
            row.onUpdateValue = { [weak self] value in
                self?.onUpdateProperty?(propKey, value)
            }
            row.onAppendListItem = { [weak self] item in
                self?.onAppendListItem?(propKey, item)
            }
            row.onRemoveListItem = { [weak self] index in
                self?.onRemoveListItem?(propKey, index)
            }
            row.onRenameKey = { [weak self] newKey in
                self?.onRenameProperty?(propKey, newKey)
            }
            row.onChangeType = { [weak self] kind in
                self?.onChangePropertyType?(propKey, kind)
            }
            row.onDelete = { [weak self] in
                self?.onDeleteProperty?(propKey)
            }
            nextRows.append(row)
        }
        rowViews = nextRows
    }

    private func updateHeaderTitle() {
        let count = document?.properties.count ?? 0
        let chevronName = isCollapsed ? "chevron.right" : "chevron.down"
        collapseButton.image = NSImage(systemSymbolName: chevronName, accessibilityDescription: nil)
        let title = isCollapsed ? "Properties · \(count)" : "Properties"
        collapseButton.attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: themePalette.secondaryText
            ]
        )
    }

    private func updateVisibility() {
        let showBody = !isCollapsed && document != nil
        headerDivider.isHidden = !showBody

        let showRaw = showBody && isRawYAMLEditing
        rawYAMLScrollView.isHidden = !showRaw
        rawYAMLCancelButton.isHidden = !showRaw
        rawYAMLCommitButton.isHidden = !showRaw
        rawYAMLErrorLabel.isHidden = !(showRaw && hasRawYAMLValidationError)

        let showRows = showBody && !isRawYAMLEditing
        for row in rowViews {
            row.isHidden = !showRows
        }
    }

    @objc private func collapseClicked() {
        onToggleCollapsed?()
    }

    @objc private func addClicked() {
        onAddProperty?()
    }

    @objc private func sourceToggleClicked() {
        toggleRawYAMLEditing()
    }

    @objc private func rawYAMLCancelClicked() {
        cancelRawYAMLEditing()
    }

    @objc private func rawYAMLCommitClicked() {
        _ = commitRawYAMLEditing()
    }
}
