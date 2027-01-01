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

    @Test("preserves backslash-escaped hash and odd/even backslash parity across raw Markdown parse, table cells, reference links, and save/reload")
    func backslashEscapedHashDestinationsRoundTripAcrossPaths() throws {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let sourceURL = URL(fileURLWithPath: "/tmp/leaf-notes/index.md")
        let markdown = """
        [Odd1](guide\\#v2.md#intro) [Even2](a\\\\#intro) [Odd3](guide\\\\\\#v2.md#intro) [Pct](a%23b.md#intro) [DoublePct](a%2520b.md#) [Spaced](<my guide\\#v2.md#intro>) [Entity](a&amp;b\\#v2.md#intro) [Ext](https://example.com/a\\#b) [Ref][r1]

        | Label | Link |
        | --- | --- |
        | Escaped | [CellEsc](guide\\#v2.md#sec) |

        [r1]: ref\\#v2.md#top
        """ + "\n"

        session.load(markdown: markdown, documentURL: sourceURL)
        let paraID = session.blocks[0].id
        let paraText = session.blocks[0].plainText as NSString
        func linkDest(named label: String) -> String? {
            let range = paraText.range(of: label)
            guard range.location != NSNotFound else { return nil }
            return session.link(at: DocumentPosition(blockID: paraID, utf16Offset: range.location + 1))?.destination
        }

        #expect(linkDest(named: "Odd1") == ##"guide\#v2.md#intro"##)
        #expect(linkDest(named: "Even2") == ##"a\\#intro"##)
        #expect(linkDest(named: "Odd3") == ##"guide\\\#v2.md#intro"##)
        #expect(linkDest(named: "Pct") == "a%23b.md#intro")
        #expect(linkDest(named: "DoublePct") == "a%2520b.md#")
        #expect(linkDest(named: "Spaced") == ##"my guide\#v2.md#intro"##)
        #expect(linkDest(named: "Entity") == ##"a&b\#v2.md#intro"##)
        #expect(linkDest(named: "Ext") == "https://example.com/a#b")
        #expect(linkDest(named: "Ref") == ##"ref\#v2.md#top"##)

        let tableID = session.blocks[1].id
        let cellLink = session.tableCellLink(
            blockID: tableID,
            coordinate: TableCellCoordinate(row: 1, column: 1),
            utf16Offset: 1
        )
        #expect(cellLink?.destination == ##"guide\#v2.md#sec"##)

        // Updating via setLink (popover path) and serializing/reloading preserves exact escape semantics.
        let odd1Range = paraText.range(of: "Odd1")
        let odd1Selection = DocumentSelection(
            anchor: DocumentPosition(blockID: paraID, utf16Offset: odd1Range.location),
            focus: DocumentPosition(blockID: paraID, utf16Offset: odd1Range.location + odd1Range.length)
        )
        _ = session.setLink(in: odd1Selection, text: "Odd1", destination: ##"guide\#v2.md#updated"##)
        let saved = session.serializeMarkdown()
        #expect(saved.contains(##"[Odd1](guide\#v2.md#updated)"##))

        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: saved, documentURL: sourceURL)
        let reloadedParaID = reloaded.blocks[0].id
        let reloadedText = reloaded.blocks[0].plainText as NSString
        let reloadedOdd1Range = reloadedText.range(of: "Odd1")
        #expect(
            reloaded.link(at: DocumentPosition(blockID: reloadedParaID, utf16Offset: reloadedOdd1Range.location + 1))?.destination
                == ##"guide\#v2.md#updated"##
        )
    }

    @Test("preserves escaped hashes only before the first unescaped fragment delimiter and unescapes hashes inside fragments")
    func escapedHashInHeadingFragmentResolvesFullTitleAndRoundTrips() throws {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let sourceURL = URL(fileURLWithPath: "/tmp/leaf-notes/index.md")
        let markdown = """
        # C#

        # C\\\\#

        [SameEsc](#C\\#) [SamePct](#C%23) [CrossEsc](guide.md#C\\#) [CrossPct](guide.md#C%23) [BothEsc](guide\\#v2.md#C\\#) [EvenAndFrag](a\\\\#C\\#) [Odd3AndFrag](guide\\\\\\#v2.md#C\\#) [LitSlash](#C\\\\#) [BothLitSlash](guide\\#v2.md#C\\\\#) [DoublePct](guide\\#v2.md#C%2523) [RefFrag][rfrag] EditMe

        [rfrag]: guide\\#v2.md#C\\#
        """ + "\n"

        session.load(markdown: markdown, documentURL: sourceURL)
        let paraID = session.blocks[2].id
        let paraText = session.blocks[2].plainText as NSString

        func linkDest(named label: String) -> String? {
            let range = paraText.range(of: label)
            guard range.location != NSNotFound else { return nil }
            return session.link(at: DocumentPosition(blockID: paraID, utf16Offset: range.location + 1))?.destination
        }

        // Fragment `\#` must unescape to literal `#` while path `\#` before the first unescaped `#` is preserved.
        #expect(linkDest(named: "SameEsc") == "#C#")
        #expect(linkDest(named: "SamePct") == "#C%23")
        #expect(linkDest(named: "CrossEsc") == "guide.md#C#")
        #expect(linkDest(named: "CrossPct") == "guide.md#C%23")
        #expect(linkDest(named: "BothEsc") == ##"guide\#v2.md#C#"##)
        #expect(linkDest(named: "EvenAndFrag") == ##"a\\#C#"##)
        #expect(linkDest(named: "Odd3AndFrag") == ##"guide\\\#v2.md#C#"##)
        #expect(linkDest(named: "LitSlash") == ##"#C\#"##)
        #expect(linkDest(named: "BothLitSlash") == ##"guide\#v2.md#C\#"##)
        #expect(linkDest(named: "DoublePct") == ##"guide\#v2.md#C%2523"##)
        #expect(linkDest(named: "RefFrag") == ##"guide\#v2.md#C#"##)

        // Same-document heading resolution matches `# C#` for both `#C\#` and `#C%23`,
        // and matches `# C\#` for `#C\\#`.
        #expect(session.resolveHeading(forRawFragment: try #require(linkDest(named: "SameEsc")))?.blockID == session.blocks[0].id)
        #expect(session.resolveHeading(forRawFragment: try #require(linkDest(named: "SamePct")))?.blockID == session.blocks[0].id)
        #expect(session.resolveHeading(forRawFragment: try #require(linkDest(named: "LitSlash")))?.blockID == session.blocks[1].id)

        // Handwritten destination with path escape + literal `#` in fragment round-trips across save/reload and undo.
        let editRange = paraText.range(of: "EditMe")
        let editSelection = DocumentSelection(
            anchor: DocumentPosition(blockID: paraID, utf16Offset: editRange.location),
            focus: DocumentPosition(blockID: paraID, utf16Offset: editRange.location + editRange.length)
        )
        _ = session.setLink(in: editSelection, text: "EditMe", destination: ##"guide\#v2.md#C#"##)
        let saved = session.serializeMarkdown()
        #expect(saved.contains(##"[EditMe](guide\#v2.md#C#)"##))

        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: saved, documentURL: sourceURL)
        let reloadedParaID = reloaded.blocks[2].id
        let reloadedText = reloaded.blocks[2].plainText as NSString
        func reloadedDest(named label: String) -> String? {
            let range = reloadedText.range(of: label)
            guard range.location != NSNotFound else { return nil }
            return reloaded.link(at: DocumentPosition(blockID: reloadedParaID, utf16Offset: range.location + 1))?.destination
        }
        #expect(reloadedDest(named: "EditMe") == ##"guide\#v2.md#C#"##)
        // Dirty-block serialization must also round-trip literal `\#` inside fragments without redirecting `# C\#` to `# C#`.
        #expect(saved.contains(##"[LitSlash](#C\\#)"##))
        #expect(saved.contains(##"[BothLitSlash](guide\#v2.md#C\\#)"##))
        #expect(reloadedDest(named: "LitSlash") == ##"#C\#"##)
        #expect(reloadedDest(named: "BothLitSlash") == ##"guide\#v2.md#C\#"##)
        #expect(reloaded.resolveHeading(forRawFragment: try #require(reloadedDest(named: "LitSlash")))?.blockID == reloaded.blocks[1].id)

        // Escaped angle brackets before `\#` in a path must not break `<...>` re-parsing.
        let angleSession = EditorSession(assetStore: InMemoryAssetStore())
        angleSession.load(
            markdown: "[AngleGT](<a\\>b\\#v2.md#intro>) [AngleBoth](<a\\<b\\>c\\#v2.md#C\\#>)\n",
            documentURL: sourceURL
        )
        let angleBlock = angleSession.blocks[0]
        let angleText = angleBlock.plainText as NSString
        let gtRange = angleText.range(of: "AngleGT")
        let bothRange = angleText.range(of: "AngleBoth")
        #expect(
            angleSession.link(at: DocumentPosition(blockID: angleBlock.id, utf16Offset: gtRange.location + 1))?.destination
                == ##"a>b\#v2.md#intro"##
        )
        #expect(
            angleSession.link(at: DocumentPosition(blockID: angleBlock.id, utf16Offset: bothRange.location + 1))?.destination
                == ##"a<b"## + ##">c\#v2.md#C#"##
        )

        #expect(session.undo())
        #expect(session.serializeMarkdown() == markdown)
    }

    @Test("preserves escaped-hash destinations across multiline links, adjacent links, blockquotes, lists, and save/reload")
    func multilineLinkDestinationsPreserveEscapedHashesWithoutMisreadingAdjacentLinks() throws {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let sourceURL = URL(fileURLWithPath: "/tmp/leaf-notes/index.md")
        let markdown =
            "[Before](\nguide\\#v2.md#intro)\n\n"
            + "[Both](\nguide\\#v2.md#intro\n)\n\n"
            + "[Close](guide\\#v2.md#intro\n)\n\n"
            + "[Single](guide\\#v2.md#intro)\n\n"
            + "[Angled](\n<guide\\#v2.md#intro>\n) [Titled](\nguide\\#v2.md#intro\n \"Title\")\n\n"
            + "[First](\nguide\\#v2.md#intro) [Second](other\\#v2.md#sec)\n"
            + "[NextLine](next\\#v2.md#end)\n\n"
            + "[Plain](\nplain.md) [AfterPlain](after\\#v2.md#sec)\n\n"
            + "[Label\nBreak](label\\#v2.md#intro) [BothHash](\nguide\\#v2.md#C\\#)\n\n"
            + "> [Quote](\n> quote\\#v2.md#intro)\n\n"
            + "- [List](\n  list\\#v2.md#intro)\n\n"
            + "![alt](\nimg.png) [SameAfterImg](sameimg\\#v2.md#intro)\n[NextAfterImg](nextimg\\#v2.md#sec)\n"

        session.load(markdown: markdown, documentURL: sourceURL)

        func destination(of label: String, inBlockAt index: Int) -> String? {
            let block = session.blocks[index]
            let text = block.plainText as NSString
            let range = text.range(of: label)
            guard range.location != NSNotFound else { return nil }
            return session.link(at: DocumentPosition(blockID: block.id, utf16Offset: range.location + 1))?.destination
        }

        #expect(destination(of: "Before", inBlockAt: 0) == ##"guide\#v2.md#intro"##)
        #expect(destination(of: "Both", inBlockAt: 1) == ##"guide\#v2.md#intro"##)
        #expect(destination(of: "Close", inBlockAt: 2) == ##"guide\#v2.md#intro"##)
        #expect(destination(of: "Single", inBlockAt: 3) == ##"guide\#v2.md#intro"##)
        #expect(destination(of: "Angled", inBlockAt: 4) == ##"guide\#v2.md#intro"##)
        #expect(destination(of: "Titled", inBlockAt: 4) == ##"guide\#v2.md#intro"##)
        #expect(destination(of: "First", inBlockAt: 5) == ##"guide\#v2.md#intro"##)
        #expect(destination(of: "Second", inBlockAt: 5) == ##"other\#v2.md#sec"##)
        #expect(destination(of: "NextLine", inBlockAt: 5) == ##"next\#v2.md#end"##)
        #expect(destination(of: "Plain", inBlockAt: 6) == "plain.md")
        #expect(destination(of: "AfterPlain", inBlockAt: 6) == ##"after\#v2.md#sec"##)
        #expect(destination(of: "Label Break", inBlockAt: 7) == ##"label\#v2.md#intro"##)
        #expect(destination(of: "BothHash", inBlockAt: 7) == ##"guide\#v2.md#C#"##)
        #expect(destination(of: "Quote", inBlockAt: 8) == ##"quote\#v2.md#intro"##)
        #expect(destination(of: "List", inBlockAt: 9) == ##"list\#v2.md#intro"##)
        #expect(destination(of: "SameAfterImg", inBlockAt: 10) == ##"sameimg\#v2.md#intro"##)
        #expect(destination(of: "NextAfterImg", inBlockAt: 10) == ##"nextimg\#v2.md#sec"##)

        // CRLF multiline destination also preserves escaped `#`.
        let crlfSession = EditorSession(assetStore: InMemoryAssetStore())
        crlfSession.load(markdown: "[CRLF](\r\nguide\\#v2.md#intro\r\n)\r\n", documentURL: sourceURL)
        #expect(
            crlfSession.link(at: DocumentPosition(blockID: crlfSession.blocks[0].id, utf16Offset: 1))?.destination
                == ##"guide\#v2.md#intro"##
        )

        // Editing, saving, and reloading a multiline link preserves the destination cleanly.
        let beforeBlockID = session.blocks[0].id
        let beforeLink = try #require(session.link(at: DocumentPosition(blockID: beforeBlockID, utf16Offset: 1)))
        _ = session.setLink(in: beforeLink.selection, text: "Before", destination: ##"guide\#v2.md#updated"##)
        let saved = session.serializeMarkdown()
        #expect(saved.contains(##"[Before](guide\#v2.md#updated)"##))

        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: saved, documentURL: sourceURL)
        #expect(
            reloaded.link(at: DocumentPosition(blockID: reloaded.blocks[0].id, utf16Offset: 1))?.destination
                == ##"guide\#v2.md#updated"##
        )
        #expect(session.undo())
        #expect(session.serializeMarkdown() == markdown)
    }

    @Test("shared URL scheme recognition handles case-insensitive schemes, schemeless relative paths, and escaped colons consistently")
    func sharedExplicitSchemeRecognitionMatchesParserBehavior() throws {
        // Explicit schemes (various casings and RFC 3986 punctuation).
        let https = try #require(LinkDestinationSyntax.extractExplicitScheme(from: "HTTPS://guide.md#intro"))
        #expect(https.scheme == "https")
        #expect(https.remainder == "//guide.md#intro")

        let fileUpper = try #require(LinkDestinationSyntax.extractExplicitScheme(from: "  FiLe:///tmp/guide.md"))
        #expect(fileUpper.scheme == "file")
        #expect(fileUpper.remainder == "///tmp/guide.md")

        let custom = try #require(LinkDestinationSyntax.extractExplicitScheme(from: "Custom+v1.2-beta:foo/bar"))
        #expect(custom.scheme == "custom+v1.2-beta")
        #expect(custom.remainder == "foo/bar")

        // Relative paths, fragments, invalid starts, and backslash-escaped colons must not be treated as schemes.
        #expect(LinkDestinationSyntax.extractExplicitScheme(from: "guide.md") == nil)
        #expect(LinkDestinationSyntax.extractExplicitScheme(from: "./a:b.md") == nil)
        #expect(LinkDestinationSyntax.extractExplicitScheme(from: "../dir/a:b.md") == nil)
        #expect(LinkDestinationSyntax.extractExplicitScheme(from: "dir/a:b.md") == nil)
        #expect(LinkDestinationSyntax.extractExplicitScheme(from: "#a:b") == nil)
        #expect(LinkDestinationSyntax.extractExplicitScheme(from: "?a:b") == nil)
        #expect(LinkDestinationSyntax.extractExplicitScheme(from: ":leading-colon") == nil)
        #expect(LinkDestinationSyntax.extractExplicitScheme(from: "123:numeric-start") == nil)
        #expect(LinkDestinationSyntax.extractExplicitScheme(from: ##"https\://example.com/a\#b"##) == nil)
        #expect(LinkDestinationSyntax.extractExplicitScheme(from: #"file\:///tmp/a.md"#) == nil)
        #expect(LinkDestinationSyntax.extractExplicitScheme(from: ##"a\:b\#c.md"##) == nil)

        // End-to-end check through EditorSession parsing:
        // explicit non-file schemes (even via escaped `\:`) unescape `\#` normally so parser and navigator agree;
        // `FILE:` (and escaped `file\:`) and schemeless paths with `:` after `/` preserve path `\#`.
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let markdown =
            "[UpperHTTPS](HTTPS://example.com/a\\#b) "
            + "[EscHTTPS](https\\://example.com/a\\#b) "
            + "[UpperFile](FILE:///tmp/guide\\#v2.md#intro) "
            + "[EscFile](file\\:///tmp/guide\\#v2.md#intro) "
            + "[RelColon](./a:b\\#v2.md#intro) "
            + "[EscColon](a\\:b\\#v2.md#intro)\n"
        session.load(markdown: markdown)
        let paraID = session.blocks[0].id
        let text = session.blocks[0].plainText as NSString
        func dest(_ label: String) -> String? {
            let range = text.range(of: label)
            guard range.location != NSNotFound else { return nil }
            return session.link(at: DocumentPosition(blockID: paraID, utf16Offset: range.location + 1))?.destination
        }
        #expect(dest("UpperHTTPS") == "HTTPS://example.com/a#b")
        #expect(dest("EscHTTPS") == "https://example.com/a#b")
        #expect(dest("UpperFile") == ##"FILE:///tmp/guide\#v2.md#intro"##)
        #expect(dest("EscFile") == ##"file:///tmp/guide\#v2.md#intro"##)
        #expect(dest("RelColon") == ##"./a:b\#v2.md#intro"##)
        #expect(dest("EscColon") == "a:b#v2.md#intro")
    }

    @Test("preserves escaped-hash reference link definitions across CRLF, blockquotes, lists, code-block decoys, and duplicate precedence")
    func referenceLinkDefinitionsPreserveEscapedHashesAcrossCRLFContainersAndPrecedence() throws {
        let sourceURL = URL(fileURLWithPath: "/tmp/leaf-notes/base.md")
        let key = ##"guide\#v2.md#intro"##

        let variants: [(name: String, markdown: String)] = [
            ("LF top-level", "[go][a] Edit\n\n[a]: \(key)\n"),
            ("CRLF top-level", "[go][a] Edit\r\n\r\n[a]: \(key)\r\n"),
            ("LF blockquote", "[go][a] Edit\n\n> [a]: \(key)\n"),
            ("LF list", "[go][a] Edit\n\n- [a]: \(key)\n"),
            ("definition before link", "[a]: \(key)\n[go][a] Edit\n"),
            ("multiple definitions before link", "[x]: unused.md\r\n[a]: \(key)\r\n[go][a] Edit\r\n"),
            ("definition before prose", "[go][a] Edit\n\n[a]: \(key)\nNotes\n"),
            ("quote before prose", "[go][a] Edit\n\n> [a]: \(key)\n> Notes\n"),
            ("list before prose", "[go][a] Edit\n\n- [a]: \(key)\n  Notes\n"),
            ("definition before inline link", "[x]: unused.md\n[go](\(key)) Edit\n"),
            ("indented definition", "  [a]: \(key)\n[go][a] Edit\n"),
            ("indented link", "[a]: \(key)\n  [go][a] Edit\n"),
            ("LF nested blockquote+list", "[go][a] Edit\n\n> - [a]: \(key)\n"),
            ("LF ordered list", "[go][a] Edit\n\n1. [a]: \(key)\n"),
            ("LF blockquote multiline", "[go][a] Edit\n\n> [a]:\n> \(key)\n"),
            ("LF list continuation", "[go][a] Edit\n\n- item\n\n  [a]: \(key)\n")
        ]

        for variant in variants {
            let session = EditorSession(assetStore: InMemoryAssetStore())
            session.load(markdown: variant.markdown, documentURL: sourceURL)

            let para = try #require(session.blocks.first(where: { $0.plainText.contains("Edit") }))
            let loadedLink = try #require(session.link(at: DocumentPosition(blockID: para.id, utf16Offset: 1)))
            #expect(loadedLink.text == "go", "Variant \(variant.name) link text")
            #expect(loadedLink.destination == key, "Variant \(variant.name) initial load")

            // Append `!` after `Edit` without touching the link, save, and reload.
            _ = session.replaceText(
                in: .collapsed(at: DocumentPosition(blockID: para.id, utf16Offset: (para.plainText as NSString).length)),
                with: "!"
            )
            let saved = session.serializeMarkdown()

            let reloaded = EditorSession(assetStore: InMemoryAssetStore())
            reloaded.load(markdown: saved, documentURL: sourceURL)
            let reloadedPara = try #require(reloaded.blocks.first(where: { $0.plainText.contains("Edit!") }))
            let reloadedLink = try #require(reloaded.link(at: DocumentPosition(blockID: reloadedPara.id, utf16Offset: 1)))
            #expect(reloadedLink.text == "go", "Variant \(variant.name) reloaded text")
            #expect(reloadedLink.destination == key, "Variant \(variant.name) after save/reload")
            #expect(reloadedPara.plainText == "go Edit!", "Variant \(variant.name) surrounding prose")

            // Undo restores exact original Markdown.
            #expect(session.undo(), "Variant \(variant.name) undo")
            #expect(session.serializeMarkdown() == variant.markdown, "Variant \(variant.name) undo markdown")
        }

        // Code-block decoys inside top-level, blockquote, or list must not shadow real definitions.
        let decoyMarkdown = """
        Regular paragraph
        [a]: guide#v2.md#intro
        More text

        > ```markdown
        > [a]: fake#v2.md#intro
        > ```

        - ```markdown
          [a]: fake#v2.md#intro
          ```

        >     [a]: fake#v2.md#intro

        [go][a] Edit

        [a]: \(key)
        """ + "\n"
        let decoySession = EditorSession(assetStore: InMemoryAssetStore())
        decoySession.load(markdown: decoyMarkdown, documentURL: sourceURL)
        let decoyPara = try #require(decoySession.blocks.first(where: { $0.plainText.contains("Edit") }))
        #expect(
            decoySession.link(at: DocumentPosition(blockID: decoyPara.id, utf16Offset: 1))?.destination == key
        )

        // Duplicate definitions: first definition wins even when nested inside a blockquote
        // and even when the later definition has the same unescaped form (`guide#v2.md#intro`).
        let precedenceUnescapedFirst = """
        > [a]: guide#v2.md#intro

        [go][a] Edit

        [a]: \(key)
        """ + "\n"
        let precSession1 = EditorSession(assetStore: InMemoryAssetStore())
        precSession1.load(markdown: precedenceUnescapedFirst, documentURL: sourceURL)
        let precPara1 = try #require(precSession1.blocks.first(where: { $0.plainText.contains("Edit") }))
        #expect(
            precSession1.link(at: DocumentPosition(blockID: precPara1.id, utf16Offset: 1))?.destination
                == "guide#v2.md#intro"
        )

        let precedenceDifferentFirst = """
        > [a]: first.md#intro

        [go][a] Edit

        [a]: \(key)
        """ + "\n"
        let precSession2 = EditorSession(assetStore: InMemoryAssetStore())
        precSession2.load(markdown: precedenceDifferentFirst, documentURL: sourceURL)
        let precPara2 = try #require(precSession2.blocks.first(where: { $0.plainText.contains("Edit") }))
        #expect(
            precSession2.link(at: DocumentPosition(blockID: precPara2.id, utf16Offset: 1))?.destination
                == "first.md#intro"
        )
    }

    @Test("editing a paragraph after a definition preserves its priority and untouched references")
    func leadingDefinitionStaysAheadOfDuplicate() throws {
        let key = ##"guide\#v2.md#intro"##
        let prefix = "[a]: \(key)\n"
        let suffix = "\n\n[other][a]\n\n[a]: other.md\n"
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: prefix + "[go][a] Edit" + suffix)
        let para = try #require(session.blocks.first)
        _ = session.replaceText(
            in: .collapsed(at: DocumentPosition(blockID: para.id, utf16Offset: para.plainText.utf16.count)),
            with: "!"
        )
        let saved = session.serializeMarkdown()
        #expect(saved == prefix + "[go](\(key)) Edit!" + suffix)
        session.load(markdown: saved)
        #expect(session.blocks.flatMap(\.runs).compactMap(\.linkDestination) == [key, key])
    }

    @Test("editing surrounding prose preserves escaped punctuation and literal entities in link destinations")
    func dirtyBlockSerializationPreservesTrailingBackslashesAndUnbalancedParensInLinks() throws {
        let sourceURL = URL(fileURLWithPath: "/tmp/leaf-notes/base.md")

        let samples: [(name: String, markdown: String, expectedDestination: String)] = [
            ("trailing single backslash", ##"[go](#C\\) Edit"## + "\n", ##"#C\"##),
            ("unbalanced closing paren", ##"[go](#Step\)) Edit"## + "\n", "#Step)"),
            ("backslash before unbalanced closing paren", ##"[go](#C\\\)) Edit"## + "\n", ##"#C\)"##),
            ("double trailing backslashes", ##"[go](#C\\\\) Edit"## + "\n", ##"#C\\"##),
            ("unbalanced opening paren", ##"[go](#Step\() Edit"## + "\n", "#Step("),
            ("balanced parens preserved", "[go](#Step(1)) Edit\n", "#Step(1)"),
            ("mixed unbalanced parens", ##"[go](#Step\)1\() Edit"## + "\n", "#Step)1("),
            ("path escape plus trailing backslash", ##"[go](guide\#v2.md#C\\) Edit"## + "\n", ##"guide\#v2.md#C\"##),
            ("path escape plus unbalanced closing paren", ##"[go](guide\#v2.md#Step\)) Edit"## + "\n", ##"guide\#v2.md#Step)"##),
            ("path escape plus backslash and closing paren", ##"[go](guide\#v2.md#C\\\)) Edit"## + "\n", ##"guide\#v2.md#C\)"##),
            ("path escape plus escaped hash fragment", ##"[go](guide\#v2.md#C\#) Edit"## + "\n", ##"guide\#v2.md#C#"##),
            ("literal backslash hash in fragment", ##"[go](#C\\#) Edit"## + "\n", ##"#C\#"##),
            ("percent encoding preserved verbatim", "[go](guide%23v2.md#C%2523) Edit\n", "guide%23v2.md#C%2523"),
            ("literal named entity", "[go](#A&amp;copy;) Edit\n", "#A&copy;"),
            ("literal numeric entities", "[go](#A&amp;#169;&amp;#xA9;) Edit\n", "#A&#169;&#xA9;"),
            ("literal entity in path", "[go](guide&amp;copy;.md#intro) Edit\n", "guide&copy;.md#intro"),
            ("ordinary query", "[go](https://leaf.app/?a=1&b=2) Edit\n", "https://leaf.app/?a=1&b=2"),
            ("angled destination with gt and trailing backslash", ##"[go](<guide.md#Step 1\>\\>) Edit"## + "\n", ##"guide.md#Step 1>\"##)
        ]

        for sample in samples {
            let session = EditorSession(assetStore: InMemoryAssetStore())
            session.load(markdown: sample.markdown, documentURL: sourceURL)

            let para = try #require(session.blocks.first)
            let beforeLink = try #require(session.link(at: DocumentPosition(blockID: para.id, utf16Offset: 1)))
            #expect(beforeLink.text == "go", "Sample \(sample.name) initial text")
            #expect(beforeLink.destination == sample.expectedDestination, "Sample \(sample.name) initial destination")
            #expect(para.plainText == "go Edit", "Sample \(sample.name) initial prose")

            // Append `!` after `Edit` without touching the link.
            _ = session.replaceText(
                in: .collapsed(at: DocumentPosition(blockID: para.id, utf16Offset: (para.plainText as NSString).length)),
                with: "!"
            )
            let saved = session.serializeMarkdown()

            if sample.name == "balanced parens preserved" {
                #expect(saved == "[go](#Step(1)) Edit!\n")
            }
            if sample.name == "ordinary query" {
                #expect(saved == "[go](https://leaf.app/?a=1&b=2) Edit!\n")
            }

            let reloaded = EditorSession(assetStore: InMemoryAssetStore())
            reloaded.load(markdown: saved, documentURL: sourceURL)
            let reloadedPara = try #require(reloaded.blocks.first)
            let afterLink = try #require(
                reloaded.link(at: DocumentPosition(blockID: reloadedPara.id, utf16Offset: 1)),
                "Sample \(sample.name) link disappeared after save: \(saved)"
            )
            #expect(afterLink.text == "go", "Sample \(sample.name) reloaded text")
            #expect(afterLink.destination == sample.expectedDestination, "Sample \(sample.name) reloaded destination (saved: \(saved))")
            #expect(reloadedPara.plainText == "go Edit!", "Sample \(sample.name) reloaded prose (saved: \(saved))")

            #expect(session.undo(), "Sample \(sample.name) undo")
            #expect(session.serializeMarkdown() == sample.markdown, "Sample \(sample.name) undo restores original")
        }
    }
}
