import AppKit
import LeafCore

final class SourceModeTextView: NSTextView {
    var onComposingChanged: ((Bool) -> Void)?
    var onCompositionCommitted: (() -> Void)?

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
}

/// Plain-text Markdown source editor for Source Mode with lightweight pure-Swift lexical coloring.
final class SourceModeEditorView: NSView, NSTextViewDelegate {
    let scrollView = NSScrollView()
    let textView: SourceModeTextView

    var onSourceTextChanged: ((String) -> Void)?
    var onComposingChanged: ((Bool) -> Void)?
    var onViewportOrSelectionChanged: ((Int, Bool) -> Void)?
    var highlightSpansProvider: (() -> [SyntaxHighlightSpan])?

    private let sourceFont = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
    private let sourceBoldFont = NSFont.monospacedSystemFont(ofSize: 14, weight: .semibold)
    private let lineHeight: CGFloat = 22
    private let horizontalMargin: CGFloat = 56
    private let maxReadingWidth: CGFloat = 720
    private let verticalPadding: CGFloat = 48

    private var isApplyingProgrammaticUpdate = false
    private var isProgrammaticScrolling = false
    private var lastCommittedText: String = ""

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: NSSize(width: 720, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = true
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)
        storage.addLayoutManager(layoutManager)
        self.textView = SourceModeTextView(frame: .zero, textContainer: textContainer)

        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.textBackgroundColor.cgColor

        configureScrollViewAndTextView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
            if !self.textView.hasMarkedText() {
                self.applySyntaxHighlighting()
            }
        }
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        updateTextContainerGeometry()
    }

    var currentScrollOrigin: NSPoint {
        scrollView.contentView.bounds.origin
    }

    var currentSelectedRange: NSRange {
        textView.selectedRange()
    }

    func loadSourceText(_ text: String, preservingScrollAndSelection: Bool = false) {
        let savedScroll = currentScrollOrigin
        let savedRange = currentSelectedRange

        isApplyingProgrammaticUpdate = true
        defer { isApplyingProgrammaticUpdate = false }

        lastCommittedText = text
        textView.textStorage?.setAttributedString(
            NSAttributedString(string: text, attributes: baseAttributes())
        )
        applySyntaxHighlighting()
        textView.typingAttributes = baseAttributes()

        if preservingScrollAndSelection {
            restoreSelectedRange(savedRange)
            restoreScrollOrigin(savedScroll)
        } else {
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            restoreScrollOrigin(.zero)
        }
    }

    func restoreSelectedRange(_ range: NSRange) {
        let totalLen = (textView.string as NSString).length
        let loc = max(0, min(range.location, totalLen))
        let len = max(0, min(range.length, totalLen - loc))
        textView.setSelectedRange(NSRange(location: loc, length: len))
    }

    func restoreScrollOrigin(_ origin: NSPoint) {
        if let lm = textView.layoutManager, let tc = textView.textContainer {
            lm.ensureLayout(for: tc)
            textView.sizeToFit()
        }
        let docHeight = textView.frame.height
        let visibleHeight = scrollView.contentSize.height
        let maxY = max(0, docHeight - visibleHeight)
        let clampedY = max(0, min(origin.y, maxY))
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: clampedY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    func scrollToUTF16Offset(
        _ utf16Offset: Int,
        animated: Bool,
        duration: TimeInterval = 0.15,
        onComplete: (@MainActor () -> Void)? = nil
    ) {
        let totalLen = (textView.string as NSString).length
        let clamped = max(0, min(utf16Offset, totalLen))
        var targetY: CGFloat = 0

        if totalLen > 0, let lm = textView.layoutManager, let tc = textView.textContainer {
            lm.ensureLayout(for: tc)
            textView.sizeToFit()
            let glyphCount = lm.numberOfGlyphs
            if glyphCount > 0 {
                let charIdx = min(clamped, totalLen - 1)
                let glyphIndex = min(lm.glyphIndexForCharacter(at: charIdx), glyphCount - 1)
                var lineRect = lm.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
                lineRect.origin.y += textView.textContainerOrigin.y
                let docHeight = textView.frame.height
                let visibleHeight = scrollView.contentSize.height
                let maxY = max(0, docHeight - visibleHeight)
                targetY = max(0, min(lineRect.minY - 36, maxY))
            }
        }

        isProgrammaticScrolling = true
        textView.setSelectedRange(NSRange(location: clamped, length: 0))
        window?.makeFirstResponder(textView)

        EditorCanvasHost.scrollClipView(
            of: scrollView,
            toY: targetY,
            animated: animated,
            duration: duration
        ) { [weak self] in
            self?.isProgrammaticScrolling = false
            onComplete?()
        }
    }

    func visibleTopUTF16Offset() -> Int {
        let totalLen = (textView.string as NSString).length
        guard totalLen > 0,
              let lm = textView.layoutManager,
              let tc = textView.textContainer else {
            return 0
        }
        lm.ensureLayout(for: tc)
        let glyphCount = lm.numberOfGlyphs
        guard glyphCount > 0 else { return 0 }

        let probeY = max(0, scrollView.contentView.bounds.minY + 48 - textView.textContainerOrigin.y)
        let probePoint = NSPoint(x: 0, y: probeY)
        let glyphIndex = min(
            lm.glyphIndex(for: probePoint, in: tc, fractionOfDistanceThroughGlyph: nil),
            glyphCount - 1
        )
        return lm.characterIndexForGlyph(at: glyphIndex)
    }

    var isScrolledToBottom: Bool {
        let maxY = max(0, textView.frame.height - scrollView.contentSize.height)
        return maxY > 1 && scrollView.contentView.bounds.minY >= maxY - 2
    }

    func applySyntaxHighlighting() {
        guard let storage = textView.textStorage else { return }
        let text = textView.string
        let totalLen = storage.length
        guard totalLen > 0 else {
            textView.typingAttributes = baseAttributes()
            return
        }

        let previousFlag = isApplyingProgrammaticUpdate
        isApplyingProgrammaticUpdate = true
        defer { isApplyingProgrammaticUpdate = previousFlag }

        let base = baseAttributes()
        let spans = highlightSpansProvider?() ?? SyntaxHighlighter.highlight(code: text, language: .markdown)

        storage.beginEditing()
        storage.setAttributes(base, range: NSRange(location: 0, length: totalLen))
        for span in spans {
            let range = NSRange(location: span.utf16Range.lowerBound, length: span.utf16Range.count)
            guard range.location >= 0, NSMaxRange(range) <= totalLen else { continue }
            storage.addAttribute(.foregroundColor, value: SyntaxTokenColors.color(for: span.kind), range: range)
            if span.kind == .keyword {
                storage.addAttribute(.font, value: sourceBoldFont, range: range)
            }
        }
        storage.endEditing()
        textView.typingAttributes = base
    }

    // MARK: - NSTextViewDelegate

    func textDidChange(_ notification: Notification) {
        guard !isApplyingProgrammaticUpdate else { return }
        if textView.hasMarkedText() { return }
        commitCurrentTextIfChanged()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !isApplyingProgrammaticUpdate, !isProgrammaticScrolling else { return }
        onViewportOrSelectionChanged?(textView.selectedRange().location, false)
    }

    @objc private func handleSourceScrollBoundsDidChange(_ notification: Notification) {
        guard !isApplyingProgrammaticUpdate, !isProgrammaticScrolling else { return }
        onViewportOrSelectionChanged?(visibleTopUTF16Offset(), isScrolledToBottom)
    }

    private func commitCurrentTextIfChanged() {
        let current = textView.string
        if current != lastCommittedText {
            lastCommittedText = current
            onSourceTextChanged?(current)
        }
        applySyntaxHighlighting()
    }

    // MARK: - Setup & Layout

    private func configureScrollViewAndTextView() {
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        addSubview(scrollView)

        textView.delegate = self
        textView.isRichText = false
        textView.isEditable = true
        textView.isSelectable = true
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.autoresizingMask = [.width]
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.insertionPointColor = .labelColor
        textView.typingAttributes = baseAttributes()

        textView.onComposingChanged = { [weak self] composing in
            self?.onComposingChanged?(composing)
        }
        textView.onCompositionCommitted = { [weak self] in
            guard let self, !self.isApplyingProgrammaticUpdate else { return }
            self.commitCurrentTextIfChanged()
        }

        scrollView.documentView = textView
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSourceScrollBoundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        updateTextContainerGeometry()
    }

    private func updateTextContainerGeometry() {
        let viewportWidth = max(320, scrollView.contentSize.width > 0 ? scrollView.contentSize.width : bounds.width)
        let contentWidth = min(maxReadingWidth, max(240, viewportWidth - horizontalMargin * 2))
        let horizontalInset = max(horizontalMargin, floor((viewportWidth - contentWidth) / 2))
        textView.textContainerInset = NSSize(width: horizontalInset, height: verticalPadding)
        let minHeight = max(scrollView.contentSize.height, bounds.height)
        textView.minSize = NSSize(width: viewportWidth, height: minHeight)
        if abs(textView.frame.width - viewportWidth) > 0.5 {
            textView.frame.size.width = viewportWidth
        }
        textView.textContainer?.containerSize = NSSize(width: contentWidth, height: CGFloat.greatestFiniteMagnitude)
    }

    private func baseAttributes() -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        return [
            .font: sourceFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style
        ]
    }
}
