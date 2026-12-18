import AppKit
import LeafCore
import QuartzCore
import SwiftUI

private final class FlippedCanvasDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// Native AppKit hybrid canvas host projecting EditorSession's Flow Segments and Heavy Blocks
/// into TextKit 2 views and standalone native Heavy Block views with 150ms interruptible Core Animation.
final class EditorCanvasHost: NSView, NSPopoverDelegate {
    let session: EditorSession
    var onUserEdit: (() -> Void)?
    var urlOpener: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    /// Test hook to force Reduce Motion on or off; when `nil`, follows macOS accessibility setting.
    var reduceMotionOverride: Bool?

    private struct ActiveLinkPopover {
        let popover: NSPopover
        let model: LinkPopoverModel
        let anchorRect: NSRect
        weak var anchorView: NSView?
    }

    private let scrollView = NSScrollView()
    private let documentContainer = FlippedCanvasDocumentView()
    private(set) var canvasItems: [CanvasItem] = []
    private var mountedViews: [UUID: NSView] = [:]
    private(set) var lastLayoutUsedAnimation: Bool = false
    private(set) var lastAnimationDuration: TimeInterval = 0
    private var linkPopoverSession: ActiveLinkPopover?

    var flowTextViews: [FlowTextView] { mountedViewsInOrder(as: FlowTextView.self) }
    var codeBlockViews: [CodeBlockView] { mountedViewsInOrder(as: CodeBlockView.self) }
    var thematicBreakViews: [ThematicBreakView] { mountedViewsInOrder(as: ThematicBreakView.self) }
    var tableBlockViews: [TableBlockView] { mountedViewsInOrder(as: TableBlockView.self) }

    private func mountedViewsInOrder<T: NSView>(as type: T.Type) -> [T] {
        canvasItems.compactMap { mountedViews[$0.id] as? T }
    }

    var initialFocusView: NSView? {
        guard let firstItem = canvasItems.first, let view = mountedViews[firstItem.id] else {
            return nil
        }
        if let flow = view as? FlowTextView {
            return flow
        }
        if let heavy = view as? HeavyBlockViewProtocol {
            return heavy.focusableResponderView
        }
        return view
    }

    var activeLinkPopover: NSPopover? { linkPopoverSession?.popover }
    var activeLinkPopoverModel: LinkPopoverModel? { linkPopoverSession?.model }
    var activeLinkAnchorRect: NSRect? { linkPopoverSession?.anchorRect }

    private let horizontalMargin: CGFloat = 56
    private let maxReadingWidth: CGFloat = 720
    private let verticalPadding: CGFloat = 48
    private let segmentGap: CGFloat = 14
    static let transitionDuration: TimeInterval = 0.15

    init(session: EditorSession, onUserEdit: (() -> Void)? = nil) {
        self.session = session
        self.onUserEdit = onUserEdit
        super.init(frame: NSRect(x: 0, y: 0, width: 880, height: 680))
        wantsLayer = true
        layer?.backgroundColor = NSColor.textBackgroundColor.cgColor

        configureScrollView()
        reloadFromSession(caretPosition: session.selection?.focus, animated: false)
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
        layoutCanvasItems(animated: false, newlyInserted: [])
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.isCommandOptionT,
           let first = window?.firstResponder as? NSView,
           first.isDescendant(of: self) {
            if let textView = first as? NSTextView, textView.hasMarkedText() {
                return super.performKeyEquivalent(with: event)
            }
            insertTable(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    @objc func insertTable(_ sender: Any?) {
        guard session.mode == .rendered, !session.isComposing else { return }
        let tableID = session.insertTable()
        reloadFromSession(
            caretPosition: DocumentPosition(blockID: tableID, utf16Offset: 0),
            animated: true
        )
        onUserEdit?()
    }

    func reloadFromSession(caretPosition: DocumentPosition? = nil, animated: Bool = false) {
        let previousIDs = canvasItems.map(\.id)
        let newItems = session.canvasProjection.items
        let newIDSet = Set(newItems.map(\.id))

        // Remove views whose CanvasItem no longer exists.
        for (id, view) in mountedViews where !newIDSet.contains(id) {
            view.removeFromSuperview()
            mountedViews.removeValue(forKey: id)
        }

        var newlyInserted: [NSView] = []
        for item in newItems {
            switch item {
            case .flowSegment(let segment):
                let targetCaret: DocumentPosition? = caretPosition.flatMap { pos in
                    segment.blocks.contains(where: { $0.id == pos.blockID }) ? pos : nil
                }
                if let existing = mountedViews[segment.id] as? FlowTextView {
                    existing.apply(segment: segment, caretPosition: targetCaret)
                } else {
                    let flowView = makeFlowTextView(for: segment)
                    documentContainer.addSubview(flowView)
                    mountedViews[segment.id] = flowView
                    newlyInserted.append(flowView)
                    if let targetCaret {
                        flowView.apply(segment: segment, caretPosition: targetCaret)
                    }
                }

            case .heavyBlock(let block):
                if let existing = mountedViews[block.id.rawValue] as? HeavyBlockViewProtocol {
                    existing.update(with: block)
                } else if let heavyView = makeHeavyBlockView(for: block) {
                    documentContainer.addSubview(heavyView)
                    mountedViews[block.id.rawValue] = heavyView
                    newlyInserted.append(heavyView)
                }
            }
        }

        canvasItems = newItems
        let structureChanged = previousIDs != newItems.map(\.id)
        let shouldAnimate = animated || (!previousIDs.isEmpty && (structureChanged || hasMountedHeightChange()))
        layoutCanvasItems(animated: shouldAnimate, newlyInserted: newlyInserted)

        if let caretPosition {
            focusPositionIfNeeded(caretPosition, forceResponderTransfer: structureChanged)
        }
    }

    // MARK: - Scroll View Setup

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

        scrollView.documentView = documentContainer
    }

    // MARK: - View Factories

    private func makeFlowTextView(for segment: FlowSegment) -> FlowTextView {
        let view = FlowTextView(segment: segment)
        view.translatesAutoresizingMaskIntoConstraints = true
        view.onSelectionChanged = { [weak self] selection in
            self?.session.setSelection(selection)
        }
        view.onReplaceText = { [weak self] selection, replacement in
            guard let self else { return selection.focus }
            let caret = self.session.replaceText(in: selection, with: replacement)
            self.reloadFromSession(caretPosition: caret, animated: false)
            self.onUserEdit?()
            return caret
        }
        view.onInsertParagraphBreak = { [weak self] position in
            guard let self else { return position }
            let oldCount = self.canvasItems.count
            let caret = self.session.insertParagraphBreak(at: position)
            let splitOccurred = self.session.canvasProjection.items.count != oldCount
            self.reloadFromSession(caretPosition: caret, animated: splitOccurred)
            self.onUserEdit?()
            return caret
        }
        view.onDeleteBackward = { [weak self] position in
            guard let self else { return position }
            let hadBlocks = self.session.blocks
            let oldCount = self.canvasItems.count
            let caret = self.session.deleteBackward(at: position)
            if self.session.blocks != hadBlocks || self.session.selection?.focus != position {
                let merged = self.session.canvasProjection.items.count != oldCount
                self.reloadFromSession(caretPosition: caret, animated: merged)
                if self.session.blocks != hadBlocks {
                    self.onUserEdit?()
                }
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
        view.onNavigateOut = { [weak self, weak view] direction in
            guard let self, let view else { return false }
            return self.navigate(fromItemID: view.segmentID, direction: direction)
        }
        return view
    }

    private func makeHeavyBlockView(for block: Block) -> NSView? {
        switch block.kind {
        case .thematicBreak:
            let hrView = ThematicBreakView(block: block)
            hrView.onDeleteBlock = { [weak self] blockID in
                self?.deleteHeavyBlock(blockID)
            }
            hrView.onExitBelow = { [weak self] blockID in
                self?.exitHeavyBlockBelow(blockID)
            }
            hrView.onNavigateOut = { [weak self] blockID, direction in
                self?.navigate(fromItemID: blockID.rawValue, direction: direction) ?? false
            }
            hrView.onFocusGained = { [weak self] blockID in
                self?.session.setSelection(.collapsed(at: DocumentPosition(blockID: blockID, utf16Offset: 0)))
            }
            return hrView

        case .codeBlock:
            let codeView = CodeBlockView(block: block)
            codeView.onCodeChanged = { [weak self] blockID, code in
                guard let self else { return }
                self.session.updateCodeBlock(at: blockID, code: code)
                self.onUserEdit?()
            }
            codeView.onLanguageChanged = { [weak self] blockID, language in
                guard let self else { return }
                self.session.setCodeBlockLanguage(language, at: blockID)
                self.onUserEdit?()
            }
            codeView.onDeleteBlock = { [weak self] blockID in
                self?.deleteHeavyBlock(blockID)
            }
            codeView.onExitBelow = { [weak self] blockID in
                self?.exitHeavyBlockBelow(blockID)
            }
            codeView.onNavigateOut = { [weak self] blockID, direction in
                self?.navigate(fromItemID: blockID.rawValue, direction: direction) ?? false
            }
            codeView.onFocusGained = { [weak self] blockID in
                guard let self else { return }
                let range = (self.mountedViews[blockID.rawValue] as? CodeBlockView)?.codeTextView.selectedRange() ?? NSRange(location: 0, length: 0)
                self.syncCodeBlockSelection(blockID: blockID, range: range)
            }
            codeView.onSelectionChanged = { [weak self] blockID, range in
                self?.syncCodeBlockSelection(blockID: blockID, range: range)
            }
            codeView.onComposingChanged = { [weak self] composing in
                self?.session.setComposing(composing)
            }
            codeView.onHeightChanged = { [weak self] animated in
                self?.layoutCanvasItems(animated: animated, newlyInserted: [])
            }
            return codeView

        case .table:
            let tableView = TableBlockView(block: block)
            tableView.reduceMotionProvider = { [weak self] in
                self?.shouldReduceMotion() ?? false
            }
            tableView.onReplaceCellText = { [weak self] blockID, coord, range, replacement in
                guard let self else { return (TableCell(), range.lowerBound) }
                let caret = self.session.replaceTextInTableCell(
                    blockID: blockID,
                    coordinate: coord,
                    utf16Range: range,
                    with: replacement
                )
                let updatedCell = self.tableData(for: blockID)?.cell(at: coord) ?? TableCell()
                self.onUserEdit?()
                return (updatedCell, caret)
            }
            tableView.onDeleteCellBackward = { [weak self] blockID, coord, offset in
                guard let self else { return (TableCell(), offset) }
                let caret = self.session.deleteBackwardInTableCell(
                    blockID: blockID,
                    coordinate: coord,
                    utf16Offset: offset
                )
                let updatedCell = self.tableData(for: blockID)?.cell(at: coord) ?? TableCell()
                self.onUserEdit?()
                return (updatedCell, caret)
            }
            tableView.onComposingChanged = { [weak self] composing in
                self?.session.setComposing(composing)
            }
            tableView.onCellSelectionChanged = { [weak self] blockID, coord, range in
                self?.session.setTableCellSelection(
                    TableCellSelection(
                        blockID: blockID,
                        coordinate: coord,
                        utf16Range: range.location..<(range.location + range.length)
                    )
                )
            }
            tableView.onTypingStyleQuery = { [weak self] blockID, coord, offset, isReplacing in
                self?.session.currentTableCellTypingStyle(
                    blockID: blockID,
                    coordinate: coord,
                    utf16Offset: offset,
                    isReplacingRange: isReplacing
                ) ?? .plain
            }
            tableView.onTab = { [weak self] blockID, coord in
                guard let self else { return (.exitedBelow(nil), nil) }
                let result = self.session.moveToNextTableCell(in: blockID, from: coord)
                if case .movedToCell(_, let didAppendRow) = result, didAppendRow {
                    self.onUserEdit?()
                    return (result, self.tableData(for: blockID))
                }
                return (result, nil)
            }
            tableView.onBacktab = { [weak self] blockID, coord in
                guard let self else { return .exitedAbove(nil) }
                return self.session.moveToPreviousTableCell(in: blockID, from: coord)
            }
            tableView.onMoveVertical = { [weak self] blockID, coord, delta in
                guard let self else { return delta < 0 ? .exitedAbove(nil) : .exitedBelow(nil) }
                return self.session.moveTableCellVertically(in: blockID, from: coord, deltaRow: delta)
            }
            tableView.onExitBelow = { [weak self] blockID in
                self?.exitTableBelow(blockID)
            }
            tableView.onNavigateOut = { [weak self] blockID, direction in
                self?.navigate(fromItemID: blockID.rawValue, direction: direction) ?? false
            }
            tableView.onInsertRowAfter = { [weak self] blockID, row in
                self?.performTableMutation(blockID: blockID) { $0.insertTableRow(in: blockID, afterRow: row) }
            }
            tableView.onDeleteRowAt = { [weak self] blockID, row in
                self?.performTableMutation(blockID: blockID) { $0.deleteTableRow(in: blockID, atRow: row) }
            }
            tableView.onInsertColumnAfter = { [weak self] blockID, col in
                self?.performTableMutation(blockID: blockID) { $0.insertTableColumn(in: blockID, afterColumn: col) }
            }
            tableView.onDeleteColumnAt = { [weak self] blockID, col in
                self?.performTableMutation(blockID: blockID) { $0.deleteTableColumn(in: blockID, atColumn: col) }
            }
            tableView.onSetColumnAlignment = { [weak self] blockID, col, alignment in
                guard let self,
                      self.session.setTableColumnAlignment(alignment, in: blockID, column: col),
                      let data = self.tableData(for: blockID) else {
                    return nil
                }
                self.onUserEdit?()
                return data
            }
            tableView.onDeleteBlock = { [weak self] blockID in
                self?.deleteHeavyBlock(blockID)
            }
            tableView.onResolveCellLink = { [weak self] blockID, coord, offset in
                self?.session.tableCellLink(
                    blockID: blockID,
                    coordinate: coord,
                    utf16Offset: offset,
                    includeTrailingEdge: false
                )
            }
            tableView.onOpenCellLinkPopover = { [weak self] cellView, blockID, coord, link, anchorRect in
                self?.presentLinkPopoverForTableCell(
                    cellView: cellView,
                    blockID: blockID,
                    coordinate: coord,
                    existingLink: link,
                    targetRange: link.utf16Range,
                    anchorRect: anchorRect
                )
            }
            tableView.onRequestCellLinkPopover = { [weak self] cellView, blockID, coord in
                self?.presentLinkPopoverForTableCellSelection(cellView: cellView, blockID: blockID, coordinate: coord)
            }
            tableView.onHeightChanged = { [weak self] animated in
                self?.layoutCanvasItems(animated: animated, newlyInserted: [])
            }
            return tableView

        case .paragraph, .heading, .blockquote, .listItem, .rawMarkdown:
            return nil
        }
    }

    private func syncCodeBlockSelection(blockID: BlockID, range: NSRange) {
        let anchor = DocumentPosition(blockID: blockID, utf16Offset: range.location)
        let focus = DocumentPosition(blockID: blockID, utf16Offset: range.location + range.length)
        session.setSelection(DocumentSelection(anchor: anchor, focus: focus))
    }

    // MARK: - Heavy Block Actions & Cross-Segment Focus Navigation

    private func deleteHeavyBlock(_ blockID: BlockID) {
        let caret = session.deleteHeavyBlock(at: blockID)
        reloadFromSession(caretPosition: caret, animated: true)
        onUserEdit?()
    }

    private func tableData(for blockID: BlockID) -> TableData? {
        guard let block = session.blocks.first(where: { $0.id == blockID }),
              case .table(let data) = block.kind else {
            return nil
        }
        return data
    }

    private func performTableMutation(
        blockID: BlockID,
        _ mutation: (EditorSession) -> TableCellCoordinate?
    ) -> (TableData, TableCellCoordinate)? {
        guard let coord = mutation(session),
              let data = tableData(for: blockID) else {
            return nil
        }
        onUserEdit?()
        return (data, coord)
    }

    private func exitHeavyBlockBelow(_ blockID: BlockID) {
        let caret = session.exitHeavyBlockBelow(at: blockID)
        reloadFromSession(caretPosition: caret, animated: true)
        onUserEdit?()
    }

    private func exitTableBelow(_ blockID: BlockID) {
        let oldCount = session.blocks.count
        let caret = session.exitTableBelow(at: blockID)
        let insertedParagraph = session.blocks.count != oldCount
        if insertedParagraph {
            reloadFromSession(caretPosition: caret, animated: true)
            onUserEdit?()
        } else {
            focusPositionIfNeeded(caret, forceResponderTransfer: true)
        }
    }

    @discardableResult
    func navigate(fromItemID: UUID, direction: CanvasNavigationDirection) -> Bool {
        guard let currentIndex = canvasItems.firstIndex(where: { $0.id == fromItemID }) else {
            return false
        }
        let targetIndex = direction == .up ? currentIndex - 1 : currentIndex + 1
        guard targetIndex >= 0 && targetIndex < canvasItems.count else {
            return false
        }
        focusCanvasItem(at: targetIndex, fromAbove: direction == .down)
        return true
    }

    func focusCanvasItem(at index: Int, fromAbove: Bool) {
        guard index >= 0 && index < canvasItems.count else { return }
        let item = canvasItems[index]
        guard let view = mountedViews[item.id] else { return }

        switch item {
        case .flowSegment(let segment):
            if let flowView = view as? FlowTextView {
                if fromAbove {
                    flowView.focusAtStart()
                    if let firstBlock = segment.blocks.first {
                        session.setSelection(.collapsed(at: DocumentPosition(blockID: firstBlock.id, utf16Offset: 0)))
                    }
                } else {
                    flowView.focusAtEnd()
                    if let lastBlock = segment.blocks.last {
                        let endOffset = (lastBlock.plainText as NSString).length
                        session.setSelection(.collapsed(at: DocumentPosition(blockID: lastBlock.id, utf16Offset: endOffset)))
                    }
                }
            }
        case .heavyBlock(let block):
            if let tableView = view as? TableBlockView {
                if fromAbove {
                    tableView.focusFromAbove()
                } else {
                    tableView.focusFromBelow()
                }
                let coord = tableView.activeCell
                let len = (tableView.cellView(at: coord)?.string as NSString?)?.length ?? 0
                let offset = fromAbove ? 0 : len
                session.setTableCellSelection(
                    TableCellSelection(blockID: block.id, coordinate: coord, utf16Range: offset..<offset)
                )
            } else if let heavyView = view as? HeavyBlockViewProtocol {
                if fromAbove {
                    heavyView.focusFromAbove()
                    session.setSelection(.collapsed(at: DocumentPosition(blockID: block.id, utf16Offset: 0)))
                } else {
                    heavyView.focusFromBelow()
                    let endOffset = (block.plainText as NSString).length
                    session.setSelection(.collapsed(at: DocumentPosition(blockID: block.id, utf16Offset: endOffset)))
                }
            }
        }
    }

    private func focusPositionIfNeeded(_ position: DocumentPosition, forceResponderTransfer: Bool) {
        for item in canvasItems {
            switch item {
            case .flowSegment(let segment):
                if segment.blocks.contains(where: { $0.id == position.blockID }),
                   let flowView = mountedViews[segment.id] as? FlowTextView {
                    if forceResponderTransfer || window?.firstResponder !== flowView {
                        flowView.focus(at: position)
                    }
                    return
                }
            case .heavyBlock(let block):
                if block.id == position.blockID {
                    if let tableView = mountedViews[item.id] as? TableBlockView {
                        let targetCoord: TableCellCoordinate
                        let targetOffset: Int
                        if let cellSel = session.activeTableCellSelection, cellSel.blockID == block.id {
                            targetCoord = cellSel.coordinate
                            targetOffset = cellSel.utf16Range.lowerBound
                        } else {
                            targetCoord = TableCellCoordinate(row: 0, column: 0)
                            targetOffset = 0
                        }
                        let responderInTable = (window?.firstResponder as? NSView)?.isDescendant(of: tableView) ?? false
                        if forceResponderTransfer || !responderInTable {
                            tableView.focusCell(at: targetCoord, utf16Offset: targetOffset)
                        }
                    } else if let codeView = mountedViews[item.id] as? CodeBlockView {
                        if forceResponderTransfer || window?.firstResponder !== codeView.codeTextView {
                            codeView.focus(at: position.utf16Offset)
                        }
                    } else if let heavyView = mountedViews[item.id] as? HeavyBlockViewProtocol {
                        if forceResponderTransfer || window?.firstResponder !== heavyView.focusableResponderView {
                            heavyView.focusFromAbove()
                        }
                    }
                    return
                }
            }
        }
    }

    // MARK: - 150ms Interruptible Core Animation Layout Pass

    private func shouldReduceMotion() -> Bool {
        if let reduceMotionOverride {
            return reduceMotionOverride
        }
        return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func currentContentWidth() -> (viewportWidth: CGFloat, contentWidth: CGFloat) {
        let viewportWidth = max(320, scrollView.contentSize.width > 0 ? scrollView.contentSize.width : bounds.width)
        let contentWidth = min(maxReadingWidth, max(240, viewportWidth - horizontalMargin * 2))
        return (viewportWidth, contentWidth)
    }

    private func hasMountedHeightChange() -> Bool {
        let (_, contentWidth) = currentContentWidth()
        for item in canvasItems {
            guard let view = mountedViews[item.id] else { continue }
            let requiredHeight: CGFloat
            if let flowView = view as? FlowTextView {
                requiredHeight = flowView.computeRequiredHeight(forWidth: contentWidth)
            } else if let heavyView = view as? HeavyBlockViewProtocol {
                requiredHeight = heavyView.computeRequiredHeight(forWidth: contentWidth)
            } else {
                continue
            }
            if abs(view.frame.height - requiredHeight) > 1.0 {
                return true
            }
        }
        return false
    }

    private func layoutCanvasItems(animated: Bool, newlyInserted: [NSView]) {
        let (viewportWidth, contentWidth) = currentContentWidth()
        let originX = floor((viewportWidth - contentWidth) / 2)

        var y = verticalPadding
        var targetFrames: [(NSView, NSRect)] = []

        for item in canvasItems {
            guard let view = mountedViews[item.id] else { continue }
            let height: CGFloat
            if let flowView = view as? FlowTextView {
                height = flowView.computeRequiredHeight(forWidth: contentWidth)
            } else if let heavyView = view as? HeavyBlockViewProtocol {
                height = heavyView.computeRequiredHeight(forWidth: contentWidth)
            } else {
                height = max(28, view.intrinsicContentSize.height)
            }
            targetFrames.append((view, NSRect(x: originX, y: y, width: contentWidth, height: height)))
            y += height + segmentGap
        }

        let contentBottom = targetFrames.isEmpty ? verticalPadding : (y - segmentGap)
        let minHeight = max(scrollView.contentSize.height, bounds.height)
        let documentHeight = max(minHeight, contentBottom + verticalPadding)

        documentContainer.frame = NSRect(x: 0, y: 0, width: viewportWidth, height: documentHeight)

        let useAnimation = animated && !shouldReduceMotion()
        lastLayoutUsedAnimation = useAnimation
        lastAnimationDuration = useAnimation ? Self.transitionDuration : 0

        let insertedSet = Set(newlyInserted.map(ObjectIdentifier.init))
        // Preserve full target height on newly inserted views and growing FlowTextViews from frame 0
        // so TextKit 2 never clips bottom lines during split, merge, or block-morph animations.
        for (view, targetRect) in targetFrames {
            if insertedSet.contains(ObjectIdentifier(view)) {
                view.frame = NSRect(
                    x: targetRect.minX,
                    y: targetRect.minY - (useAnimation ? 6 : 0),
                    width: targetRect.width,
                    height: targetRect.height
                )
                view.alphaValue = useAnimation ? 0.0 : 1.0
                (view as? FlowTextView)?.refreshViewportLayout()
            } else if useAnimation, let flowView = view as? FlowTextView, targetRect.height > flowView.frame.height {
                flowView.frame = NSRect(
                    x: flowView.frame.minX,
                    y: flowView.frame.minY,
                    width: targetRect.width,
                    height: targetRect.height
                )
                flowView.refreshViewportLayout()
            }
        }

        if useAnimation {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = Self.transitionDuration
                ctx.allowsImplicitAnimation = true
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                for (view, rect) in targetFrames {
                    view.animator().frame = rect
                    view.animator().alphaValue = 1.0
                }
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    for view in self.mountedViews.values {
                        (view as? FlowTextView)?.refreshViewportLayout()
                    }
                }
            })
        } else {
            for (view, rect) in targetFrames {
                view.frame = rect
                view.alphaValue = 1.0
                (view as? FlowTextView)?.refreshViewportLayout()
            }
        }
    }

    // MARK: - Link Popover Presentation

    @objc func editLink(_ sender: Any?) {
        presentLinkPopoverForCurrentSelection()
    }

    @discardableResult
    func presentLinkPopoverForCurrentSelection() -> Bool {
        guard session.mode == .rendered else { return false }

        if let cellSel = session.activeTableCellSelection,
           let tableView = mountedViews[cellSel.blockID.rawValue] as? TableBlockView,
           let cellView = tableView.cellView(at: cellSel.coordinate) {
            presentLinkPopoverForTableCellSelection(
                cellView: cellView,
                blockID: cellSel.blockID,
                coordinate: cellSel.coordinate
            )
            return true
        }

        guard let selection = session.selection ?? session.blocks.first.map({
            DocumentSelection.collapsed(at: DocumentPosition(blockID: $0.id, utf16Offset: 0))
        }) else {
            return false
        }

        // Only single-block inline-formattable selections are eligible for inline links.
        guard selection.anchor.blockID == selection.focus.blockID,
              let block = session.blocks.first(where: { $0.id == selection.focus.blockID }),
              block.kind.supportsInlineFormatting,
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
        if restoreFocus, let restoreView = current.anchorView, let window = restoreView.window {
            window.makeFirstResponder(restoreView)
        }
        return current.popover
    }

    private func presentLinkPopoverForTableCellSelection(
        cellView: TableCellTextView,
        blockID: BlockID,
        coordinate: TableCellCoordinate
    ) {
        let sel = cellView.selectedRange()
        let utf16Range = sel.location..<(sel.location + sel.length)
        let cellSelection = TableCellSelection(blockID: blockID, coordinate: coordinate, utf16Range: utf16Range)
        if let existing = session.tableCellLink(in: cellSelection) {
            let rect = cellView.boundingRect(forUTF16Range: existing.utf16Range)
            presentLinkPopoverForTableCell(
                cellView: cellView,
                blockID: blockID,
                coordinate: coordinate,
                existingLink: existing,
                targetRange: existing.utf16Range,
                anchorRect: rect
            )
        } else {
            let rect = cellView.boundingRect(forUTF16Range: utf16Range)
            presentLinkPopoverForTableCell(
                cellView: cellView,
                blockID: blockID,
                coordinate: coordinate,
                existingLink: nil,
                targetRange: utf16Range,
                anchorRect: rect
            )
        }
    }

    private func presentLinkPopoverForTableCell(
        cellView: TableCellTextView,
        blockID: BlockID,
        coordinate: TableCellCoordinate,
        existingLink: InlineLink?,
        targetRange: Range<Int>,
        anchorRect: NSRect
    ) {
        let selectedText = existingLink?.text ?? session.tableCellPlainText(
            in: TableCellSelection(blockID: blockID, coordinate: coordinate, utf16Range: targetRange)
        )
        let model = LinkPopoverModel(
            targetSelection: DocumentSelection(
                anchor: DocumentPosition(blockID: blockID, utf16Offset: targetRange.lowerBound),
                focus: DocumentPosition(blockID: blockID, utf16Offset: targetRange.upperBound)
            ),
            isEditingExistingLink: existingLink != nil,
            text: selectedText,
            destination: existingLink?.destination ?? "",
            documentURL: session.documentURL
        )

        dismissLinkPopover()

        model.onSave = { [weak self] text, destination in
            guard let self else { return }
            let caret = self.session.setTableCellLink(
                blockID: blockID,
                coordinate: coordinate,
                utf16Range: targetRange,
                text: text,
                destination: destination
            )
            self.finishTableCellLinkEdit(blockID: blockID, coordinate: coordinate, caretOffset: caret)
        }
        model.onRemove = { [weak self] in
            guard let self else { return }
            let caret = self.session.removeTableCellLink(
                blockID: blockID,
                coordinate: coordinate,
                utf16Range: targetRange
            )
            self.finishTableCellLinkEdit(blockID: blockID, coordinate: coordinate, caretOffset: caret)
        }
        model.onOpen = { [weak self] url in
            guard let self else { return }
            _ = self.urlOpener(url)
            self.dismissLinkPopover()
        }
        model.onCancel = { [weak self] in
            self?.dismissLinkPopover()
        }

        showLinkPopover(model: model, anchorRect: anchorRect, anchorView: cellView)
    }

    private func finishTableCellLinkEdit(blockID: BlockID, coordinate: TableCellCoordinate, caretOffset: Int) {
        // Refresh the cell BEFORE dismissing the popover so restoring first responder
        // reflects the updated caret offset and preserves pending plain typing style.
        if let tableView = mountedViews[blockID.rawValue] as? TableBlockView,
           let updatedCell = tableData(for: blockID)?.cell(at: coordinate) {
            tableView.refreshCell(at: coordinate, with: updatedCell, caretOffset: caretOffset)
        }
        dismissLinkPopover()
        onUserEdit?()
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
            self.reloadFromSession(caretPosition: caret, animated: false)
            self.onUserEdit?()
        }
        model.onRemove = { [weak self, weak model] in
            guard let self, let model else { return }
            let caret = self.session.removeLink(in: model.targetSelection)
            self.dismissLinkPopover()
            self.reloadFromSession(caretPosition: caret, animated: false)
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

        showLinkPopover(model: model, anchorRect: anchorRect, anchorView: flowView)
    }

    private func showLinkPopover(model: LinkPopoverModel, anchorRect: NSRect, anchorView: NSView) {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !shouldReduceMotion()
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: LinkPopoverView(model: model))

        linkPopoverSession = ActiveLinkPopover(
            popover: popover,
            model: model,
            anchorRect: anchorRect,
            anchorView: anchorView
        )

        if anchorView.window != nil {
            popover.show(relativeTo: anchorRect, of: anchorView, preferredEdge: .maxY)
        }
    }

    private func performBlockAction(_ action: (EditorSession) -> Bool) -> Bool {
        let hadBlocks = session.blocks
        let caret = session.selection?.focus
        let handled = action(session)
        if session.blocks != hadBlocks {
            reloadFromSession(caretPosition: caret, animated: false)
            onUserEdit?()
        }
        return handled
    }
}
