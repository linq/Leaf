import AppKit
import Foundation
import LeafCore
import Observation
import SwiftUI

@MainActor
@Observable
final class LinkPopoverModel {
    enum Field: Hashable {
        case text
        case destination
    }

    struct FocusRequest: Equatable {
        let field: Field
        let moveCaretToEnd: Bool
        let nonce: Int
    }

    let targetSelection: DocumentSelection
    let isEditingExistingLink: Bool
    let documentURL: URL?
    @ObservationIgnored
    private let headingCandidatesProvider: ((String) -> [HeadingAnchor]?)?

    var text: String
    var destination: String {
        didSet {
            guard !isSyncingDestinationInternally else { return }
            pickedHeadingBlockID = nil
            commitDestinationForCandidates(destination)
        }
    }

    private(set) var headingCandidates: [HeadingAnchor] = []
    private(set) var selectedHeadingCandidateID: BlockID?
    private(set) var pickedHeadingBlockID: BlockID?
    private(set) var isHeadingPickerDismissed: Bool
    private(set) var isComposingText: Bool = false
    private(set) var isComposingDestination: Bool = false
    private(set) var focusRequest: FocusRequest?
    private(set) var destinationProgrammaticUpdateNonce: Int = 0

    @ObservationIgnored
    private var committedDestinationForCandidates: String
    @ObservationIgnored
    private var isSyncingDestinationInternally: Bool = false
    @ObservationIgnored
    private var focusNonce: Int = 0

    var onSave: ((String, String) -> Void)?
    var onRemove: (() -> Void)?
    var onOpen: ((LinkNavigationTarget) -> Void)?
    var onCancel: (() -> Void)?

    init(
        targetSelection: DocumentSelection,
        isEditingExistingLink: Bool,
        text: String,
        destination: String,
        documentURL: URL? = nil,
        headingCandidatesProvider: ((String) -> [HeadingAnchor]?)? = nil
    ) {
        self.targetSelection = targetSelection
        self.isEditingExistingLink = isEditingExistingLink
        self.text = text
        self.destination = destination
        self.documentURL = documentURL
        self.headingCandidatesProvider = headingCandidatesProvider
        self.isHeadingPickerDismissed = isEditingExistingLink
        self.committedDestinationForCandidates = destination
        refreshHeadingCandidates(resetSelection: true)
    }

    var isComposing: Bool {
        isComposingText || isComposingDestination
    }

    var isHeadingPickerVisible: Bool {
        !isHeadingPickerDismissed && !headingCandidates.isEmpty
    }

    var selectedHeadingCandidate: HeadingAnchor? {
        guard isHeadingPickerVisible else { return nil }
        if let selectedHeadingCandidateID,
           let matched = headingCandidates.first(where: { $0.id == selectedHeadingCandidateID }) {
            return matched
        }
        return headingCandidates.first
    }

    var resolvedTarget: LinkNavigationTarget? {
        LinkNavigationTarget.resolve(from: destination, relativeTo: documentURL)
    }

    var resolvedURL: URL? {
        resolvedTarget?.resolvedURL
    }

    var canOpen: Bool {
        resolvedTarget?.isNavigable ?? false
    }

    var canSave: Bool {
        !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func requestInitialFocus() {
        requestFocus(text.isEmpty ? .text : .destination, moveCaretToEnd: false)
    }

    func requestFocus(_ field: Field, moveCaretToEnd: Bool = false) {
        focusNonce &+= 1
        focusRequest = FocusRequest(field: field, moveCaretToEnd: moveCaretToEnd, nonce: focusNonce)
    }

    func updateTextInput(_ newValue: String, isComposing: Bool) {
        isComposingText = isComposing
        if text != newValue {
            text = newValue
        }
    }

    func updateDestinationInput(_ newValue: String, isComposing: Bool) {
        if !isComposing,
           !isComposingDestination,
           destination == newValue,
           committedDestinationForCandidates == newValue {
            return
        }

        if newValue != destination || isComposing {
            pickedHeadingBlockID = nil
        }
        isComposingDestination = isComposing
        setDestinationInternally(newValue)

        guard !isComposing else { return }
        commitDestinationForCandidates(newValue)
    }

    func refreshHeadingCandidates(resetSelection: Bool = false) {
        guard let candidates = headingCandidatesProvider?(committedDestinationForCandidates) else {
            headingCandidates = []
            selectedHeadingCandidateID = nil
            return
        }
        headingCandidates = candidates
        if candidates.isEmpty {
            selectedHeadingCandidateID = nil
        } else if resetSelection
            || selectedHeadingCandidateID == nil
            || !candidates.contains(where: { $0.id == selectedHeadingCandidateID }) {
            selectedHeadingCandidateID = candidates.first?.id
        }
    }

    @discardableResult
    func moveHeadingSelection(delta: Int) -> Bool {
        guard isHeadingPickerVisible, !headingCandidates.isEmpty else { return false }
        let count = headingCandidates.count
        let currentIndex = selectedHeadingCandidateID.flatMap { id in
            headingCandidates.firstIndex(where: { $0.id == id })
        } ?? 0
        let nextIndex = ((currentIndex + delta) % count + count) % count
        selectedHeadingCandidateID = headingCandidates[nextIndex].id
        return true
    }

    func selectHeadingCandidate(_ candidate: HeadingAnchor) {
        isComposingDestination = false
        setDestinationInternally(candidate.fragment)
        committedDestinationForCandidates = candidate.fragment
        pickedHeadingBlockID = candidate.id
        destinationProgrammaticUpdateNonce &+= 1

        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            text = candidate.title
        }
        isHeadingPickerDismissed = true
        refreshHeadingCandidates(resetSelection: false)
        requestFocus(.destination, moveCaretToEnd: true)
    }

    @discardableResult
    func confirmSelectedHeadingCandidate() -> Bool {
        guard isHeadingPickerVisible, let candidate = selectedHeadingCandidate else {
            return false
        }
        selectHeadingCandidate(candidate)
        return true
    }

    func handleTextSubmit() {
        guard !isComposing else { return }
        save()
    }

    func handleDestinationSubmit() {
        guard !isComposing else { return }
        if confirmSelectedHeadingCandidate() {
            return
        }
        save()
    }

    func handleEscape() {
        guard !isComposing else { return }
        if isHeadingPickerVisible {
            isHeadingPickerDismissed = true
            return
        }
        cancel()
    }

    func save() {
        guard canSave else { return }
        onSave?(text, destination)
    }

    func remove() {
        onRemove?()
    }

    func openDestination() {
        guard let target = resolvedTarget, target.isNavigable else { return }
        onOpen?(target)
    }

    func cancel() {
        onCancel?()
    }

    private func setDestinationInternally(_ newValue: String) {
        isSyncingDestinationInternally = true
        if destination != newValue {
            destination = newValue
        }
        isSyncingDestinationInternally = false
    }

    private func commitDestinationForCandidates(_ newValue: String) {
        committedDestinationForCandidates = newValue
        isHeadingPickerDismissed = false
        refreshHeadingCandidates(resetSelection: true)
    }
}

// MARK: - Popover Hosting Controller

final class LinkPopoverHostingController: NSHostingController<LinkPopoverView> {
    private let model: LinkPopoverModel

    init(model: LinkPopoverModel, appearanceStore: AppearanceSettingsStore) {
        self.model = model
        super.init(
            rootView: LinkPopoverView(
                model: model,
                appearanceStore: appearanceStore
            )
        )
        sizingOptions = .preferredContentSize
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func cancelOperation(_ sender: Any?) {
        model.handleEscape()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            model.handleEscape()
            return
        }
        super.keyDown(with: event)
    }
}

// MARK: - IME-Aware AppKit TextField

/// Field editor used by LinkPopover text fields so IME composition state (`setMarkedText`,
/// `unmarkText`, `insertText`, and keyDown during marked text) is observed accurately without
/// misinterpreting IME candidate confirmation as heading selection, link save, or popover cancel.
final class LinkPopoverFieldEditor: NSTextView {
    var onCompositionStateChanged: ((_ text: String, _ isComposing: Bool) -> Void)?
    private(set) var isSuppressingCommandsDuringIMEKeyDown: Bool = false
    private(set) var isApplyingProgrammaticSync: Bool = false

    func performProgrammaticSync(_ updates: () -> Void) {
        isApplyingProgrammaticSync = true
        defer { isApplyingProgrammaticSync = false }
        if hasMarkedText() {
            super.unmarkText()
        }
        updates()
    }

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
        isFieldEditor = true
        isRichText = false
        importsGraphics = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
    }

    override func keyDown(with event: NSEvent) {
        let wasMarked = hasMarkedText()
        isSuppressingCommandsDuringIMEKeyDown = wasMarked
        defer { isSuppressingCommandsDuringIMEKeyDown = false }
        super.keyDown(with: event)
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        guard !isApplyingProgrammaticSync else { return }
        onCompositionStateChanged?(self.string, hasMarkedText())
    }

    override func unmarkText() {
        let wasMarked = hasMarkedText()
        super.unmarkText()
        guard !isApplyingProgrammaticSync else { return }
        if wasMarked {
            onCompositionStateChanged?(self.string, hasMarkedText())
        }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        guard !isApplyingProgrammaticSync else { return }
        onCompositionStateChanged?(self.string, hasMarkedText())
    }

    override func cancelOperation(_ sender: Any?) {
        if hasMarkedText() || isSuppressingCommandsDuringIMEKeyDown {
            return
        }
        if let control = delegate as? NSTextField,
           let fieldDelegate = control.delegate,
           fieldDelegate.control?(control, textView: self, doCommandBy: #selector(NSResponder.cancelOperation(_:))) == true {
            return
        }
        super.cancelOperation(sender)
    }
}

final class LinkPopoverTextFieldCell: NSTextFieldCell {
    override func fieldEditor(for controlView: NSView) -> NSTextView? {
        if let field = controlView as? LinkPopoverNSTextField {
            return field.popoverFieldEditor
        }
        return super.fieldEditor(for: controlView)
    }
}

final class LinkPopoverNSTextField: NSTextField {
    override class var cellClass: AnyClass? {
        get { LinkPopoverTextFieldCell.self }
        set {}
    }

    let popoverFieldEditor = LinkPopoverFieldEditor()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        bezelStyle = .roundedBezel
        focusRingType = .default
        controlSize = .regular
        font = .systemFont(ofSize: 13)
        usesSingleLineMode = true
        lineBreakMode = .byTruncatingTail
        cell?.isScrollable = true
        cell?.wraps = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }
}

private struct LinkPopoverTextField: NSViewRepresentable {
    let placeholder: String
    let text: String
    let accessibilityIdentifier: String
    let field: LinkPopoverModel.Field
    let focusRequest: LinkPopoverModel.FocusRequest?
    let programmaticUpdateNonce: Int
    let onTextChange: (String, Bool) -> Void
    let onMoveSelection: ((Int) -> Bool)?
    let onSubmit: () -> Void
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> LinkPopoverNSTextField {
        let fieldView = LinkPopoverNSTextField()
        fieldView.placeholderString = placeholder
        fieldView.stringValue = text
        fieldView.delegate = context.coordinator
        fieldView.setAccessibilityIdentifier(accessibilityIdentifier)
        fieldView.popoverFieldEditor.onCompositionStateChanged = { [weak coordinator = context.coordinator] value, isComposing in
            coordinator?.handleCompositionStateChanged(text: value, isComposing: isComposing)
        }
        return fieldView
    }

    func updateNSView(_ nsView: LinkPopoverNSTextField, context: Context) {
        context.coordinator.parent = self

        if nsView.placeholderString != placeholder {
            nsView.placeholderString = placeholder
        }

        let fieldEditor = nsView.currentEditor() as? NSTextView
        let forceProgrammaticSync = programmaticUpdateNonce != context.coordinator.lastProgrammaticUpdateNonce
        if forceProgrammaticSync {
            context.coordinator.lastProgrammaticUpdateNonce = programmaticUpdateNonce
        }

        let isMarked = fieldEditor?.hasMarkedText() ?? false
        let needsSync = forceProgrammaticSync || (!isMarked && nsView.stringValue != text)
        if needsSync {
            nsView.popoverFieldEditor.performProgrammaticSync {
                if nsView.stringValue != text {
                    nsView.stringValue = text
                }
                if let editor = nsView.currentEditor() as? NSTextView {
                    Self.moveCaretToEnd(of: text, in: editor)
                }
            }
        }

        if let request = focusRequest,
           request.field == field,
           request.nonce != context.coordinator.lastAppliedFocusNonce {
            context.coordinator.lastAppliedFocusNonce = request.nonce
            let moveCaretToEnd = request.moveCaretToEnd
            DispatchQueue.main.async { [weak nsView] in
                guard let nsView, let window = nsView.window else { return }
                if window.firstResponder !== nsView.currentEditor() {
                    window.makeFirstResponder(nsView)
                }
                if moveCaretToEnd, let editor = nsView.currentEditor() as? NSTextView {
                    Self.moveCaretToEnd(of: nsView.stringValue, in: editor)
                }
            }
        }
    }

    private static func moveCaretToEnd(of text: String, in editor: NSTextView) {
        let end = (text as NSString).length
        editor.selectedRange = NSRange(location: end, length: 0)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: LinkPopoverTextField
        var lastAppliedFocusNonce: Int = 0
        var lastProgrammaticUpdateNonce: Int = 0

        init(parent: LinkPopoverTextField) {
            self.parent = parent
        }

        func handleCompositionStateChanged(text: String, isComposing: Bool) {
            parent.onTextChange(text, isComposing)
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            if let customField = field as? LinkPopoverNSTextField,
               customField.popoverFieldEditor.isApplyingProgrammaticSync {
                return
            }
            let editor = field.currentEditor() as? NSTextView
            let isComposing = editor?.hasMarkedText() ?? false
            parent.onTextChange(field.stringValue, isComposing)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            let customEditor = textView as? LinkPopoverFieldEditor
            let isComposing = textView.hasMarkedText() || (customEditor?.isSuppressingCommandsDuringIMEKeyDown ?? false)

            if commandSelector == #selector(NSResponder.moveDown(_:)) {
                if isComposing { return true }
                return parent.onMoveSelection?(1) ?? false
            }
            if commandSelector == #selector(NSResponder.moveUp(_:)) {
                if isComposing { return true }
                return parent.onMoveSelection?(-1) ?? false
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:))
                || commandSelector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) {
                if isComposing { return true }
                parent.onSubmit()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                if isComposing { return true }
                parent.onEscape()
                return true
            }
            return false
        }
    }
}

// MARK: - SwiftUI Popover View

struct LinkPopoverView: View {
    @Bindable var model: LinkPopoverModel
    var appearanceStore: AppearanceSettingsStore = .shared

    private var palette: LeafThemePalette {
        appearanceStore.palette
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "textformat")
                    .foregroundStyle(Color(nsColor: palette.secondaryText))
                    .frame(width: 14)
                LinkPopoverTextField(
                    placeholder: "Text",
                    text: model.text,
                    accessibilityIdentifier: "leaf.linkPopover.textField",
                    field: .text,
                    focusRequest: model.focusRequest,
                    programmaticUpdateNonce: 0,
                    onTextChange: { value, isComposing in
                        model.updateTextInput(value, isComposing: isComposing)
                    },
                    onMoveSelection: nil,
                    onSubmit: { model.handleTextSubmit() },
                    onEscape: { model.handleEscape() }
                )
                .frame(height: 22)
            }

            HStack(spacing: 8) {
                Image(systemName: "link")
                    .foregroundStyle(Color(nsColor: palette.secondaryText))
                    .frame(width: 14)
                LinkPopoverTextField(
                    placeholder: "https://example.com or #heading",
                    text: model.destination,
                    accessibilityIdentifier: "leaf.linkPopover.destinationField",
                    field: .destination,
                    focusRequest: model.focusRequest,
                    programmaticUpdateNonce: model.destinationProgrammaticUpdateNonce,
                    onTextChange: { value, isComposing in
                        model.updateDestinationInput(value, isComposing: isComposing)
                    },
                    onMoveSelection: { delta in
                        model.moveHeadingSelection(delta: delta)
                    },
                    onSubmit: { model.handleDestinationSubmit() },
                    onEscape: { model.handleEscape() }
                )
                .frame(height: 22)
            }

            if model.isHeadingPickerVisible {
                headingCandidateList
            }

            HStack(spacing: 6) {
                if model.isEditingExistingLink {
                    Button(action: model.openDestination) {
                        Image(systemName: "arrow.up.right.square")
                    }
                    .buttonStyle(.borderless)
                    .help("Open Link")
                    .disabled(!model.canOpen)

                    Button(role: .destructive, action: model.remove) {
                        Image(systemName: "link.badge.minus")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove Link")
                }

                Spacer()

                Button(model.isEditingExistingLink ? "Save" : "Add") {
                    model.save()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!model.canSave)
            }
            .padding(.top, 2)
        }
        .padding(12)
        .frame(width: 320)
        .tint(Color(nsColor: palette.accent))
        .onAppear {
            model.requestInitialFocus()
        }
        .onExitCommand {
            model.handleEscape()
        }
    }

    private var headingCandidateList: some View {
        let rowHeight: CGFloat = 28
        let listHeight = min(CGFloat(model.headingCandidates.count) * rowHeight + 8, 176)
        let selectedCandidateID = model.selectedHeadingCandidateID ?? model.headingCandidates.first?.id

        return ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(model.headingCandidates) { candidate in
                        LinkPopoverHeadingCandidateRow(
                            candidate: candidate,
                            isSelected: candidate.id == selectedCandidateID,
                            palette: palette,
                            onSelect: { model.selectHeadingCandidate(candidate) }
                        )
                        .frame(height: 26)
                        .id(candidate.id)
                    }
                }
                .padding(4)
            }
            .frame(height: listHeight)
            .onChange(of: model.selectedHeadingCandidateID) { _, newID in
                guard let newID else { return }
                proxy.scrollTo(newID)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(nsColor: palette.elevatedSurfaceBackground).opacity(0.55))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(Color(nsColor: palette.border).opacity(0.75), lineWidth: 1)
        )
        .accessibilityIdentifier("leaf.linkPopover.headingPicker")
    }
}

final class LinkPopoverHeadingCandidateButton: NSButton {
    var onSelect: (() -> Void)?

    private let levelLabel = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(labelWithString: "")
    private let fragmentLabel = NSTextField(labelWithString: "")
    private var leadingConstraint: NSLayoutConstraint?

    override var acceptsFirstResponder: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        title = ""
        wantsLayer = true
        layer?.cornerRadius = 5
        refusesFirstResponder = true
        target = self
        action = #selector(handleClick)

        levelLabel.translatesAutoresizingMaskIntoConstraints = false
        levelLabel.font = .monospacedSystemFont(ofSize: 10, weight: .semibold)
        levelLabel.lineBreakMode = .byClipping
        levelLabel.setContentHuggingPriority(.required, for: .horizontal)
        levelLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        fragmentLabel.translatesAutoresizingMaskIntoConstraints = false
        fragmentLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        fragmentLabel.lineBreakMode = .byTruncatingMiddle
        fragmentLabel.alignment = .right
        fragmentLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        fragmentLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        addSubview(levelLabel)
        addSubview(titleLabel)
        addSubview(fragmentLabel)

        let leading = levelLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6)
        leadingConstraint = leading

        NSLayoutConstraint.activate([
            leading,
            levelLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            levelLabel.widthAnchor.constraint(equalToConstant: 20),

            titleLabel.leadingAnchor.constraint(equalTo: levelLabel.trailingAnchor, constant: 6),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            fragmentLabel.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 6),
            fragmentLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            fragmentLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 26)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    func update(candidate: HeadingAnchor, isSelected: Bool, palette: LeafThemePalette) {
        levelLabel.stringValue = "H\(candidate.level)"
        levelLabel.textColor = isSelected ? palette.accent : palette.tertiaryText

        titleLabel.stringValue = candidate.title
        titleLabel.font = .systemFont(ofSize: 12.5, weight: isSelected ? .medium : .regular)
        titleLabel.textColor = palette.primaryText

        fragmentLabel.stringValue = candidate.fragment
        fragmentLabel.textColor = palette.tertiaryText

        leadingConstraint?.constant = 6 + CGFloat(min(candidate.depth, 4)) * 8
        layer?.backgroundColor = isSelected
            ? palette.accent.withAlphaComponent(0.16).cgColor
            : NSColor.clear.cgColor

        setAccessibilityIdentifier("leaf.linkPopover.headingCandidate.\(candidate.anchor)")
        setAccessibilityTitle("\(candidate.title) \(candidate.fragment)")
    }

    @objc private func handleClick() {
        onSelect?()
    }
}

private struct LinkPopoverHeadingCandidateRow: NSViewRepresentable {
    let candidate: HeadingAnchor
    let isSelected: Bool
    let palette: LeafThemePalette
    let onSelect: () -> Void

    func makeNSView(context: Context) -> LinkPopoverHeadingCandidateButton {
        let button = LinkPopoverHeadingCandidateButton()
        button.onSelect = onSelect
        button.update(candidate: candidate, isSelected: isSelected, palette: palette)
        return button
    }

    func updateNSView(_ nsView: LinkPopoverHeadingCandidateButton, context: Context) {
        nsView.onSelect = onSelect
        nsView.update(candidate: candidate, isSelected: isSelected, palette: palette)
    }
}
