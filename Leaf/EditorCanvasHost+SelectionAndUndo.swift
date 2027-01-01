import AppKit
import LeafCore

extension EditorCanvasHost: CanvasSelectionCoordinating {
    internal struct DragSelectionSession {
        let startDocumentPoint: NSPoint
        let anchorPosition: DocumentPosition
        let startedInTableCell: (blockID: BlockID, coordinate: TableCellCoordinate, offset: Int)?
        var pendingTrailingParagraphAfterBlockID: BlockID?
        var didDrag: Bool
    }

    var hasCanvasCrossSegmentSelection: Bool {
        session.usesCanvasCrossSegmentHighlight
    }

    func ensureVisible(rect: NSRect, in view: NSView, trigger: CaretRevealTrigger) {
        guard view.isDescendant(of: documentContainer) else { return }
        let docRect = documentContainer.convert(rect, from: view)
        if trigger == .pointer {
            isTypewriterCenteredLocked = false
            ensureDocumentRectVisible(docRect)
            return
        }
        if trigger == .keyboard && isTypewriterModeActive {
            let targetBlockID = activeCollapsedCaretBlockID()
            if revealCaretRectWithTypewriterIfEligible(
                docRect: docRect,
                targetBlockID: targetBlockID,
                animated: true
            ) {
                return
            }
        }
        ensureDocumentRectVisible(docRect)
    }

    internal func ensureDocumentRectVisible(_ docRect: NSRect, padding: CGFloat = 24) {
        let visibleRect = scrollView.contentView.bounds
        guard visibleRect.height > 1 else { return }
        let maxY = max(0, documentContainer.frame.height - visibleRect.height)
        let currentY = visibleRect.minY

        var targetY = currentY
        if docRect.minY < visibleRect.minY {
            targetY = max(0, docRect.minY - padding)
        } else if docRect.maxY > visibleRect.maxY {
            targetY = min(maxY, docRect.maxY + padding - visibleRect.height)
        } else {
            return
        }
        guard abs(targetY - currentY) > 0.5 else { return }
        performLayoutOrProgrammaticScroll(toY: targetY)
    }

    // MARK: - Global Undo / Redo

    @objc func undo(_ sender: Any?) {
        _ = performUndo()
    }

    @objc func redo(_ sender: Any?) {
        _ = performRedo()
    }

    @discardableResult
    func performUndo() -> Bool {
        performHistoryStep(isUndo: true)
    }

    @discardableResult
    func performRedo() -> Bool {
        performHistoryStep(isUndo: false)
    }

    private func performHistoryStep(isUndo: Bool) -> Bool {
        if session.mode == .source {
            guard !sourceEditorView.textView.hasMarkedText(),
                  let undoManager = sourceEditorView.textView.undoManager else {
                return false
            }
            if isUndo {
                guard undoManager.canUndo else { return false }
                undoManager.undo()
            } else {
                guard undoManager.canRedo else { return false }
                undoManager.redo()
            }
            return true
        }

        guard !session.isComposing && !isAnyTextViewComposing() else {
            return false
        }

        dismissLinkPopover()
        dismissImagePopover(restoreFocus: false)
        _frontMatterView?.exitRawYAMLEditingWithoutCommit()

        let previousIDs = canvasItems.map(\.id)
        let didApply = isUndo ? session.undo() : session.redo()
        guard didApply else { return false }

        let structureChanged = previousIDs != session.canvasProjection.items.map(\.id)
        reloadFromSession(caretPosition: nil, animated: structureChanged)
        applySessionSelectionToRenderedViews(makeFirstResponder: !isFindBarVisible)
        revealCollapsedCaretForKeyboardAction(animated: true)
        refreshFindMatchesIfVisible(scrollToActive: false)
        onUndoRedoApplied?()
        return true
    }

    // MARK: - Document-Wide Select All & Vertical Selection Extension

    func selectAllDocument() {
        if session.mode == .source {
            sourceEditorView.textView.selectAll(nil)
            return
        }
        guard !session.isComposing && !isAnyTextViewComposing() else { return }
        dismissLinkPopover()
        dismissImagePopover(restoreFocus: false)

        guard session.selectAll() != nil else { return }
        applySessionSelectionToRenderedViews(makeFirstResponder: true)
    }

    func extendSelectionVertically(_ direction: SelectionVerticalDirection) {
        guard session.mode == .rendered, !session.isComposing && !isAnyTextViewComposing() else { return }
        dismissLinkPopover()
        dismissImagePopover(restoreFocus: false)

        guard session.extendSelectionVertically(direction) != nil else { return }
        isTypewriterCenteredLocked = false
        applySessionSelectionToRenderedViews(makeFirstResponder: true)
    }

    func collapseCrossBlockSelection(toStart: Bool) {
        guard session.mode == .rendered else { return }
        guard session.collapseSelection(toStart: toStart) != nil else { return }
        applySessionSelectionToRenderedViews(makeFirstResponder: true)
        revealCollapsedCaretForKeyboardAction(animated: true)
    }

    func replaceCrossBlockSelection(with text: String) {
        guard let current = session.selection else { return }
        applyCrossBlockEdit { session in
            session.replaceText(in: current, with: text)
        }
    }

    func deleteCrossBlockSelection() {
        guard session.hasCrossBlockSelection else { return }
        applyCrossBlockEdit { session in
            session.deleteSelection()
        }
    }

    func insertParagraphBreakOverCrossBlockSelection() {
        guard session.hasCrossBlockSelection else { return }
        applyCrossBlockEdit { session in
            session.replaceSelectionWithParagraphBreak()
        }
    }

    private func applyCrossBlockEdit(_ mutation: (EditorSession) -> DocumentPosition?) {
        guard session.mode == .rendered else { return }
        dismissLinkPopover()
        dismissImagePopover(restoreFocus: false)
        _frontMatterView?.exitRawYAMLEditingWithoutCommit()

        let previousIDs = canvasItems.map(\.id)
        let caret = mutation(session)
        let structureChanged = previousIDs != session.canvasProjection.items.map(\.id)
        reloadFromSession(caretPosition: caret, animated: structureChanged)
        syncSelectionHighlights()
        revealCollapsedCaretForKeyboardAction(animated: true)
        notifyDocumentDidMutate()
    }

    // MARK: - Clipboard Interop (Markdown + HTML + Plain Text)

    @discardableResult
    func copySelectionToClipboard() -> Bool {
        copySelectionToPasteboard(clipboardPasteboard)
    }

    @discardableResult
    func cutSelectionToClipboard() -> Bool {
        cutSelectionToPasteboard(clipboardPasteboard)
    }

    @discardableResult
    func pasteFromClipboard(asPlainText: Bool) -> Bool {
        pasteFromPasteboard(clipboardPasteboard, asPlainText: asPlainText)
    }

    func validateClipboardMenuAction(_ action: Selector?) -> Bool? {
        guard let action else { return nil }
        if action == #selector(NSText.selectAll(_:)) {
            if session.mode == .source {
                return !sourceEditorView.textView.hasMarkedText()
            }
            return !session.isComposing && !isAnyTextViewComposing()
        }
        if action == #selector(NSText.copy(_:)) || action == #selector(NSText.cut(_:)) {
            if session.mode == .source {
                return !sourceEditorView.textView.hasMarkedText()
                    && sourceEditorView.textView.selectedRange().length > 0
            }
            return !session.isComposing && !isAnyTextViewComposing() && session.copySelection() != nil
        }
        if action == #selector(NSText.paste(_:)) {
            if session.mode == .source {
                return !sourceEditorView.textView.hasMarkedText()
                    && (clipboardPasteboard.string(forType: .string)?.isEmpty == false)
            }
            guard !session.isComposing && !isAnyTextViewComposing() else { return false }
            let pb = clipboardPasteboard
            return ImagePasteboard.containsImage(pb)
                || (pb.string(forType: .string)?.isEmpty == false)
                || readHTMLString(from: pb) != nil
        }
        if action == #selector(NSTextView.pasteAsPlainText(_:)) {
            if session.mode == .source {
                return !sourceEditorView.textView.hasMarkedText()
                    && (clipboardPasteboard.string(forType: .string)?.isEmpty == false)
            }
            return !session.isComposing
                && !isAnyTextViewComposing()
                && (clipboardPasteboard.string(forType: .string)?.isEmpty == false)
        }
        return nil
    }

    @discardableResult
    func copySelectionToPasteboard(_ pasteboard: NSPasteboard = .general) -> Bool {
        guard session.mode == .rendered, !session.isComposing && !isAnyTextViewComposing() else {
            return false
        }
        guard let payload = session.copySelection() else {
            return false
        }
        writeClipboardPayload(payload, to: pasteboard)
        return true
    }

    @discardableResult
    func cutSelectionToPasteboard(_ pasteboard: NSPasteboard = .general) -> Bool {
        applyClipboardCanvasMutation { session in
            guard let payload = session.cutSelection() else { return false }
            self.writeClipboardPayload(payload, to: pasteboard)
            return true
        }
    }

    @discardableResult
    func pasteFromPasteboard(_ pasteboard: NSPasteboard = .general, asPlainText: Bool = false) -> Bool {
        handlePaste(from: pasteboard, after: nil, asPlainText: asPlainText)
    }

    @discardableResult
    internal func pasteTextOrHTML(from pasteboard: NSPasteboard, asPlainText: Bool) -> Bool {
        let plainText = pasteboard.string(forType: .string)
        let html = asPlainText ? nil : readHTMLString(from: pasteboard)
        let content = ClipboardContent(plainText: plainText, html: html)
        return applyClipboardCanvasMutation { session in
            session.paste(content, asPlainText: asPlainText)
        }
    }

    private func applyClipboardCanvasMutation(_ mutate: (EditorSession) -> Bool) -> Bool {
        guard session.mode == .rendered, !session.isComposing && !isAnyTextViewComposing() else {
            return false
        }
        dismissLinkPopover()
        dismissImagePopover(restoreFocus: false)
        _frontMatterView?.exitRawYAMLEditingWithoutCommit()

        let previousIDs = canvasItems.map(\.id)
        guard mutate(session) else {
            return false
        }

        let structureChanged = previousIDs != session.canvasProjection.items.map(\.id)
        reloadFromSession(caretPosition: nil, animated: structureChanged)
        applySessionSelectionToRenderedViews(makeFirstResponder: true)
        revealCollapsedCaretForKeyboardAction(animated: true)
        notifyDocumentDidMutate()
        return true
    }

    private func writeClipboardPayload(_ payload: ClipboardPayload, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.declareTypes([.string, .html], owner: nil)
        pasteboard.setString(payload.markdown, forType: .string)
        pasteboard.setString("<meta charset=\"utf-8\">" + payload.html, forType: .html)
    }

    internal func readHTMLString(from pasteboard: NSPasteboard) -> String? {
        if let str = pasteboard.string(forType: .html), !str.isEmpty {
            return str
        }
        if let data = pasteboard.data(forType: .html),
           let decoded = String(data: data, encoding: .utf8),
           !decoded.isEmpty {
            return decoded
        }
        return nil
    }

    // MARK: - Selection Highlight Synchronization

    func syncSelectionHighlights() {
        let useCanvasOverlay = session.usesCanvasCrossSegmentHighlight
        for item in canvasItems {
            switch item {
            case .flowSegment(let segment):
                guard let flowView = mountedViews[segment.id] as? FlowTextView else { continue }
                if useCanvasOverlay {
                    flowView.setCrossBlockSelectedRange(session.flowSegmentSelectedRange(for: segment))
                } else {
                    flowView.setCrossBlockSelectedRange(nil)
                }

            case .heavyBlock(let block):
                guard let heavyView = mountedViews[item.id] as? HeavyBlockViewProtocol else { continue }
                let highlight = useCanvasOverlay ? session.selectionHighlight(forBlockID: block.id) : .none
                heavyView.setCrossBlockSelection(highlight)
            }
        }
        syncParagraphFocus(animated: true)
    }

    // MARK: - Mouse Drag Selection Across Flow Segments & Heavy Blocks

    @discardableResult
    func handleMouseDownForDragSelection(_ event: NSEvent) -> Bool {
        guard session.mode == .rendered, !session.isComposing && !isAnyTextViewComposing() else {
            return false
        }
        let docPoint = documentContainer.convert(event.locationInWindow, from: nil)
        let extending = event.modifierFlags.contains(.shift)
        beginDragSelection(atDocumentPoint: docPoint, extending: extending)
        return true
    }

    func handleMouseDraggedForDragSelection(_ event: NSEvent) {
        guard session.mode == .rendered, activeDragSelection != nil else { return }
        documentContainer.autoscroll(with: event)
        let docPoint = documentContainer.convert(event.locationInWindow, from: nil)
        updateDragSelection(toDocumentPoint: docPoint)
    }

    @discardableResult
    func handleMouseUpForDragSelection(_ event: NSEvent) -> Bool {
        guard session.mode == .rendered, activeDragSelection != nil else {
            return true
        }
        return endDragSelection()
    }

    /// Starts a mouse drag selection (or Shift-click extension) at a point in `documentContainer` coordinates.
    func beginDragSelection(atDocumentPoint docPoint: NSPoint, extending: Bool = false) {
        dismissLinkPopover()
        dismissImagePopover(restoreFocus: false)
        isTypewriterCenteredLocked = false

        guard let targetPos = documentPosition(atDocumentPoint: docPoint) else { return }

        if extending {
            if let existingCell = session.activeTableCellSelection,
               let cellHit = tableCellLocation(atDocumentPoint: docPoint),
               cellHit.blockID == existingCell.blockID,
               cellHit.coordinate == existingCell.coordinate {
                let anchorOffset = existingCell.utf16Range.lowerBound
                let lower = min(anchorOffset, cellHit.offset)
                let upper = max(anchorOffset, cellHit.offset)
                session.setTableCellSelection(
                    TableCellSelection(
                        blockID: cellHit.blockID,
                        coordinate: cellHit.coordinate,
                        utf16Range: lower..<upper
                    )
                )
                applySessionSelectionToRenderedViews(makeFirstResponder: true)
                activeDragSelection = DragSelectionSession(
                    startDocumentPoint: docPoint,
                    anchorPosition: DocumentPosition(blockID: cellHit.blockID, utf16Offset: 0),
                    startedInTableCell: (cellHit.blockID, cellHit.coordinate, anchorOffset),
                    pendingTrailingParagraphAfterBlockID: nil,
                    didDrag: true
                )
                return
            }

            _ = session.extendSelection(to: targetPos)
            applySessionSelectionToRenderedViews(makeFirstResponder: true)
            activeDragSelection = DragSelectionSession(
                startDocumentPoint: docPoint,
                anchorPosition: session.selection?.anchor ?? targetPos,
                startedInTableCell: nil,
                pendingTrailingParagraphAfterBlockID: nil,
                didDrag: true
            )
            return
        }

        if let trailingBlockID = trailingHeavyBlockID(aboveDocumentPoint: docPoint) {
            activeDragSelection = DragSelectionSession(
                startDocumentPoint: docPoint,
                anchorPosition: targetPos,
                startedInTableCell: nil,
                pendingTrailingParagraphAfterBlockID: trailingBlockID,
                didDrag: false
            )
            return
        }

        if let cellHit = tableCellLocation(atDocumentPoint: docPoint) {
            activeDragSelection = DragSelectionSession(
                startDocumentPoint: docPoint,
                anchorPosition: DocumentPosition(blockID: cellHit.blockID, utf16Offset: 0),
                startedInTableCell: cellHit,
                pendingTrailingParagraphAfterBlockID: nil,
                didDrag: false
            )
            session.setTableCellSelection(
                TableCellSelection(
                    blockID: cellHit.blockID,
                    coordinate: cellHit.coordinate,
                    utf16Range: cellHit.offset..<cellHit.offset
                )
            )
            applySessionSelectionToRenderedViews(makeFirstResponder: true)
            return
        }

        activeDragSelection = DragSelectionSession(
            startDocumentPoint: docPoint,
            anchorPosition: targetPos,
            startedInTableCell: nil,
            pendingTrailingParagraphAfterBlockID: nil,
            didDrag: false
        )
        session.setSelection(.collapsed(at: targetPos))
        applySessionSelectionToRenderedViews(makeFirstResponder: true)
    }

    private func trailingHeavyBlockID(aboveDocumentPoint docPoint: NSPoint) -> BlockID? {
        guard let lastItem = canvasItems.last,
              case .heavyBlock(let lastBlock) = lastItem,
              let lastFrame = mountedViews[lastItem.id]?.frame ?? itemFrames[lastItem.id],
              docPoint.y > lastFrame.maxY else {
            return nil
        }
        return lastBlock.id
    }

    /// Updates the active mouse drag selection to `docPoint` in `documentContainer` coordinates.
    func updateDragSelection(toDocumentPoint docPoint: NSPoint) {
        guard var drag = activeDragSelection else { return }
        if hypot(docPoint.x - drag.startDocumentPoint.x, docPoint.y - drag.startDocumentPoint.y) > 2.0 {
            drag.didDrag = true
            drag.pendingTrailingParagraphAfterBlockID = nil
            activeDragSelection = drag
        }

        // Case 1: Drag originated inside a Table cell.
        if let startCell = drag.startedInTableCell,
           let tableView = mountedViews[startCell.blockID.rawValue] as? TableBlockView {
            if tableView.frame.contains(docPoint) {
                let tablePoint = tableView.convert(docPoint, from: documentContainer)
                if let cellHit = tableView.cellLocation(atTablePoint: tablePoint),
                   cellHit.coordinate == startCell.coordinate {
                    let lower = min(startCell.offset, cellHit.utf16Offset)
                    let upper = max(startCell.offset, cellHit.utf16Offset)
                    session.setTableCellSelection(
                        TableCellSelection(
                            blockID: startCell.blockID,
                            coordinate: startCell.coordinate,
                            utf16Range: lower..<upper
                        )
                    )
                    applySessionSelectionToRenderedViews(makeFirstResponder: true)
                    return
                }
                if let cellView = tableView.cellHost(at: startCell.coordinate) {
                    let cellPoint = cellView.convert(docPoint, from: documentContainer)
                    let clampedOffset = cellView.nearestUTF16Offset(atViewPoint: cellPoint)
                    let lower = min(startCell.offset, clampedOffset)
                    let upper = max(startCell.offset, clampedOffset)
                    session.setTableCellSelection(
                        TableCellSelection(
                            blockID: startCell.blockID,
                            coordinate: startCell.coordinate,
                            utf16Range: lower..<upper
                        )
                    )
                    applySessionSelectionToRenderedViews(makeFirstResponder: true)
                }
                return
            }

            // Pointer exited the Table bounds (above, below, or horizontal margins) -> promote to whole-table selection.
            guard let targetPos = documentPosition(atDocumentPoint: docPoint) else { return }
            _ = session.promoteTableDragToCrossBlock(tableBlockID: startCell.blockID, target: targetPos)
            applySessionSelectionToRenderedViews(makeFirstResponder: true)
            return
        }

        // Case 2: Drag originated in a Flow Segment or non-table Heavy Block.
        guard let targetPos = documentPosition(atDocumentPoint: docPoint) else { return }
        _ = session.updateDragSelection(anchor: drag.anchorPosition, focus: targetPos, didDrag: drag.didDrag)
        applySessionSelectionToRenderedViews(makeFirstResponder: true)
    }

    /// Finishes the active drag selection and returns `true` when it was a simple click (no drag).
    @discardableResult
    func endDragSelection() -> Bool {
        let pendingTrailingBlockID = (activeDragSelection?.didDrag == false)
            ? activeDragSelection?.pendingTrailingParagraphAfterBlockID
            : nil
        let wasSimpleClick = !(activeDragSelection?.didDrag ?? false)
        activeDragSelection = nil
        if let trailingBlockID = pendingTrailingBlockID {
            exitHeavyBlockBelow(trailingBlockID)
            return true
        }
        if session.usesCanvasCrossSegmentHighlight {
            applySessionSelectionToRenderedViews(makeFirstResponder: true)
        }
        return wasSimpleClick
    }

    /// Converts a point in `documentContainer` coordinates into the nearest `DocumentPosition`.
    func documentPosition(atDocumentPoint docPoint: NSPoint) -> DocumentPosition? {
        guard !canvasItems.isEmpty else { return nil }

        var chosenItem: CanvasItem?
        var bestDistance = CGFloat.greatestFiniteMagnitude

        for item in canvasItems {
            guard let frame = mountedViews[item.id]?.frame ?? itemFrames[item.id] else { continue }
            let dist: CGFloat
            if docPoint.y < frame.minY {
                dist = frame.minY - docPoint.y
            } else if docPoint.y > frame.maxY {
                dist = docPoint.y - frame.maxY
            } else {
                dist = 0
            }
            if dist < bestDistance {
                bestDistance = dist
                chosenItem = item
                if dist == 0 { break }
            }
        }

        guard let item = chosenItem, let view = ensureMountedView(for: item) else { return nil }
        switch item {
        case .flowSegment(let segment):
            guard let flowView = view as? FlowTextView else {
                return segment.blocks.first.map { DocumentPosition(blockID: $0.id, utf16Offset: 0) }
            }
            let localPoint = flowView.convert(docPoint, from: documentContainer)
            return flowView.nearestDocumentPosition(atViewPoint: localPoint)
                ?? segment.blocks.first.map { DocumentPosition(blockID: $0.id, utf16Offset: 0) }

        case .heavyBlock(let block):
            if let codeView = view as? CodeBlockView {
                let localPoint = codeView.convert(docPoint, from: documentContainer)
                let offset = codeView.nearestUTF16Offset(atViewPoint: localPoint)
                return DocumentPosition(blockID: block.id, utf16Offset: offset)
            }
            if let htmlView = view as? HTMLBlockView {
                let localPoint = htmlView.convert(docPoint, from: documentContainer)
                let offset = htmlView.nearestUTF16Offset(atViewPoint: localPoint)
                return DocumentPosition(blockID: block.id, utf16Offset: offset)
            }
            if let mermaidView = view as? MermaidBlockView {
                let localPoint = mermaidView.convert(docPoint, from: documentContainer)
                let offset = mermaidView.nearestUTF16Offset(atViewPoint: localPoint)
                return DocumentPosition(blockID: block.id, utf16Offset: offset)
            }
            return DocumentPosition(blockID: block.id, utf16Offset: 0)
        }
    }

    func tableCellLocation(atDocumentPoint docPoint: NSPoint) -> (blockID: BlockID, coordinate: TableCellCoordinate, offset: Int)? {
        for item in canvasItems {
            guard case .heavyBlock(let block) = item,
                  case .table = block.kind,
                  let frame = mountedViews[item.id]?.frame ?? itemFrames[item.id],
                  frame.contains(docPoint),
                  let tableView = ensureMountedView(for: item) as? TableBlockView else {
                continue
            }
            let tablePoint = tableView.convert(docPoint, from: documentContainer)
            if let hit = tableView.cellLocation(atTablePoint: tablePoint) {
                return (block.id, hit.coordinate, hit.utf16Offset)
            }
        }
        return nil
    }

    /// Helper for tests and views to convert a view-local point into `documentContainer` coordinates.
    func documentPoint(from point: NSPoint, in view: NSView) -> NSPoint {
        documentContainer.convert(point, from: view)
    }
}
