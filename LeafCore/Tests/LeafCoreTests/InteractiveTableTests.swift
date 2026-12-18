import Foundation
import Testing
@testable import LeafCore

@Suite("Interactive GFM Table Heavy Block")
struct InteractiveTableTests {
    @Test("loading Markdown with a GFM table projects it as a Heavy Block, preserves untouched bytes, and serializes dirty tables cleanly")
    func loadProjectsTableHeavyBlockAndPreservesUntouchedSiblings() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = """
        #   Report  ###

        |  Name  |  Role  |  Score  |
        | :--- | :---: | ---: |
        | **Alice** | `eng` | 98 |
        | *Bob* | [docs](https://leaf.app) | 95 |

        Trailing *kept* paragraph.
        """ + "\n"

        session.load(markdown: original)

        #expect(session.hasDirtyBlocks == false)
        #expect(session.blocks.count == 3)

        let items = session.canvasProjection.items
        #expect(items.count == 3)
        guard case .flowSegment = items[0],
              case .heavyBlock(let tableBlock) = items[1],
              case .flowSegment = items[2] else {
            Issue.record("Expected FlowSegment -> Table Heavy Block -> FlowSegment")
            return
        }

        guard case .table(let table) = tableBlock.kind else {
            Issue.record("Expected .table BlockKind")
            return
        }

        #expect(table.columnCount == 3)
        #expect(table.rowCount == 3) // row 0 header + 2 body rows
        #expect(table.alignments == [.left, .center, .right])
        #expect(table.headers.map(\.plainText) == ["Name", "Role", "Score"])
        #expect(table.cell(at: TableCellCoordinate(row: 1, column: 0))?.runs == [InlineRun(text: "Alice", style: .bold)])
        #expect(table.cell(at: TableCellCoordinate(row: 1, column: 1))?.runs == [InlineRun(text: "eng", style: .code)])
        #expect(table.cell(at: TableCellCoordinate(row: 2, column: 0))?.runs == [InlineRun(text: "Bob", style: .italic)])
        #expect(table.cell(at: TableCellCoordinate(row: 2, column: 1))?.runs == [InlineRun(text: "docs", linkDestination: "https://leaf.app")])

        // Untouched table and siblings serialize byte-for-byte identically
        #expect(session.serializeMarkdown() == original)

        // Mutating alignment marks ONLY the table dirty and emits canonical GFM table
        #expect(session.setTableColumnAlignment(.right, in: tableBlock.id, column: 0) == true)
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[1].isDirty == true)
        #expect(session.blocks[2].isDirty == false)

        let expectedAfterEdit = """
        #   Report  ###

        | Name | Role | Score |
        | ---: | :---: | ---: |
        | **Alice** | `eng` | 98 |
        | *Bob* | [docs](https://leaf.app) | 95 |

        Trailing *kept* paragraph.
        """ + "\n"
        #expect(session.serializeMarkdown() == expectedAfterEdit)
    }

    @Test("typing | 列1 | 列2 | and Enter splits Flow Segment into a GFM table with IME gating, and deleting merges back")
    func pipeHeaderInputRuleSplitsFlowSegmentAndDeletesCleanly() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = "#   Top  ###\n\nplaceholder\n\nBottom *kept*\n"
        session.load(markdown: original)

        let originalSegmentID = session.canvasProjection.items[0].id
        let midID = session.blocks[1].id

        // IME composing must suppress table creation on Enter
        session.setComposing(true)
        let imePos = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: midID, utf16Offset: 0),
                focus: DocumentPosition(blockID: midID, utf16Offset: 11)
            ),
            with: "| 列1 | 列2 |"
        )
        _ = session.insertParagraphBreak(at: imePos)
        #expect(session.canvasProjection.items.count == 1)
        #expect(session.blocks[1].kind == .paragraph)

        // Reload clean state and trigger without IME composing (including inline bold in header)
        session.load(markdown: original)
        let cleanSegID = session.canvasProjection.items[0].id
        let targetID = session.blocks[1].id
        let endPos = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: targetID, utf16Offset: 0),
                focus: DocumentPosition(blockID: targetID, utf16Offset: 11)
            ),
            with: "| **列1** | 列2 |"
        )
        let tablePos = session.insertParagraphBreak(at: endPos)

        let items = session.canvasProjection.items
        #expect(items.count == 3)
        if case .flowSegment(let upper) = items[0] {
            #expect(upper.id == cleanSegID)
            #expect(upper.blocks.map(\.plainText) == ["Top"])
        } else {
            Issue.record("Expected upper FlowSegment")
        }

        guard case .heavyBlock(let tableBlock) = items[1],
              case .table(let table) = tableBlock.kind else {
            Issue.record("Expected Table Heavy Block at index 1")
            return
        }

        #expect(table.columnCount == 2)
        #expect(table.rowCount == 2)
        #expect(table.headers[0].runs == [InlineRun(text: "列1", style: .bold)])
        #expect(table.headers[1].plainText == "列2")
        #expect(table.rows[0].map(\.plainText) == ["", ""])
        #expect(tablePos == DocumentPosition(blockID: tableBlock.id, utf16Offset: 0))
        // Headers are pre-filled so focus lands on first body cell (row 1, col 0)
        #expect(session.activeTableCellSelection == TableCellSelection(
            blockID: tableBlock.id,
            coordinate: TableCellCoordinate(row: 1, column: 0),
            utf16Range: 0..<0
        ))

        // Untouched top and bottom blocks preserve exact original Markdown bytes
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[2].isDirty == false)
        #expect(session.serializeMarkdown() == """
        #   Top  ###

        | **列1** | 列2 |
        | --- | --- |
        |  |  |

        Bottom *kept*
        """ + "\n")

        // Deleting the table merges upper and lower Flow Segments back into one
        _ = session.deleteHeavyBlock(at: tableBlock.id)
        #expect(session.canvasProjection.items.count == 1)
        #expect(session.activeTableCellSelection == nil)
        if case .flowSegment(let merged) = session.canvasProjection.items[0] {
            #expect(merged.id == cleanSegID)
            #expect(merged.blocks.map(\.plainText) == ["Top", "Bottom kept"])
        } else {
            Issue.record("Expected merged single FlowSegment")
        }
        #expect(session.serializeMarkdown() == "#   Top  ###\n\nBottom *kept*\n")
        _ = originalSegmentID
    }

    @Test("insertTable (Cmd+Option+T) replaces empty paragraph or splits below non-empty block and round-trips cleanly")
    func insertTableShortcutReplacesEmptyOrSplitsFlowSegment() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "Upper *kept*\n\nLower **kept**\n")

        let upperID = session.blocks[0].id
        let tableID = session.insertTable(after: upperID, columns: 3, bodyRows: 1)

        #expect(session.canvasProjection.items.count == 3)
        guard case .heavyBlock(let block) = session.canvasProjection.items[1],
              block.id == tableID,
              case .table(let table) = block.kind else {
            Issue.record("Expected inserted Table Heavy Block")
            return
        }
        #expect(table.columnCount == 3)
        #expect(table.rowCount == 2)
        #expect(session.activeTableCellSelection == TableCellSelection(
            blockID: tableID,
            coordinate: TableCellCoordinate(row: 0, column: 0),
            utf16Range: 0..<0
        ))
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[2].isDirty == false)

        // Serialized empty table reloads cleanly as a 3-column GFM table
        let saved = session.serializeMarkdown()
        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: saved)
        #expect(reloaded.blocks.count == 3)
        if case .table(let reloadedTable) = reloaded.blocks[1].kind {
            #expect(reloadedTable.columnCount == 3)
            #expect(reloadedTable.rowCount == 2)
        } else {
            Issue.record("Expected reloaded block 1 to be a GFM table")
        }

        // Inserting into an empty paragraph replaces that paragraph in place
        let emptySession = EditorSession(assetStore: InMemoryAssetStore())
        let emptyID = emptySession.blocks[0].id
        let replacedID = emptySession.insertTable(after: emptyID, columns: 2, bodyRows: 1)
        #expect(emptySession.blocks.count == 1)
        #expect(emptySession.blocks[0].id == replacedID)
        if case .table(let t) = emptySession.blocks[0].kind {
            #expect(t.columnCount == 2)
            #expect(t.rowCount == 2)
        } else {
            Issue.record("Expected empty paragraph to be replaced in place by table")
        }

        // Inserting a table inside a list separates the following list item with a blank line
        let listSession = EditorSession(assetStore: InMemoryAssetStore())
        listSession.load(markdown: "- First\n- Second\n")
        _ = listSession.insertTable(after: listSession.blocks[0].id, columns: 2, bodyRows: 1)
        #expect(listSession.serializeMarkdown() == """
        - First

        |  |  |
        | --- | --- |
        |  |  |

        - Second
        """ + "\n")

        // Backspace at offset 0 of list item after table first downgrades it to paragraph (clearing table cell selection),
        // then a second Backspace at offset 0 enters the table's bottom-right cell.
        let belowID = listSession.blocks[2].id
        _ = listSession.deleteBackward(at: DocumentPosition(blockID: belowID, utf16Offset: 0))
        #expect(listSession.blocks[2].kind == .paragraph)
        #expect(listSession.activeTableCellSelection == nil)
        _ = listSession.deleteBackward(at: DocumentPosition(blockID: belowID, utf16Offset: 0))
        #expect(listSession.activeTableCellSelection?.coordinate == TableCellCoordinate(row: 1, column: 1))
    }

    @Test("Tab, Shift+Tab, last-cell auto-append row, Up/Down boundary exit, and Cmd+Enter exit work cleanly")
    func tableKeyboardNavigationAndCmdEnterExit() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = """
        Above *kept*

        | A | B |
        | --- | --- |
        | 1 | 2 |

        Below **kept**
        """ + "\n"
        session.load(markdown: original)

        let aboveID = session.blocks[0].id
        let tableID = session.blocks[1].id
        let belowID = session.blocks[2].id

        // Tab forward across cells
        #expect(session.moveToNextTableCell(in: tableID, from: TableCellCoordinate(row: 0, column: 0)) == .movedToCell(TableCellCoordinate(row: 0, column: 1), didAppendRow: false))
        #expect(session.moveToNextTableCell(in: tableID, from: TableCellCoordinate(row: 0, column: 1)) == .movedToCell(TableCellCoordinate(row: 1, column: 0), didAppendRow: false))
        #expect(session.moveToNextTableCell(in: tableID, from: TableCellCoordinate(row: 1, column: 0)) == .movedToCell(TableCellCoordinate(row: 1, column: 1), didAppendRow: false))
        #expect(session.hasDirtyBlocks == false)

        // Last cell + Tab appends a new row and focuses its first cell (2, 0)
        #expect(session.moveToNextTableCell(in: tableID, from: TableCellCoordinate(row: 1, column: 1)) == .movedToCell(TableCellCoordinate(row: 2, column: 0), didAppendRow: true))
        if case .table(let table) = session.blocks[1].kind {
            #expect(table.rowCount == 3)
            #expect(table.rows.count == 2)
        } else {
            Issue.record("Expected table")
        }
        #expect(session.activeTableCellSelection?.coordinate == TableCellCoordinate(row: 2, column: 0))
        #expect(session.blocks[1].isDirty == true)
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[2].isDirty == false)

        // Shift+Tab moves backward and exits above from (0, 0)
        #expect(session.moveToPreviousTableCell(in: tableID, from: TableCellCoordinate(row: 2, column: 0)) == .movedToCell(TableCellCoordinate(row: 1, column: 1), didAppendRow: false))
        let exitAbove = session.moveToPreviousTableCell(in: tableID, from: TableCellCoordinate(row: 0, column: 0))
        #expect(exitAbove == .exitedAbove(DocumentPosition(blockID: aboveID, utf16Offset: ("Above kept" as NSString).length)))
        #expect(session.activeTableCellSelection == nil)

        // Up on row 0 exits above; Down on last row exits below
        #expect(session.moveTableCellVertically(in: tableID, from: TableCellCoordinate(row: 1, column: 1), deltaRow: -1) == .movedToCell(TableCellCoordinate(row: 0, column: 1), didAppendRow: false))
        #expect(session.moveTableCellVertically(in: tableID, from: TableCellCoordinate(row: 0, column: 1), deltaRow: -1) == .exitedAbove(DocumentPosition(blockID: aboveID, utf16Offset: ("Above kept" as NSString).length)))
        #expect(session.moveTableCellVertically(in: tableID, from: TableCellCoordinate(row: 2, column: 0), deltaRow: 1) == .exitedBelow(DocumentPosition(blockID: belowID, utf16Offset: 0)))

        // Cmd+Enter when a Flow paragraph already exists below focuses that paragraph without creating a redundant block
        let focusExisting = session.exitTableBelow(at: tableID)
        #expect(session.blocks.count == 3)
        #expect(focusExisting == DocumentPosition(blockID: belowID, utf16Offset: 0))
        #expect(session.activeTableCellSelection == nil)
        #expect(session.blocks[2].isDirty == false)

        // Cmd+Enter when table is at document end creates and focuses a new empty paragraph below
        let trailingSession = EditorSession(assetStore: InMemoryAssetStore())
        trailingSession.load(markdown: "| A | B |\n| --- | --- |\n| 1 | 2 |\n")
        let trailingTableID = trailingSession.blocks[0].id
        let newParaPos = trailingSession.exitTableBelow(at: trailingTableID)
        #expect(trailingSession.blocks.count == 2)
        #expect(trailingSession.blocks[1].kind == .paragraph)
        #expect(trailingSession.blocks[1].plainText == "")
        #expect(newParaPos == DocumentPosition(blockID: trailingSession.blocks[1].id, utf16Offset: 0))
        #expect(trailingSession.blocks[0].isDirty == false)
    }

    @Test("inserting/deleting rows and columns and cycling alignment update table structure and GFM serialization")
    func tableRowColumnAndAlignmentMutations() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "| H1 | H2 |\n| --- | --- |\n| A1 | A2 |\n")
        let tableID = session.blocks[0].id

        // Insert row after header (row 0) -> inserts new row at index 1
        let insertedRowCoord = session.insertTableRow(in: tableID, afterRow: 0)
        #expect(insertedRowCoord == TableCellCoordinate(row: 1, column: 0))
        if case .table(let t) = session.blocks[0].kind {
            #expect(t.rowCount == 3)
            #expect(t.rows[0].map(\.plainText) == ["", ""])
            #expect(t.rows[1].map(\.plainText) == ["A1", "A2"])
        }

        // Deleting header row 0 is rejected; deleting body row 1 succeeds
        #expect(session.deleteTableRow(in: tableID, atRow: 0) == nil)
        let afterDeleteRow = session.deleteTableRow(in: tableID, atRow: 1)
        #expect(afterDeleteRow == TableCellCoordinate(row: 1, column: 0))
        if case .table(let t) = session.blocks[0].kind {
            #expect(t.rowCount == 2)
            #expect(t.rows[0].map(\.plainText) == ["A1", "A2"])
        }

        // Insert column after col 0 -> new middle column, staying on active row 1
        let insertedColCoord = session.insertTableColumn(in: tableID, afterColumn: 0)
        #expect(insertedColCoord == TableCellCoordinate(row: 1, column: 1))
        if case .table(let t) = session.blocks[0].kind {
            #expect(t.columnCount == 3)
            #expect(t.headers.map(\.plainText) == ["H1", "", "H2"])
            #expect(t.rows[0].map(\.plainText) == ["A1", "", "A2"])
        }

        // Set alignment on col 1 (.center) and col 2 (.right)
        #expect(session.setTableColumnAlignment(.center, in: tableID, column: 1) == true)
        #expect(session.setTableColumnAlignment(.right, in: tableID, column: 2) == true)

        #expect(session.serializeMarkdown() == """
        | H1 |  | H2 |
        | --- | :---: | ---: |
        | A1 |  | A2 |
        """ + "\n")

        // Delete middle column -> preserves col 0 (.left) and col 2 (.right), staying on active row 1
        let afterDeleteCol = session.deleteTableColumn(in: tableID, atColumn: 1)
        #expect(afterDeleteCol == TableCellCoordinate(row: 1, column: 1))
        if case .table(let t) = session.blocks[0].kind {
            #expect(t.columnCount == 2)
            #expect(t.alignments == [.left, .right])
            #expect(t.headers.map(\.plainText) == ["H1", "H2"])
        }

        // Deleting down to 1 column succeeds; deleting the last remaining column is rejected
        #expect(session.deleteTableColumn(in: tableID, atColumn: 1) != nil)
        #expect(session.deleteTableColumn(in: tableID, atColumn: 0) == nil)
    }

    @Test("table cells support inline Input Rules, IME protection, pipe escaping, and link editing while keeping untouched siblings verbatim")
    func tableCellInlineRunsIMEAndLinkEditing() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = """
        #   Kept Heading  ###

        | Item | Notes |
        | --- | --- |
        |  |  |

        *Kept* footer.
        """ + "\n"
        session.load(markdown: original)
        let tableID = session.blocks[1].id
        let cellA = TableCellCoordinate(row: 1, column: 0)
        let cellB = TableCellCoordinate(row: 1, column: 1)

        // 1. Typing bold, italic, inline code, and link inside a cell triggers Inline Input Rules and resets typing style
        var offset = 0
        for ch in "**粗体** *斜体* `code` [Leaf](https://leaf.app) tail" {
            offset = session.replaceTextInTableCell(
                blockID: tableID,
                coordinate: cellA,
                utf16Range: offset..<offset,
                with: String(ch)
            )
        }

        if case .table(let t) = session.blocks[1].kind {
            #expect(t.cell(at: cellA)?.runs == [
                InlineRun(text: "粗体", style: .bold),
                InlineRun(text: " "),
                InlineRun(text: "斜体", style: .italic),
                InlineRun(text: " "),
                InlineRun(text: "code", style: .code),
                InlineRun(text: " "),
                InlineRun(text: "Leaf", linkDestination: "https://leaf.app"),
                InlineRun(text: " tail")
            ])
        } else {
            Issue.record("Expected table")
        }

        // 2. IME composing suppresses inline Input Rules inside table cells
        session.setComposing(true)
        let imeEnd = session.replaceTextInTableCell(
            blockID: tableID,
            coordinate: cellB,
            utf16Range: 0..<0,
            with: "**zhongwen**"
        )
        if case .table(let t) = session.blocks[1].kind {
            #expect(t.cell(at: cellB)?.runs == [InlineRun(text: "**zhongwen**")])
        }
        session.setComposing(false)
        // Replace composing text with committed Chinese bold + literal pipe
        let afterCommit = session.replaceTextInTableCell(
            blockID: tableID,
            coordinate: cellB,
            utf16Range: 0..<imeEnd,
            with: "**中文** a | b"
        )
        #expect(afterCommit == ("中文 a | b" as NSString).length)
        if case .table(let t) = session.blocks[1].kind {
            #expect(t.cell(at: cellB)?.runs == [
                InlineRun(text: "中文", style: .bold),
                InlineRun(text: " a | b")
            ])
        }

        // 3. Link inspection, update, and removal inside table cell
        let linkOffset = ("粗体 斜体 code Le" as NSString).length
        let link = session.tableCellLink(blockID: tableID, coordinate: cellA, utf16Offset: linkOffset)
        #expect(link?.text == "Leaf")
        #expect(link?.destination == "https://leaf.app")

        if let link {
            _ = session.setTableCellLink(
                blockID: tableID,
                coordinate: cellA,
                utf16Range: link.utf16Range,
                text: "Leaf Docs",
                destination: "https://docs.leaf.app"
            )
            let updatedLink = session.tableCellLink(blockID: tableID, coordinate: cellA, utf16Offset: link.utf16Range.lowerBound + 2)
            #expect(updatedLink?.text == "Leaf Docs")
            #expect(updatedLink?.destination == "https://docs.leaf.app")
        }

        // 4. Dirty-Block GFM serialization escapes literal pipe and preserves untouched siblings byte-for-byte
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[1].isDirty == true)
        #expect(session.blocks[2].isDirty == false)
        let serialized = session.serializeMarkdown()
        #expect(serialized == """
        #   Kept Heading  ###

        | Item | Notes |
        | --- | --- |
        | **粗体** *斜体* `code` [Leaf Docs](https://docs.leaf.app) tail | **中文** a \\| b |

        *Kept* footer.
        """ + "\n")

        // Round-trip reloads literal pipe back inside cell B without splitting columns
        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: serialized)
        if case .table(let reloadedTable) = reloaded.blocks[1].kind {
            #expect(reloadedTable.columnCount == 2)
            #expect(reloadedTable.cell(at: cellB)?.plainText == "中文 a | b")
        } else {
            Issue.record("Expected reloaded table")
        }

        // 5. Removing link in cell preserves label text and strips link destination
        if let updated = session.tableCellLink(blockID: tableID, coordinate: cellA, utf16Offset: ("粗体 斜体 code " as NSString).length + 1) {
            _ = session.removeTableCellLink(blockID: tableID, coordinate: cellA, utf16Range: updated.utf16Range)
            #expect(session.tableCellLink(blockID: tableID, coordinate: cellA, utf16Offset: updated.utf16Range.lowerBound + 1) == nil)
        }
    }
}
