import Foundation
import Testing
@testable import LeafCore

@Suite("Dirty Block Round-Trip Validation, Reference Links, Mixed Line Endings, and Minimal Escaping")
struct DirtyBlockPreservationTests {
    @Test("round-trip validation downgrades to stage-1 adjacent separator rewrite when editing a block breaks a tight boundary, keeping untouched blocks verbatim")
    func roundTripStage1RewritesOnlyAdjacentSeparators() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        // Table followed tightly by a thematic break and paragraph; deleting the break after editing the table
        // leaves a dirty table followed by "\n" + paragraph, which GFM would swallow into the table if unvalidated.
        let original = """
        | A | B |
        | --- | --- |
        | 1 | 2 |
        ***
        Footer   untouched

        * untouched *footer*
        """ + "\n"
        session.load(markdown: original)

        #expect(session.blocks.count == 4)
        let tableID = session.blocks[0].id
        _ = session.replaceTextInTableCell(
            blockID: tableID,
            coordinate: TableCellCoordinate(row: 1, column: 0),
            utf16Range: 0..<1,
            with: "9"
        )

        let footerID = session.blocks[2].id
        _ = session.deleteBackward(at: DocumentPosition(blockID: footerID, utf16Offset: 0))

        #expect(session.blocks.count == 3)
        let serialized = session.serializeMarkdown()

        // Untouched blocks must stay byte-for-byte intact (Stage 1, NOT full canonical).
        #expect(serialized.contains("Footer   untouched"))
        #expect(serialized.contains("* untouched *footer*"))

        // Reloading the serialized Markdown must preserve all 3 blocks with matching kinds and text.
        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: serialized)
        #expect(reloaded.blocks.count == 3)
        if case .table(let table) = reloaded.blocks[0].kind {
            #expect(table.rows.count == 1)
            #expect(table.rows[0][0].plainText == "9")
        } else {
            Issue.record("Expected table at index 0")
        }
        #expect(reloaded.blocks[1].kind == .paragraph)
        #expect(reloaded.blocks[1].plainText == "Footer   untouched")
        #expect(reloaded.blocks[2].kind == .listItem(kind: .unordered, depth: 0))
        #expect(reloaded.blocks[2].plainText == "untouched footer")
    }

    @Test("round-trip validation downgrades to stage-2 canonical output when deleting a block leaves two clean blocks separated by a broken boundary")
    func roundTripStage2FallsBackToCanonicalWhenCleanBoundaryBreaks() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = "First paragraph\n***\nSecond paragraph\n"
        session.load(markdown: original)
        #expect(session.blocks.count == 3)
        #expect(session.blocks[1].kind == .thematicBreak)

        // Backspace at offset 0 of Second paragraph deletes the preceding thematic break,
        // leaving First paragraph (clean) and Second paragraph (clean) with Second's "\n" separator.
        let secondID = session.blocks[2].id
        _ = session.deleteBackward(at: DocumentPosition(blockID: secondID, utf16Offset: 0))
        #expect(session.blocks.count == 2)
        #expect(session.blocks[0].plainText == "First paragraph")
        #expect(session.blocks[1].plainText == "Second paragraph")

        let serialized = session.serializeMarkdown()
        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: serialized)
        #expect(reloaded.blocks.count == 2)
        #expect(reloaded.blocks[0].kind == .paragraph)
        #expect(reloaded.blocks[0].plainText == "First paragraph")
        #expect(reloaded.blocks[1].kind == .paragraph)
        #expect(reloaded.blocks[1].plainText == "Second paragraph")

        // markSaved should keep subsequent serializations consistent and clean.
        session.markSaved()
        #expect(session.hasDirtyBlocks == false)
        #expect(session.serializeMarkdown() == serialized)
    }

    @Test("when canonical output also cannot round-trip (e.g. an empty middle paragraph), serializer keeps stage-1 preservation instead of destroying untouched blocks")
    func roundTripKeepsPreservationWhenCanonicalAlsoCannotRoundTrip() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = "#   Keep Heading  ###\n\nFooter *untouched*.\n"
        session.load(markdown: original)

        let headingID = session.blocks[0].id
        let headingLen = (session.blocks[0].plainText as NSString).length
        _ = session.insertParagraphBreak(at: DocumentPosition(blockID: headingID, utf16Offset: headingLen))

        #expect(session.blocks.count == 3)
        #expect(session.blocks[1].kind == .paragraph)
        #expect(session.blocks[1].plainText == "")

        let serialized = session.serializeMarkdown()
        #expect(serialized.contains("#   Keep Heading  ###"))
        #expect(serialized.contains("Footer *untouched*."))
    }

    // MARK: - Reference Link Definition Preservation

    @Test("deleting or editing blocks adjacent to reference link definitions preserves definitions (including multiline titles) so untouched reference links stay valid")
    func preservesReferenceLinkDefinitionsWhenAdjacentBlocksAreDeletedOrEdited() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = """
        Read [Leaf Docs][leaf] and [Spec][spec].

        [leaf]: https://leaf.app "Leaf Website"
        [spec]: https://commonmark.org
          "CommonMark Spec"

        Temporary middle paragraph.

        ```markdown
        [fake]: https://not-a-real-def.example
        ```
        """ + "\n"

        session.load(markdown: original)
        #expect(session.blocks.count == 3)

        // Delete the middle paragraph whose preceding separator holds the reference link definitions.
        let middleID = session.blocks[1].id
        let middleLen = (session.blocks[1].plainText as NSString).length
        _ = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: middleID, utf16Offset: 0),
                focus: DocumentPosition(blockID: middleID, utf16Offset: middleLen)
            ),
            with: ""
        )
        _ = session.deleteBackward(at: DocumentPosition(blockID: middleID, utf16Offset: 0))

        #expect(session.blocks.count == 2)
        let serialized = session.serializeMarkdown()

        // Both real definitions must be preserved in original order; the fake one inside code block must not be duplicated.
        let leafRange = serialized.range(of: "[leaf]: https://leaf.app \"Leaf Website\"")
        let specRange = serialized.range(of: "[spec]: https://commonmark.org\n  \"CommonMark Spec\"")
        #expect(leafRange != nil)
        #expect(specRange != nil)
        if let leafRange, let specRange {
            #expect(leafRange.lowerBound < specRange.lowerBound)
        }
        #expect(serialized.components(separatedBy: "[fake]: https://not-a-real-def.example").count == 2)

        // Reloading must resolve both links in the untouched first paragraph.
        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: serialized)
        #expect(reloaded.blocks.count == 2)
        let leafRun = reloaded.blocks[0].runs.first { $0.text == "Leaf Docs" }
        let specRun = reloaded.blocks[0].runs.first { $0.text == "Spec" }
        #expect(leafRun?.linkDestination == "https://leaf.app")
        #expect(specRun?.linkDestination == "https://commonmark.org")
    }

    @Test("document containing only reference link definitions stays editable, preserves untouched bytes, and keeps definitions after adding body text")
    func referenceLinkDefinitionsOnlyDocumentPreservesDefinitionsBeforeAndAfterEdit() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = "[a]: https://a.example\n[b]: https://b.example \"B\"\n"
        session.load(markdown: original)

        #expect(session.blocks.count == 1)
        #expect(session.blocks[0].kind == .paragraph)
        #expect(session.blocks[0].plainText == "")
        #expect(session.hasDirtyBlocks == false)
        // Untouched save preserves exact original text.
        #expect(session.serializeMarkdown() == original)

        // Adding body text preserves both definitions on save.
        let firstID = session.blocks[0].id
        _ = session.replaceText(
            in: .collapsed(at: DocumentPosition(blockID: firstID, utf16Offset: 0)),
            with: "New intro paragraph."
        )
        let serialized = session.serializeMarkdown()
        #expect(serialized.hasPrefix("New intro paragraph.\n\n"))
        #expect(serialized.contains("[a]: https://a.example"))
        #expect(serialized.contains("[b]: https://b.example \"B\""))
        #expect(serialized.hasSuffix("\n"))
    }

    @Test("deleting or editing reference link definitions in Source Mode is respected after returning to Rendered Mode or saving")
    func sourceModeDeletionOfReferenceLinkDefinitionIsRespected() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = """
        See [Leaf][leaf] and [Old][old].

        [leaf]: https://leaf.app
        [old]: https://old.example
        """ + "\n"
        session.load(markdown: original)

        session.setMode(.source)
        let updatedSource = """
        See [Leaf][leaf] and Old.

        [leaf]: https://leaf.app
        """ + "\n"
        _ = session.updateSourceText(updatedSource)
        session.setMode(.rendered)

        // Edit the paragraph in Rendered Mode and verify [old] is NOT resurrected.
        let firstID = session.blocks[0].id
        _ = session.replaceText(
            in: .collapsed(at: DocumentPosition(blockID: firstID, utf16Offset: 0)),
            with: "Updated: "
        )
        let serialized = session.serializeMarkdown()
        #expect(serialized.contains("[leaf]: https://leaf.app"))
        #expect(!serialized.contains("[old]: https://old.example"))

        // Also verify deleting a definition in Source Mode and calling markSaved() directly from Source Mode.
        session.setMode(.source)
        _ = session.updateSourceText("Updated: See Leaf and Old.\n")
        session.markSaved()
        #expect(session.mode == .source)
        session.setMode(.rendered)
        let afterSaveID = session.blocks[0].id
        _ = session.replaceText(
            in: .collapsed(at: DocumentPosition(blockID: afterSaveID, utf16Offset: 0)),
            with: "Final: "
        )
        let afterSaveSerialized = session.serializeMarkdown()
        #expect(!afterSaveSerialized.contains("[leaf]: https://leaf.app"))
        #expect(!afterSaveSerialized.contains("[old]: https://old.example"))
    }

    // MARK: - Mixed LF / CRLF Line-Ending Preservation

    @Test("editing a line inside a mixed LF/CRLF code block preserves untouched lines' original line endings")
    func preservesMixedLineEndingsInsideEditedCodeBlock() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        // Mixed endings: opening fence and line 1 use CRLF, line 2 and closing fence use LF.
        let original = "```swift\r\nlet a = 1\r\nlet b = 2\nlet c = 3\n```\n"
        session.load(markdown: original)

        #expect(session.blocks.count == 1)
        let codeID = session.blocks[0].id
        // Change "let b = 2" -> "let b = 20" (offset of "2" is 18 in "let a = 1\nlet b = 2\nlet c = 3").
        let plain = session.blocks[0].plainText
        let rangeOfTwo = (plain as NSString).range(of: "2")
        #expect(rangeOfTwo.location != NSNotFound)
        _ = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: codeID, utf16Offset: rangeOfTwo.location),
                focus: DocumentPosition(blockID: codeID, utf16Offset: rangeOfTwo.location + rangeOfTwo.length)
            ),
            with: "20"
        )

        let serialized = session.serializeMarkdown()
        // Untouched lines keep their exact original line endings:
        #expect(serialized.contains("```swift\r\n"))
        #expect(serialized.contains("let a = 1\r\n"))
        #expect(serialized.contains("let c = 3\n"))
        #expect(serialized.hasSuffix("```\n"))
        // Edited line exists with updated content.
        #expect(serialized.contains("let b = 20"))
    }

    @Test("mixed LF/CRLF document preserves untouched lines' line endings even when stage-2 canonical fallback runs")
    func preservesMixedLineEndingsAcrossStage2Fallback() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        // Tight boundary with mixed endings: CRLF after First, LF after ***, LF after Second, CRLF after Third.
        let original = "First paragraph\r\n***\nSecond paragraph\n\nThird paragraph\r\n"
        session.load(markdown: original)
        #expect(session.blocks.count == 4)

        // Delete the thematic break so stage-2 canonical fallback must run.
        let secondID = session.blocks[2].id
        _ = session.deleteBackward(at: DocumentPosition(blockID: secondID, utf16Offset: 0))

        let serialized = session.serializeMarkdown()
        #expect(serialized.contains("First paragraph\r\n"))
        #expect(serialized.contains("Second paragraph\n"))
        #expect(serialized.hasSuffix("Third paragraph\r\n"))
    }

    // MARK: - Minimal Dirty-Block Escaping with Round-Trip Safety Net

    @Test("editing a dirty paragraph avoids over-escaping ordinary punctuation while escaping syntax-ambiguous literal markers to preserve round-trip semantics")
    func minimalEscapingPreservesLiteralMarkersWithoutOverEscapingOrdinaryPunctuation() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        // Paragraph containing literal escaped Markdown markers plus ordinary punctuation.
        let original = "\\# Not a heading; use \\*literal\\* with C#, foo_bar_baz, and (2 * 3 = 6).\n"
        session.load(markdown: original)

        #expect(session.blocks.count == 1)
        #expect(session.blocks[0].kind == .paragraph)
        #expect(session.blocks[0].plainText == "# Not a heading; use *literal* with C#, foo_bar_baz, and (2 * 3 = 6).")

        // Edit the end of the paragraph to make it dirty.
        let blockID = session.blocks[0].id
        let len = (session.blocks[0].plainText as NSString).length
        _ = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: blockID, utf16Offset: len - 1),
                focus: DocumentPosition(blockID: blockID, utf16Offset: len)
            ),
            with: "!"
        )

        let serialized = session.serializeMarkdown()

        // Ordinary non-ambiguous punctuation must NOT be over-escaped.
        #expect(serialized.contains("C#"))
        #expect(!serialized.contains("C\\#"))
        #expect(serialized.contains("foo_bar_baz"))
        #expect(!serialized.contains("foo\\_bar\\_baz"))
        #expect(serialized.contains("(2 * 3 = 6)!"))

        // Reloading must preserve paragraph kind and literal unstyled text (not heading, not italic).
        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: serialized)
        #expect(reloaded.blocks.count == 1)
        #expect(reloaded.blocks[0].kind == .paragraph)
        #expect(reloaded.blocks[0].runs == [
            InlineRun(text: "# Not a heading; use *literal* with C#, foo_bar_baz, and (2 * 3 = 6)!")
        ])
    }

    @Test("editing a dirty paragraph with only ordinary punctuation produces zero unnecessary backslash escapes")
    func ordinaryPunctuationProducesZeroBackslashEscapes() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "Intro.\n")
        let blockID = session.blocks[0].id
        _ = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: blockID, utf16Offset: 0),
                focus: DocumentPosition(blockID: blockID, utf16Offset: 6)
            ),
            with: "Hello, world! (a + b) = 2 * 3 - 1; C# and foo_bar_baz & 100%."
        )

        let serialized = session.serializeMarkdown()
        #expect(serialized == "Hello, world! (a + b) = 2 * 3 - 1; C# and foo_bar_baz & 100%.\n")
    }

    @Test("blockquote and list items starting with literal block markers and adjacent shared bold runs round-trip cleanly")
    func blockquoteAndListItemLiteralBlockMarkersAndAdjacentBoldRunsRoundTrip() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "> quote\n\n- bullet\n")

        // Prepend literal "1. " inside blockquote and mix bold+code with adjacent bold text.
        let quoteID = session.blocks[0].id
        _ = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: quoteID, utf16Offset: 0),
                focus: DocumentPosition(blockID: quoteID, utf16Offset: 5)
            ),
            with: "1. **`inline`**"
        )
        let quoteEnd = (session.blocks[0].plainText as NSString).length
        _ = session.replaceText(
            in: .collapsed(at: DocumentPosition(blockID: quoteID, utf16Offset: quoteEnd)),
            with: "**中文**"
        )

        // Prepend literal "# " inside a list item.
        let listID = session.blocks[1].id
        _ = session.replaceText(
            in: .collapsed(at: DocumentPosition(blockID: listID, utf16Offset: 0)),
            with: "# "
        )

        let serialized = session.serializeMarkdown()
        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: serialized)

        #expect(reloaded.blocks.count == 2)
        #expect(reloaded.blocks[0].kind == .blockquote(depth: 1))
        #expect(reloaded.blocks[0].runs == session.blocks[0].runs)
        #expect(reloaded.blocks[1].kind == .listItem(kind: .unordered, depth: 0))
        #expect(reloaded.blocks[1].runs == session.blocks[1].runs)
    }
}
