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

    @Test("generates normalized document-order heading anchors with collision suffixes and skips empty slugs")
    func headingAnchorGenerationNormalizationAndCollisions() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        // Use NFD e + combining acute in "Cafe\u{0301}" and a combining mark in Devanagari "हिन्दी"
        let markdown = """
        # !!!

        #   **Hello** `World_1` - Test!

        ## Cafe\u{0301} & हिन्दी: 2027?

        ## 概述

        ## 概述

        ## 概述-1

        ## 概述

        ### foo-1

        ### foo

        ### foo
        """ + "\n"

        session.load(markdown: markdown)
        let outline = session.outline
        #expect(outline.items.count == 10)

        let anchors = session.headingAnchors
        // `# !!!` generates an empty anchor and is skipped, while subsequent outlineIndex values remain accurate.
        #expect(anchors.count == 9)
        #expect(anchors.map(\.outlineIndex) == [1, 2, 3, 4, 5, 6, 7, 8, 9])
        #expect(anchors.map(\.id) == Array(outline.items.dropFirst().map(\.id)))
        #expect(anchors.map(\.level) == [1, 2, 2, 2, 2, 2, 3, 3, 3])
        #expect(anchors.map(\.title) == [
            "Hello World_1 - Test!",
            "Cafe\u{0301} & हिन्दी: 2027?",
            "概述",
            "概述",
            "概述-1",
            "概述",
            "foo-1",
            "foo",
            "foo"
        ])
        #expect(anchors.map(\.anchor) == [
            "hello-world_1---test",
            "caf\u{00E9}--हिन्दी-2027",
            "概述",
            "概述-1",
            "概述-1-1",
            "概述-2",
            "foo-1",
            "foo",
            "foo-2"
        ])
        #expect(anchors.map(\.fragment) == [
            "#hello-world_1---test",
            "#caf\u{00E9}--हिन्दी-2027",
            "#概述",
            "#概述-1",
            "#概述-1-1",
            "#概述-2",
            "#foo-1",
            "#foo",
            "#foo-2"
        ])
        // NFC normalization ensures the Café anchor stores precomposed é (U+00E9), not decomposed e + U+0301.
        #expect(Array(anchors[1].anchor.unicodeScalars).contains("\u{00E9}"))
        #expect(!Array(anchors[1].anchor.unicodeScalars).contains("\u{0301}"))
    }

    @Test("resolves fragments by exact anchor then case-insensitive title across edits, Undo/Redo, and Source Mode without dirtying state")
    func headingFragmentResolutionAcrossEditsUndoAndModes() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let markdown = """
        # !!!

        # Chapter **One**

        ## Section `1.1`

        ## Café

        ## 概述

        ## 概述

        ## 概述-1

        ## Dupe Title

        ## Dupe Title
        """ + "\n"

        session.load(markdown: markdown)
        let items = session.outline.items
        #expect(items.count == 9)

        // 1. Exact anchor matches (including inline-formatted headings, collision suffixes, and NFD->NFC canonical equivalence).
        let chapterMatch = session.resolveHeading(forFragment: "chapter-one")
        #expect(chapterMatch?.blockID == items[1].id)
        #expect(chapterMatch?.outlineIndex == 1)
        #expect(chapterMatch?.anchor == "chapter-one")

        let sectionMatch = session.resolveHeading(forFragment: "section-11")
        #expect(sectionMatch?.blockID == items[2].id)

        // NFD incoming fragment matches NFC heading anchor.
        let cafeMatch = session.resolveHeading(forFragment: "cafe\u{0301}")
        #expect(cafeMatch?.blockID == items[3].id)
        #expect(cafeMatch?.anchor == "caf\u{00E9}")

        #expect(session.resolveHeading(forFragment: "概述")?.blockID == items[4].id)
        #expect(session.resolveHeading(forFragment: "概述-1")?.blockID == items[5].id)
        #expect(session.resolveHeading(forFragment: "概述-1-1")?.blockID == items[6].id)

        // 1b. Raw percent-encoded fragments perform a single decode pass (never double-decoding %2520).
        #expect(session.resolveHeading(forRawFragment: "#%E6%A6%82%E8%BF%B0-1")?.blockID == items[5].id)
        #expect(session.resolveHeading(forRawFragment: "%E6%A6%82%E8%BF%B0-1-1")?.blockID == items[6].id)
        #expect(session.resolveHeading(forRawFragment: "#Section%201.1")?.blockID == items[2].id)
        #expect(session.resolveHeading(forRawFragment: "#Section%25201.1") == nil)
        #expect(session.resolveHeading(forRawFragment: "#") == nil)

        // 2. Fallback to case-insensitive full visible title match; duplicates pick the first heading.
        #expect(session.resolveHeading(forFragment: "CHAPTER ONE")?.blockID == items[1].id)
        #expect(session.resolveHeading(forFragment: "section 1.1")?.blockID == items[2].id)
        #expect(session.resolveHeading(forFragment: "dupe title")?.blockID == items[7].id)
        #expect(session.resolveHeading(forFragment: "dupe-title-1")?.blockID == items[8].id)

        // 3. No fuzzy matches; empty or partial fragments return nil.
        #expect(session.resolveHeading(forFragment: "") == nil)
        #expect(session.resolveHeading(forFragment: "   ") == nil)
        #expect(session.resolveHeading(forFragment: "Chapter") == nil)
        #expect(session.resolveHeading(forFragment: "概述-2") == nil)
        #expect(session.resolveHeading(forFragment: "missing") == nil)

        // Navigating to a resolved heading moves selection without dirtying blocks or pushing undo.
        let resolvedPos = session.navigateToOutlineItem(blockID: items[5].id)
        #expect(resolvedPos == DocumentPosition(blockID: items[5].id, utf16Offset: 0))
        #expect(session.hasDirtyBlocks == false)
        #expect(session.canUndo == false)

        // 4. Live heading rename in Rendered Mode updates resolution; Undo and Redo stay consistent.
        let chapterID = items[1].id
        _ = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: chapterID, utf16Offset: 0),
                focus: DocumentPosition(blockID: chapterID, utf16Offset: 11)
            ),
            with: "Renamed Intro"
        )
        #expect(session.resolveHeading(forFragment: "chapter-one") == nil)
        #expect(session.resolveHeading(forFragment: "renamed-intro")?.blockID == chapterID)

        #expect(session.undo() == true)
        #expect(session.resolveHeading(forFragment: "renamed-intro") == nil)
        #expect(session.resolveHeading(forFragment: "chapter-one")?.blockID == chapterID)

        #expect(session.redo() == true)
        #expect(session.resolveHeading(forFragment: "renamed-intro")?.blockID == chapterID)

        // 5. Source Mode live unsaved edits update anchor resolution and return accurate UTF-16 offsets
        //    even after an empty-anchor heading (`# !!!`).
        session.setMode(.source)
        let updatedSource = """
        # !!!

        # Live Source Heading

        Paragraph.

        ## 概述

        ## 概述
        """ + "\n"
        _ = session.updateSourceText(updatedSource)

        #expect(session.resolveHeading(forFragment: "renamed-intro") == nil)
        let liveMatch = session.resolveHeading(forFragment: "live-source-heading")
        #expect(liveMatch != nil)
        #expect(liveMatch?.outlineIndex == 1)
        let expectedLiveOffset = (updatedSource as NSString).range(of: "# Live Source Heading").location
        #expect(liveMatch?.sourceUTF16Offset == expectedLiveOffset)

        let secondOverviewMatch = session.resolveHeading(forFragment: "概述-1")
        #expect(secondOverviewMatch?.outlineIndex == 3)
        let secondOverviewOffset = (updatedSource as NSString).range(
            of: "## 概述",
            options: .backwards
        ).location
        #expect(secondOverviewMatch?.sourceUTF16Offset == secondOverviewOffset)

        // 6. Returning to Rendered Mode reflects the edited Source Mode headings cleanly.
        session.setMode(.rendered)
        let renderedLive = session.resolveHeading(forFragment: "live-source-heading")
        #expect(renderedLive != nil)
        #expect(renderedLive?.title == "Live Source Heading")
        #expect(session.navigateToOutlineItem(blockID: renderedLive!.blockID) == DocumentPosition(blockID: renderedLive!.blockID, utf16Offset: 0))
    }
}
