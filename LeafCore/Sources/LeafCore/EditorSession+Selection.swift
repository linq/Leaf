import Foundation

internal enum AtomicBlockEdge {
    static let leading = 0
    static let trailing = 1
}

extension EditorSession {
    // MARK: - Cross-Block Document Selection

    /// Returns `true` when the active Document Selection spans multiple Blocks or selects
    /// an atomic Heavy Block as a non-collapsed range.
    public var hasCrossBlockSelection: Bool {
        guard activeTableCellSelection == nil,
              let selection,
              let range = normalizedRange(for: selection) else {
            return false
        }
        if range.startIndex != range.endIndex {
            return true
        }
        return storedBlocks[range.startIndex].block.kind.isAtomicHeavyBlock && range.startOffset != range.endOffset
    }

    /// Returns `true` only when the selection crosses multiple Flow Segments or includes any Heavy Block,
    /// requiring canvas-coordinated overlays instead of delegating to a single FlowTextView's native TextKit 2 selection.
    public var usesCanvasCrossSegmentHighlight: Bool {
        guard activeTableCellSelection == nil,
              let selection,
              let range = normalizedRange(for: selection) else {
            return false
        }
        let isCollapsed = range.startIndex == range.endIndex && range.startOffset == range.endOffset
        guard !isCollapsed else { return false }

        for idx in range.startIndex...range.endIndex {
            if storedBlocks[idx].block.kind.isHeavyBlock {
                // Single code/HTML block text range is handled natively by its text editor.
                if range.startIndex == range.endIndex {
                    if case .codeBlock = storedBlocks[idx].block.kind {
                        return false
                    }
                    if case .htmlBlock = storedBlocks[idx].block.kind {
                        return false
                    }
                }
                return true
            }
        }
        return false
    }

    /// Selects the entire Document from the first Block's start to the last Block's end.
    @discardableResult
    public func selectAll() -> DocumentSelection? {
        guard let first = storedBlocks.first?.block, let last = storedBlocks.last?.block else {
            return nil
        }
        activeTableCellSelection = nil
        pendingTypingStyle = nil
        pendingTableCellTypingStyle = nil
        let full = DocumentSelection(
            anchor: DocumentPosition(blockID: first.id, utf16Offset: AtomicBlockEdge.leading),
            focus: DocumentPosition(blockID: last.id, utf16Offset: maxSelectionOffset(for: last))
        )
        selection = full
        return full
    }

    /// Computes the observable selection highlight state for a specific Block.
    public func selectionHighlight(forBlockID blockID: BlockID) -> BlockSelectionHighlight {
        guard activeTableCellSelection == nil,
              let selection,
              let range = normalizedRange(for: selection),
              let index = blockIndex(for: blockID) else {
            return .none
        }

        let isCollapsed = range.startIndex == range.endIndex && range.startOffset == range.endOffset
        guard !isCollapsed else { return .none }
        guard index >= range.startIndex && index <= range.endIndex else { return .none }

        let block = storedBlocks[index].block
        if block.kind.isAtomicHeavyBlock {
            return .wholeBlock
        }

        let len = block.runs.utf16Length
        let start = (index == range.startIndex) ? range.startOffset : 0
        let end = (index == range.endIndex) ? range.endOffset : len
        if start == end && range.startIndex == range.endIndex {
            return .none
        }
        return .textRange(start..<end)
    }

    /// Computes the UTF-16 selected range inside a projected Flow Segment for the current Document Selection.
    public func flowSegmentSelectedRange(for segment: FlowSegment) -> Range<Int>? {
        guard activeTableCellSelection == nil,
              let selection,
              let range = normalizedRange(for: selection) else {
            return nil
        }
        let isCollapsed = range.startIndex == range.endIndex && range.startOffset == range.endOffset
        guard !isCollapsed else { return nil }

        var segmentStart: Int?
        var segmentEnd: Int?
        var cursor = 0

        for (segIdx, block) in segment.blocks.enumerated() {
            let blockLen = (block.plainText as NSString).length
            let blockEnd = cursor + blockLen
            if let docIndex = blockIndex(for: block.id),
               docIndex >= range.startIndex && docIndex <= range.endIndex {
                let localStart = (docIndex == range.startIndex) ? range.startOffset : 0
                let localEnd = (docIndex == range.endIndex) ? range.endOffset : blockLen
                let absStart = cursor + max(0, min(localStart, blockLen))
                var absEnd = cursor + max(0, min(localEnd, blockLen))
                if docIndex < range.endIndex && segIdx < segment.blocks.count - 1 {
                    absEnd = blockEnd + 1
                }
                if segmentStart == nil {
                    segmentStart = absStart
                }
                segmentEnd = absEnd
            }
            cursor = blockEnd + 1
        }

        guard let start = segmentStart, let end = segmentEnd, start <= end else {
            return nil
        }
        if start == end && range.startIndex == range.endIndex {
            return nil
        }
        return start..<end
    }

    /// Updates Document Selection during a pointer drag, resolving atomic Heavy Block endpoints
    /// cleanly inside LeafCore.
    @discardableResult
    public func updateDragSelection(
        anchor: DocumentPosition,
        focus target: DocumentPosition,
        didDrag: Bool
    ) -> DocumentSelection? {
        guard let anchorIdx = blockIndex(for: anchor.blockID),
              let targetIdx = blockIndex(for: target.blockID) else {
            return selection
        }

        let anchorBlock = storedBlocks[anchorIdx].block
        let targetBlock = storedBlocks[targetIdx].block
        var resolvedAnchor = DocumentPosition(
            blockID: anchorBlock.id,
            utf16Offset: max(0, min(anchor.utf16Offset, maxSelectionOffset(for: anchorBlock)))
        )
        var resolvedFocus = DocumentPosition(
            blockID: targetBlock.id,
            utf16Offset: max(0, min(target.utf16Offset, maxSelectionOffset(for: targetBlock)))
        )

        if anchorIdx != targetIdx {
            if anchorBlock.kind.isAtomicHeavyBlock {
                resolvedAnchor = DocumentPosition(
                    blockID: anchorBlock.id,
                    utf16Offset: targetIdx < anchorIdx ? AtomicBlockEdge.trailing : AtomicBlockEdge.leading
                )
            }
            if targetBlock.kind.isAtomicHeavyBlock {
                resolvedFocus = DocumentPosition(
                    blockID: targetBlock.id,
                    utf16Offset: targetIdx > anchorIdx ? AtomicBlockEdge.trailing : AtomicBlockEdge.leading
                )
            }
        } else if anchorBlock.kind.isAtomicHeavyBlock {
            resolvedAnchor = DocumentPosition(blockID: anchorBlock.id, utf16Offset: AtomicBlockEdge.leading)
            resolvedFocus = DocumentPosition(
                blockID: anchorBlock.id,
                utf16Offset: didDrag ? AtomicBlockEdge.trailing : AtomicBlockEdge.leading
            )
        }

        activeTableCellSelection = nil
        pendingTypingStyle = nil
        pendingTableCellTypingStyle = nil
        let updated = DocumentSelection(anchor: resolvedAnchor, focus: resolvedFocus)
        selection = updated
        return updated
    }

    /// Promotes a drag that originated inside a Table cell and exited the table bounds
    /// into a whole-table (or cross-block) Document Selection.
    @discardableResult
    public func promoteTableDragToCrossBlock(
        tableBlockID: BlockID,
        target: DocumentPosition
    ) -> DocumentSelection? {
        guard let tableIdx = blockIndex(for: tableBlockID),
              let targetIdx = blockIndex(for: target.blockID) else {
            return selection
        }
        activeTableCellSelection = nil
        pendingTypingStyle = nil
        pendingTableCellTypingStyle = nil

        if targetIdx == tableIdx {
            let wholeTable = DocumentSelection(
                anchor: DocumentPosition(blockID: tableBlockID, utf16Offset: AtomicBlockEdge.leading),
                focus: DocumentPosition(blockID: tableBlockID, utf16Offset: AtomicBlockEdge.trailing)
            )
            selection = wholeTable
            return wholeTable
        }

        let anchor = DocumentPosition(
            blockID: tableBlockID,
            utf16Offset: targetIdx < tableIdx ? AtomicBlockEdge.trailing : AtomicBlockEdge.leading
        )
        let targetBlock = storedBlocks[targetIdx].block
        let resolvedFocus: DocumentPosition
        if targetBlock.kind.isAtomicHeavyBlock {
            resolvedFocus = DocumentPosition(
                blockID: targetBlock.id,
                utf16Offset: targetIdx > tableIdx ? AtomicBlockEdge.trailing : AtomicBlockEdge.leading
            )
        } else {
            resolvedFocus = DocumentPosition(
                blockID: targetBlock.id,
                utf16Offset: max(0, min(target.utf16Offset, maxSelectionOffset(for: targetBlock)))
            )
        }
        let updated = DocumentSelection(anchor: anchor, focus: resolvedFocus)
        selection = updated
        return updated
    }

    /// Extends the current selection's focus to `target`, preserving the current anchor
    /// (or promoting an active table cell selection to whole-table anchor when crossing out of the table).
    @discardableResult
    public func extendSelection(to target: DocumentPosition) -> DocumentSelection? {
        guard let targetIdx = blockIndex(for: target.blockID) else {
            return selection
        }
        let targetBlock = storedBlocks[targetIdx].block
        let clampedTargetOffset = max(0, min(target.utf16Offset, maxSelectionOffset(for: targetBlock)))

        var anchor: DocumentPosition
        if let cellSel = activeTableCellSelection, let tableIdx = blockIndex(for: cellSel.blockID) {
            if targetIdx == tableIdx {
                return selection
            }
            return promoteTableDragToCrossBlock(tableBlockID: cellSel.blockID, target: target)
        } else if let existing = selection, let anchorIdx = blockIndex(for: existing.anchor.blockID) {
            let anchorBlock = storedBlocks[anchorIdx].block
            var anchorOffset = max(0, min(existing.anchor.utf16Offset, maxSelectionOffset(for: anchorBlock)))
            if anchorBlock.kind.isAtomicHeavyBlock && targetIdx != anchorIdx {
                anchorOffset = targetIdx < anchorIdx ? AtomicBlockEdge.trailing : AtomicBlockEdge.leading
            }
            anchor = DocumentPosition(blockID: anchorBlock.id, utf16Offset: anchorOffset)
        } else {
            let fallback = DocumentPosition(blockID: targetBlock.id, utf16Offset: clampedTargetOffset)
            setSelection(.collapsed(at: fallback))
            return selection
        }

        var resolvedFocusOffset = clampedTargetOffset
        if let anchorIdx = blockIndex(for: anchor.blockID),
           targetBlock.kind.isAtomicHeavyBlock,
           targetIdx != anchorIdx {
            resolvedFocusOffset = targetIdx > anchorIdx ? AtomicBlockEdge.trailing : AtomicBlockEdge.leading
        }

        let updated = DocumentSelection(
            anchor: anchor,
            focus: DocumentPosition(blockID: targetBlock.id, utf16Offset: resolvedFocusOffset)
        )
        pendingTypingStyle = nil
        pendingTableCellTypingStyle = nil
        selection = updated
        return updated
    }

    /// Extends or shrinks the Document Selection vertically across block boundaries (Shift+Up / Shift+Down).
    @discardableResult
    public func extendSelectionVertically(_ direction: SelectionVerticalDirection) -> DocumentSelection? {
        guard !storedBlocks.isEmpty else { return nil }
        pendingTypingStyle = nil
        pendingTableCellTypingStyle = nil

        // Crossing out of a Table cell promotes the table to whole-block selection.
        if let cellSel = activeTableCellSelection, let tableIdx = blockIndex(for: cellSel.blockID) {
            activeTableCellSelection = nil
            let tableID = cellSel.blockID
            let anchor = DocumentPosition(
                blockID: tableID,
                utf16Offset: direction == .up ? AtomicBlockEdge.trailing : AtomicBlockEdge.leading
            )
            let targetIdx = direction == .up ? tableIdx - 1 : tableIdx + 1
            let focus: DocumentPosition
            if targetIdx >= 0 && targetIdx < storedBlocks.count {
                focus = entryPosition(
                    at: targetIdx,
                    relativeToAnchorIndex: tableIdx,
                    movingDirection: direction
                )
            } else {
                focus = DocumentPosition(
                    blockID: tableID,
                    utf16Offset: direction == .up ? AtomicBlockEdge.leading : AtomicBlockEdge.trailing
                )
            }
            let updated = DocumentSelection(anchor: anchor, focus: focus)
            selection = updated
            return updated
        }

        guard let current = selection,
              let anchorIdx = blockIndex(for: current.anchor.blockID),
              let focusIdx = blockIndex(for: current.focus.blockID) else {
            return selectAll()
        }

        var anchor = current.anchor
        let focus = current.focus
        let focusBlock = storedBlocks[focusIdx].block

        if current.isCollapsed && focusBlock.kind.isAtomicHeavyBlock {
            anchor = DocumentPosition(
                blockID: focusBlock.id,
                utf16Offset: direction == .up ? AtomicBlockEdge.trailing : AtomicBlockEdge.leading
            )
        }

        // Code blocks step line-by-line internally before crossing out of the block.
        if case .codeBlock = focusBlock.kind {
            let lineRanges = utf16LineRanges(in: focusBlock.plainText)
            if lineRanges.count > 1 {
                let currentLineIdx = lineIndex(forUTF16Offset: focus.utf16Offset, in: lineRanges)
                let nextLineIdx = direction == .down ? currentLineIdx + 1 : currentLineIdx - 1
                if nextLineIdx >= 0 && nextLineIdx < lineRanges.count {
                    let isAnchorBeforeFocus = anchorIdx < focusIdx
                        || (anchorIdx == focusIdx && anchor.utf16Offset <= focus.utf16Offset)
                    let isAnchorAfterFocus = anchorIdx > focusIdx
                        || (anchorIdx == focusIdx && anchor.utf16Offset >= focus.utf16Offset)
                    let targetOffset: Int
                    if direction == .down {
                        targetOffset = isAnchorBeforeFocus ? lineRanges[nextLineIdx].upperBound : lineRanges[nextLineIdx].lowerBound
                    } else {
                        targetOffset = isAnchorAfterFocus ? lineRanges[nextLineIdx].lowerBound : lineRanges[nextLineIdx].upperBound
                    }
                    let updated = DocumentSelection(
                        anchor: anchor,
                        focus: DocumentPosition(blockID: focusBlock.id, utf16Offset: targetOffset)
                    )
                    selection = updated
                    return updated
                }
            }
        }

        let targetIdx = direction == .down ? focusIdx + 1 : focusIdx - 1
        let nextFocus: DocumentPosition
        if targetIdx < 0 {
            nextFocus = DocumentPosition(blockID: storedBlocks[0].block.id, utf16Offset: AtomicBlockEdge.leading)
        } else if targetIdx >= storedBlocks.count {
            let last = storedBlocks[storedBlocks.count - 1].block
            nextFocus = DocumentPosition(blockID: last.id, utf16Offset: maxSelectionOffset(for: last))
        } else if targetIdx == anchorIdx {
            nextFocus = anchor
        } else {
            nextFocus = entryPosition(
                at: targetIdx,
                relativeToAnchorIndex: anchorIdx,
                movingDirection: direction
            )
        }

        let updated = DocumentSelection(anchor: anchor, focus: nextFocus)
        selection = updated
        return updated
    }

    /// Collapses the current Document Selection to its leading (`start`) or trailing (`end`) boundary.
    @discardableResult
    public func collapseSelection(toStart: Bool) -> DocumentPosition? {
        guard let current = selection, let range = normalizedRange(for: current) else {
            return nil
        }
        let targetIdx = toStart ? range.startIndex : range.endIndex
        let targetBlock = storedBlocks[targetIdx].block
        let rawOffset = toStart ? range.startOffset : range.endOffset
        let targetOffset = targetBlock.kind.isAtomicHeavyBlock ? AtomicBlockEdge.leading : rawOffset
        let pos = DocumentPosition(blockID: targetBlock.id, utf16Offset: targetOffset)
        setSelection(.collapsed(at: pos))
        return pos
    }

    /// Deletes the active non-collapsed Document Selection (including cross-block ranges),
    /// or deletes backward from the collapsed caret when no range is selected.
    @discardableResult
    public func deleteSelection() -> DocumentPosition? {
        guard let current = selection else { return nil }
        if !current.isCollapsed {
            return replaceText(in: current, with: "")
        }
        return deleteBackward(at: current.focus)
    }

    /// Deletes a non-collapsed Document Selection (if any) and inserts a paragraph break
    /// at the resulting caret as a single atomic Undo transaction.
    @discardableResult
    public func replaceSelectionWithParagraphBreak(_ explicitSelection: DocumentSelection? = nil) -> DocumentPosition? {
        recordUndoMutation {
            guard let target = explicitSelection ?? selection else { return nil }
            if !target.isCollapsed {
                let caret = replaceText(in: target, with: "")
                return insertParagraphBreak(at: caret)
            }
            return insertParagraphBreak(at: target.focus)
        }
    }

    // MARK: - Cross-Block Replacement & Merge Helpers

    internal func replaceSelectedAtomicHeavyBlock(at index: Int, with replacement: String) -> DocumentPosition {
        let blockID = storedBlocks[index].block.id
        if replacement.isEmpty {
            return deleteHeavyBlock(at: blockID)
        }
        let oldKind = storedBlocks[index].block.kind
        storedBlocks[index].markDirty(kind: .paragraph, runs: [InlineRun(text: "")])
        resetBoundarySeparatorsIfNeeded(at: index, oldKind: oldKind, newKind: .paragraph)
        hasStructuralChanges = true
        syncFlowSegmentIDs()
        return replaceText(
            in: .collapsed(at: DocumentPosition(blockID: blockID, utf16Offset: 0)),
            with: replacement
        )
    }

    /// Handles cross-block `replaceText` when either endpoint is a Heavy Block or the entire Document is wiped.
    /// Returns `nil` when both endpoints are Flow text blocks (falling through to compatible Flow merge).
    internal func replaceCrossBlockRange(
        _ range: NormalizedBlockRange,
        with replacement: String
    ) -> DocumentPosition? {
        let lastIndex = storedBlocks.count - 1
        let isEntireDocument = range.startIndex == 0
            && range.startOffset == 0
            && range.endIndex == lastIndex
            && range.endOffset == maxSelectionOffset(for: storedBlocks[lastIndex].block)

        if isEntireDocument {
            pendingTypingStyle = nil
            let leadingSeparator = storedBlocks[0].separatorBefore ?? ""
            let freshBlock = StoredBlock(
                block: Block(kind: .paragraph, runs: [InlineRun(text: "")], isDirty: true),
                rawMarkdown: nil,
                separatorBefore: leadingSeparator
            )
            storedBlocks = [freshBlock]
            hasStructuralChanges = true
            syncFlowSegmentIDs()
            let startPos = DocumentPosition(blockID: freshBlock.block.id, utf16Offset: 0)
            if replacement.isEmpty {
                selection = .collapsed(at: startPos)
                return startPos
            }
            return replaceText(in: .collapsed(at: startPos), with: replacement)
        }

        let startKind = storedBlocks[range.startIndex].block.kind
        let endKind = storedBlocks[range.endIndex].block.kind

        let startIsAtomic = startKind.isAtomicHeavyBlock
        let endIsAtomic = endKind.isAtomicHeavyBlock
        let startIsCode: Bool
        if case .codeBlock = startKind { startIsCode = true } else { startIsCode = false }
        let endIsCode: Bool
        if case .codeBlock = endKind { endIsCode = true } else { endIsCode = false }
        let startIsFlow = !startKind.isHeavyBlock
        let endIsFlow = !endKind.isHeavyBlock

        if startIsFlow && endIsFlow {
            return nil
        }

        pendingTypingStyle = nil

        if startIsCode && endIsCode {
            let startText = storedBlocks[range.startIndex].block.plainText as NSString
            let endText = storedBlocks[range.endIndex].block.plainText as NSString
            let prefix = startText.substring(to: min(range.startOffset, startText.length))
            let suffix = endText.substring(from: min(range.endOffset, endText.length))
            storedBlocks[range.startIndex].markDirty(runs: [InlineRun(text: prefix + replacement + suffix)])
            storedBlocks.removeSubrange((range.startIndex + 1)...range.endIndex)
            normalizeSeparatorAfterDeletion(at: range.startIndex + 1)
            hasStructuralChanges = true
            syncFlowSegmentIDs()
            let caret = DocumentPosition(
                blockID: storedBlocks[range.startIndex].block.id,
                utf16Offset: (prefix as NSString).length + (replacement as NSString).length
            )
            selection = .collapsed(at: caret)
            return caret
        }

        let startFullyConsumed = startIsAtomic || (startIsCode && range.startOffset == 0)
        let endLen = storedBlocks[range.endIndex].block.runs.utf16Length
        let endFullyConsumed = endIsAtomic
            || (endIsCode && range.endOffset >= endLen)
            || (endIsFlow && range.endOffset >= endLen && startIsCode)

        if startFullyConsumed && endFullyConsumed {
            return deleteOrReplaceWholeBlockRange(range.startIndex...range.endIndex, with: replacement)
        }

        if startFullyConsumed {
            let leadingSeparator = range.startIndex == 0 ? storedBlocks[0].separatorBefore : nil
            storedBlocks.removeSubrange(range.startIndex..<range.endIndex)
            if range.startIndex == 0 {
                storedBlocks[0].separatorBefore = leadingSeparator ?? ""
            } else {
                normalizeSeparatorAfterDeletion(at: range.startIndex)
                renumberJoinedOrderedList(at: range.startIndex)
            }
            hasStructuralChanges = true
            syncFlowSegmentIDs()
            let survivingID = storedBlocks[range.startIndex].block.id
            let trimSelection = DocumentSelection(
                anchor: DocumentPosition(blockID: survivingID, utf16Offset: 0),
                focus: DocumentPosition(blockID: survivingID, utf16Offset: range.endOffset)
            )
            return replaceText(in: trimSelection, with: replacement)
        }

        if endFullyConsumed {
            storedBlocks.removeSubrange((range.startIndex + 1)...range.endIndex)
            renumberJoinedOrderedList(at: range.startIndex + 1)
            return trimStartBlockTailAndReplace(at: range.startIndex, fromOffset: range.startOffset, with: replacement)
        }

        // Incompatible endpoints where both have surviving content (Flow <-> partial Code).
        if startIsFlow && endIsCode {
            let endText = storedBlocks[range.endIndex].block.plainText as NSString
            let survivingCode = endText.substring(from: min(range.endOffset, endText.length))
            storedBlocks[range.endIndex].markDirty(runs: [InlineRun(text: survivingCode)])
        } else if startIsCode && endIsFlow {
            let endRuns = storedBlocks[range.endIndex].block.runs
            let survivingRuns = endRuns.sliced(utf16Start: range.endOffset, utf16End: endRuns.utf16Length)
            storedBlocks[range.endIndex].markDirty(runs: survivingRuns)
        } else {
            return nil
        }

        if range.startIndex + 1 < range.endIndex {
            storedBlocks.removeSubrange((range.startIndex + 1)..<range.endIndex)
        }
        return trimStartBlockTailAndReplace(at: range.startIndex, fromOffset: range.startOffset, with: replacement)
    }

    private func trimStartBlockTailAndReplace(
        at startIndex: Int,
        fromOffset startOffset: Int,
        with replacement: String
    ) -> DocumentPosition {
        normalizeSeparatorAfterDeletion(at: startIndex + 1)
        hasStructuralChanges = true
        syncFlowSegmentIDs()
        let startBlock = storedBlocks[startIndex].block
        let trimSelection = DocumentSelection(
            anchor: DocumentPosition(blockID: startBlock.id, utf16Offset: startOffset),
            focus: DocumentPosition(blockID: startBlock.id, utf16Offset: startBlock.runs.utf16Length)
        )
        return replaceText(in: trimSelection, with: replacement)
    }

    private func deleteOrReplaceWholeBlockRange(
        _ indices: ClosedRange<Int>,
        with replacement: String
    ) -> DocumentPosition {
        let startIndex = indices.lowerBound
        let leadingSeparator = startIndex == 0 ? storedBlocks[0].separatorBefore : nil
        storedBlocks.removeSubrange(indices)
        hasStructuralChanges = true

        if !replacement.isEmpty {
            let inserted = StoredBlock(
                block: Block(kind: .paragraph, runs: [InlineRun(text: "")], isDirty: true),
                rawMarkdown: nil,
                separatorBefore: startIndex == 0 ? (leadingSeparator ?? "") : nil
            )
            storedBlocks.insert(inserted, at: startIndex)
            normalizeSeparatorAfterDeletion(at: startIndex + 1)
            syncFlowSegmentIDs()
            return replaceText(
                in: .collapsed(at: DocumentPosition(blockID: inserted.block.id, utf16Offset: 0)),
                with: replacement
            )
        }

        if storedBlocks.isEmpty {
            let fallback = StoredBlock(
                block: Block(kind: .paragraph, runs: [InlineRun(text: "")], isDirty: true),
                rawMarkdown: nil,
                separatorBefore: leadingSeparator ?? ""
            )
            storedBlocks.append(fallback)
            syncFlowSegmentIDs()
            let caret = DocumentPosition(blockID: fallback.block.id, utf16Offset: 0)
            selection = .collapsed(at: caret)
            return caret
        }

        if startIndex == 0 {
            storedBlocks[0].separatorBefore = leadingSeparator ?? ""
        } else {
            normalizeSeparatorAfterDeletion(at: startIndex)
            renumberJoinedOrderedList(at: startIndex)
        }
        syncFlowSegmentIDs()

        let caret: DocumentPosition
        if startIndex > 0 {
            let prev = storedBlocks[startIndex - 1].block
            let offset = prev.kind.isAtomicHeavyBlock ? AtomicBlockEdge.leading : prev.runs.utf16Length
            caret = DocumentPosition(blockID: prev.id, utf16Offset: offset)
        } else {
            let next = storedBlocks[0].block
            caret = DocumentPosition(blockID: next.id, utf16Offset: AtomicBlockEdge.leading)
        }
        selection = .collapsed(at: caret)
        return caret
    }

    internal func normalizeSeparatorAfterDeletion(at index: Int) {
        guard index > 0 && index < storedBlocks.count else { return }
        let prevKind = storedBlocks[index - 1].block.kind
        let currKind = storedBlocks[index].block.kind
        if let existing = storedBlocks[index].separatorBefore,
           !existing.contains("\n\n") && !existing.contains("\r\n\r\n") {
            let bothLists: Bool
            if case .listItem = prevKind, case .listItem = currKind { bothLists = true } else { bothLists = false }
            let bothQuotes: Bool
            if case .blockquote = prevKind, case .blockquote = currKind { bothQuotes = true } else { bothQuotes = false }
            if !bothLists && !bothQuotes {
                storedBlocks[index].separatorBefore = nil
            }
        }
    }

    // MARK: - Selection Line Helpers

    private func entryPosition(
        at targetIdx: Int,
        relativeToAnchorIndex anchorIdx: Int,
        movingDirection direction: SelectionVerticalDirection
    ) -> DocumentPosition {
        let block = storedBlocks[targetIdx].block
        if block.kind.isAtomicHeavyBlock {
            return DocumentPosition(
                blockID: block.id,
                utf16Offset: targetIdx > anchorIdx ? AtomicBlockEdge.trailing : AtomicBlockEdge.leading
            )
        }
        if case .codeBlock = block.kind {
            let lines = utf16LineRanges(in: block.plainText)
            if targetIdx > anchorIdx {
                let targetLine = direction == .down ? lines.first : lines.last
                return DocumentPosition(blockID: block.id, utf16Offset: targetLine?.upperBound ?? block.runs.utf16Length)
            } else {
                let targetLine = direction == .up ? lines.last : lines.first
                return DocumentPosition(blockID: block.id, utf16Offset: targetLine?.lowerBound ?? 0)
            }
        }
        let offset = targetIdx > anchorIdx ? block.runs.utf16Length : 0
        return DocumentPosition(blockID: block.id, utf16Offset: offset)
    }

    private func utf16LineRanges(in text: String) -> [Range<Int>] {
        let ns = text as NSString
        let total = ns.length
        if total == 0 {
            return [0..<0]
        }
        var ranges: [Range<Int>] = []
        var lineStart = 0
        var idx = 0
        while idx < total {
            if ns.character(at: idx) == 0x0A {
                ranges.append(lineStart..<idx)
                lineStart = idx + 1
            }
            idx += 1
        }
        ranges.append(lineStart..<total)
        return ranges
    }

    private func lineIndex(forUTF16Offset offset: Int, in lineRanges: [Range<Int>]) -> Int {
        for (idx, range) in lineRanges.enumerated() {
            if offset <= range.upperBound || idx == lineRanges.count - 1 {
                return idx
            }
        }
        return 0
    }
}
