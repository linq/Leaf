import Foundation

extension EditorSession {
    /// Current Markdown source text. In Source Mode this reflects live raw edits;
    /// in Rendered Mode it returns the Dirty-Block serialized Markdown.
    public var sourceText: String {
        mode == .source ? sourceBuffer : serializeMarkdown()
    }

    /// Switches between Rendered Mode and Source Mode.
    /// - Entering Source Mode snapshots the exact Dirty-Block serialized Markdown.
    /// - Returning to Rendered Mode re-parses the Source Mode buffer, refreshing every
    ///   top-level Block's raw Markdown slice and clearing dirty flags (ADR-0002).
    public func setMode(_ targetMode: EditorMode) {
        guard mode != targetMode else { return }

        switch targetMode {
        case .source:
            sourceBuffer = serializeMarkdown()
            hasSourceEdits = false
            sourceOutlineCache = nil
            mode = .source
            isComposing = false
            activeTableCellSelection = nil
            pendingTypingStyle = nil
            pendingTableCellTypingStyle = nil

        case .rendered:
            let parsed = parser.parse(sourceBuffer)
            storedBlocks = parsed.blocks
            trailingTrivia = parsed.trailingTrivia
            lineEnding = parsed.lineEnding
            lineEndingProfile = parsed.lineEndingProfile
            referenceLinkDefinitions = parsed.referenceLinkDefinitions
            documentLeadingBOM = parsed.leadingBOM
            frontMatterStorage = parsed.frontMatter
            hasFrontMatterChanges = false
            hasSourceEdits = false
            sourceOutlineCache = nil
            hasStructuralChanges = false
            isComposing = false
            activeTableCellSelection = nil
            pendingTypingStyle = nil
            pendingTableCellTypingStyle = nil
            clearHistory()
            mode = .rendered
            syncFlowSegmentIDs(reset: true)
            if let firstBlock = storedBlocks.first?.block {
                selection = .collapsed(at: DocumentPosition(blockID: firstBlock.id, utf16Offset: 0))
            } else {
                selection = nil
            }
        }
    }

    /// Toggles between Rendered Mode and Source Mode.
    public func toggleMode() {
        setMode(mode == .rendered ? .source : .rendered)
    }

    /// Updates the raw Markdown buffer while in Source Mode.
    /// Returns `true` when the buffer actually changed; no-op returning `false` in Rendered Mode.
    @discardableResult
    public func updateSourceText(_ text: String) -> Bool {
        guard mode == .source else { return false }
        guard sourceBuffer != text else { return false }
        sourceBuffer = text
        hasSourceEdits = true
        return true
    }

    /// Lexical Markdown syntax highlight spans for Source Mode.
    public func sourceHighlightSpans() -> [SyntaxHighlightSpan] {
        SyntaxHighlighter.highlight(code: sourceText, language: .markdown)
    }

    /// Captures the current block/table selection by structural index so it can be restored
    /// after a full document reload (when BlockIDs regenerate).
    public func captureSelectionSnapshot() -> SelectionSnapshot? {
        if let cellSel = activeTableCellSelection,
           let blockIdx = blockIndex(for: cellSel.blockID) {
            return .tableCell(
                blockIndex: blockIdx,
                coordinate: cellSel.coordinate,
                utf16Range: cellSel.utf16Range
            )
        }
        guard let sel = selection,
              let anchorIdx = blockIndex(for: sel.anchor.blockID),
              let focusIdx = blockIndex(for: sel.focus.blockID) else {
            return nil
        }
        return .text(
            anchorBlockIndex: anchorIdx,
            anchorUTF16Offset: sel.anchor.utf16Offset,
            focusBlockIndex: focusIdx,
            focusUTF16Offset: sel.focus.utf16Offset
        )
    }

    /// Restores a previously captured selection snapshot into the current parsed blocks,
    /// clamping block indices, table coordinates, and UTF-16 offsets safely.
    public func restoreSelection(from snapshot: SelectionSnapshot?) {
        guard let snapshot, !storedBlocks.isEmpty else { return }

        let maxBlockIdx = storedBlocks.count - 1
        switch snapshot {
        case .tableCell(let blockIndex, let cellCoord, let rawRange):
            let clampedIdx = max(0, min(blockIndex, maxBlockIdx))
            guard case .table(let table) = storedBlocks[clampedIdx].block.kind else {
                let fallbackBlock = storedBlocks[clampedIdx].block
                setSelection(.collapsed(at: DocumentPosition(blockID: fallbackBlock.id, utf16Offset: 0)))
                return
            }
            let clampedRow = max(0, min(cellCoord.row, table.rowCount - 1))
            let clampedCol = max(0, min(cellCoord.column, table.columnCount - 1))
            let targetCoord = TableCellCoordinate(row: clampedRow, column: clampedCol)
            let cellLen = table.cell(at: targetCoord)?.runs.utf16Length ?? 0
            let lower = max(0, min(rawRange.lowerBound, cellLen))
            let upper = max(lower, min(rawRange.upperBound, cellLen))
            setTableCellSelection(
                TableCellSelection(
                    blockID: storedBlocks[clampedIdx].block.id,
                    coordinate: targetCoord,
                    utf16Range: lower..<upper
                )
            )

        case .text(let anchorBlockIndex, let anchorUTF16Offset, let focusBlockIndex, let focusUTF16Offset):
            let clampedAnchorIdx = max(0, min(anchorBlockIndex, maxBlockIdx))
            let clampedFocusIdx = max(0, min(focusBlockIndex, maxBlockIdx))
            let anchorBlock = storedBlocks[clampedAnchorIdx].block
            let focusBlock = storedBlocks[clampedFocusIdx].block
            let anchorOffset = max(0, min(anchorUTF16Offset, anchorBlock.runs.utf16Length))
            let focusOffset = max(0, min(focusUTF16Offset, focusBlock.runs.utf16Length))
            setSelection(
                DocumentSelection(
                    anchor: DocumentPosition(blockID: anchorBlock.id, utf16Offset: anchorOffset),
                    focus: DocumentPosition(blockID: focusBlock.id, utf16Offset: focusOffset)
                )
            )
        }
    }
}
