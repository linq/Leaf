import Foundation

extension EditorSession {
    // MARK: - Interactive GFM Table Operations

    @discardableResult
    public func insertTable(
        after blockID: BlockID? = nil,
        columns: Int = 3,
        bodyRows: Int = 1
    ) -> BlockID {
        recordUndoMutation {
            insertTableUnrecorded(after: blockID, columns: columns, bodyRows: bodyRows)
        }
    }

    private func insertTableUnrecorded(
        after blockID: BlockID? = nil,
        columns: Int = 3,
        bodyRows: Int = 1
    ) -> BlockID {
        let colCount = max(1, columns)
        let bodyCount = max(1, bodyRows)
        let tableData = TableData(
            alignments: Array(repeating: .left, count: colCount),
            headers: Array(repeating: TableCell(), count: colCount),
            rows: Array(repeating: Array(repeating: TableCell(), count: colCount), count: bodyCount)
        )
        pendingTypingStyle = nil

        let targetIndex: Int?
        if let blockID {
            targetIndex = blockIndex(for: blockID)
        } else if let selectedID = selection?.focus.blockID {
            targetIndex = blockIndex(for: selectedID)
        } else {
            targetIndex = storedBlocks.isEmpty ? nil : storedBlocks.count - 1
        }

        let createdBlockID: BlockID
        if let idx = targetIndex,
           storedBlocks[idx].block.kind == .paragraph,
           storedBlocks[idx].block.plainText.isEmpty {
            let oldKind = storedBlocks[idx].block.kind
            storedBlocks[idx].markDirty(kind: .table(tableData), runs: [InlineRun(text: "")])
            resetBoundarySeparatorsIfNeeded(at: idx, oldKind: oldKind, newKind: .table(tableData))
            createdBlockID = storedBlocks[idx].block.id
        } else {
            let newBlock = StoredBlock(
                block: Block(kind: .table(tableData), runs: [InlineRun(text: "")], isDirty: true),
                rawMarkdown: nil,
                separatorBefore: nil
            )
            let insertionIndex = targetIndex.map { $0 + 1 } ?? storedBlocks.count
            storedBlocks.insert(newBlock, at: insertionIndex)
            // Reset separator on the following block so inserting a table inside a list or
            // blockquote always emits a clean blank line after the table.
            if insertionIndex + 1 < storedBlocks.count {
                storedBlocks[insertionIndex + 1].separatorBefore = nil
            }
            createdBlockID = newBlock.block.id
        }

        hasStructuralChanges = true
        syncFlowSegmentIDs()
        let caret = DocumentPosition(blockID: createdBlockID, utf16Offset: 0)
        self.selection = .collapsed(at: caret)
        self.activeTableCellSelection = TableCellSelection(
            blockID: createdBlockID,
            coordinate: TableCellCoordinate(row: 0, column: 0),
            utf16Range: 0..<0
        )
        return createdBlockID
    }

    @discardableResult
    public func moveToNextTableCell(
        in blockID: BlockID,
        from coordinate: TableCellCoordinate
    ) -> TableNavigationResult {
        recordUndoMutation {
            moveToNextTableCellUnrecorded(in: blockID, from: coordinate)
        }
    }

    private func moveToNextTableCellUnrecorded(
        in blockID: BlockID,
        from coordinate: TableCellCoordinate
    ) -> TableNavigationResult {
        guard let index = blockIndex(for: blockID),
              case .table(var table) = storedBlocks[index].block.kind else {
            return .exitedBelow(nil)
        }
        let colCount = table.columnCount
        let rowCount = table.rowCount
        if coordinate.column + 1 < colCount {
            let next = TableCellCoordinate(row: coordinate.row, column: coordinate.column + 1)
            setTableCellSelection(TableCellSelection(blockID: blockID, coordinate: next, utf16Range: 0..<0))
            return .movedToCell(next, didAppendRow: false)
        }
        if coordinate.row + 1 < rowCount {
            let next = TableCellCoordinate(row: coordinate.row + 1, column: 0)
            setTableCellSelection(TableCellSelection(blockID: blockID, coordinate: next, utf16Range: 0..<0))
            return .movedToCell(next, didAppendRow: false)
        }
        // Last cell + Tab: smoothly append a new body row and focus its first cell
        table.rows.append(Array(repeating: TableCell(), count: colCount))
        storedBlocks[index].markDirty(kind: .table(table))
        let next = TableCellCoordinate(row: table.rowCount - 1, column: 0)
        setTableCellSelection(TableCellSelection(blockID: blockID, coordinate: next, utf16Range: 0..<0))
        return .movedToCell(next, didAppendRow: true)
    }

    @discardableResult
    public func moveToPreviousTableCell(
        in blockID: BlockID,
        from coordinate: TableCellCoordinate
    ) -> TableNavigationResult {
        guard let index = blockIndex(for: blockID),
              case .table(let table) = storedBlocks[index].block.kind else {
            return .exitedAbove(nil)
        }
        if coordinate.column > 0 {
            let prev = TableCellCoordinate(row: coordinate.row, column: coordinate.column - 1)
            setTableCellSelection(TableCellSelection(blockID: blockID, coordinate: prev, utf16Range: 0..<0))
            return .movedToCell(prev, didAppendRow: false)
        }
        if coordinate.row > 0 {
            let prev = TableCellCoordinate(row: coordinate.row - 1, column: table.columnCount - 1)
            setTableCellSelection(TableCellSelection(blockID: blockID, coordinate: prev, utf16Range: 0..<0))
            return .movedToCell(prev, didAppendRow: false)
        }
        return exitTableAbovePosition(fromIndex: index)
    }

    @discardableResult
    public func moveTableCellVertically(
        in blockID: BlockID,
        from coordinate: TableCellCoordinate,
        deltaRow: Int
    ) -> TableNavigationResult {
        guard let index = blockIndex(for: blockID),
              case .table(let table) = storedBlocks[index].block.kind else {
            return deltaRow < 0 ? .exitedAbove(nil) : .exitedBelow(nil)
        }
        let targetRow = coordinate.row + deltaRow
        if targetRow < 0 {
            return exitTableAbovePosition(fromIndex: index)
        }
        if targetRow >= table.rowCount {
            return exitTableBelowPosition(fromIndex: index)
        }
        let clampedCol = max(0, min(coordinate.column, table.columnCount - 1))
        let next = TableCellCoordinate(row: targetRow, column: clampedCol)
        setTableCellSelection(TableCellSelection(blockID: blockID, coordinate: next, utf16Range: 0..<0))
        return .movedToCell(next, didAppendRow: false)
    }

    @discardableResult
    public func exitTableBelow(at blockID: BlockID) -> DocumentPosition {
        recordUndoMutation {
            guard let index = blockIndex(for: blockID) else {
                return selection?.focus ?? DocumentPosition(blockID: blockID, utf16Offset: 0)
            }
            pendingTypingStyle = nil
            activeTableCellSelection = nil
            if index + 1 < storedBlocks.count, !storedBlocks[index + 1].block.kind.isHeavyBlock {
                let nextBlock = storedBlocks[index + 1].block
                let caret = DocumentPosition(blockID: nextBlock.id, utf16Offset: 0)
                self.selection = .collapsed(at: caret)
                return caret
            }
            return exitHeavyBlockBelow(at: blockID)
        }
    }

    @discardableResult
    public func insertTableRow(
        in blockID: BlockID,
        afterRow row: Int? = nil
    ) -> TableCellCoordinate? {
        recordUndoMutation {
            insertTableRowUnrecorded(in: blockID, afterRow: row)
        }
    }

    private func insertTableRowUnrecorded(
        in blockID: BlockID,
        afterRow row: Int? = nil
    ) -> TableCellCoordinate? {
        guard let index = blockIndex(for: blockID),
              case .table(var table) = storedBlocks[index].block.kind else {
            return nil
        }
        let newRow = Array(repeating: TableCell(), count: table.columnCount)
        let bodyInsertIndex: Int
        if let row {
            bodyInsertIndex = max(0, min(row, table.rows.count))
        } else {
            bodyInsertIndex = table.rows.count
        }
        table.rows.insert(newRow, at: bodyInsertIndex)
        storedBlocks[index].markDirty(kind: .table(table))
        let target = TableCellCoordinate(row: bodyInsertIndex + 1, column: 0)
        setTableCellSelection(TableCellSelection(blockID: blockID, coordinate: target, utf16Range: 0..<0))
        return target
    }

    @discardableResult
    public func deleteTableRow(
        in blockID: BlockID,
        atRow row: Int
    ) -> TableCellCoordinate? {
        recordUndoMutation {
            deleteTableRowUnrecorded(in: blockID, atRow: row)
        }
    }

    private func deleteTableRowUnrecorded(
        in blockID: BlockID,
        atRow row: Int
    ) -> TableCellCoordinate? {
        guard let index = blockIndex(for: blockID),
              case .table(var table) = storedBlocks[index].block.kind,
              row >= 1,
              row - 1 < table.rows.count else {
            return nil
        }
        table.rows.remove(at: row - 1)
        storedBlocks[index].markDirty(kind: .table(table))
        let currentCol = activeTableCellSelection?.blockID == blockID
            ? min(activeTableCellSelection?.coordinate.column ?? 0, table.columnCount - 1)
            : 0
        let clampedRow = min(row, table.rowCount - 1)
        let target = TableCellCoordinate(row: clampedRow, column: currentCol)
        setTableCellSelection(TableCellSelection(blockID: blockID, coordinate: target, utf16Range: 0..<0))
        return target
    }

    @discardableResult
    public func insertTableColumn(
        in blockID: BlockID,
        afterColumn column: Int? = nil
    ) -> TableCellCoordinate? {
        recordUndoMutation {
            insertTableColumnUnrecorded(in: blockID, afterColumn: column)
        }
    }

    private func insertTableColumnUnrecorded(
        in blockID: BlockID,
        afterColumn column: Int? = nil
    ) -> TableCellCoordinate? {
        guard let index = blockIndex(for: blockID),
              case .table(var table) = storedBlocks[index].block.kind else {
            return nil
        }
        let insertIndex: Int
        if let column {
            insertIndex = max(0, min(column + 1, table.columnCount))
        } else {
            insertIndex = table.columnCount
        }
        table.alignments.insert(.left, at: insertIndex)
        table.headers.insert(TableCell(), at: insertIndex)
        for rowIdx in table.rows.indices {
            table.rows[rowIdx].insert(TableCell(), at: insertIndex)
        }
        storedBlocks[index].markDirty(kind: .table(table))
        let targetRow = activeTableCellSelection?.blockID == blockID
            ? min(activeTableCellSelection?.coordinate.row ?? 0, table.rowCount - 1)
            : 0
        let target = TableCellCoordinate(row: targetRow, column: insertIndex)
        setTableCellSelection(TableCellSelection(blockID: blockID, coordinate: target, utf16Range: 0..<0))
        return target
    }

    @discardableResult
    public func deleteTableColumn(
        in blockID: BlockID,
        atColumn column: Int
    ) -> TableCellCoordinate? {
        recordUndoMutation {
            deleteTableColumnUnrecorded(in: blockID, atColumn: column)
        }
    }

    private func deleteTableColumnUnrecorded(
        in blockID: BlockID,
        atColumn column: Int
    ) -> TableCellCoordinate? {
        guard let index = blockIndex(for: blockID),
              case .table(var table) = storedBlocks[index].block.kind,
              table.columnCount > 1,
              column >= 0 && column < table.columnCount else {
            return nil
        }
        table.alignments.remove(at: column)
        table.headers.remove(at: column)
        for rowIdx in table.rows.indices {
            table.rows[rowIdx].remove(at: column)
        }
        storedBlocks[index].markDirty(kind: .table(table))
        let targetRow = activeTableCellSelection?.blockID == blockID
            ? min(activeTableCellSelection?.coordinate.row ?? 0, table.rowCount - 1)
            : 0
        let clampedCol = min(column, table.columnCount - 1)
        let target = TableCellCoordinate(row: targetRow, column: clampedCol)
        setTableCellSelection(TableCellSelection(blockID: blockID, coordinate: target, utf16Range: 0..<0))
        return target
    }

    @discardableResult
    public func setTableColumnAlignment(
        _ alignment: TableColumnAlignment,
        in blockID: BlockID,
        column: Int
    ) -> Bool {
        recordUndoMutation {
            guard let index = blockIndex(for: blockID),
                  case .table(var table) = storedBlocks[index].block.kind,
                  column >= 0 && column < table.columnCount else {
                return false
            }
            guard table.alignments[column] != alignment else { return true }
            table.alignments[column] = alignment
            storedBlocks[index].markDirty(kind: .table(table))
            return true
        }
    }

    public func currentTableCellTypingStyle(
        blockID: BlockID,
        coordinate: TableCellCoordinate,
        utf16Offset: Int,
        isReplacingRange: Bool = false
    ) -> TypingStyle {
        if !isReplacingRange,
           let pending = pendingTableCellTypingStyle,
           pending.blockID == blockID,
           pending.coordinate == coordinate,
           pending.utf16Offset == utf16Offset {
            return pending.style
        }
        guard let index = blockIndex(for: blockID),
              case .table(let table) = storedBlocks[index].block.kind,
              let cell = table.cell(at: coordinate) else {
            return .plain
        }
        return cell.runs.styleAtInsertion(utf16Offset: utf16Offset, isReplacingRange: isReplacingRange)
    }

    @discardableResult
    public func replaceTextInTableCell(
        blockID: BlockID,
        coordinate: TableCellCoordinate,
        utf16Range: Range<Int>,
        with replacement: String
    ) -> Int {
        recordUndoMutation {
            replaceTextInTableCellUnrecorded(
                blockID: blockID,
                coordinate: coordinate,
                utf16Range: utf16Range,
                with: replacement
            )
        }
    }

    private func replaceTextInTableCellUnrecorded(
        blockID: BlockID,
        coordinate: TableCellCoordinate,
        utf16Range: Range<Int>,
        with replacement: String
    ) -> Int {
        guard let index = blockIndex(for: blockID),
              case .table(var table) = storedBlocks[index].block.kind,
              let cell = table.cell(at: coordinate) else {
            return utf16Range.lowerBound
        }

        let singleLine = Self.flattenLineBreaks(in: replacement)
        let totalLen = cell.runs.utf16Length
        let start = max(0, min(utf16Range.lowerBound, totalLen))
        let end = max(start, min(utf16Range.upperBound, totalLen))
        let isCollapsed = start == end

        let insertionStyle = currentTableCellTypingStyle(
            blockID: blockID,
            coordinate: coordinate,
            utf16Offset: start,
            isReplacingRange: !isCollapsed
        )
        pendingTableCellTypingStyle = nil

        var merged = cell.runs.sliced(utf16Start: 0, utf16End: start)
        if !singleLine.isEmpty {
            merged.appendMerged(
                InlineRun(
                    text: singleLine,
                    style: insertionStyle.style,
                    linkDestination: insertionStyle.linkDestination
                )
            )
        }
        for run in cell.runs.sliced(utf16Start: end, utf16End: totalLen) {
            merged.appendMerged(run)
        }
        if merged.isEmpty {
            merged = [InlineRun(text: "")]
        }

        var caretOffset = start + (singleLine as NSString).length
        var resetToPlain = false
        if !singleLine.isEmpty && mode == .rendered && !isComposing,
           let outcome = InlineInputRuleEngine.apply(
               to: merged,
               editStartOffset: start,
               caretOffset: caretOffset
           ) {
            merged = outcome.runs
            caretOffset = outcome.caretOffset
            resetToPlain = outcome.triggeredAtCaret
        }

        table.setCell(TableCell(runs: merged), at: coordinate)
        storedBlocks[index].markDirty(kind: .table(table))

        if resetToPlain {
            pendingTableCellTypingStyle = PendingTableCellTypingStyle(
                style: .plain,
                blockID: blockID,
                coordinate: coordinate,
                utf16Offset: caretOffset
            )
        }
        activeTableCellSelection = TableCellSelection(
            blockID: blockID,
            coordinate: coordinate,
            utf16Range: caretOffset..<caretOffset
        )
        selection = .collapsed(at: DocumentPosition(blockID: blockID, utf16Offset: 0))
        return caretOffset
    }

    @discardableResult
    public func deleteBackwardInTableCell(
        blockID: BlockID,
        coordinate: TableCellCoordinate,
        utf16Offset: Int
    ) -> Int {
        guard let index = blockIndex(for: blockID),
              case .table(let table) = storedBlocks[index].block.kind,
              let cell = table.cell(at: coordinate) else {
            return utf16Offset
        }
        let plain = cell.plainText as NSString
        let clamped = max(0, min(utf16Offset, plain.length))
        guard clamped > 0 else { return 0 }
        let composed = plain.rangeOfComposedCharacterSequence(at: clamped - 1)
        return replaceTextInTableCell(
            blockID: blockID,
            coordinate: coordinate,
            utf16Range: composed.location..<clamped,
            with: ""
        )
    }

    public func tableCellLink(
        blockID: BlockID,
        coordinate: TableCellCoordinate,
        utf16Offset: Int,
        includeTrailingEdge: Bool = true
    ) -> InlineLink? {
        guard mode == .rendered,
              let index = blockIndex(for: blockID),
              case .table(let table) = storedBlocks[index].block.kind,
              let cell = table.cell(at: coordinate) else {
            return nil
        }
        return cell.runs.inlineLink(
            at: utf16Offset,
            blockID: blockID,
            includeTrailingEdge: includeTrailingEdge
        )
    }

    public func tableCellLink(in cellSelection: TableCellSelection) -> InlineLink? {
        guard mode == .rendered,
              let index = blockIndex(for: cellSelection.blockID),
              case .table(let table) = storedBlocks[index].block.kind,
              let cell = table.cell(at: cellSelection.coordinate) else {
            return nil
        }
        let totalLen = cell.runs.utf16Length
        let start = max(0, min(cellSelection.utf16Range.lowerBound, totalLen))
        let end = max(start, min(cellSelection.utf16Range.upperBound, totalLen))
        if start == end {
            return cell.runs.inlineLink(at: start, blockID: cellSelection.blockID, includeTrailingEdge: true)
        }
        guard let startLink = cell.runs.inlineLink(at: start, blockID: cellSelection.blockID, includeTrailingEdge: false),
              let endLink = cell.runs.inlineLink(at: end, blockID: cellSelection.blockID, includeTrailingEdge: true),
              startLink == endLink else {
            return nil
        }
        return startLink
    }

    public func tableCellPlainText(in cellSelection: TableCellSelection) -> String {
        guard let index = blockIndex(for: cellSelection.blockID),
              case .table(let table) = storedBlocks[index].block.kind,
              let cell = table.cell(at: cellSelection.coordinate) else {
            return ""
        }
        let totalLen = cell.runs.utf16Length
        let start = max(0, min(cellSelection.utf16Range.lowerBound, totalLen))
        let end = max(start, min(cellSelection.utf16Range.upperBound, totalLen))
        return cell.runs.sliced(utf16Start: start, utf16End: end).map(\.text).joined()
    }

    @discardableResult
    public func setTableCellLink(
        blockID: BlockID,
        coordinate: TableCellCoordinate,
        utf16Range: Range<Int>,
        text: String,
        destination: String
    ) -> Int {
        recordUndoMutation {
            setTableCellLinkUnrecorded(
                blockID: blockID,
                coordinate: coordinate,
                utf16Range: utf16Range,
                text: text,
                destination: destination
            )
        }
    }

    private func setTableCellLinkUnrecorded(
        blockID: BlockID,
        coordinate: TableCellCoordinate,
        utf16Range: Range<Int>,
        text: String,
        destination: String
    ) -> Int {
        guard let index = blockIndex(for: blockID),
              case .table(var table) = storedBlocks[index].block.kind,
              let cell = table.cell(at: coordinate) else {
            return utf16Range.upperBound
        }

        let trimmedDestination = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDestination.isEmpty else {
            return removeTableCellLink(blockID: blockID, coordinate: coordinate, utf16Range: utf16Range)
        }

        let (merged, newOffset) = Self.applyingLink(
            to: cell.runs,
            utf16Range: utf16Range,
            text: text,
            destination: trimmedDestination
        )
        table.setCell(TableCell(runs: merged), at: coordinate)
        storedBlocks[index].markDirty(kind: .table(table))

        pendingTableCellTypingStyle = PendingTableCellTypingStyle(
            style: .plain,
            blockID: blockID,
            coordinate: coordinate,
            utf16Offset: newOffset
        )
        activeTableCellSelection = TableCellSelection(
            blockID: blockID,
            coordinate: coordinate,
            utf16Range: newOffset..<newOffset
        )
        selection = .collapsed(at: DocumentPosition(blockID: blockID, utf16Offset: 0))
        return newOffset
    }

    @discardableResult
    public func removeTableCellLink(
        blockID: BlockID,
        coordinate: TableCellCoordinate,
        utf16Range: Range<Int>
    ) -> Int {
        recordUndoMutation {
            removeTableCellLinkUnrecorded(
                blockID: blockID,
                coordinate: coordinate,
                utf16Range: utf16Range
            )
        }
    }

    private func removeTableCellLinkUnrecorded(
        blockID: BlockID,
        coordinate: TableCellCoordinate,
        utf16Range: Range<Int>
    ) -> Int {
        guard let index = blockIndex(for: blockID),
              case .table(var table) = storedBlocks[index].block.kind,
              let cell = table.cell(at: coordinate) else {
            return utf16Range.upperBound
        }

        let totalLen = cell.runs.utf16Length
        var start = max(0, min(utf16Range.lowerBound, totalLen))
        var end = max(start, min(utf16Range.upperBound, totalLen))
        if start == end,
           let expanded = cell.runs.inlineLink(at: start, blockID: blockID, includeTrailingEdge: true) {
            start = expanded.utf16Range.lowerBound
            end = expanded.utf16Range.upperBound
        }

        if let updated = Self.removingLink(from: cell.runs, utf16Range: start..<end) {
            table.setCell(TableCell(runs: updated), at: coordinate)
            storedBlocks[index].markDirty(kind: .table(table))
        }
        pendingTableCellTypingStyle = nil
        activeTableCellSelection = TableCellSelection(
            blockID: blockID,
            coordinate: coordinate,
            utf16Range: end..<end
        )
        selection = .collapsed(at: DocumentPosition(blockID: blockID, utf16Offset: 0))
        return end
    }

    // MARK: - Shared Internal Helpers

    internal static func flattenLineBreaks(in text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    internal static func applyingLink(
        to runs: [InlineRun],
        utf16Range: Range<Int>,
        text: String,
        destination: String
    ) -> (runs: [InlineRun], caretOffset: Int) {
        let totalLen = runs.utf16Length
        let start = max(0, min(utf16Range.lowerBound, totalLen))
        let end = max(start, min(utf16Range.upperBound, totalLen))

        let prefixRuns = runs.sliced(utf16Start: 0, utf16End: start)
        let targetRuns = runs.sliced(utf16Start: start, utf16End: end)
        let suffixRuns = runs.sliced(utf16Start: end, utf16End: totalLen)

        let existingText = targetRuns.map(\.text).joined()
        let resolvedText = text.isEmpty ? destination : text

        let replacementRuns: [InlineRun]
        if existingText == resolvedText && !targetRuns.isEmpty {
            replacementRuns = targetRuns.map { run in
                InlineRun(text: run.text, style: run.style, linkDestination: destination)
            }
        } else {
            let uniformStyle: InlineStyle
            if let first = targetRuns.first,
               targetRuns.allSatisfy({ $0.style == first.style }) {
                uniformStyle = first.style
            } else {
                uniformStyle = []
            }
            replacementRuns = [
                InlineRun(text: resolvedText, style: uniformStyle, linkDestination: destination)
            ]
        }

        var merged = prefixRuns
        for run in replacementRuns {
            merged.appendMerged(run)
        }
        for run in suffixRuns {
            merged.appendMerged(run)
        }
        return (merged.isEmpty ? [InlineRun(text: "")] : merged, start + (resolvedText as NSString).length)
    }

    internal static func removingLink(
        from runs: [InlineRun],
        utf16Range: Range<Int>
    ) -> [InlineRun]? {
        let totalLen = runs.utf16Length
        let start = max(0, min(utf16Range.lowerBound, totalLen))
        let end = max(start, min(utf16Range.upperBound, totalLen))
        let targetRuns = runs.sliced(utf16Start: start, utf16End: end)
        guard targetRuns.contains(where: { $0.linkDestination != nil }) else {
            return nil
        }
        var merged = runs.sliced(utf16Start: 0, utf16End: start)
        for run in targetRuns {
            merged.appendMerged(InlineRun(text: run.text, style: run.style, linkDestination: nil))
        }
        for run in runs.sliced(utf16Start: end, utf16End: totalLen) {
            merged.appendMerged(run)
        }
        return merged.isEmpty ? [InlineRun(text: "")] : merged
    }

    private func exitTableAbovePosition(fromIndex index: Int) -> TableNavigationResult {
        guard index > 0 else {
            return .exitedAbove(nil)
        }
        activeTableCellSelection = nil
        let prev = storedBlocks[index - 1].block
        let pos = DocumentPosition(blockID: prev.id, utf16Offset: prev.runs.utf16Length)
        selection = .collapsed(at: pos)
        return .exitedAbove(pos)
    }

    private func exitTableBelowPosition(fromIndex index: Int) -> TableNavigationResult {
        guard index + 1 < storedBlocks.count else {
            return .exitedBelow(nil)
        }
        activeTableCellSelection = nil
        let next = storedBlocks[index + 1].block
        let pos = DocumentPosition(blockID: next.id, utf16Offset: 0)
        selection = .collapsed(at: pos)
        return .exitedBelow(pos)
    }
}
