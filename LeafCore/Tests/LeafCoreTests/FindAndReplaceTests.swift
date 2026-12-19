import Foundation
import Testing
@testable import LeafCore

@Suite("Document-Wide Find and Replace")
struct FindAndReplaceTests {
    @Test("finds matches in document order across Flow Segments, table cells, and code blocks with case-sensitivity toggle")
    func findsMatchesInDocumentOrderAcrossFlowTablesAndCode() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let markdown = """
        # Leaf Guide

        Intro with **leaf** and `LEAF` text.

        | Name | Note |
        | --- | --- |
        | Leaf Core | First leaf cell |
        | Other | Second LEAF cell |

        ```swift
        let leaf = "Leaf"
        ```

        ---

        Closing leaf paragraph.
        """ + "\n"

        session.load(markdown: markdown)

        // Blocks: 0=H1, 1=P1, 2=Table, 3=Code, 4=HR, 5=P2
        let blocks = session.blocks
        #expect(blocks.count == 6)

        // Case-insensitive search (default):
        // H1: "Leaf" (0..<4)
        // P1: "leaf" (11..<15), "LEAF" (20..<24)
        // Table (0,0) "Name" -> none; (0,1) "Note" -> none;
        //       (1,0) "Leaf Core" -> 0..<4; (1,1) "First leaf cell" -> 6..<10;
        //       (2,1) "Second LEAF cell" -> 7..<11
        // Code: "let leaf = \"Leaf\"" -> 4..<8, 12..<16
        // HR: skipped
        // P2: "Closing leaf paragraph." -> 8..<12
        let insensitive = session.findMatches(for: "leaf")
        #expect(insensitive.count == 9)
        #expect(insensitive == [
            FindMatch(location: .block(blocks[0].id), utf16Range: 0..<4),
            FindMatch(location: .block(blocks[1].id), utf16Range: 11..<15),
            FindMatch(location: .block(blocks[1].id), utf16Range: 20..<24),
            FindMatch(location: .tableCell(blockID: blocks[2].id, coordinate: TableCellCoordinate(row: 1, column: 0)), utf16Range: 0..<4),
            FindMatch(location: .tableCell(blockID: blocks[2].id, coordinate: TableCellCoordinate(row: 1, column: 1)), utf16Range: 6..<10),
            FindMatch(location: .tableCell(blockID: blocks[2].id, coordinate: TableCellCoordinate(row: 2, column: 1)), utf16Range: 7..<11),
            FindMatch(location: .block(blocks[3].id), utf16Range: 4..<8),
            FindMatch(location: .block(blocks[3].id), utf16Range: 12..<16),
            FindMatch(location: .block(blocks[5].id), utf16Range: 8..<12)
        ])

        // Case-sensitive search matches exact casing only ("Leaf" -> H1, Table (1,0), Code 12..<16).
        let sensitive = session.findMatches(for: "Leaf", options: FindOptions(isCaseSensitive: true))
        #expect(sensitive == [
            FindMatch(location: .block(blocks[0].id), utf16Range: 0..<4),
            FindMatch(location: .tableCell(blockID: blocks[2].id, coordinate: TableCellCoordinate(row: 1, column: 0)), utf16Range: 0..<4),
            FindMatch(location: .block(blocks[3].id), utf16Range: 12..<16)
        ])

        // Empty query returns empty results.
        #expect(session.findMatches(for: "").isEmpty)

        // Wrap-around navigation forward and backward.
        #expect(session.nextFindMatchIndex(from: nil, in: sensitive, backwards: false) == 0)
        #expect(session.nextFindMatchIndex(from: nil, in: sensitive, backwards: true) == 2)
        #expect(session.nextFindMatchIndex(from: 2, in: sensitive, backwards: false) == 0)
        #expect(session.nextFindMatchIndex(from: 0, in: sensitive, backwards: true) == 2)

        // FlowSegment highlight projection maps block offsets into segment UTF-16 coordinates.
        let projection = session.canvasProjection
        guard case .flowSegment(let firstSegment) = projection.items[0] else {
            Issue.record("Expected leading Flow Segment")
            return
        }
        let headerOffset = ("Leaf Guide\n" as NSString).length
        let segmentRanges = session.flowSegmentFindRanges(
            for: firstSegment,
            matches: insensitive,
            currentMatchIndex: 1
        )
        #expect(segmentRanges.allRanges == [
            0..<4,
            (headerOffset + 11)..<(headerOffset + 15),
            (headerOffset + 20)..<(headerOffset + 24)
        ])
        #expect(segmentRanges.activeRange == (headerOffset + 11)..<(headerOffset + 15))
    }

    @Test("single replace updates Flow blocks, table cells, and code blocks, preserves inline styles and untouched blocks, advances past self-containing replacements, and undoes cleanly")
    func singleReplacePreservesStylesDirtyBlocksAndUndo() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = """
        #   Untouched Title  ###

        Alpha **foo** and foo.

        | Col | Value |
        | --- | --- |
        | Key | foo cell |

        ```swift
        let x = "foo"
        ```

        - kept *verbatim* item
        """ + "\n"

        session.load(markdown: original)
        let blocks = session.blocks
        #expect(blocks.count == 5)

        // Initial match selection from caret in table picks the table cell match first.
        session.setTableCellSelection(
            TableCellSelection(
                blockID: blocks[2].id,
                coordinate: TableCellCoordinate(row: 1, column: 0),
                utf16Range: 0..<0
            )
        )
        let matches = session.findMatches(for: "foo")
        #expect(matches.count == 4)
        #expect(session.initialFindMatchIndex(in: matches) == 2)

        // Select match 0 ("foo" inside **foo** in paragraph) and replace with "foobar" (contains query!).
        #expect(session.selectFindMatch(matches[0]) == true)
        #expect(session.selection == DocumentSelection(
            anchor: DocumentPosition(blockID: blocks[1].id, utf16Offset: 6),
            focus: DocumentPosition(blockID: blocks[1].id, utf16Offset: 9)
        ))

        let firstReplace = session.replaceMatch(matches[0], with: "foobar", query: "foo")
        #expect(firstReplace.replacedCount == 1)
        // Bold style is preserved on "foobar" and Input Rules are not triggered.
        #expect(session.blocks[1].runs == [
            InlineRun(text: "Alpha "),
            InlineRun(text: "foobar", style: .bold),
            InlineRun(text: " and foo.")
        ])
        // Only block 1 is dirty; title, table, code, and list item remain clean.
        #expect(session.blocks.map(\.isDirty) == [false, true, false, false, false])
        // Next match advances to the second "foo" in block 1 (index 1 in remainingMatches), not stuck on "foobar"'s prefix.
        #expect(firstReplace.remainingMatches.count == 4)
        #expect(firstReplace.nextMatchIndex == 1)
        #expect(firstReplace.remainingMatches[1] == FindMatch(location: .block(blocks[1].id), utf16Range: 17..<20))

        // Replace table cell match (index 2 in remainingMatches).
        let tableMatch = firstReplace.remainingMatches[2]
        let secondReplace = session.replaceMatch(tableMatch, with: "bar", query: "foo")
        #expect(secondReplace.replacedCount == 1)
        #expect(session.blocks.map(\.isDirty) == [false, true, true, false, false])
        if case .table(let table) = session.blocks[2].kind {
            #expect(table.cell(at: TableCellCoordinate(row: 1, column: 1))?.plainText == "bar cell")
        } else {
            Issue.record("Expected table block")
        }

        // Replace code block match (now at index 2 in secondReplace.remainingMatches).
        let codeMatch = secondReplace.remainingMatches[2]
        let thirdReplace = session.replaceMatch(codeMatch, with: "bar", query: "foo")
        #expect(thirdReplace.replacedCount == 1)
        #expect(session.blocks[3].plainText == "let x = \"bar\"")
        #expect(session.blocks.map(\.isDirty) == [false, true, true, true, false])

        // Untouched blocks retain their exact original raw Markdown bytes.
        let serialized = session.serializeMarkdown()
        #expect(serialized.hasPrefix("#   Untouched Title  ###\n\nAlpha **foobar** and foo.\n\n"))
        #expect(serialized.hasSuffix("\n\n- kept *verbatim* item\n"))

        // Undo steps back through code, table, and paragraph replacements.
        #expect(session.undo() == true)
        #expect(session.blocks[3].plainText == "let x = \"foo\"")
        #expect(session.blocks[3].isDirty == false)

        #expect(session.undo() == true)
        #expect(session.blocks[2].isDirty == false)

        #expect(session.undo() == true)
        #expect(session.serializeMarkdown() == original)
        #expect(session.hasDirtyBlocks == false)
    }

    @Test("replaceAll updates Flow Segments, table cells, and code blocks in one atomic Undo step while keeping untouched blocks verbatim")
    func replaceAllAcrossDocumentUndoesInOneStep() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = """
        #   Untouched Header  ###

        🌿 Find draft and DRAFT here.

        | Draft Header | Status |
        | --- | --- |
        | First | draft value |
        | Second | unchanged |

        ```python
        draft = "DRAFT"
        ```

        > Untouched *quote* with _formatting_.
        """ + "\n"

        session.load(markdown: original)

        // Case-sensitive replaceAll for "draft" only hits lowercase occurrences:
        // P1: "draft" (1), Table (1,1): "draft" (1), Code: "draft" (1) => 3 matches.
        let sensitiveResult = session.replaceAll(
            matching: "draft",
            with: "final",
            options: FindOptions(isCaseSensitive: true)
        )
        #expect(sensitiveResult.replacedCount == 3)
        #expect(sensitiveResult.remainingMatches.isEmpty)
        #expect(session.blocks.map(\.isDirty) == [false, true, true, true, false])

        // Check updated content including emoji UTF-16 alignment.
        #expect(session.blocks[1].plainText == "🌿 Find final and DRAFT here.")
        if case .table(let table) = session.blocks[2].kind {
            #expect(table.cell(at: TableCellCoordinate(row: 0, column: 0))?.plainText == "Draft Header")
            #expect(table.cell(at: TableCellCoordinate(row: 1, column: 1))?.plainText == "final value")
        } else {
            Issue.record("Expected table block")
        }
        #expect(session.blocks[3].plainText == "final = \"DRAFT\"")

        // Untouched header and quote preserve exact raw Markdown bytes.
        let serializedSensitive = session.serializeMarkdown()
        #expect(serializedSensitive.hasPrefix("#   Untouched Header  ###\n\n"))
        #expect(serializedSensitive.hasSuffix("\n\n> Untouched *quote* with _formatting_.\n"))

        // Single Cmd+Z undoes ALL 3 replacements across Flow, Table, and Code in one step!
        #expect(session.undo() == true)
        #expect(session.serializeMarkdown() == original)
        #expect(session.hasDirtyBlocks == false)
        #expect(session.canUndo == false)

        // Single Redo reapplies all 3 replacements.
        #expect(session.redo() == true)
        #expect(session.blocks[1].plainText == "🌿 Find final and DRAFT here.")
        #expect(session.blocks[3].plainText == "final = \"DRAFT\"")

        // Undo back to clean, then run case-insensitive replaceAll for "draft" (hits all 6 occurrences).
        #expect(session.undo() == true)
        let insensitiveResult = session.replaceAll(
            matching: "draft",
            with: "release",
            options: FindOptions(isCaseSensitive: false)
        )
        #expect(insensitiveResult.replacedCount == 6)
        #expect(insensitiveResult.remainingMatches.isEmpty)
        #expect(session.blocks[1].plainText == "🌿 Find release and release here.")
        if case .table(let table) = session.blocks[2].kind {
            #expect(table.cell(at: TableCellCoordinate(row: 0, column: 0))?.plainText == "release Header")
            #expect(table.cell(at: TableCellCoordinate(row: 1, column: 1))?.plainText == "release value")
        } else {
            Issue.record("Expected table block")
        }
        #expect(session.blocks[3].plainText == "release = \"release\"")

        // Single undo reverts all 5 replacements cleanly.
        #expect(session.undo() == true)
        #expect(session.serializeMarkdown() == original)

        // No-op replaceAll does not push undo history or dirty the document.
        let noop = session.replaceAll(matching: "nonexistent-token", with: "x")
        #expect(noop.replacedCount == 0)
        #expect(session.hasDirtyBlocks == false)
        #expect(session.canUndo == false)
    }

    @Test("find and replace also operates cleanly in Source Mode")
    func findAndReplaceInSourceMode() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "# Title\n\nAlpha beta alpha.\n")
        session.setMode(.source)

        let matches = session.findMatches(for: "alpha")
        #expect(matches.count == 2)
        #expect(matches.allSatisfy { $0.location == .sourceBuffer })

        let single = session.replaceMatch(matches[0], with: "omega", query: "alpha")
        #expect(single.replacedCount == 1)
        #expect(session.sourceText == "# Title\n\nomega beta alpha.\n")
        #expect(single.remainingMatches.count == 1)
        #expect(single.nextMatchIndex == 0)

        let all = session.replaceAll(matching: "alpha", with: "gamma")
        #expect(all.replacedCount == 1)
        #expect(session.sourceText == "# Title\n\nomega beta gamma.\n")
    }

    @Test("case-insensitive identical-text replacement leaves unchanged blocks clean and avoids no-op undo entries")
    func identicalTextReplacementDoesNotDirtyUnchangedBlocks() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = """
        #   foo Heading  ###

        Second FOO paragraph.
        """ + "\n"

        session.load(markdown: original)

        // Single replace on already-lowercase "foo" -> "foo" does not dirty heading or push undo, yet advances to match 1.
        let matches = session.findMatches(for: "foo")
        #expect(matches.count == 2)
        let noopSingle = session.replaceMatch(matches[0], with: "foo", query: "foo")
        #expect(noopSingle.replacedCount == 0)
        #expect(noopSingle.nextMatchIndex == 1)
        #expect(session.hasDirtyBlocks == false)
        #expect(session.canUndo == false)

        // ReplaceAll "foo" -> "foo" normalizes ONLY "FOO" in block 1 while keeping heading #0 verbatim and clean.
        let normalized = session.replaceAll(matching: "foo", with: "foo")
        #expect(normalized.replacedCount == 1)
        #expect(session.blocks.map(\.isDirty) == [false, true])
        #expect(session.serializeMarkdown() == "#   foo Heading  ###\n\nSecond foo paragraph.\n")
        #expect(session.canUndo == true)

        // Running replaceAll "foo" -> "foo" again when all matches already match is a complete no-op.
        #expect(session.undo() == true)
        #expect(session.serializeMarkdown() == original)
        #expect(session.hasDirtyBlocks == false)
    }
}
