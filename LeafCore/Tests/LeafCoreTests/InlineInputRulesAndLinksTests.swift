import Foundation
import Testing
@testable import LeafCore

@Suite("Inline Input Rules, IME Gating, and Link Editing")
struct InlineInputRulesAndLinksTests {
    private func typeKeyByKey(_ text: String, into session: EditorSession, startingAt position: DocumentPosition) -> DocumentPosition {
        var caret = position
        for ch in text {
            caret = session.replaceText(in: .collapsed(at: caret), with: String(ch))
        }
        return caret
    }

    @Test("typing **bold**, *italic*, ~~strike~~, `code`, and [text](url) renders inline runs, hides markers, and resets subsequent typing to plain")
    func allInlineInputRulesAndResetToPlain() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        var caret = session.selection!.focus

        caret = typeKeyByKey("Start ", into: session, startingAt: caret)
        caret = typeKeyByKey("**bold**", into: session, startingAt: caret)
        caret = typeKeyByKey(" and ", into: session, startingAt: caret)
        caret = typeKeyByKey("*italic*", into: session, startingAt: caret)
        caret = typeKeyByKey(" and ", into: session, startingAt: caret)
        caret = typeKeyByKey("~~gone~~", into: session, startingAt: caret)
        caret = typeKeyByKey(" and ", into: session, startingAt: caret)
        caret = typeKeyByKey("`let x = 1`", into: session, startingAt: caret)
        caret = typeKeyByKey(" and ", into: session, startingAt: caret)
        caret = typeKeyByKey("[Leaf](https://leaf.app)", into: session, startingAt: caret)
        caret = typeKeyByKey(" tail", into: session, startingAt: caret)

        let block = session.blocks[0]
        #expect(block.plainText == "Start bold and italic and gone and let x = 1 and Leaf tail")
        #expect(block.runs == [
            InlineRun(text: "Start "),
            InlineRun(text: "bold", style: .bold),
            InlineRun(text: " and "),
            InlineRun(text: "italic", style: .italic),
            InlineRun(text: " and "),
            InlineRun(text: "gone", style: .strikethrough),
            InlineRun(text: " and "),
            InlineRun(text: "let x = 1", style: .code),
            InlineRun(text: " and "),
            InlineRun(text: "Leaf", style: [], linkDestination: "https://leaf.app"),
            InlineRun(text: " tail")
        ])
        #expect(caret == DocumentPosition(blockID: block.id, utf16Offset: (block.plainText as NSString).length))
        #expect(
            session.serializeMarkdown()
                == "Start **bold** and *italic* and ~~gone~~ and `let x = 1` and [Leaf](https://leaf.app) tail"
        )
    }

    @Test("moving caret back inside rendered inline styles or links edits in place without revealing Markdown markers")
    func editingInsideRenderedInlineRunKeepsStyleAndMarkersHidden() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "See **bold** and `code` and [Leaf](https://leaf.app) here.\n")
        let blockID = session.blocks[0].id

        // Edit inside "bold" (offset 4..8 -> insert "er" at offset 6 => "boerld")
        let boldInsertPos = DocumentPosition(blockID: blockID, utf16Offset: 6)
        session.setSelection(.collapsed(at: boldInsertPos))
        _ = session.replaceText(in: .collapsed(at: boldInsertPos), with: "er")

        // Edit inside "code" (now "See boerld and code..." -> "code" starts at 15, insert "s" at 17 => "cosde")
        let codeInsertPos = DocumentPosition(blockID: blockID, utf16Offset: 17)
        session.setSelection(.collapsed(at: codeInsertPos))
        _ = session.replaceText(in: .collapsed(at: codeInsertPos), with: "s")

        // Edit inside "Leaf" ("See boerld and cosde and Leaf" -> "Leaf" starts at 25, insert "y" at 27 => "Leyaf")
        let linkInsertPos = DocumentPosition(blockID: blockID, utf16Offset: 27)
        session.setSelection(.collapsed(at: linkInsertPos))
        _ = session.replaceText(in: .collapsed(at: linkInsertPos), with: "y")

        let block = session.blocks[0]
        #expect(block.plainText == "See boerld and cosde and Leyaf here.")
        #expect(!block.plainText.contains("*"))
        #expect(!block.plainText.contains("`"))
        #expect(!block.plainText.contains("["))
        #expect(block.runs == [
            InlineRun(text: "See "),
            InlineRun(text: "boerld", style: .bold),
            InlineRun(text: " and "),
            InlineRun(text: "cosde", style: .code),
            InlineRun(text: " and "),
            InlineRun(text: "Leyaf", style: [], linkDestination: "https://leaf.app"),
            InlineRun(text: " here.")
        ])
        #expect(
            session.serializeMarkdown()
                == "See **boerld** and `cosde` and [Leyaf](https://leaf.app) here.\n"
        )
    }

    @Test("inline input rules avoid false triggers on multiplication, image syntax, triple backticks, and escaped markers")
    func inlineInputRuleEdgeCasesAvoidFalseTriggers() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        var caret = session.selection!.focus

        caret = typeKeyByKey("2 * 3 * 4 and ![alt](img.png) and ``` and \\*lit\\*", into: session, startingAt: caret)

        let block = session.blocks[0]
        #expect(block.runs == [InlineRun(text: "2 * 3 * 4 and ![alt](img.png) and ``` and \\*lit\\*")])
    }

    @Test("IME composing suppresses inline input rules until commit and does not retro-trigger on leftover raw text")
    func imeComposingSuppressesInlineRulesAndTriggersOnCommit() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        var caret = session.selection!.focus

        // While composing, inline markers must not trigger
        session.setComposing(true)
        caret = session.replaceText(in: .collapsed(at: caret), with: "**草稿**")
        #expect(session.blocks[0].runs == [InlineRun(text: "**草稿**")])

        // Typing plain text after composing ends does not retro-trigger leftover markers
        session.setComposing(false)
        caret = session.replaceText(in: .collapsed(at: caret), with: " 后续 ")
        #expect(session.blocks[0].runs == [InlineRun(text: "**草稿** 后续 ")])

        // Committing a completed inline pattern after composing ends triggers immediately
        caret = session.replaceText(in: .collapsed(at: caret), with: "**确认**")
        caret = session.replaceText(in: .collapsed(at: caret), with: "正文")
        #expect(session.blocks[0].runs == [
            InlineRun(text: "**草稿** 后续 "),
            InlineRun(text: "确认", style: .bold),
            InlineRun(text: "正文")
        ])

        // Committing a multi-char chunk that closes an earlier opener followed immediately by CJK text
        let secondStart = session.insertParagraphBreak(at: caret)
        let afterOpener = session.replaceText(in: .collapsed(at: secondStart), with: "**草稿")
        _ = session.replaceText(in: .collapsed(at: afterOpener), with: "**正文")
        #expect(session.blocks[1].runs == [
            InlineRun(text: "草稿", style: .bold),
            InlineRun(text: "正文")
        ])
    }

    @Test("inspecting, updating, and removing a link marks only that Dirty Block and preserves untouched siblings")
    func inspectUpdateAndRemoveLinkWithDirtyBlockPreservation() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = """
        #   Kept Heading  ###

        Read [**Leaf** Docs](https://old.example) today.

        * untouched *sibling*
        """ + "\n"
        session.load(markdown: original)

        let paragraphID = session.blocks[1].id
        // "Read Leaf Docs today." -> "Leaf Docs" is UTF-16 range 5..<14
        let found = session.link(at: DocumentPosition(blockID: paragraphID, utf16Offset: 7))
        #expect(found == InlineLink(
            blockID: paragraphID,
            utf16Range: 5..<14,
            text: "Leaf Docs",
            destination: "https://old.example"
        ))

        // Backward (right-to-left) selection over the link also resolves the same InlineLink
        let backwardSelection = DocumentSelection(
            anchor: DocumentPosition(blockID: paragraphID, utf16Offset: 14),
            focus: DocumentPosition(blockID: paragraphID, utf16Offset: 5)
        )
        #expect(session.link(in: backwardSelection) == found)

        // Update link text and URL
        let afterUpdate = session.setLink(
            in: found!.selection,
            text: "Leaf Guide",
            destination: "https://leaf.app/guide"
        )
        #expect(afterUpdate == DocumentPosition(blockID: paragraphID, utf16Offset: 15))
        #expect(session.currentTypingStyle == .plain)
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[1].isDirty == true)
        #expect(session.blocks[2].isDirty == false)
        #expect(session.serializeMarkdown() == """
        #   Kept Heading  ###

        Read [Leaf Guide](https://leaf.app/guide) today.

        * untouched *sibling*
        """ + "\n")

        // Remove the link while preserving its text
        let updatedLink = session.link(at: DocumentPosition(blockID: paragraphID, utf16Offset: 8))!
        let afterRemove = session.removeLink(in: updatedLink.selection)
        #expect(afterRemove == DocumentPosition(blockID: paragraphID, utf16Offset: 15))
        #expect(session.link(at: DocumentPosition(blockID: paragraphID, utf16Offset: 8)) == nil)
        #expect(session.blocks[1].runs == [InlineRun(text: "Read Leaf Guide today.")])
        #expect(session.serializeMarkdown() == """
        #   Kept Heading  ###

        Read Leaf Guide today.

        * untouched *sibling*
        """ + "\n")
    }

    @Test("Cmd+K link creation wraps selected plain text or inserts at collapsed caret and resets typing style")
    func createLinkFromSelectionOrCollapsedCaret() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "Visit Leaf now\n")
        let blockID = session.blocks[0].id

        // Wrap selected word "Leaf" (6..<10)
        let selection = DocumentSelection(
            anchor: DocumentPosition(blockID: blockID, utf16Offset: 6),
            focus: DocumentPosition(blockID: blockID, utf16Offset: 10)
        )
        let endOfLink = session.setLink(in: selection, text: "Leaf", destination: "https://leaf.app")
        #expect(endOfLink == DocumentPosition(blockID: blockID, utf16Offset: 10))
        #expect(session.blocks[0].runs == [
            InlineRun(text: "Visit "),
            InlineRun(text: "Leaf", style: [], linkDestination: "https://leaf.app"),
            InlineRun(text: " now")
        ])

        // Insert a brand-new link at collapsed end of paragraph and continue typing plain text
        let paraEnd = DocumentPosition(blockID: blockID, utf16Offset: 14)
        let afterInsert = session.setLink(
            in: .collapsed(at: paraEnd),
            text: "Docs",
            destination: "https://leaf.app/docs"
        )
        _ = session.replaceText(in: .collapsed(at: afterInsert), with: "!")
        #expect(session.serializeMarkdown() == "Visit [Leaf](https://leaf.app) now[Docs](https://leaf.app/docs)!\n")
    }

    @Test("serializing styled runs inside one link emits a single Markdown link and handles backticks inside inline code")
    func serializeMultiRunLinkAndBacktickInlineCode() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "See [**bold** link](https://example.com) and ``a`b``.\n")
        let blockID = session.blocks[0].id

        // Dirty the block by appending plain text at the end
        let len = (session.blocks[0].plainText as NSString).length
        _ = session.replaceText(in: .collapsed(at: DocumentPosition(blockID: blockID, utf16Offset: len)), with: "!")

        #expect(session.serializeMarkdown() == "See [**bold** link](https://example.com) and ``a`b``.!\n")
    }

    @Test("local Markdown relative links in prose and tables preserve raw relative destinations, fragments, encodings, untouched blocks, and undo history")
    func localMarkdownLinksPreserveRelativeDestinationsInProseAndTables() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let sourceURL = URL(fileURLWithPath: "/tmp/leaf-notes/sub/index.md")
        let original = """
        #   Untouched Heading  ###

        Read [Guide](../guide%20name.md#intro) and [Hash](a%23b.md) and [Literal](a%2520b.md).

        | 文档 | 链接 |
        | --- | --- |
        | 中文 | [指南](<中文 指南.md#概述>) |

        * untouched *sibling*
        """ + "\n"
        session.load(markdown: original, documentURL: sourceURL)

        // Inspecting links in prose and table does not dirty blocks or push undo records.
        let paraID = session.blocks[1].id
        let tableID = session.blocks[2].id
        let guideLink = session.link(at: DocumentPosition(blockID: paraID, utf16Offset: 6))
        #expect(guideLink?.text == "Guide")
        #expect(guideLink?.destination == "../guide%20name.md#intro")

        let hashLink = session.link(at: DocumentPosition(blockID: paraID, utf16Offset: 16))
        #expect(hashLink?.text == "Hash")
        #expect(hashLink?.destination == "a%23b.md")

        let literalLink = session.link(at: DocumentPosition(blockID: paraID, utf16Offset: 26))
        #expect(literalLink?.text == "Literal")
        #expect(literalLink?.destination == "a%2520b.md")

        let cellLink = session.tableCellLink(
            blockID: tableID,
            coordinate: TableCellCoordinate(row: 1, column: 1),
            utf16Offset: 1
        )
        #expect(cellLink?.text == "指南")
        #expect(cellLink?.destination == "中文 指南.md#概述")
        #expect(!session.hasDirtyBlocks)
        #expect(!session.canUndo)

        // Updating a prose link keeps its raw relative destination (never rewritten to an absolute path)
        // and leaves untouched blocks pristine.
        _ = session.setLink(
            in: guideLink!.selection,
            text: "Updated Guide",
            destination: "guide.md#intro"
        )
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[1].isDirty == true)
        #expect(session.blocks[2].isDirty == false)
        #expect(session.blocks[3].isDirty == false)

        // Updating a table cell link also keeps raw relative destination with spaces and fragment.
        _ = session.setTableCellLink(
            blockID: tableID,
            coordinate: TableCellCoordinate(row: 1, column: 1),
            utf16Range: cellLink!.utf16Range,
            text: "说明",
            destination: "../docs/说明 文档.md#节%201"
        )

        let saved = session.serializeMarkdown()
        #expect(!saved.contains("/tmp/leaf-notes"))
        #expect(saved.contains("[Updated Guide](guide.md#intro)"))
        #expect(saved.contains("[说明](<../docs/说明 文档.md#节%201>)"))
        #expect(saved.hasPrefix("#   Untouched Heading  ###\n"))
        #expect(saved.hasSuffix("* untouched *sibling*\n"))

        // Reloading serialized Markdown round-trips both prose and table links verbatim.
        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: saved, documentURL: sourceURL)
        #expect(reloaded.link(at: DocumentPosition(blockID: reloaded.blocks[1].id, utf16Offset: 6))?.destination == "guide.md#intro")
        #expect(
            reloaded.tableCellLink(
                blockID: reloaded.blocks[2].id,
                coordinate: TableCellCoordinate(row: 1, column: 1),
                utf16Offset: 1
            )?.destination == "../docs/说明 文档.md#节%201"
        )

        // Two single-step undos restore the exact original Markdown.
        #expect(session.undo())
        #expect(session.undo())
        #expect(session.serializeMarkdown() == original)
        #expect(!session.canUndo)
    }
}
