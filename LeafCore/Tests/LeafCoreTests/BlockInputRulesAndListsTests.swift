import Foundation
import Testing
@testable import LeafCore

@Suite("Blockquotes, Lists, Tasks, and Block Input Rules")
struct BlockInputRulesAndListsTests {
    @Test("loading blockquotes, nested lists, and task lists exposes structured Blocks with hidden markers and preserves untouched bytes")
    func loadStructuredQuotesListsAndTasksPreservesRawBytes() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = """
        > Outer quote
        >
        > > Nested quote

        * alpha
          * nested beta
        * gamma

        1. first step
        2. second step

        - [ ] unchecked task
        - [x] finished task
        """ + "\n"

        session.load(markdown: original)

        #expect(session.hasDirtyBlocks == false)
        #expect(session.blocks.count == 9)

        #expect(session.blocks[0].kind == .blockquote(depth: 1))
        #expect(session.blocks[0].plainText == "Outer quote")

        #expect(session.blocks[1].kind == .blockquote(depth: 2))
        #expect(session.blocks[1].plainText == "Nested quote")

        #expect(session.blocks[2].kind == .listItem(kind: .unordered, depth: 0))
        #expect(session.blocks[2].plainText == "alpha")

        #expect(session.blocks[3].kind == .listItem(kind: .unordered, depth: 1))
        #expect(session.blocks[3].plainText == "nested beta")

        #expect(session.blocks[4].kind == .listItem(kind: .unordered, depth: 0))
        #expect(session.blocks[4].plainText == "gamma")

        #expect(session.blocks[5].kind == .listItem(kind: .ordered(number: 1), depth: 0))
        #expect(session.blocks[5].plainText == "first step")

        #expect(session.blocks[6].kind == .listItem(kind: .ordered(number: 2), depth: 0))
        #expect(session.blocks[6].plainText == "second step")

        #expect(session.blocks[7].kind == .listItem(kind: .task(checked: false), depth: 0))
        #expect(session.blocks[7].plainText == "unchecked task")

        #expect(session.blocks[8].kind == .listItem(kind: .task(checked: true), depth: 0))
        #expect(session.blocks[8].plainText == "finished task")

        #expect(session.serializeMarkdown() == original)
    }

    @Test("editing an existing list item preserves its original list marker while keeping untouched siblings verbatim")
    func editListItemPreservesOriginalMarker() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = """
        #   Kept Heading  ###

        * alpha *kept*
        * beta
          * nested child
        * gamma

        + plus item
        """ + "\n"

        session.load(markdown: original)

        let betaID = session.blocks[2].id
        _ = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: betaID, utf16Offset: 0),
                focus: DocumentPosition(blockID: betaID, utf16Offset: 4)
            ),
            with: "beta updated"
        )

        let plusID = session.blocks[5].id
        _ = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: plusID, utf16Offset: 0),
                focus: DocumentPosition(blockID: plusID, utf16Offset: 9)
            ),
            with: "plus edited"
        )

        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[1].isDirty == false)
        #expect(session.blocks[2].isDirty == true)
        #expect(session.blocks[3].isDirty == false)
        #expect(session.blocks[4].isDirty == false)
        #expect(session.blocks[5].isDirty == true)

        let expected = """
        #   Kept Heading  ###

        * alpha *kept*
        * beta updated
          * nested child
        * gamma

        + plus edited
        """ + "\n"
        #expect(session.serializeMarkdown() == expected)
    }

    @Test("typing # through ###### and space converts paragraph into H1-H6 hiding markers")
    func headingInputRulesH1ThroughH6() {
        for level in 1...6 {
            let session = EditorSession(assetStore: InMemoryAssetStore())
            var caret = session.selection!.focus
            let hashes = String(repeating: "#", count: level)

            for ch in hashes {
                caret = session.replaceText(in: .collapsed(at: caret), with: String(ch))
            }
            #expect(session.blocks[0].kind == .paragraph)
            #expect(session.blocks[0].plainText == hashes)

            caret = session.replaceText(in: .collapsed(at: caret), with: " ")
            #expect(session.blocks[0].kind == .heading(level: level))
            #expect(session.blocks[0].plainText == "")
            #expect(caret == DocumentPosition(blockID: session.blocks[0].id, utf16Offset: 0))

            caret = session.replaceText(in: .collapsed(at: caret), with: "Title \(level)")
            #expect(session.blocks[0].plainText == "Title \(level)")
            #expect(session.serializeMarkdown() == "\(hashes) Title \(level)")
        }

        // Seven hashes + space must NOT trigger a heading
        let sevenSession = EditorSession(assetStore: InMemoryAssetStore())
        _ = sevenSession.replaceText(in: sevenSession.selection!, with: "####### ")
        #expect(sevenSession.blocks[0].kind == .paragraph)
        #expect(sevenSession.blocks[0].plainText == "####### ")
    }

    @Test("typing > and space creates a blockquote and typing > again nests it deeper")
    func blockquoteAndNestedBlockquoteInputRules() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        var caret = session.selection!.focus

        caret = session.replaceText(in: .collapsed(at: caret), with: ">")
        #expect(session.blocks[0].kind == .paragraph)

        caret = session.replaceText(in: .collapsed(at: caret), with: " ")
        #expect(session.blocks[0].kind == .blockquote(depth: 1))
        #expect(session.blocks[0].plainText == "")
        #expect(caret.utf16Offset == 0)

        caret = session.replaceText(in: .collapsed(at: caret), with: ">")
        caret = session.replaceText(in: .collapsed(at: caret), with: " ")
        #expect(session.blocks[0].kind == .blockquote(depth: 2))
        #expect(session.blocks[0].plainText == "")
        #expect(caret.utf16Offset == 0)

        caret = session.replaceText(in: .collapsed(at: caret), with: "Deep quote")
        #expect(session.blocks[0].plainText == "Deep quote")
        #expect(session.serializeMarkdown() == "> > Deep quote")
    }

    @Test("typing -, *, or 1. with space converts paragraph into unordered or ordered list preserving marker")
    func listPrefixInputRules() {
        let hyphenSession = EditorSession(assetStore: InMemoryAssetStore())
        var caret = hyphenSession.selection!.focus
        caret = hyphenSession.replaceText(in: .collapsed(at: caret), with: "-")
        caret = hyphenSession.replaceText(in: .collapsed(at: caret), with: " ")
        #expect(hyphenSession.blocks[0].kind == .listItem(kind: .unordered, depth: 0))
        #expect(hyphenSession.blocks[0].plainText == "")
        _ = hyphenSession.replaceText(in: .collapsed(at: caret), with: "First")
        #expect(hyphenSession.serializeMarkdown() == "- First")

        let starSession = EditorSession(assetStore: InMemoryAssetStore())
        caret = starSession.selection!.focus
        caret = starSession.replaceText(in: .collapsed(at: caret), with: "* ")
        #expect(starSession.blocks[0].kind == .listItem(kind: .unordered, depth: 0))
        _ = starSession.replaceText(in: .collapsed(at: caret), with: "Starred")
        #expect(starSession.serializeMarkdown() == "* Starred")

        let orderedSession = EditorSession(assetStore: InMemoryAssetStore())
        caret = orderedSession.selection!.focus
        caret = orderedSession.replaceText(in: .collapsed(at: caret), with: "1.")
        #expect(orderedSession.blocks[0].kind == .paragraph)
        caret = orderedSession.replaceText(in: .collapsed(at: caret), with: " ")
        #expect(orderedSession.blocks[0].kind == .listItem(kind: .ordered(number: 1), depth: 0))
        #expect(orderedSession.blocks[0].plainText == "")
        _ = orderedSession.replaceText(in: .collapsed(at: caret), with: "Step one")
        #expect(orderedSession.serializeMarkdown() == "1. Step one")
    }

    @Test("key-by-key typing - [ ] or - [x] promotes unordered list to task list at same depth, and whole-line paste works too")
    func taskListKeyByKeyAndPasteInputRules() {
        // Key-by-key unchecked task
        let session = EditorSession(assetStore: InMemoryAssetStore())
        var caret = session.selection!.focus
        for ch in "- [ ] " {
            caret = session.replaceText(in: .collapsed(at: caret), with: String(ch))
        }
        #expect(session.blocks[0].kind == .listItem(kind: .task(checked: false), depth: 0))
        #expect(session.blocks[0].plainText == "")
        #expect(caret.utf16Offset == 0)
        _ = session.replaceText(in: .collapsed(at: caret), with: "Write tests")
        #expect(session.serializeMarkdown() == "- [ ] Write tests")

        // Key-by-key checked task with * marker preserved
        let checkedSession = EditorSession(assetStore: InMemoryAssetStore())
        caret = checkedSession.selection!.focus
        for ch in "* [x] " {
            caret = checkedSession.replaceText(in: .collapsed(at: caret), with: String(ch))
        }
        #expect(checkedSession.blocks[0].kind == .listItem(kind: .task(checked: true), depth: 0))
        _ = checkedSession.replaceText(in: .collapsed(at: caret), with: "Done")
        #expect(checkedSession.serializeMarkdown() == "* [x] Done")

        // Whole-line paste of `- [ ] ` and `- [x] `
        let pasteSession = EditorSession(assetStore: InMemoryAssetStore())
        _ = pasteSession.replaceText(
            in: pasteSession.selection!,
            with: "- [ ] First pasted\n- [x] Second pasted"
        )
        #expect(pasteSession.blocks.count == 2)
        #expect(pasteSession.blocks[0].kind == .listItem(kind: .task(checked: false), depth: 0))
        #expect(pasteSession.blocks[0].plainText == "First pasted")
        #expect(pasteSession.blocks[1].kind == .listItem(kind: .task(checked: true), depth: 0))
        #expect(pasteSession.blocks[1].plainText == "Second pasted")
        #expect(pasteSession.serializeMarkdown() == "- [ ] First pasted\n- [x] Second pasted")
    }

    @Test("pressing Enter continues lists with auto-incrementing numbers and exits empty lists or blockquotes to paragraphs")
    func enterContinuationAndEmptyExit() {
        // Ordered list auto-increment and empty exit
        let ordered = EditorSession(assetStore: InMemoryAssetStore())
        var caret = ordered.replaceText(in: ordered.selection!, with: "1. First")
        caret = ordered.insertParagraphBreak(at: caret)
        #expect(ordered.blocks.count == 2)
        #expect(ordered.blocks[1].kind == .listItem(kind: .ordered(number: 2), depth: 0))
        caret = ordered.replaceText(in: .collapsed(at: caret), with: "Second")
        caret = ordered.insertParagraphBreak(at: caret)
        #expect(ordered.blocks.count == 3)
        #expect(ordered.blocks[2].kind == .listItem(kind: .ordered(number: 3), depth: 0))

        // Pressing Enter on the empty third ordered item exits to a plain paragraph
        caret = ordered.insertParagraphBreak(at: caret)
        #expect(ordered.blocks.count == 3)
        #expect(ordered.blocks[2].kind == .paragraph)
        _ = ordered.replaceText(in: .collapsed(at: caret), with: "After list")
        #expect(ordered.serializeMarkdown() == "1. First\n2. Second\n\nAfter list")

        // Unordered * list preserves * marker on Enter
        let starred = EditorSession(assetStore: InMemoryAssetStore())
        caret = starred.replaceText(in: starred.selection!, with: "* One")
        caret = starred.insertParagraphBreak(at: caret)
        _ = starred.replaceText(in: .collapsed(at: caret), with: "Two")
        #expect(starred.serializeMarkdown() == "* One\n* Two")

        // Task list continues as unchecked task
        let tasks = EditorSession(assetStore: InMemoryAssetStore())
        caret = tasks.replaceText(in: tasks.selection!, with: "- [x] Done")
        caret = tasks.insertParagraphBreak(at: caret)
        #expect(tasks.blocks[1].kind == .listItem(kind: .task(checked: false), depth: 0))
        _ = tasks.replaceText(in: .collapsed(at: caret), with: "Next")
        #expect(tasks.serializeMarkdown() == "- [x] Done\n- [ ] Next")

        // Blockquote continues at same depth and empty blockquote exits to paragraph
        let quotes = EditorSession(assetStore: InMemoryAssetStore())
        caret = quotes.replaceText(in: quotes.selection!, with: "> > Quoted")
        caret = quotes.insertParagraphBreak(at: caret)
        #expect(quotes.blocks.count == 2)
        #expect(quotes.blocks[1].kind == .blockquote(depth: 2))
        caret = quotes.insertParagraphBreak(at: caret)
        #expect(quotes.blocks.count == 2)
        #expect(quotes.blocks[1].kind == .paragraph)
        _ = quotes.replaceText(in: .collapsed(at: caret), with: "Body")
        #expect(quotes.serializeMarkdown() == "> > Quoted\n\nBody")
    }

    @Test("backspace at offset 0 downgrades headings, nested blockquotes, and nested list items without merging")
    func backspaceAtStartDowngradesBlocks() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "Lead\n\n## Title\n\n> > Deep\n\n- Parent\n  - Nested\n")

        // Heading -> Paragraph
        let titleID = session.blocks[1].id
        var caret = session.deleteBackward(at: DocumentPosition(blockID: titleID, utf16Offset: 0))
        #expect(session.blocks.count == 5)
        #expect(session.blocks[1].kind == .paragraph)
        #expect(session.blocks[1].plainText == "Title")
        #expect(caret == DocumentPosition(blockID: titleID, utf16Offset: 0))

        // Blockquote depth 2 -> depth 1 -> Paragraph
        let quoteID = session.blocks[2].id
        caret = session.deleteBackward(at: DocumentPosition(blockID: quoteID, utf16Offset: 0))
        #expect(session.blocks[2].kind == .blockquote(depth: 1))
        #expect(session.blocks[2].plainText == "Deep")
        #expect(caret == DocumentPosition(blockID: quoteID, utf16Offset: 0))

        caret = session.deleteBackward(at: DocumentPosition(blockID: quoteID, utf16Offset: 0))
        #expect(session.blocks[2].kind == .paragraph)
        #expect(session.blocks[2].plainText == "Deep")
        #expect(caret == DocumentPosition(blockID: quoteID, utf16Offset: 0))

        // Nested list item depth 1 -> depth 0 -> Paragraph
        let listID = session.blocks[4].id
        caret = session.deleteBackward(at: DocumentPosition(blockID: listID, utf16Offset: 0))
        #expect(session.blocks[4].kind == .listItem(kind: .unordered, depth: 0))
        #expect(session.blocks[4].plainText == "Nested")

        caret = session.deleteBackward(at: DocumentPosition(blockID: listID, utf16Offset: 0))
        #expect(session.blocks[4].kind == .paragraph)
        #expect(session.blocks[4].plainText == "Nested")
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[3].isDirty == false)
    }

    @Test("indentBlock and outdentBlock adjust list nesting depth and preserve depth during task promotion")
    func indentOutdentAndNestedTaskPromotion() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        var caret = session.replaceText(in: session.selection!, with: "* Parent")
        caret = session.insertParagraphBreak(at: caret)
        let childID = session.blocks[1].id

        #expect(session.indentBlock(at: childID) == true)
        #expect(session.blocks[1].kind == .listItem(kind: .unordered, depth: 1))

        // Promote indented unordered item to task item at the SAME depth (depth 1)
        caret = session.replaceText(in: .collapsed(at: caret), with: "[ ] ")
        #expect(session.blocks[1].kind == .listItem(kind: .task(checked: false), depth: 1))
        _ = session.replaceText(in: .collapsed(at: caret), with: "Subtask")
        #expect(session.serializeMarkdown() == "* Parent\n  * [ ] Subtask")

        // Outdent back to depth 0
        #expect(session.outdentBlock(at: childID) == true)
        #expect(session.blocks[1].kind == .listItem(kind: .task(checked: false), depth: 0))
        #expect(session.serializeMarkdown() == "* Parent\n* [ ] Subtask")

        // Non-list block returns false
        let paraSession = EditorSession(assetStore: InMemoryAssetStore())
        #expect(paraSession.indentBlock(at: paraSession.blocks[0].id) == false)
        #expect(paraSession.outdentBlock(at: paraSession.blocks[0].id) == false)
    }

    @Test("toggleTaskItem flips task completion preserving original marker and leaving sibling blocks clean")
    func toggleTaskItemPreservesMarkerAndCleanSiblings() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = "#   Keep Me  ###\n\n* [ ] First task\n* [x] Second task\n"
        session.load(markdown: original)

        let firstTaskID = session.blocks[1].id
        #expect(session.toggleTaskItem(at: firstTaskID) == true)
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[1].kind == .listItem(kind: .task(checked: true), depth: 0))
        #expect(session.blocks[1].isDirty == true)
        #expect(session.blocks[2].isDirty == false)
        #expect(session.serializeMarkdown() == "#   Keep Me  ###\n\n* [x] First task\n* [x] Second task\n")

        // Toggle back to unchecked
        #expect(session.toggleTaskItem(at: firstTaskID) == true)
        #expect(session.blocks[1].kind == .listItem(kind: .task(checked: false), depth: 0))
        #expect(session.serializeMarkdown() == "#   Keep Me  ###\n\n* [ ] First task\n* [x] Second task\n")

        // Non-task block returns false
        #expect(session.toggleTaskItem(at: session.blocks[0].id) == false)
    }

    @Test("nested ordered list serialization round-trips at depth 1 and indent/outdent renumbers siblings cleanly")
    func nestedOrderedListRoundTripAndRenumbering() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        var caret = session.replaceText(in: session.selection!, with: "1. Alpha")
        caret = session.insertParagraphBreak(at: caret)
        caret = session.replaceText(in: .collapsed(at: caret), with: "Beta")
        caret = session.insertParagraphBreak(at: caret)
        _ = session.replaceText(in: .collapsed(at: caret), with: "Gamma")

        // First list item cannot be indented into an orphan code block
        #expect(session.indentBlock(at: session.blocks[0].id) == true)
        #expect(session.blocks[0].kind == .listItem(kind: .ordered(number: 1), depth: 0))

        // Indent Beta under Alpha -> Gamma renumbers from 3 to 2
        let betaID = session.blocks[1].id
        #expect(session.indentBlock(at: betaID) == true)
        #expect(session.blocks[1].kind == .listItem(kind: .ordered(number: 1), depth: 1))
        #expect(session.blocks[2].kind == .listItem(kind: .ordered(number: 2), depth: 0))

        // Reload serialized Markdown and verify Beta stays nested at depth 1 (not flattened)
        let serialized = session.serializeMarkdown()
        #expect(serialized == "1. Alpha\n   1. Beta\n2. Gamma")

        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: serialized)
        #expect(reloaded.blocks.count == 3)
        #expect(reloaded.blocks[0].kind == .listItem(kind: .ordered(number: 1), depth: 0))
        #expect(reloaded.blocks[1].kind == .listItem(kind: .ordered(number: 1), depth: 1))
        #expect(reloaded.blocks[2].kind == .listItem(kind: .ordered(number: 2), depth: 0))

        // Outdent Beta back -> becomes 2, Gamma renumbers to 3
        #expect(session.outdentBlock(at: betaID) == true)
        #expect(session.blocks[1].kind == .listItem(kind: .ordered(number: 2), depth: 0))
        #expect(session.blocks[2].kind == .listItem(kind: .ordered(number: 3), depth: 0))
        #expect(session.serializeMarkdown() == "1. Alpha\n2. Beta\n3. Gamma")
    }

    @Test("Enter at offset 0 of non-first checked task inserts clean unchecked task without splitting list and reloads as task")
    func enterAtOffsetZeroOfCheckedTaskAndEmptyTaskRoundTrip() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "Intro\n\n- [x] Done\n")

        let taskID = session.blocks[1].id
        _ = session.insertParagraphBreak(at: DocumentPosition(blockID: taskID, utf16Offset: 0))

        #expect(session.blocks.count == 3)
        #expect(session.blocks[1].kind == .listItem(kind: .task(checked: false), depth: 0))
        #expect(session.blocks[2].kind == .listItem(kind: .task(checked: true), depth: 0))

        let saved = session.serializeMarkdown()
        #expect(saved == "Intro\n\n- [ ] \n- [x] Done\n")

        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: saved)
        #expect(reloaded.blocks[1].kind == .listItem(kind: .task(checked: false), depth: 0))
        #expect(reloaded.blocks[2].kind == .listItem(kind: .task(checked: true), depth: 0))
    }

    @Test("IME composing suppresses block Input Rules and typing past leftover prefix does not retro-trigger")
    func composingGatingAndNoRetroTrigger() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.setComposing(true)
        let caret = session.replaceText(in: session.selection!, with: "# ")
        #expect(session.blocks[0].kind == .paragraph)
        #expect(session.blocks[0].plainText == "# ")

        // Typing at offset 2 after leftover prefix does not retro-trigger once composing ends
        session.setComposing(false)
        _ = session.replaceText(in: .collapsed(at: caret), with: "text")
        #expect(session.blocks[0].kind == .paragraph)
        #expect(session.blocks[0].plainText == "# text")
    }

    @Test("downgrading nested blockquote updates inter-quote separator to match new depth")
    func downgradingNestedBlockquoteResetsSeparator() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "> > First\n> >\n> > Second\n")

        let secondID = session.blocks[1].id
        _ = session.deleteBackward(at: DocumentPosition(blockID: secondID, utf16Offset: 0))
        #expect(session.blocks[1].kind == .blockquote(depth: 1))
        #expect(session.serializeMarkdown() == "> > First\n>\n> Second\n")
    }

    @Test("deleting a heavy block or merging a paragraph between two ordered lists renumbers joined siblings cleanly")
    func deletingSeparatorBetweenOrderedListsRenumbersJoinedSiblings() {
        // 1. Deleting a thematic break between two ordered lists via deleteHeavyBlock.
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "1. First\n2. Second\n\n---\n\n1. Third\n2. Fourth\n")
        let hrID = session.blocks[2].id
        _ = session.deleteHeavyBlock(at: hrID)
        #expect(session.blocks.map(\.kind) == [
            .listItem(kind: .ordered(number: 1), depth: 0),
            .listItem(kind: .ordered(number: 2), depth: 0),
            .listItem(kind: .ordered(number: 3), depth: 0),
            .listItem(kind: .ordered(number: 4), depth: 0)
        ])

        // 2. Backspacing a middle paragraph into a preceding ordered item joins and renumbers the following ordered list.
        session.load(markdown: "1. One\n\nBridge\n\n1. Two\n2. Three\n")
        let bridgeID = session.blocks[1].id
        _ = session.deleteBackward(at: DocumentPosition(blockID: bridgeID, utf16Offset: 0))
        #expect(session.blocks.map(\.kind) == [
            .listItem(kind: .ordered(number: 1), depth: 0),
            .listItem(kind: .ordered(number: 2), depth: 0),
            .listItem(kind: .ordered(number: 3), depth: 0)
        ])

        // 3. Cross-block deletion spanning a heavy block between two ordered lists renumbers cleanly.
        session.load(markdown: "1. Alpha\n   1. Child\n\n---\n\n1. Beta\n")
        let childID = session.blocks[1].id
        let hrBlockID = session.blocks[2].id
        _ = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: childID, utf16Offset: 5),
                focus: DocumentPosition(blockID: hrBlockID, utf16Offset: 1)
            ),
            with: ""
        )
        #expect(session.blocks.map(\.kind) == [
            .listItem(kind: .ordered(number: 1), depth: 0),
            .listItem(kind: .ordered(number: 1), depth: 1),
            .listItem(kind: .ordered(number: 2), depth: 0)
        ])

        // 4. Smart-pasting ordered list items after an existing ordered list item renumbers the joined run.
        session.load(markdown: "4. Four\n5. Five\n")
        let fiveID = session.blocks[1].id
        session.setSelection(.collapsed(at: DocumentPosition(blockID: fiveID, utf16Offset: 4)))
        #expect(session.paste(ClipboardContent(plainText: "1. Six\n2. Seven")) == true)
        #expect(session.blocks.map(\.kind) == [
            .listItem(kind: .ordered(number: 4), depth: 0),
            .listItem(kind: .ordered(number: 5), depth: 0),
            .listItem(kind: .ordered(number: 6), depth: 0),
            .listItem(kind: .ordered(number: 7), depth: 0)
        ])
    }

    @Test("empty nested hyphen list item under a non-empty parent round-trips without becoming a Setext heading")
    func emptyNestedHyphenListItemDoesNotBecomeSetextHeading() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "- Parent\n- Child\n- Sibling\n")
        let midID = session.blocks[1].id
        _ = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: midID, utf16Offset: 0),
                focus: DocumentPosition(blockID: midID, utf16Offset: 5)
            ),
            with: ""
        )
        #expect(session.indentBlock(at: midID) == true)
        #expect(session.blocks.map(\.kind) == [
            .listItem(kind: .unordered, depth: 0),
            .listItem(kind: .unordered, depth: 1),
            .listItem(kind: .unordered, depth: 0)
        ])

        let serialized = session.serializeMarkdown()
        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: serialized)
        #expect(reloaded.blocks.count == 3)
        #expect(reloaded.blocks.map(\.kind) == [
            .listItem(kind: .unordered, depth: 0),
            .listItem(kind: .unordered, depth: 1),
            .listItem(kind: .unordered, depth: 0)
        ])
        #expect(reloaded.blocks.map(\.plainText) == ["Parent", "", "Sibling"])
    }
}
