import Foundation
import Testing
@testable import LeafCore

@Suite("Source Mode, Raw Slice Refresh, and Reload Snapshots")
struct SourceModeAndReloadTests {
    @Test("switching from Rendered Mode to Source Mode exposes exact Dirty-Block serialization and switching back refreshes raw slices and clears dirty flags")
    func renderedToSourceAndBackRefreshesRawSlicesAndClearsDirtyFlags() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = "#   Keep Heading  ###\n\nFirst paragraph.\n\n* untouched *item*\n"
        session.load(markdown: original)

        // Edit only the middle paragraph in Rendered Mode
        let middleID = session.blocks[1].id
        _ = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: middleID, utf16Offset: 0),
                focus: DocumentPosition(blockID: middleID, utf16Offset: 5)
            ),
            with: "Edited"
        )
        #expect(session.hasDirtyBlocks == true)
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[1].isDirty == true)
        #expect(session.blocks[2].isDirty == false)

        let expectedSerialized = "#   Keep Heading  ###\n\nEdited paragraph.\n\n* untouched *item*\n"
        #expect(session.serializeMarkdown() == expectedSerialized)

        // Switch to Source Mode -> exact Dirty-Block serialization
        session.setMode(.source)
        #expect(session.mode == .source)
        #expect(session.sourceText == expectedSerialized)
        #expect(session.serializeMarkdown() == expectedSerialized)
        #expect(session.hasDirtyBlocks == true)

        // Edit raw Markdown in Source Mode with non-canonical formatting (Setext heading + `+` list marker)
        let editedSource = "Custom Title\n============\n\nBody with **bold**.\n\n+ plus item\n"
        let didChange = session.updateSourceText(editedSource)
        #expect(didChange == true)
        #expect(session.sourceText == editedSource)
        #expect(session.serializeMarkdown() == editedSource)
        #expect(session.hasDirtyBlocks == true)

        // Switching back to Rendered Mode re-parses the document, refreshes raw slices, and clears dirty flags
        session.setMode(.rendered)
        #expect(session.mode == .rendered)
        #expect(session.hasDirtyBlocks == false)
        #expect(session.blocks.count == 3)
        #expect(session.blocks.allSatisfy { !$0.isDirty })
        #expect(session.blocks[0].kind == .heading(level: 1))
        #expect(session.blocks[0].plainText == "Custom Title")
        #expect(session.blocks[1].runs == [
            InlineRun(text: "Body with "),
            InlineRun(text: "bold", style: .bold),
            InlineRun(text: ".")
        ])
        #expect(session.blocks[2].kind == .listItem(kind: .unordered, depth: 0))
        #expect(session.blocks[2].plainText == "plus item")
        #expect(session.serializeMarkdown() == editedSource)

        // Subsequent single-block edit in Rendered Mode proves untouched blocks kept their refreshed Source Mode slices verbatim
        let bodyID = session.blocks[1].id
        _ = session.replaceText(
            in: .collapsed(at: DocumentPosition(blockID: bodyID, utf16Offset: 15)),
            with: "!"
        )
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[1].isDirty == true)
        #expect(session.blocks[2].isDirty == false)
        #expect(
            session.serializeMarkdown()
                == "Custom Title\n============\n\nBody with **bold**.!\n\n+ plus item\n"
        )
    }

    @Test("toggleMode switches back and forth and idempotent setMode preserves dirty flags without re-parsing")
    func toggleModeAndIdempotentSetMode() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "# Title\n\nBody\n")

        let bodyID = session.blocks[1].id
        _ = session.replaceText(
            in: .collapsed(at: DocumentPosition(blockID: bodyID, utf16Offset: 4)),
            with: " updated"
        )
        #expect(session.hasDirtyBlocks == true)

        // Calling setMode(.rendered) when already in Rendered Mode must NOT clear dirty flags
        session.setMode(.rendered)
        #expect(session.hasDirtyBlocks == true)
        #expect(session.blocks[1].isDirty == true)

        // Toggle to Source Mode
        session.toggleMode()
        #expect(session.mode == .source)
        #expect(session.sourceText == "# Title\n\nBody updated\n")

        // Updating with identical text returns false
        #expect(session.updateSourceText("# Title\n\nBody updated\n") == false)

        // Calling setMode(.source) again preserves edited source buffer
        _ = session.updateSourceText("# Title\n\nSource edit\n")
        session.setMode(.source)
        #expect(session.sourceText == "# Title\n\nSource edit\n")

        // Toggle back to Rendered Mode clears dirty flags and updates blocks
        session.toggleMode()
        #expect(session.mode == .rendered)
        #expect(session.hasDirtyBlocks == false)
        #expect(session.blocks[1].plainText == "Source edit")
    }

    @Test("saving in Source Mode clears dirty state while remaining in Source Mode, and external load preserves current mode")
    func saveInSourceModeAndExternalReloadPreservesMode() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "Initial\n")
        session.setMode(.source)
        #expect(session.updateSourceText("# Saved From Source\n\nParagraph\n") == true)
        #expect(session.hasDirtyBlocks == true)

        let savedURL = URL(fileURLWithPath: "/tmp/source-save.md")
        session.markSaved(documentURL: savedURL)
        #expect(session.mode == .source)
        #expect(session.documentURL == savedURL)
        #expect(session.hasDirtyBlocks == false)
        #expect(session.sourceText == "# Saved From Source\n\nParagraph\n")
        #expect(session.blocks.count == 2)
        #expect(session.blocks[0].kind == .heading(level: 1))

        // External reload while in Source Mode refreshes both sourceText and blocks while staying in Source Mode
        session.load(markdown: "## External Disk Version\n\nReloaded body.\n", documentURL: savedURL)
        #expect(session.mode == .source)
        #expect(session.hasDirtyBlocks == false)
        #expect(session.sourceText == "## External Disk Version\n\nReloaded body.\n")
        #expect(session.blocks[0].kind == .heading(level: 2))
        #expect(session.blocks[1].plainText == "Reloaded body.")

        // updateSourceText is a no-op when in Rendered Mode
        session.setMode(.rendered)
        #expect(session.updateSourceText("Ignored") == false)
        #expect(session.blocks[0].plainText == "External Disk Version")
    }

    @Test("SelectionSnapshot restores block and table cell selection with clamping after reloading Markdown")
    func selectionSnapshotRestoresAndClampsAcrossReload() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "# Title\n\nSecond paragraph here.\n\n| A | B |\n| --- | --- |\n| 1 | hello |\n")

        let secondID = session.blocks[1].id
        session.setSelection(
            DocumentSelection(
                anchor: DocumentPosition(blockID: secondID, utf16Offset: 7),
                focus: DocumentPosition(blockID: secondID, utf16Offset: 16)
            )
        )
        let textSnapshot = session.captureSelectionSnapshot()

        // Reload where second paragraph became shorter -> offsets clamp safely
        session.load(markdown: "# Title\n\nShort\n\n| A | B |\n| --- | --- |\n| 1 | hello |\n")
        session.restoreSelection(from: textSnapshot)
        let newSecondID = session.blocks[1].id
        #expect(
            session.selection == DocumentSelection(
                anchor: DocumentPosition(blockID: newSecondID, utf16Offset: 5),
                focus: DocumentPosition(blockID: newSecondID, utf16Offset: 5)
            )
        )

        // Capture and restore table cell selection
        let tableID = session.blocks[2].id
        session.setTableCellSelection(
            TableCellSelection(
                blockID: tableID,
                coordinate: TableCellCoordinate(row: 1, column: 1),
                utf16Range: 2..<5
            )
        )
        let tableSnapshot = session.captureSelectionSnapshot()

        session.load(markdown: "# Title\n\nShort\n\n| A | B |\n| --- | --- |\n| 1 | hi |\n")
        session.restoreSelection(from: tableSnapshot)
        let newTableID = session.blocks[2].id
        #expect(
            session.activeTableCellSelection == TableCellSelection(
                blockID: newTableID,
                coordinate: TableCellCoordinate(row: 1, column: 1),
                utf16Range: 2..<2
            )
        )
    }

    @Test("sourceHighlightSpans highlights Markdown syntax accurately and avoids false heading highlights inside fenced code blocks")
    func sourceHighlightSpansCoversMarkdownConstructsAndFences() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let markdown = """
        # Heading 🌿

        > Quoted line

        - [x] Task with **bold**, *italic*, ~~strike~~, `code`, and [Leaf](https://leaf.app)

        ---

        ```python
        # not a markdown heading
        x = 1
        ```
        """
        session.load(markdown: markdown)
        session.setMode(.source)

        let spans = session.sourceHighlightSpans()
        let ns = markdown as NSString
        let totalUTF16 = ns.length

        // Spans must be strictly in-bounds and non-overlapping
        var previousEnd = 0
        for span in spans {
            #expect(span.utf16Range.lowerBound >= previousEnd)
            #expect(span.utf16Range.upperBound <= totalUTF16)
            #expect(span.utf16Range.lowerBound < span.utf16Range.upperBound)
            previousEnd = span.utf16Range.upperBound
        }

        func hasSpan(_ text: String, kind: SyntaxTokenKind) -> Bool {
            spans.contains { span in
                span.kind == kind &&
                ns.substring(with: NSRange(location: span.utf16Range.lowerBound, length: span.utf16Range.count)) == text
            }
        }

        #expect(hasSpan("# Heading 🌿", kind: .keyword))
        #expect(hasSpan("> Quoted line", kind: .comment))
        #expect(hasSpan("- [x] ", kind: .property))
        #expect(hasSpan("**bold**", kind: .attribute))
        #expect(hasSpan("*italic*", kind: .attribute))
        #expect(hasSpan("~~strike~~", kind: .comment))
        #expect(hasSpan("`code`", kind: .string))
        #expect(hasSpan("[Leaf]", kind: .type))
        #expect(hasSpan("(https://leaf.app)", kind: .number))
        #expect(hasSpan("---", kind: .comment))
        #expect(hasSpan("```python", kind: .comment))
        // `# not a markdown heading` inside fenced code block must NOT be highlighted as a Markdown heading keyword
        #expect(hasSpan("# not a markdown heading", kind: .keyword) == false)
    }
}
