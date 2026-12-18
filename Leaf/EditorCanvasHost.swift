import AppKit
import LeafCore

private final class FlippedCanvasDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// Native AppKit hybrid canvas host projecting EditorSession's Flow Segments into TextKit 2 views.
final class EditorCanvasHost: NSView {
    let session: EditorSession
    var onUserEdit: (() -> Void)?

    private let scrollView = NSScrollView()
    private let documentContainer = FlippedCanvasDocumentView()
    private let stackView = NSStackView()
    private(set) var flowTextViews: [FlowTextView] = []

    private let horizontalMargin: CGFloat = 56
    private let maxReadingWidth: CGFloat = 720
    private let verticalPadding: CGFloat = 48

    init(session: EditorSession, onUserEdit: (() -> Void)? = nil) {
        self.session = session
        self.onUserEdit = onUserEdit
        super.init(frame: NSRect(x: 0, y: 0, width: 880, height: 680))
        wantsLayer = true
        layer?.backgroundColor = NSColor.textBackgroundColor.cgColor

        configureScrollView()
        reloadFromSession()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        }
    }

    override func layout() {
        super.layout()
        updateDocumentContainerLayout()
    }

    func reloadFromSession(caretPosition: DocumentPosition? = nil) {
        let projection = session.canvasProjection
        let segments: [FlowSegment] = projection.items.compactMap { item in
            switch item {
            case .flowSegment(let segment):
                return segment
            }
        }

        if flowTextViews.count == segments.count && zip(flowTextViews, segments).allSatisfy({ $0.segmentID == $1.id }) {
            for (view, segment) in zip(flowTextViews, segments) {
                view.apply(segment: segment, caretPosition: caretPosition)
            }
        } else {
            for view in flowTextViews {
                stackView.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
            flowTextViews = segments.map { makeFlowTextView(for: $0) }
            for view in flowTextViews {
                stackView.addArrangedSubview(view)
                view.widthAnchor.constraint(equalTo: stackView.widthAnchor).isActive = true
            }
            if let caretPosition, let first = flowTextViews.first, let segment = segments.first {
                first.apply(segment: segment, caretPosition: caretPosition)
            }
        }

        updateDocumentContainerLayout()
    }

    private func configureScrollView() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        addSubview(scrollView)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = 12
        stackView.translatesAutoresizingMaskIntoConstraints = true

        documentContainer.addSubview(stackView)
        scrollView.documentView = documentContainer
    }

    private func makeFlowTextView(for segment: FlowSegment) -> FlowTextView {
        let view = FlowTextView(segment: segment)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.onSelectionChanged = { [weak self] selection in
            self?.session.setSelection(selection)
        }
        view.onReplaceText = { [weak self] selection, replacement in
            guard let self else { return selection.focus }
            let caret = self.session.replaceText(in: selection, with: replacement)
            self.reloadFromSession(caretPosition: caret)
            self.onUserEdit?()
            return caret
        }
        view.onInsertParagraphBreak = { [weak self] position in
            guard let self else { return position }
            let caret = self.session.insertParagraphBreak(at: position)
            self.reloadFromSession(caretPosition: caret)
            self.onUserEdit?()
            return caret
        }
        view.onDeleteBackward = { [weak self] position in
            guard let self else { return position }
            let hadBlocks = self.session.blocks
            let caret = self.session.deleteBackward(at: position)
            if self.session.blocks != hadBlocks {
                self.reloadFromSession(caretPosition: caret)
                self.onUserEdit?()
            }
            return caret
        }
        view.onComposingChanged = { [weak self] composing in
            self?.session.setComposing(composing)
        }
        view.onIndentBlock = { [weak self] blockID in
            self?.performBlockAction { $0.indentBlock(at: blockID) } ?? false
        }
        view.onOutdentBlock = { [weak self] blockID in
            self?.performBlockAction { $0.outdentBlock(at: blockID) } ?? false
        }
        view.onToggleTaskItem = { [weak self] blockID in
            self?.performBlockAction { $0.toggleTaskItem(at: blockID) } ?? false
        }
        return view
    }

    private func performBlockAction(_ action: (EditorSession) -> Bool) -> Bool {
        let hadBlocks = session.blocks
        let caret = session.selection?.focus
        let handled = action(session)
        if session.blocks != hadBlocks {
            reloadFromSession(caretPosition: caret)
            onUserEdit?()
        }
        return handled
    }

    private func updateDocumentContainerLayout() {
        let viewportWidth = max(320, scrollView.contentSize.width > 0 ? scrollView.contentSize.width : bounds.width)
        let contentWidth = min(maxReadingWidth, max(240, viewportWidth - horizontalMargin * 2))
        let originX = floor((viewportWidth - contentWidth) / 2)

        for view in flowTextViews {
            view.textContainer?.size = NSSize(width: contentWidth, height: .greatestFiniteMagnitude)
            view.invalidateIntrinsicContentSize()
        }

        let totalStackHeight = flowTextViews.reduce(CGFloat(0)) { partial, view in
            partial + view.intrinsicContentSize.height
        } + CGFloat(max(0, flowTextViews.count - 1)) * stackView.spacing

        let minHeight = max(scrollView.contentSize.height, bounds.height)
        let documentHeight = max(minHeight, totalStackHeight + verticalPadding * 2)

        documentContainer.frame = NSRect(x: 0, y: 0, width: viewportWidth, height: documentHeight)
        stackView.frame = NSRect(x: originX, y: verticalPadding, width: contentWidth, height: totalStackHeight)
        stackView.layoutSubtreeIfNeeded()
    }
}
