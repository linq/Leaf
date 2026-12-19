import Foundation
import Testing
@testable import LeafCore

@Suite("Live Document Outline")
struct OutlineTests {
    @Test("derives flat items and nested H1-H6 tree including skipped levels and inline-styled heading text")
    func derivesFlatItemsAndNestedHierarchy() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let markdown = """
        # Chapter **One**

        Intro paragraph.

        ## Section `1.1`

        #### Deep Jump

        ### Back to Level 3

        ## Section 1.2

        # Chapter Two
        """ + "\n"

        session.load(markdown: markdown)
        let outline = session.outline

        #expect(outline.isEmpty == false)
        #expect(outline.items.count == 6)

        let headingBlocks = session.blocks.filter {
            if case .heading = $0.kind { return true }
            return false
        }
        #expect(headingBlocks.count == 6)

        // Flat items preserve document order, clean rendered titles, exact levels, visual nesting depth, and parent links.
        #expect(outline.items.map(\.id) == headingBlocks.map(\.id))
        #expect(outline.items.map(\.level) == [1, 2, 4, 3, 2, 1])
        #expect(outline.items.map(\.title) == [
            "Chapter One",
            "Section 1.1",
            "Deep Jump",
            "Back to Level 3",
            "Section 1.2",
            "Chapter Two"
        ])
        #expect(outline.items.map(\.depth) == [0, 1, 2, 2, 1, 0])
        #expect(outline.items.map(\.parentID) == [
            nil,
            headingBlocks[0].id,
            headingBlocks[1].id,
            headingBlocks[1].id,
            headingBlocks[0].id,
            nil
        ])

        // Nested tree mirrors the same hierarchy.
        #expect(outline.tree.count == 2)
        #expect(outline.tree[0].title == "Chapter One")
        #expect(outline.tree[0].children.map(\.title) == ["Section 1.1", "Section 1.2"])
        #expect(outline.tree[0].children[0].children.map(\.title) == ["Deep Jump", "Back to Level 3"])
        #expect(outline.tree[1].title == "Chapter Two")
        #expect(outline.tree[1].children.isEmpty)
    }

    @Test("outline updates live on heading Input Rules, edits, backspace downgrade, cross-block delete, Undo/Redo, and Source Mode edits")
    func liveSynchronizationAcrossEditsAndHistory() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        #expect(session.outline.isEmpty == true)

        // 1. Create H1 via Input Rule
        let firstID = session.blocks[0].id
        var caret = session.replaceText(
            in: .collapsed(at: DocumentPosition(blockID: firstID, utf16Offset: 0)),
            with: "# "
        )
        #expect(session.outline.items.count == 1)
        #expect(session.outline.items[0].level == 1)
        #expect(session.outline.items[0].title == "")

        caret = session.replaceText(in: .collapsed(at: caret), with: "Intro")
        #expect(session.outline.items.map(\.title) == ["Intro"])

        // 2. Press Enter and create an H2 via Input Rule
        caret = session.insertParagraphBreak(at: caret)
        caret = session.replaceText(in: .collapsed(at: caret), with: "## ")
        caret = session.replaceText(in: .collapsed(at: caret), with: "Details")
        #expect(session.outline.items.map(\.title) == ["Intro", "Details"])
        #expect(session.outline.items.map(\.level) == [1, 2])
        #expect(session.outline.items.map(\.depth) == [0, 1])

        // 3. Edit existing heading text in place
        let h2ID = session.outline.items[1].id
        _ = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: h2ID, utf16Offset: 0),
                focus: DocumentPosition(blockID: h2ID, utf16Offset: 7)
            ),
            with: "Architecture"
        )
        #expect(session.outline.items.map(\.title) == ["Intro", "Architecture"])

        // 4. Downgrade H2 to paragraph via backspace at offset 0
        _ = session.deleteBackward(at: DocumentPosition(blockID: h2ID, utf16Offset: 0))
        #expect(session.outline.items.map(\.title) == ["Intro"])

        // 5. Undo restores H2 in Outline; Redo removes it again
        #expect(session.undo() == true)
        #expect(session.outline.items.map(\.title) == ["Intro", "Architecture"])
        #expect(session.outline.items.map(\.depth) == [0, 1])

        #expect(session.redo() == true)
        #expect(session.outline.items.map(\.title) == ["Intro"])
        #expect(session.undo() == true)

        // 6. Cross-block delete removing H2 updates Outline immediately
        let introID = session.outline.items[0].id
        let archID = session.outline.items[1].id
        session.setSelection(
            DocumentSelection(
                anchor: DocumentPosition(blockID: introID, utf16Offset: 5),
                focus: DocumentPosition(blockID: archID, utf16Offset: 12)
            )
        )
        _ = session.deleteSelection()
        #expect(session.outline.items.map(\.title) == ["Intro"])

        // 7. Source Mode live edits reflect immediately in Outline
        session.setMode(.source)
        _ = session.updateSourceText("# Intro\n\n### Live Source Heading\n")
        #expect(session.outline.items.map(\.title) == ["Intro", "Live Source Heading"])
        #expect(session.outline.items.map(\.level) == [1, 3])
        #expect(session.outline.items.map(\.depth) == [0, 1])
    }

    @Test("navigating to an outline item places caret at heading start and active heading resolves from caret or scroll offset")
    func navigationAndActiveHeadingResolution() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let markdown = """
        Preamble before any heading.

        # First Chapter

        Body paragraph one.

        ## Sub Section

        | A | B |
        | --- | --- |
        | 1 | 2 |

        # Second Chapter

        Closing text.
        """ + "\n"

        session.load(markdown: markdown)
        let outline = session.outline
        #expect(outline.items.count == 3)

        let preambleID = session.blocks[0].id
        let h1ID = outline.items[0].id
        let bodyID = session.blocks[2].id
        let h2ID = outline.items[1].id
        let tableID = session.blocks[4].id
        let secondH1ID = outline.items[2].id
        let closingID = session.blocks[6].id

        // Active heading from block / caret position
        #expect(session.activeOutlineHeadingID(for: preambleID) == nil)
        #expect(session.activeOutlineHeadingID(for: h1ID) == h1ID)
        #expect(session.activeOutlineHeadingID(for: bodyID) == h1ID)
        #expect(session.activeOutlineHeadingID(for: tableID) == h2ID)
        #expect(session.activeOutlineHeadingID(for: closingID) == secondH1ID)

        // Put focus inside table cell, then navigate to Second Chapter
        session.setTableCellSelection(
            TableCellSelection(blockID: tableID, coordinate: TableCellCoordinate(row: 1, column: 0), utf16Range: 0..<1)
        )
        #expect(session.activeTableCellSelection != nil)

        let targetPos = session.navigateToOutlineItem(blockID: secondH1ID)
        #expect(targetPos == DocumentPosition(blockID: secondH1ID, utf16Offset: 0))
        #expect(session.selection == .collapsed(at: DocumentPosition(blockID: secondH1ID, utf16Offset: 0)))
        #expect(session.activeTableCellSelection == nil)
        #expect(session.activeOutlineHeadingID() == secondH1ID)

        // Navigating to a non-heading or unknown BlockID returns nil without corrupting selection
        #expect(session.navigateToOutlineItem(blockID: bodyID) == nil)
        #expect(session.navigateToOutlineItem(blockID: BlockID()) == nil)
        #expect(session.selection == .collapsed(at: DocumentPosition(blockID: secondH1ID, utf16Offset: 0)))

        // Scroll-offset active heading resolution
        let offsets: [(BlockID, Double)] = [
            (h1ID, 120),
            (h2ID, 420),
            (secondH1ID, 860)
        ]
        #expect(DocumentOutline.activeHeadingID(forScrollY: 0, headingOffsets: offsets, activationMargin: 48) == h1ID)
        #expect(DocumentOutline.activeHeadingID(forScrollY: 360, headingOffsets: offsets, activationMargin: 48) == h1ID)
        #expect(DocumentOutline.activeHeadingID(forScrollY: 380, headingOffsets: offsets, activationMargin: 48) == h2ID)
        #expect(DocumentOutline.activeHeadingID(forScrollY: 900, headingOffsets: offsets, activationMargin: 48) == secondH1ID)
        #expect(DocumentOutline.activeHeadingID(forScrollY: 100, headingOffsets: [], activationMargin: 48) == nil)

        // Source Mode heading UTF-16 offset lookup
        let sourceText = session.sourceText as NSString
        let secondHeadingRange = sourceText.range(of: "# Second Chapter")
        #expect(session.sourceHeadingUTF16Offset(atOutlineIndex: 2) == secondHeadingRange.location)
        #expect(session.sourceHeadingUTF16Offset(atOutlineIndex: 99) == nil)
    }

    @Test("document starting at H2 and pasting Markdown headings maintains normalized root depths")
    func startsAtSubheadingAndPasteUpdatesOutline() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "## Overview\n\n### Scope\n\n## Goals\n")

        #expect(session.outline.items.map(\.level) == [2, 3, 2])
        #expect(session.outline.items.map(\.depth) == [0, 1, 0])
        #expect(session.outline.tree.map(\.title) == ["Overview", "Goals"])
        #expect(session.outline.tree[0].children.map(\.title) == ["Scope"])

        // Move caret to end of Goals and paste a new H1 + H3 snippet
        let goalsID = session.outline.items[2].id
        session.setSelection(.collapsed(at: DocumentPosition(blockID: goalsID, utf16Offset: 5)))
        _ = session.insertParagraphBreak(at: DocumentPosition(blockID: goalsID, utf16Offset: 5))
        _ = session.paste(ClipboardContent(plainText: "# Appendix\n\n### Notes"))

        #expect(session.outline.items.map(\.title) == ["Overview", "Scope", "Goals", "Appendix", "Notes"])
        #expect(session.outline.items.map(\.depth) == [0, 1, 0, 0, 1])

        // Undo removes pasted headings cleanly
        #expect(session.undo() == true)
        #expect(session.outline.items.map(\.title) == ["Overview", "Scope", "Goals"])
    }

    @Test("Source Mode keeps heading BlockIDs stable across edits, tracks active source offset, and highlights final heading at scroll bottom")
    func sourceModeStableIDsAndBottomHeadingTracking() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "# First\n\nBody.\n\n## Second\n\nTail.\n\n### Final\n")
        session.setMode(.source)

        let beforeIDs = session.outline.items.map(\.id)
        #expect(beforeIDs.count == 3)

        // Editing inside Source Mode preserves BlockIDs for existing headings across keystrokes
        _ = session.updateSourceText("# First!\n\nBody.\n\n## Second\n\nTail.\n\n### Final\n")
        let afterFirstEditIDs = session.outline.items.map(\.id)
        #expect(afterFirstEditIDs == beforeIDs)
        #expect(session.outline.items[0].title == "First!")

        // Active Source Mode heading lookup by UTF-16 offset and bottom flag
        let secondOffset = session.sourceHeadingUTF16Offset(atOutlineIndex: 1)!
        #expect(session.activeSourceOutlineHeadingID(atUTF16Offset: 0) == beforeIDs[0])
        #expect(session.activeSourceOutlineHeadingID(atUTF16Offset: secondOffset + 2) == beforeIDs[1])
        #expect(session.activeSourceOutlineHeadingID(atUTF16Offset: 0, isAtBottom: true) == beforeIDs[2])

        // Bottom-of-document scroll resolves the final heading even when its Y exceeds scrollY + margin
        let offsets: [(BlockID, Double)] = [
            (beforeIDs[0], 40),
            (beforeIDs[1], 320),
            (beforeIDs[2], 780)
        ]
        #expect(
            DocumentOutline.activeHeadingID(
                forScrollY: 400,
                headingOffsets: offsets,
                activationMargin: 48,
                isAtBottom: true
            ) == beforeIDs[2]
        )
    }
}
