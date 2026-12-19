import AppKit
import QuartzCore

struct FindHighlightSet: Equatable {
    var ranges: [Range<Int>]
    var activeRange: Range<Int>?

    static let empty = FindHighlightSet(ranges: [], activeRange: nil)
}

enum FindHighlightStyle {
    static let matchFill = NSColor.systemYellow.withAlphaComponent(0.32)
    static let activeFill = NSColor.systemOrange.withAlphaComponent(0.55)
    static let activeStroke = NSColor.systemOrange.withAlphaComponent(0.92)

    static func clamp(
        ranges: [Range<Int>],
        activeRange: Range<Int>?,
        utf16Length: Int
    ) -> FindHighlightSet {
        let clampedRanges: [Range<Int>] = ranges.compactMap { range in
            let lower = max(0, min(range.lowerBound, utf16Length))
            let upper = max(lower, min(range.upperBound, utf16Length))
            return upper > lower ? (lower..<upper) : nil
        }
        let clampedActive: Range<Int>? = activeRange.flatMap { range in
            let lower = max(0, min(range.lowerBound, utf16Length))
            let upper = max(lower, min(range.upperBound, utf16Length))
            return upper > lower ? (lower..<upper) : nil
        }
        return FindHighlightSet(ranges: clampedRanges, activeRange: clampedActive)
    }

    static func applyTemporaryHighlights(
        _ highlights: FindHighlightSet,
        to layoutManager: NSLayoutManager,
        utf16Length: Int,
        clearExisting: Bool = true,
        matchColor: NSColor = matchFill,
        activeColor: NSColor = activeFill
    ) {
        guard utf16Length > 0 else { return }
        if clearExisting {
            layoutManager.removeTemporaryAttribute(
                .backgroundColor,
                forCharacterRange: NSRange(location: 0, length: utf16Length)
            )
        }
        for range in highlights.ranges {
            let lower = max(0, min(range.lowerBound, utf16Length))
            let upper = max(lower, min(range.upperBound, utf16Length))
            guard upper > lower else { continue }
            let color = (highlights.activeRange == range) ? activeColor : matchColor
            layoutManager.addTemporaryAttribute(
                .backgroundColor,
                value: color,
                forCharacterRange: NSRange(location: lower, length: upper - lower)
            )
        }
    }
}

/// Lightweight floating Find & Replace bar anchored at the top of the editor canvas.
final class FindReplaceBarView: NSVisualEffectView, NSTextFieldDelegate {
    static let compactHeight: CGFloat = 40
    static let expandedHeight: CGFloat = 76
    static let barWidth: CGFloat = 452
    static let transitionDuration: TimeInterval = LeafMotion.compactDuration

    let toggleReplaceButton = NSButton()
    let findField = NSTextField()
    let matchCountLabel = NSTextField(labelWithString: "")
    let caseSensitiveButton = NSButton()
    let previousButton = NSButton()
    let nextButton = NSButton()
    let closeButton = NSButton()

    let replaceRowContainer = NSView()
    let replaceField = NSTextField()
    let replaceButton = NSButton(title: "替换", target: nil, action: nil)
    let replaceAllButton = NSButton(title: "全部替换", target: nil, action: nil)

    var onQueryChanged: ((String) -> Void)?
    var onCaseSensitiveChanged: ((Bool) -> Void)?
    var onReplaceExpandedChanged: ((Bool) -> Void)?
    var onFindNext: (() -> Void)?
    var onFindPrevious: (() -> Void)?
    var onReplaceCurrent: (() -> Void)?
    var onReplaceAll: (() -> Void)?
    var onDismiss: (() -> Void)?
    var reduceMotionProvider: (() -> Bool)?

    private(set) var isReplaceExpanded: Bool = false
    private(set) var isCaseSensitive: Bool = false
    private var heightConstraint: NSLayoutConstraint?
    private var themePalette: LeafThemePalette = LeafTheme.palette(for: .system)
    private let themeTintLayer = CALayer()

    var query: String {
        get { findField.stringValue }
        set {
            if findField.stringValue != newValue {
                findField.stringValue = newValue
            }
        }
    }

    var replacementText: String {
        get { replaceField.stringValue }
        set {
            if replaceField.stringValue != newValue {
                replaceField.stringValue = newValue
            }
        }
    }

    var preferredBarHeight: CGFloat {
        isReplaceExpanded ? Self.expandedHeight : Self.compactHeight
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .popover
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        layer?.masksToBounds = false
        themeTintLayer.cornerRadius = 10
        themeTintLayer.zPosition = -1
        layer?.addSublayer(themeTintLayer)
        shadow = {
            let s = NSShadow()
            s.shadowBlurRadius = 14
            s.shadowOffset = NSSize(width: 0, height: -4)
            s.shadowColor = NSColor.black.withAlphaComponent(0.14)
            return s
        }()

        setupControls()
        applyAppearanceColors()
        updateMatchStatus(currentIndex: nil, totalCount: 0, hasQuery: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        themeTintLayer.frame = bounds
        CATransaction.commit()
    }

    func applyAppearance(palette: LeafThemePalette) {
        themePalette = palette
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.applyAppearanceColors()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.applyAppearanceColors()
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if let textView = window?.firstResponder as? NSTextView, textView.hasMarkedText() {
            return
        }
        onDismiss?()
    }

    func clearFieldEditorUndoHistory() {
        findField.currentEditor()?.undoManager?.removeAllActions()
        replaceField.currentEditor()?.undoManager?.removeAllActions()
    }

    // MARK: - Public Controls API

    func setReplaceExpanded(_ expanded: Bool, animated: Bool = true) {
        guard isReplaceExpanded != expanded else { return }
        isReplaceExpanded = expanded
        updateToggleReplaceButtonAppearance()

        let targetHeight = preferredBarHeight
        let useAnimation = animated && !(reduceMotionProvider?() ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)

        if expanded {
            replaceRowContainer.isHidden = false
            findField.nextKeyView = replaceField
            replaceField.nextKeyView = findField
        } else {
            findField.nextKeyView = nil
            replaceField.nextKeyView = nil
        }

        if useAnimation {
            if expanded {
                replaceRowContainer.alphaValue = 0
            }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = Self.transitionDuration
                ctx.allowsImplicitAnimation = true
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                heightConstraint?.animator().constant = targetHeight
                replaceRowContainer.animator().alphaValue = expanded ? 1 : 0
                superview?.layoutSubtreeIfNeeded()
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if !self.isReplaceExpanded {
                        self.replaceRowContainer.isHidden = true
                        self.replaceRowContainer.alphaValue = 1
                    }
                }
            })
        } else {
            heightConstraint?.constant = targetHeight
            replaceRowContainer.alphaValue = 1
            replaceRowContainer.isHidden = !expanded
            superview?.layoutSubtreeIfNeeded()
        }
    }

    func setCaseSensitive(_ enabled: Bool) {
        guard isCaseSensitive != enabled else { return }
        isCaseSensitive = enabled
        updateCaseSensitiveAppearance()
    }

    func updateMatchStatus(currentIndex: Int?, totalCount: Int, hasQuery: Bool) {
        if !hasQuery {
            matchCountLabel.stringValue = ""
            matchCountLabel.isHidden = true
        } else if totalCount == 0 {
            matchCountLabel.stringValue = "0 / 0"
            matchCountLabel.textColor = .systemRed
            matchCountLabel.isHidden = false
        } else {
            let displayIndex = (currentIndex ?? 0) + 1
            matchCountLabel.stringValue = "\(displayIndex) / \(totalCount)"
            matchCountLabel.textColor = themePalette.secondaryText
            matchCountLabel.isHidden = false
        }

        let hasMatches = totalCount > 0
        previousButton.isEnabled = hasMatches
        nextButton.isEnabled = hasMatches
        replaceButton.isEnabled = hasMatches && currentIndex != nil
        replaceAllButton.isEnabled = hasMatches
    }

    func focusFindField(selectAll: Bool = true) {
        window?.makeFirstResponder(findField)
        if selectAll {
            findField.currentEditor()?.selectAll(nil)
        }
    }

    func focusReplaceField(selectAll: Bool = true) {
        window?.makeFirstResponder(replaceField)
        if selectAll {
            replaceField.currentEditor()?.selectAll(nil)
        }
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        if field === findField {
            onQueryChanged?(findField.stringValue)
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            guard !textView.hasMarkedText() else { return false }
            onDismiss?()
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            guard !textView.hasMarkedText() else { return false }
            let flags = NSApp.currentEvent?.modifierFlags.intersection([.shift, .command, .option, .control]) ?? []
            if control === findField {
                if flags.contains(.shift) {
                    onFindPrevious?()
                } else {
                    onFindNext?()
                }
                return true
            }
            if control === replaceField {
                onReplaceCurrent?()
                return true
            }
        }
        return false
    }

    // MARK: - Setup & Styling

    private func applyAppearanceColors() {
        layer?.borderColor = themePalette.border.cgColor
        themeTintLayer.backgroundColor = themePalette.preset == .system
            ? NSColor.clear.cgColor
            : themePalette.elevatedSurfaceBackground.withAlphaComponent(0.72).cgColor
        toggleReplaceButton.contentTintColor = themePalette.secondaryText
        previousButton.contentTintColor = themePalette.secondaryText
        nextButton.contentTintColor = themePalette.secondaryText
        closeButton.contentTintColor = themePalette.secondaryText
        if matchCountLabel.stringValue != "0 / 0" {
            matchCountLabel.textColor = themePalette.secondaryText
        }
        updateCaseSensitiveAppearance()
    }

    private func updateToggleReplaceButtonAppearance() {
        let symbol = isReplaceExpanded ? "chevron.down" : "chevron.right"
        toggleReplaceButton.image = NSImage(
            systemSymbolName: symbol,
            accessibilityDescription: isReplaceExpanded ? "收起替换栏" : "展开替换栏"
        )
        toggleReplaceButton.toolTip = isReplaceExpanded ? "收起替换栏" : "展开替换栏 (⌥⌘F)"
    }

    private func updateCaseSensitiveAppearance() {
        caseSensitiveButton.state = isCaseSensitive ? .on : .off
        caseSensitiveButton.contentTintColor = isCaseSensitive ? themePalette.accent : themePalette.secondaryText
        caseSensitiveButton.layer?.backgroundColor = isCaseSensitive
            ? themePalette.accent.withAlphaComponent(0.16).cgColor
            : NSColor.clear.cgColor
    }

    private func setupControls() {
        let findRow = NSView()
        findRow.translatesAutoresizingMaskIntoConstraints = false
        addSubview(findRow)

        toggleReplaceButton.translatesAutoresizingMaskIntoConstraints = false
        toggleReplaceButton.isBordered = false
        toggleReplaceButton.bezelStyle = .accessoryBarAction
        toggleReplaceButton.imagePosition = .imageOnly
        toggleReplaceButton.contentTintColor = .secondaryLabelColor
        toggleReplaceButton.target = self
        toggleReplaceButton.action = #selector(toggleReplaceClicked)
        toggleReplaceButton.setAccessibilityIdentifier("leaf.find.toggleReplace")
        updateToggleReplaceButtonAppearance()
        findRow.addSubview(toggleReplaceButton)

        findField.translatesAutoresizingMaskIntoConstraints = false
        findField.placeholderString = "查找"
        findField.font = NSFont.systemFont(ofSize: 13)
        findField.focusRingType = .default
        findField.bezelStyle = .roundedBezel
        findField.controlSize = .regular
        findField.usesSingleLineMode = true
        findField.cell?.isScrollable = true
        findField.delegate = self
        findField.setAccessibilityIdentifier("leaf.find.queryField")
        findRow.addSubview(findField)

        matchCountLabel.translatesAutoresizingMaskIntoConstraints = false
        matchCountLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        matchCountLabel.textColor = .secondaryLabelColor
        matchCountLabel.alignment = .right
        matchCountLabel.setContentHuggingPriority(.required, for: .horizontal)
        matchCountLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        matchCountLabel.setAccessibilityIdentifier("leaf.find.matchCount")
        findRow.addSubview(matchCountLabel)

        caseSensitiveButton.translatesAutoresizingMaskIntoConstraints = false
        caseSensitiveButton.setButtonType(.toggle)
        caseSensitiveButton.isBordered = false
        caseSensitiveButton.title = "Aa"
        caseSensitiveButton.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        caseSensitiveButton.toolTip = "区分大小写"
        caseSensitiveButton.wantsLayer = true
        caseSensitiveButton.layer?.cornerRadius = 5
        caseSensitiveButton.target = self
        caseSensitiveButton.action = #selector(caseSensitiveToggled)
        caseSensitiveButton.setAccessibilityIdentifier("leaf.find.caseSensitive")
        findRow.addSubview(caseSensitiveButton)

        previousButton.translatesAutoresizingMaskIntoConstraints = false
        previousButton.isBordered = false
        previousButton.bezelStyle = .accessoryBarAction
        previousButton.image = NSImage(systemSymbolName: "chevron.up", accessibilityDescription: "上一个")
        previousButton.imagePosition = .imageOnly
        previousButton.contentTintColor = .secondaryLabelColor
        previousButton.toolTip = "上一个 (⇧⌘G)"
        previousButton.target = self
        previousButton.action = #selector(previousClicked)
        previousButton.setAccessibilityIdentifier("leaf.find.previous")
        findRow.addSubview(previousButton)

        nextButton.translatesAutoresizingMaskIntoConstraints = false
        nextButton.isBordered = false
        nextButton.bezelStyle = .accessoryBarAction
        nextButton.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "下一个")
        nextButton.imagePosition = .imageOnly
        nextButton.contentTintColor = .secondaryLabelColor
        nextButton.toolTip = "下一个 (⌘G)"
        nextButton.target = self
        nextButton.action = #selector(nextClicked)
        nextButton.setAccessibilityIdentifier("leaf.find.next")
        findRow.addSubview(nextButton)

        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.isBordered = false
        closeButton.bezelStyle = .accessoryBarAction
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭")
        closeButton.imagePosition = .imageOnly
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.toolTip = "关闭 (Esc)"
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        closeButton.setAccessibilityIdentifier("leaf.find.close")
        findRow.addSubview(closeButton)

        replaceRowContainer.translatesAutoresizingMaskIntoConstraints = false
        replaceRowContainer.wantsLayer = true
        replaceRowContainer.isHidden = true
        addSubview(replaceRowContainer)

        replaceField.translatesAutoresizingMaskIntoConstraints = false
        replaceField.placeholderString = "替换为"
        replaceField.font = NSFont.systemFont(ofSize: 13)
        replaceField.focusRingType = .default
        replaceField.bezelStyle = .roundedBezel
        replaceField.controlSize = .regular
        replaceField.usesSingleLineMode = true
        replaceField.cell?.isScrollable = true
        replaceField.delegate = self
        replaceField.setAccessibilityIdentifier("leaf.find.replaceField")
        replaceRowContainer.addSubview(replaceField)

        replaceButton.translatesAutoresizingMaskIntoConstraints = false
        replaceButton.bezelStyle = .rounded
        replaceButton.controlSize = .small
        replaceButton.target = self
        replaceButton.action = #selector(replaceCurrentClicked)
        replaceButton.setAccessibilityIdentifier("leaf.find.replaceOne")
        replaceRowContainer.addSubview(replaceButton)

        replaceAllButton.translatesAutoresizingMaskIntoConstraints = false
        replaceAllButton.bezelStyle = .rounded
        replaceAllButton.controlSize = .small
        replaceAllButton.target = self
        replaceAllButton.action = #selector(replaceAllClicked)
        replaceAllButton.setAccessibilityIdentifier("leaf.find.replaceAll")
        replaceRowContainer.addSubview(replaceAllButton)

        let hConstraint = heightAnchor.constraint(equalToConstant: Self.compactHeight)
        heightConstraint = hConstraint

        NSLayoutConstraint.activate([
            hConstraint,

            findRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            findRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            findRow.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            findRow.heightAnchor.constraint(equalToConstant: 32),

            toggleReplaceButton.leadingAnchor.constraint(equalTo: findRow.leadingAnchor),
            toggleReplaceButton.centerYAnchor.constraint(equalTo: findRow.centerYAnchor),
            toggleReplaceButton.widthAnchor.constraint(equalToConstant: 20),
            toggleReplaceButton.heightAnchor.constraint(equalToConstant: 22),

            findField.leadingAnchor.constraint(equalTo: toggleReplaceButton.trailingAnchor, constant: 4),
            findField.centerYAnchor.constraint(equalTo: findRow.centerYAnchor),
            findField.heightAnchor.constraint(equalToConstant: 24),

            matchCountLabel.leadingAnchor.constraint(equalTo: findField.trailingAnchor, constant: 6),
            matchCountLabel.centerYAnchor.constraint(equalTo: findRow.centerYAnchor),

            caseSensitiveButton.leadingAnchor.constraint(equalTo: matchCountLabel.trailingAnchor, constant: 6),
            caseSensitiveButton.centerYAnchor.constraint(equalTo: findRow.centerYAnchor),
            caseSensitiveButton.widthAnchor.constraint(equalToConstant: 26),
            caseSensitiveButton.heightAnchor.constraint(equalToConstant: 22),

            previousButton.leadingAnchor.constraint(equalTo: caseSensitiveButton.trailingAnchor, constant: 4),
            previousButton.centerYAnchor.constraint(equalTo: findRow.centerYAnchor),
            previousButton.widthAnchor.constraint(equalToConstant: 22),
            previousButton.heightAnchor.constraint(equalToConstant: 22),

            nextButton.leadingAnchor.constraint(equalTo: previousButton.trailingAnchor, constant: 2),
            nextButton.centerYAnchor.constraint(equalTo: findRow.centerYAnchor),
            nextButton.widthAnchor.constraint(equalToConstant: 22),
            nextButton.heightAnchor.constraint(equalToConstant: 22),

            closeButton.leadingAnchor.constraint(equalTo: nextButton.trailingAnchor, constant: 4),
            closeButton.trailingAnchor.constraint(equalTo: findRow.trailingAnchor),
            closeButton.centerYAnchor.constraint(equalTo: findRow.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 22),
            closeButton.heightAnchor.constraint(equalToConstant: 22),

            replaceRowContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            replaceRowContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            replaceRowContainer.topAnchor.constraint(equalTo: findRow.bottomAnchor, constant: 4),
            replaceRowContainer.heightAnchor.constraint(equalToConstant: 32),

            replaceField.leadingAnchor.constraint(equalTo: findField.leadingAnchor),
            replaceField.centerYAnchor.constraint(equalTo: replaceRowContainer.centerYAnchor),
            replaceField.heightAnchor.constraint(equalToConstant: 24),

            replaceButton.leadingAnchor.constraint(equalTo: replaceField.trailingAnchor, constant: 6),
            replaceButton.centerYAnchor.constraint(equalTo: replaceRowContainer.centerYAnchor),

            replaceAllButton.leadingAnchor.constraint(equalTo: replaceButton.trailingAnchor, constant: 6),
            replaceAllButton.trailingAnchor.constraint(equalTo: replaceRowContainer.trailingAnchor),
            replaceAllButton.centerYAnchor.constraint(equalTo: replaceRowContainer.centerYAnchor)
        ])
    }

    // MARK: - Actions

    @objc private func toggleReplaceClicked() {
        let next = !isReplaceExpanded
        setReplaceExpanded(next, animated: true)
        onReplaceExpandedChanged?(next)
        if next {
            focusReplaceField(selectAll: true)
        }
    }

    @objc private func caseSensitiveToggled() {
        isCaseSensitive = (caseSensitiveButton.state == .on)
        updateCaseSensitiveAppearance()
        onCaseSensitiveChanged?(isCaseSensitive)
    }

    @objc private func previousClicked() {
        onFindPrevious?()
    }

    @objc private func nextClicked() {
        onFindNext?()
    }

    @objc private func closeClicked() {
        onDismiss?()
    }

    @objc private func replaceCurrentClicked() {
        onReplaceCurrent?()
    }

    @objc private func replaceAllClicked() {
        onReplaceAll?()
    }
}
