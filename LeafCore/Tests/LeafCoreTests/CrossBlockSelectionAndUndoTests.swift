import Foundation
import Testing
@testable import LeafCore

@Suite("Cross-Block Document Selection and Global Undo/Redo")
struct CrossBlockSelectionAndUndoTests {
    @Test("selectAll and selection highlights span Flow Segments and Heavy Blocks atomically")
    func selectAllAndHighlightsAcrossMixedDocument() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let markdown = """
        # Heading

        Intro paragraph.

        ---

        ![Diagram](assets/diagram.png)

        | Col A | Col B |
        | --- | --- |
        | 1 | 2 |

        ```swift
        let x = 1
        ```

        Closing paragraph.
        """
        session.load(markdown: markdown)

        // Initially collapsed at start -> no cross-block selection or block highlight
        #expect(session.hasCrossBlockSelection == false)
        for block in session.blocks {
            #expect(session.selectionHighlight(forBlockID: block.id) == .none)
        }

        // Cmd+A selects the entire Document from first block offset 0 to last block end
        let all = session.selectAll()
        #expect(all != nil)
        #expect(session.hasCrossBlockSelection == true)
        #expect(session.activeTableCellSelection == nil)

        let blocks = session.blocks
        #expect(blocks.count == 7)
        #expect(session.selectionHighlight(forBlockID: blocks[0].id) == .textRange(0..<("Heading" as NSString).length))
        #expect(session.selectionHighlight(forBlockID: blocks[1].id) == .textRange(0..<("Intro paragraph." as NSString).length))
        #expect(session.selectionHighlight(forBlockID: blocks[2].id) == .wholeBlock) // HR
        #expect(session.selectionHighlight(forBlockID: blocks[3].id) == .wholeBlock) // Image
        #expect(session.selectionHighlight(forBlockID: blocks[4].id) == .wholeBlock) // Table
        #expect(session.selectionHighlight(forBlockID: blocks[5].id) == .textRange(0..<("let x = 1" as NSString).length)) // Code block
        #expect(session.selectionHighlight(forBlockID: blocks[6].id) == .textRange(0..<("Closing paragraph." as NSString).length))

        // Flow Segment projected selected ranges cover both segments completely
        let segments = session.canvasProjection.items.compactMap { item -> FlowSegment? in
            if case .flowSegment(let seg) = item { return seg }
            return nil
        }
        #expect(segments.count == 2)
        #expect(session.flowSegmentSelectedRange(for: segments[0]) == 0..<(segments[0].plainText as NSString).length)
        #expect(session.flowSegmentSelectedRange(for: segments[1]) == 0..<(segments[1].plainText as NSString).length)

        // Single atomic Heavy Block document also becomes non-collapsed under selectAll()
        session.load(markdown: "![Solo](assets/solo.png)\n")
        let soloAll = session.selectAll()
        #expect(soloAll?.isCollapsed == false)
        #expect(session.hasCrossBlockSelection == true)
        #expect(session.selectionHighlight(forBlockID: session.blocks[0].id) == .wholeBlock)
    }

    @Test("Shift+Up and Shift+Down extend and shrink selection across Flow Segments, Heavy Blocks, and out of Table cells")
    func extendSelectionVerticallyAcrossBlocksAndOutOfTable() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let markdown = """
        Alpha line

        | H1 | H2 |
        | --- | --- |
        | A | B |

        ![Pic](assets/pic.png)

        ```swift
        line 1
        line 2
        ```

        Omega line
        """
        session.load(markdown: markdown)
        let blocks = session.blocks
        #expect(blocks.count == 5)
        let alphaID = blocks[0].id
        let tableID = blocks[1].id
        let imageID = blocks[2].id
        let codeID = blocks[3].id
        let omegaID = blocks[4].id

        // 1. Start in Alpha at offset 3 ("Alp|ha line"), Shift+Down crosses into Table (whole table)
        session.setSelection(.collapsed(at: DocumentPosition(blockID: alphaID, utf16Offset: 3)))
        let step1 = session.extendSelectionVertically(.down)
        #expect(step1?.anchor == DocumentPosition(blockID: alphaID, utf16Offset: 3))
        #expect(step1?.focus == DocumentPosition(blockID: tableID, utf16Offset: 1))
        #expect(session.hasCrossBlockSelection == true)
        #expect(session.selectionHighlight(forBlockID: alphaID) == .textRange(3..<10))
        #expect(session.selectionHighlight(forBlockID: tableID) == .wholeBlock)
        #expect(session.selectionHighlight(forBlockID: imageID) == .none)

        // 2. Shift+Down crosses into Image (atomic whole block)
        let step2 = session.extendSelectionVertically(.down)
        #expect(step2?.focus == DocumentPosition(blockID: imageID, utf16Offset: 1))
        #expect(session.selectionHighlight(forBlockID: tableID) == .wholeBlock)
        #expect(session.selectionHighlight(forBlockID: imageID) == .wholeBlock)

        // 3. Shift+Down crosses into CodeBlock line 1, then line 2, then Omega
        let step3 = session.extendSelectionVertically(.down)
        #expect(step3?.focus.blockID == codeID)
        #expect(step3?.focus.utf16Offset == 6) // end of "line 1"
        #expect(session.selectionHighlight(forBlockID: codeID) == .textRange(0..<6))

        let step4 = session.extendSelectionVertically(.down)
        #expect(step4?.focus == DocumentPosition(blockID: codeID, utf16Offset: 13)) // end of "line 1\nline 2"
        #expect(session.selectionHighlight(forBlockID: codeID) == .textRange(0..<13))

        let step5 = session.extendSelectionVertically(.down)
        #expect(step5?.focus == DocumentPosition(blockID: omegaID, utf16Offset: 10))
        #expect(session.selectionHighlight(forBlockID: omegaID) == .textRange(0..<10))

        // 4. Shift+Up shrinks back smoothly from Omega -> CodeBlock -> Image -> Table -> Alpha
        _ = session.extendSelectionVertically(.up)
        #expect(session.selection?.focus.blockID == codeID)
        #expect(session.selectionHighlight(forBlockID: omegaID) == .none)

        _ = session.extendSelectionVertically(.up) // up to line 1 of code block
        #expect(session.selection?.focus.blockID == codeID)

        _ = session.extendSelectionVertically(.up) // back to Image
        #expect(session.selection?.focus == DocumentPosition(blockID: imageID, utf16Offset: 1))
        #expect(session.selectionHighlight(forBlockID: codeID) == .none)
        #expect(session.selectionHighlight(forBlockID: imageID) == .wholeBlock)

        // 5. Starting inside a Table cell and Shift+Up crossing out of the table promotes to whole-table highlight
        session.setTableCellSelection(
            TableCellSelection(
                blockID: tableID,
                coordinate: TableCellCoordinate(row: 0, column: 0),
                utf16Range: 0..<2
            )
        )
        #expect(session.hasCrossBlockSelection == false)
        #expect(session.selectionHighlight(forBlockID: tableID) == .none)

        let promotedUp = session.extendSelectionVertically(.up)
        #expect(session.activeTableCellSelection == nil)
        #expect(promotedUp?.anchor == DocumentPosition(blockID: tableID, utf16Offset: 1))
        #expect(promotedUp?.focus == DocumentPosition(blockID: alphaID, utf16Offset: 0))
        #expect(session.hasCrossBlockSelection == true)
        #expect(session.selectionHighlight(forBlockID: tableID) == .wholeBlock)
        #expect(session.selectionHighlight(forBlockID: alphaID) == .textRange(0..<10))

        // 6. Starting inside a Table cell and Shift+Down crossing out promotes to whole-table + Image
        session.setTableCellSelection(
            TableCellSelection(
                blockID: tableID,
                coordinate: TableCellCoordinate(row: 1, column: 1),
                utf16Range: 0..<1
            )
        )
        let promotedDown = session.extendSelectionVertically(.down)
        #expect(session.activeTableCellSelection == nil)
        #expect(promotedDown?.anchor == DocumentPosition(blockID: tableID, utf16Offset: 0))
        #expect(promotedDown?.focus == DocumentPosition(blockID: imageID, utf16Offset: 1))
        #expect(session.selectionHighlight(forBlockID: tableID) == .wholeBlock)
        #expect(session.selectionHighlight(forBlockID: imageID) == .wholeBlock)
    }

    @Test("deleting or typing over cross-block selections trims endpoints, merges compatible blocks and Flow Segments, and preserves untouched siblings")
    func crossBlockDeleteReplaceAndMergeBehavior() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = """
        #   Kept Header  ###

        Hello world

        | H1 | H2 |
        | --- | --- |
        | 1 | 2 |

        ![Pic](assets/pic.png)

        Goodbye moon

        * untouched *tail*
        """ + "\n"
        session.load(markdown: original)
        #expect(session.canvasProjection.items.count == 4) // Flow, Table, Image, Flow

        let helloID = session.blocks[1].id
        let goodbyeID = session.blocks[4].id

        // 1. Delete from "Hello |world" across Table and Image to "Goodbye |moon" -> merges into "Hello moon" and 1 Flow Segment
        session.setSelection(
            DocumentSelection(
                anchor: DocumentPosition(blockID: helloID, utf16Offset: 6),
                focus: DocumentPosition(blockID: goodbyeID, utf16Offset: 8)
            )
        )
        let caret = session.deleteSelection()
        #expect(caret == DocumentPosition(blockID: helloID, utf16Offset: 6))
        #expect(session.blocks.count == 3)
        #expect(session.blocks[1].plainText == "Hello moon")
        #expect(session.canvasProjection.items.count == 1)
        // Untouched header and tail stay byte-for-byte verbatim
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[2].isDirty == false)
        #expect(session.serializeMarkdown() == "#   Kept Header  ###\n\nHello moon\n\n* untouched *tail*\n")

        // 2. Atomic Heavy Block start -> Flow block end: deletes Image and keeps surviving paragraph suffix
        session.load(markdown: "Before\n\n![Img](assets/a.png)\n\nAfter text\n")
        let imgID = session.blocks[1].id
        let afterID = session.blocks[2].id
        let replacedCaret = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: imgID, utf16Offset: 0),
                focus: DocumentPosition(blockID: afterID, utf16Offset: 6)
            ),
            with: "New "
        )
        #expect(replacedCaret == DocumentPosition(blockID: afterID, utf16Offset: 4))
        #expect(session.blocks.count == 2)
        #expect(session.blocks[0].plainText == "Before")
        #expect(session.blocks[1].plainText == "New text")
        #expect(session.canvasProjection.items.count == 1)

        // 3. Flow block start -> Atomic Heavy Block end: trims Flow block, deletes Table, merges adjacent Flow Segments
        session.load(markdown: "First part\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n\nSecond part\n")
        let firstID = session.blocks[0].id
        let tblID = session.blocks[1].id
        let trimCaret = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: firstID, utf16Offset: 5),
                focus: DocumentPosition(blockID: tblID, utf16Offset: 1)
            ),
            with: ""
        )
        #expect(trimCaret == DocumentPosition(blockID: firstID, utf16Offset: 5))
        #expect(session.blocks.count == 2)
        #expect(session.blocks[0].plainText == "First")
        #expect(session.blocks[1].plainText == "Second part")
        #expect(session.canvasProjection.items.count == 1)

        // 4. Incompatible endpoints (Paragraph -> partial CodeBlock) trim both without corrupting CodeBlock type
        session.load(markdown: "Intro text\n\n```swift\nlet a = 1\nlet b = 2\n```\n\nEnd\n")
        let introID = session.blocks[0].id
        let codeID = session.blocks[1].id
        _ = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: introID, utf16Offset: 5),
                focus: DocumentPosition(blockID: codeID, utf16Offset: 10) // "let a = 1\n"
            ),
            with: ""
        )
        #expect(session.blocks.count == 3)
        #expect(session.blocks[0].kind == .paragraph)
        #expect(session.blocks[0].plainText == "Intro")
        #expect(session.blocks[1].kind == .codeBlock(language: "swift"))
        #expect(session.blocks[1].plainText == "let b = 2")

        // 5. Compatible CodeBlock -> CodeBlock merges into single CodeBlock preserving first language
        session.load(markdown: "```swift\nlet a = 1\n```\n\n---\n\n```python\nprint(2)\n```\n")
        let code1 = session.blocks[0].id
        let code2 = session.blocks[2].id
        _ = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: code1, utf16Offset: 6), // "let a "
                focus: DocumentPosition(blockID: code2, utf16Offset: 6)   // "print("
            ),
            with: "= "
        )
        #expect(session.blocks.count == 1)
        #expect(session.blocks[0].kind == .codeBlock(language: "swift"))
        #expect(session.blocks[0].plainText == "let a = 2)")

        // 6. selectAll + deleteSelection on multi-block doc (starting with Heading) resets to clean empty paragraph
        session.load(markdown: "# Title\n\n---\n\nBody\n")
        _ = session.selectAll()
        let clearedCaret = session.deleteSelection()
        #expect(session.blocks.count == 1)
        #expect(session.blocks[0].kind == .paragraph)
        #expect(session.blocks[0].plainText == "")
        #expect(clearedCaret == DocumentPosition(blockID: session.blocks[0].id, utf16Offset: 0))
    }

    @Test("global Undo and Redo restore prose, Input Rules, table mutations, code/image blocks, Flow Segment splits, and selections")
    func globalUndoRedoRestoresAllMutationsAndSelections() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let initialMarkdown = "#   Original  ###\n\nStart text\n"
        session.load(markdown: initialMarkdown)

        #expect(session.canUndo == false)
        #expect(session.canRedo == false)

        // Step 1: Inline edit with bold Input Rule
        let bodyID = session.blocks[1].id
        let afterBold = session.replaceText(
            in: .collapsed(at: DocumentPosition(blockID: bodyID, utf16Offset: 10)),
            with: " **bold**"
        )
        #expect(session.blocks[1].runs == [
            InlineRun(text: "Start text "),
            InlineRun(text: "bold", style: .bold)
        ])
        let mdAfterStep1 = session.serializeMarkdown()

        // Step 2: Insert paragraph break + block Input Rule (`## Sub`)
        let afterBreak = session.insertParagraphBreak(at: afterBold)
        let afterHeading = session.replaceText(in: .collapsed(at: afterBreak), with: "## Sub")
        #expect(session.blocks[2].kind == .heading(level: 2))
        let mdAfterStep2 = session.serializeMarkdown()

        // Step 3: Insert Table (splits Flow Segment), edit cell, Tab auto-append row, align column
        let tableID = session.insertTable(after: afterHeading.blockID, columns: 2, bodyRows: 1)
        #expect(session.canvasProjection.items.count == 2) // Flow, Table
        let cell00 = TableCellCoordinate(row: 0, column: 0)
        _ = session.replaceTextInTableCell(blockID: tableID, coordinate: cell00, utf16Range: 0..<0, with: "Name")
        let navResult = session.moveToNextTableCell(in: tableID, from: TableCellCoordinate(row: 1, column: 1))
        #expect(navResult == .movedToCell(TableCellCoordinate(row: 2, column: 0), didAppendRow: true))
        _ = session.setTableColumnAlignment(.center, in: tableID, column: 1)
        let cellSelectionBeforeExit = session.activeTableCellSelection
        let mdAfterTableEdits = session.serializeMarkdown()

        // Step 4: Exit below table, insert image, update image alt
        let afterTablePos = session.exitTableBelow(at: tableID)
        let imageID = session.insertImage(source: "assets/shot.png", altText: "V1", after: afterTablePos.blockID)
        _ = session.updateImage(at: imageID, altText: "V2")
        let mdAfterImage = session.serializeMarkdown()

        // Step 5: Insert trailing paragraph, select across Heading -> Table -> Image -> trailing paragraph, and delete (merges Flow Segments!)
        let trailingPos = session.exitHeavyBlockBelow(at: imageID)
        _ = session.replaceText(in: .collapsed(at: trailingPos), with: "Tail end")
        let headingID = session.blocks[2].id
        let trailingID = session.blocks.last!.id
        let crossSelection = DocumentSelection(
            anchor: DocumentPosition(blockID: headingID, utf16Offset: 1), // "S|ub"
            focus: DocumentPosition(blockID: trailingID, utf16Offset: 5)  // "Tail |end"
        )
        session.setSelection(crossSelection)
        let mdBeforeCrossDelete = session.serializeMarkdown()
        let itemsBeforeCrossDelete = session.canvasProjection.items.count
        #expect(itemsBeforeCrossDelete == 4) // Flow, Table, Image, Flow

        let mergeCaret = session.deleteSelection()
        #expect(mergeCaret == DocumentPosition(blockID: headingID, utf16Offset: 1))
        #expect(session.canvasProjection.items.count == 1) // Merged back into 1 Flow Segment!
        #expect(session.blocks[2].plainText == "Send")
        let mdAfterCrossDelete = session.serializeMarkdown()

        // Undo Step 5 (cross-block delete): restores Table, Image, Flow Segment split, AND exact cross-block selection!
        #expect(session.undo() == true)
        #expect(session.serializeMarkdown() == mdBeforeCrossDelete)
        #expect(session.canvasProjection.items.count == itemsBeforeCrossDelete)
        #expect(session.selection == crossSelection)
        #expect(session.hasCrossBlockSelection == true)

        // Redo Step 5: re-applies cross-block delete and restores merged caret
        #expect(session.redo() == true)
        #expect(session.serializeMarkdown() == mdAfterCrossDelete)
        #expect(session.canvasProjection.items.count == 1)
        #expect(session.selection == .collapsed(at: DocumentPosition(blockID: headingID, utf16Offset: 1)))

        // Undo back through: cross-delete, "Tail end", exitHeavyBlockBelow -> back to mdAfterImage
        #expect(session.undo() == true) // undo cross-delete
        #expect(session.undo() == true) // undo "Tail end"
        #expect(session.undo() == true) // undo exitHeavyBlockBelow
        #expect(session.serializeMarkdown() == mdAfterImage)

        // Undo image alt update, image insert, exitTableBelow -> back to mdAfterTableEdits with table cell selection restored!
        #expect(session.undo() == true) // undo alt "V2" -> "V1"
        #expect(session.undo() == true) // undo insertImage
        #expect(session.undo() == true) // undo exitTableBelow
        #expect(session.serializeMarkdown() == mdAfterTableEdits)
        #expect(session.activeTableCellSelection == cellSelectionBeforeExit)

        // Undo table alignment, Tab auto-append row, cell text, insertTable -> back to mdAfterStep2
        #expect(session.undo() == true) // alignment
        #expect(session.undo() == true) // auto-append row
        #expect(session.undo() == true) // cell "Name"
        #expect(session.undo() == true) // insertTable
        #expect(session.serializeMarkdown() == mdAfterStep2)
        #expect(session.activeTableCellSelection == nil)

        // Undo heading text, paragraph break -> back to mdAfterStep1
        #expect(session.undo() == true) // "## Sub"
        #expect(session.undo() == true) // paragraph break
        #expect(session.serializeMarkdown() == mdAfterStep1)

        // Undo bold edit -> back to clean initial Markdown byte-for-byte!
        #expect(session.undo() == true)
        #expect(session.serializeMarkdown() == initialMarkdown)
        #expect(session.hasDirtyBlocks == false)
        #expect(session.canUndo == false)
        #expect(session.canRedo == true)

        // New edit mid-history clears redo stack
        _ = session.replaceText(
            in: .collapsed(at: DocumentPosition(blockID: bodyID, utf16Offset: 0)),
            with: "Fresh "
        )
        #expect(session.canRedo == false)
        #expect(session.canUndo == true)
    }

    @Test("Undo/Redo tracks dirty state across markSaved, ignores no-ops, and respects IME composing")
    func undoRedoAfterSaveNoOpsAndComposing() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "One\n")
        let p0 = session.blocks[0].id

        // No-op backspace at offset 0 must not push an undo entry
        _ = session.deleteBackward(at: DocumentPosition(blockID: p0, utf16Offset: 0))
        #expect(session.canUndo == false)

        // Edit 1 -> Save -> Edit 2
        _ = session.replaceText(in: .collapsed(at: DocumentPosition(blockID: p0, utf16Offset: 3)), with: " Two")
        session.markSaved()
        #expect(session.hasDirtyBlocks == false)

        _ = session.replaceText(in: .collapsed(at: DocumentPosition(blockID: p0, utf16Offset: 7)), with: " Three")
        #expect(session.hasDirtyBlocks == true)

        // IME composing blocks undo
        session.setComposing(true)
        #expect(session.undo() == false)
        session.setComposing(false)

        // Undo Edit 2 -> back to saved state (clean)
        #expect(session.undo() == true)
        #expect(session.serializeMarkdown() == "One Two\n")
        #expect(session.hasDirtyBlocks == false)

        // Undo Edit 1 -> differs from saved disk state (dirty!)
        #expect(session.undo() == true)
        #expect(session.serializeMarkdown() == "One\n")
        #expect(session.hasDirtyBlocks == true)

        // Redo Edit 1 -> back to saved state (clean)
        #expect(session.redo() == true)
        #expect(session.serializeMarkdown() == "One Two\n")
        #expect(session.hasDirtyBlocks == false)
    }

    @Test("intra-FlowSegment multi-block selection delegates to native TextKit 2 while Heavy Block / cross-segment uses canvas overlay, and Return over selection is one Undo step")
    func intraSegmentNativeDelegationTableMarginPromotionAndAtomicReturnUndo() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "# Heading\n\nParagraph\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n")

        let headingID = session.blocks[0].id
        let paraID = session.blocks[1].id
        let tableID = session.blocks[2].id

        // Multi-block selection within the same Flow Segment: hasCrossBlockSelection is true,
        // but usesCanvasCrossSegmentHighlight is false (native TextKit 2 handles it).
        let intraSegSel = DocumentSelection(
            anchor: DocumentPosition(blockID: headingID, utf16Offset: 2),
            focus: DocumentPosition(blockID: paraID, utf16Offset: 4)
        )
        session.setSelection(intraSegSel)
        #expect(session.hasCrossBlockSelection == true)
        #expect(session.usesCanvasCrossSegmentHighlight == false)

        // Pressing Return over selection must undo in ONE step
        _ = session.replaceSelectionWithParagraphBreak(intraSegSel)
        #expect(session.blocks[0].plainText == "He")
        #expect(session.blocks[1].plainText == "graph")
        #expect(session.undo() == true)
        #expect(session.blocks[0].plainText == "Heading")
        #expect(session.blocks[1].plainText == "Paragraph")
        #expect(session.selection == intraSegSel)
        #expect(session.canUndo == false)

        // Promoting a table drag to same-table margin produces whole-table non-collapsed selection
        session.setTableCellSelection(
            TableCellSelection(blockID: tableID, coordinate: TableCellCoordinate(row: 0, column: 0), utf16Range: 0..<1)
        )
        let wholeTable = session.promoteTableDragToCrossBlock(
            tableBlockID: tableID,
            target: DocumentPosition(blockID: tableID, utf16Offset: 0)
        )
        #expect(wholeTable?.isCollapsed == false)
        #expect(session.activeTableCellSelection == nil)
        #expect(session.usesCanvasCrossSegmentHighlight == true)
        #expect(session.selectionHighlight(forBlockID: tableID) == .wholeBlock)
    }
}
