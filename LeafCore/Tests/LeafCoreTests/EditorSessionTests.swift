import Foundation
import Testing
@testable import LeafCore

@Suite("EditorSession")
struct EditorSessionTests {
    @Test("loading Markdown exposes headings and paragraphs in a single Flow Segment with hidden markers and preserves untouched bytes")
    func loadAndPreserveUntouchedMarkdown() {
        let store = InMemoryAssetStore()
        let session = EditorSession(assetStore: store)
        let original = """
        # Heading One

        First   paragraph with 中文 and 🌿.


        ##   Second Heading  ###

        - untouched list item
        * second untouched item

        ```swift
        let kept = 1
        ```
        """ + "\n"

        session.load(markdown: original)

        #expect(session.mode == .rendered)
        #expect(session.hasDirtyBlocks == false)
        #expect(session.canvasProjection.items.count == 2)

        guard case .flowSegment(let segment) = session.canvasProjection.items[0] else {
            Issue.record("Expected FlowSegment at index 0")
            return
        }

        #expect(segment.blocks.count == 5)
        #expect(segment.blocks[0].kind == .heading(level: 1))
        #expect(segment.blocks[0].plainText == "Heading One")
        #expect(segment.blocks[0].isDirty == false)

        #expect(segment.blocks[1].kind == .paragraph)
        #expect(segment.blocks[1].plainText == "First   paragraph with 中文 and 🌿.")
        #expect(segment.blocks[1].isDirty == false)

        #expect(segment.blocks[2].kind == .heading(level: 2))
        #expect(segment.blocks[2].plainText == "Second Heading")
        #expect(segment.blocks[2].isDirty == false)

        #expect(segment.blocks[3].kind == .listItem(kind: .unordered, depth: 0))
        #expect(segment.blocks[3].plainText == "untouched list item")
        #expect(segment.blocks[3].isDirty == false)

        #expect(segment.blocks[4].kind == .listItem(kind: .unordered, depth: 0))
        #expect(segment.blocks[4].plainText == "second untouched item")
        #expect(segment.blocks[4].isDirty == false)

        guard case .heavyBlock(let codeBlock) = session.canvasProjection.items[1] else {
            Issue.record("Expected code block Heavy Block at index 1")
            return
        }
        #expect(codeBlock.kind == .codeBlock(language: "swift"))
        #expect(codeBlock.plainText == "let kept = 1")
        #expect(codeBlock.isDirty == false)

        #expect(session.serializeMarkdown() == original)
    }

    @Test("editing one paragraph re-serializes only that Dirty Block and preserves untouched blocks byte-for-byte")
    func editSingleParagraphPreservesUntouchedBlocks() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = "Setext Title\r\n============\r\n\r\nOld paragraph.\r\n\r\n\r\n##   Kept Heading  ###\r\n\r\n- item *one*\r\n"

        session.load(markdown: original)
        let paragraphID = session.blocks[1].id

        let endPos = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: paragraphID, utf16Offset: 0),
                focus: DocumentPosition(blockID: paragraphID, utf16Offset: 3)
            ),
            with: "Updated"
        )

        #expect(endPos == DocumentPosition(blockID: paragraphID, utf16Offset: 7))
        #expect(session.hasDirtyBlocks == true)
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[1].isDirty == true)
        #expect(session.blocks[1].plainText == "Updated paragraph.")
        #expect(session.blocks[2].isDirty == false)
        #expect(session.blocks[3].isDirty == false)

        let expected = "Setext Title\r\n============\r\n\r\nUpdated paragraph.\r\n\r\n\r\n##   Kept Heading  ###\r\n\r\n- item *one*\r\n"
        #expect(session.serializeMarkdown() == expected)
    }

    @Test("editing a heading re-serializes it with canonical ATX prefix while keeping sibling blocks untouched")
    func editHeadingReSerializesCanonicalATX() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = "Intro   with  spacing.\n\n### Old Title ###\n\nOutro *kept*.\n"

        session.load(markdown: original)
        let headingID = session.blocks[1].id
        let fullLen = (session.blocks[1].plainText as NSString).length

        _ = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: headingID, utf16Offset: 0),
                focus: DocumentPosition(blockID: headingID, utf16Offset: fullLen)
            ),
            with: "New Title"
        )

        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[1].isDirty == true)
        #expect(session.blocks[2].isDirty == false)
        #expect(session.serializeMarkdown() == "Intro   with  spacing.\n\n### New Title\n\nOutro *kept*.\n")

        session.markSaved()
        #expect(session.hasDirtyBlocks == false)
        #expect(session.blocks.allSatisfy { !$0.isDirty })
        #expect(session.serializeMarkdown() == "Intro   with  spacing.\n\n### New Title\n\nOutro *kept*.\n")
    }

    @Test("inserting a paragraph break splits paragraphs and creates a paragraph below headings without dirtying untouched blocks")
    func insertParagraphBreakAndMergeWithBackspace() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = "#   Heading  ###\n\nHello world\n\nFooter *untouched*.\n"
        session.load(markdown: original)

        // Pressing Enter at the end of an untouched heading inserts a new empty paragraph below without dirtying the heading
        let headingID = session.blocks[0].id
        let newParaPos = session.insertParagraphBreak(
            at: DocumentPosition(blockID: headingID, utf16Offset: 7)
        )
        #expect(session.blocks.count == 4)
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[1].kind == .paragraph)
        #expect(session.blocks[1].plainText == "")
        #expect(session.blocks[1].isDirty == true)
        #expect(newParaPos == DocumentPosition(blockID: session.blocks[1].id, utf16Offset: 0))

        // Type into the new paragraph
        _ = session.replaceText(in: .collapsed(at: newParaPos), with: "Lead-in")
        #expect(session.blocks[2].isDirty == false)
        #expect(session.blocks[3].isDirty == false)

        // Split "Hello world" at offset 5
        let helloID = session.blocks[2].id
        let splitPos = session.insertParagraphBreak(
            at: DocumentPosition(blockID: helloID, utf16Offset: 5)
        )
        #expect(session.blocks.count == 5)
        #expect(session.blocks[2].plainText == "Hello")
        #expect(session.blocks[3].plainText == " world")
        #expect(session.blocks[4].isDirty == false)
        #expect(splitPos == DocumentPosition(blockID: session.blocks[3].id, utf16Offset: 0))
        #expect(
            session.serializeMarkdown()
                == "#   Heading  ###\n\nLead-in\n\nHello\n\n world\n\nFooter *untouched*.\n"
        )

        // Backspace at offset 0 of " world" merges it back into "Hello"
        let mergedPos = session.deleteBackward(at: splitPos)
        #expect(session.blocks.count == 4)
        #expect(session.blocks[2].plainText == "Hello world")
        #expect(mergedPos == DocumentPosition(blockID: session.blocks[2].id, utf16Offset: 5))
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[3].isDirty == false)
        #expect(
            session.serializeMarkdown()
                == "#   Heading  ###\n\nLead-in\n\nHello world\n\nFooter *untouched*.\n"
        )
    }

    @Test("empty document starts with one editable clean paragraph and serializes edits cleanly")
    func emptyDocumentLifecycle() {
        let session = EditorSession(assetStore: InMemoryAssetStore())

        #expect(session.blocks.count == 1)
        #expect(session.blocks[0].kind == .paragraph)
        #expect(session.blocks[0].plainText == "")
        #expect(session.hasDirtyBlocks == false)
        #expect(session.serializeMarkdown() == "")

        let firstID = session.blocks[0].id
        let afterFirst = session.replaceText(
            in: .collapsed(at: DocumentPosition(blockID: firstID, utf16Offset: 0)),
            with: "First line"
        )
        let secondStart = session.insertParagraphBreak(at: afterFirst)
        _ = session.replaceText(in: .collapsed(at: secondStart), with: "Second line")

        #expect(session.hasDirtyBlocks == true)
        #expect(session.serializeMarkdown() == "First line\n\nSecond line")
    }

    @Test("all heading levels H1 through H6 parse with hidden markers and re-serialize at their exact level")
    func allSixHeadingLevels() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let markdown = """
        # One

        ## Two

        ### Three

        #### Four

        ##### Five

        ###### Six
        """ + "\n"
        session.load(markdown: markdown)

        #expect(session.blocks.count == 6)
        for level in 1...6 {
            #expect(session.blocks[level - 1].kind == .heading(level: level))
        }

        let h6 = session.blocks[5]
        _ = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: h6.id, utf16Offset: 0),
                focus: DocumentPosition(blockID: h6.id, utf16Offset: 3)
            ),
            with: "Six Edited"
        )

        #expect(session.blocks[0..<5].allSatisfy { !$0.isDirty })
        #expect(session.blocks[5].isDirty == true)
        #expect(session.serializeMarkdown().hasSuffix("###### Six Edited\n"))
    }

    @Test("FlowSegment maps UTF-16 offsets across blocks including surrogate-pair emoji")
    func flowSegmentUTF16Mapping() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "# 🌿 Leaf\n\nBody")

        guard case .flowSegment(let segment) = session.canvasProjection.items.first else {
            Issue.record("Expected FlowSegment")
            return
        }

        #expect(segment.plainText == "🌿 Leaf\nBody")
        // "🌿" is 2 UTF-16 code units, " Leaf" is 5 -> block 0 length is 7; "\n" is at index 7; block 1 starts at 8.
        let posInHeading = segment.documentPosition(forSegmentUTF16Offset: 3)
        #expect(posInHeading == DocumentPosition(blockID: segment.blocks[0].id, utf16Offset: 3))
        #expect(segment.segmentUTF16Offset(for: posInHeading!) == 3)

        let posInBody = segment.documentPosition(forSegmentUTF16Offset: 10)
        #expect(posInBody == DocumentPosition(blockID: segment.blocks[1].id, utf16Offset: 2))
        #expect(segment.segmentUTF16Offset(for: posInBody!) == 10)
    }

    @Test("InMemoryAssetStore adapter stores, deduplicates, resolves, and reads assets without disk I/O")
    func inMemoryAssetStoreContract() throws {
        let store = InMemoryAssetStore()
        let docURL = URL(fileURLWithPath: "/tmp/docs/readme.md")
        let session = EditorSession(assetStore: store, documentURL: docURL)

        let bytesA = Data([0x89, 0x50, 0x4E, 0x47])
        let bytesB = Data([0xFF, 0xD8, 0xFF, 0xE0])

        let path1 = try session.assetStore.storeAsset(data: bytesA, suggestedFilename: "shot.png", relativeTo: session.documentURL)
        let path2 = try session.assetStore.storeAsset(data: bytesB, suggestedFilename: "shot.png", relativeTo: session.documentURL)

        #expect(path1 == "assets/shot.png")
        #expect(path2 == "assets/shot-2.png")
        #expect(session.assetStore.resolveAssetURL(relativePath: path1, relativeTo: session.documentURL)?.path == "/tmp/docs/assets/shot.png")
        #expect(try session.assetStore.readAsset(relativePath: path1, relativeTo: session.documentURL) == bytesA)
        #expect(try session.assetStore.readAsset(relativePath: path2, relativeTo: session.documentURL) == bytesB)
    }

    @Test("deleting an emptied block preserves dirty state while keeping untouched sibling blocks verbatim")
    func deletingEmptiedBlockKeepsDirtyState() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "#   Keep Me  ###\n\nGone\n\nFooter *kept*\n")

        let middleID = session.blocks[1].id
        let emptied = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: middleID, utf16Offset: 0),
                focus: DocumentPosition(blockID: middleID, utf16Offset: 4)
            ),
            with: ""
        )
        _ = session.deleteBackward(at: emptied)

        #expect(session.blocks.count == 2)
        #expect(session.hasDirtyBlocks == true)
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[1].isDirty == false)
        #expect(session.serializeMarkdown() == "#   Keep Me  ###\n\nFooter *kept*\n")

        let savedURL = URL(fileURLWithPath: "/tmp/saved.md")
        session.markSaved(documentURL: savedURL)
        #expect(session.hasDirtyBlocks == false)
        #expect(session.documentURL == savedURL)
    }
}
