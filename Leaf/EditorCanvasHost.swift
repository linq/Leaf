import AppKit
import LeafCore
import SwiftUI

private final class FlippedCanvasDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// Native AppKit hybrid canvas host projecting EditorSession's Flow Segments into TextKit 2 views.
final class EditorCanvasHost: NSView, NSPopoverDelegate {
    let session: EditorSession
    var onUserEdit: (() -> Void)?
    var urlOpener: (URL) -> Bool = { NSWorkspace.shared.open($0) }

    private struct ActiveLinkPopover {
        let popover: NSPopover
        let model: LinkPopoverModel
        let anchorRect: NSRect
        weak var anchorTextView: FlowTextView?
    }

    private let scrollView = NSScrollView()
    private let documentContainer = FlippedCanvasDocumentView()
    private let stackView = NSStackView()
    private(set) var flowTextViews: [FlowTextView] = []
    private var linkPopoverSession: ActiveLinkPopover?

    var activeLinkPopover: NSPopover? { linkPopoverSession?.popover }
    var activeLinkPopoverModel: LinkPopoverModel? { linkPopoverSession?.model }
    var activeLinkAnchorRect: NSRect? { linkPopoverSession?.anchorRect }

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
        view.onTypingStyleQuery = { [weak self] in
            self?.session.currentTypingStyle ?? .plain
        }
        view.onResolveLinkAtPosition = { [weak self] position in
            self?.session.link(at: position, includeTrailingEdge: false)
        }
        view.onOpenLinkPopover = { [weak self, weak view] link, anchorRect in
            guard let self, let view else { return }
            self.presentLinkPopover(for: link, anchorRect: anchorRect, in: view)
        }
        view.onRequestLinkPopover = { [weak self] in
            self?.presentLinkPopoverForCurrentSelection()
        }
        return view
    }

    @objc func editLink(_ sender: Any?) {
        presentLinkPopoverForCurrentSelection()
    }

    @discardableResult
    func presentLinkPopoverForCurrentSelection() -> Bool {
        guard session.mode == .rendered else { return false }
        guard let selection = session.selection ?? session.blocks.first.map({
            DocumentSelection.collapsed(at: DocumentPosition(blockID: $0.id, utf16Offset: 0))
        }) else {
            return false
        }

        // Only single-block non-rawMarkdown selections are eligible for inline links.
        guard selection.anchor.blockID == selection.focus.blockID,
              let block = session.blocks.first(where: { $0.id == selection.focus.blockID }),
              block.kind != .rawMarkdown,
              let flowView = flowTextView(containing: selection.focus.blockID) else {
            return false
        }

        if let existing = session.link(in: selection) {
            let rect = flowView.boundingRect(for: existing.selection)
            presentLinkPopover(for: existing, anchorRect: rect, in: flowView)
            return true
        }

        let selectedText = session.plainText(in: selection)
        let model = LinkPopoverModel(
            targetSelection: selection,
            isEditingExistingLink: false,
            text: selectedText,
            destination: "",
            documentURL: session.documentURL
        )
        let rect = flowView.boundingRect(for: selection)
        presentLinkPopover(model: model, anchorRect: rect, in: flowView)
        return true
    }

    func dismissLinkPopover() {
        let existing = clearLinkPopoverState(restoreFocus: true)
        if let existing, existing.isShown {
            existing.performClose(nil)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPopover, closed === linkPopoverSession?.popover else {
            return
        }
        _ = clearLinkPopoverState(restoreFocus: true)
    }

    private func clearLinkPopoverState(restoreFocus: Bool) -> NSPopover? {
        guard let current = linkPopoverSession else { return nil }
        linkPopoverSession = nil
        if restoreFocus, let restoreView = current.anchorTextView, let window = restoreView.window {
            window.makeFirstResponder(restoreView)
        }
        return current.popover
    }

    private func flowTextView(containing blockID: BlockID) -> FlowTextView? {
        flowTextViews.first { view in
            view.currentSegment.blocks.contains { $0.id == blockID }
        }
    }

    private func presentLinkPopover(for link: InlineLink, anchorRect: NSRect, in flowView: FlowTextView) {
        let model = LinkPopoverModel(
            targetSelection: link.selection,
            isEditingExistingLink: true,
            text: link.text,
            destination: link.destination,
            documentURL: session.documentURL
        )
        presentLinkPopover(model: model, anchorRect: anchorRect, in: flowView)
    }

    private func presentLinkPopover(model: LinkPopoverModel, anchorRect: NSRect, in flowView: FlowTextView) {
        dismissLinkPopover()

        model.onSave = { [weak self, weak model] text, destination in
            guard let self, let model else { return }
            let caret = self.session.setLink(
                in: model.targetSelection,
                text: text,
                destination: destination
            )
            self.dismissLinkPopover()
            self.reloadFromSession(caretPosition: caret)
            self.onUserEdit?()
        }
        model.onRemove = { [weak self, weak model] in
            guard let self, let model else { return }
            let caret = self.session.removeLink(in: model.targetSelection)
            self.dismissLinkPopover()
            self.reloadFromSession(caretPosition: caret)
            self.onUserEdit?()
        }
        model.onOpen = { [weak self] url in
            guard let self else { return }
            _ = self.urlOpener(url)
            self.dismissLinkPopover()
        }
        model.onCancel = { [weak self] in
            self?.dismissLinkPopover()
        }

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: LinkPopoverView(model: model))

        linkPopoverSession = ActiveLinkPopover(
            popover: popover,
            model: model,
            anchorRect: anchorRect,
            anchorTextView: flowView
        )

        if flowView.window != nil {
            popover.show(relativeTo: anchorRect, of: flowView, preferredEdge: .maxY)
        }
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
