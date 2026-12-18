import Foundation
import Testing
@testable import LeafCore

@Suite("Image Heavy Block, Asset Folder, and Workspace Relative References")
struct ImageHeavyBlockTests {
    @Test("loading Markdown with standalone local and remote images projects them as Heavy Blocks and preserves untouched bytes")
    func loadImagesProjectsHeavyBlocksAndPreservesUntouchedBytes() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = """
        #   Architecture  ###

        Intro paragraph.

        ![System Diagram](assets/diagram.png "Main Overview")

        Middle paragraph.

        ![Remote Banner](https://example.com/banner.png)

        Outro *kept*.
        """ + "\n"

        session.load(markdown: original)

        #expect(session.blocks.count == 6)
        #expect(session.blocks[0].kind == .heading(level: 1))
        #expect(session.blocks[1].kind == .paragraph)
        #expect(session.blocks[2].kind == .image(ImageData(
            source: "assets/diagram.png",
            altText: "System Diagram",
            title: "Main Overview",
            scale: 1.0
        )))
        #expect(session.blocks[3].kind == .paragraph)
        #expect(session.blocks[4].kind == .image(ImageData(
            source: "https://example.com/banner.png",
            altText: "Remote Banner",
            title: nil,
            scale: 1.0
        )))
        #expect(session.blocks[5].kind == .paragraph)

        // Interleaved Flow Segments and Heavy Blocks: Flow(H1, P1), Image1, Flow(P2), Image2, Flow(P3)
        let projection = session.canvasProjection
        #expect(projection.items.count == 5)
        if case .flowSegment(let seg0) = projection.items[0] {
            #expect(seg0.blocks.count == 2)
        } else {
            Issue.record("Expected Flow Segment at index 0")
        }
        if case .heavyBlock(let img1) = projection.items[1] {
            #expect(img1.id == session.blocks[2].id)
        } else {
            Issue.record("Expected Image Heavy Block at index 1")
        }
        if case .flowSegment(let seg1) = projection.items[2] {
            #expect(seg1.blocks.count == 1)
        } else {
            Issue.record("Expected Flow Segment at index 2")
        }
        if case .heavyBlock(let img2) = projection.items[3] {
            #expect(img2.id == session.blocks[4].id)
        } else {
            Issue.record("Expected Image Heavy Block at index 3")
        }

        // Untouched document serializes byte-for-byte verbatim.
        #expect(session.hasDirtyBlocks == false)
        #expect(session.serializeMarkdown() == original)
    }

    @Test("editing image alt, source, and scale marks dirty only when Markdown changes and deletes merge adjacent Flow Segments")
    func editImagePropertiesAndDeleteMergesFlowSegments() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = """
        #   Kept Heading  ###

        ![Old Alt](assets/old.png)

        Outro *untouched*.
        """ + "\n"

        session.load(markdown: original)
        let imageID = session.blocks[1].id
        let topSegmentID = session.canvasProjection.items[0].id

        // Updating scale alone updates live ImageData without dirtying untouched Markdown bytes.
        #expect(session.updateImage(at: imageID, scale: 0.5) == true)
        #expect(session.blocks[1].kind == .image(ImageData(
            source: "assets/old.png",
            altText: "Old Alt",
            title: nil,
            scale: 0.5
        )))
        #expect(session.blocks[1].isDirty == false)
        #expect(session.serializeMarkdown() == original)

        // Updating alt (including bracket and trailing backslash) and source with spaces round-trips cleanly.
        #expect(session.updateImage(at: imageID, altText: "New [Alt] C:\\", source: "assets/my shot.png") == true)
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[1].isDirty == true)
        #expect(session.blocks[2].isDirty == false)
        let savedMarkdown = session.serializeMarkdown()
        #expect(savedMarkdown == """
        #   Kept Heading  ###

        ![New \\[Alt\\] C:\\\\](<assets/my shot.png>)

        Outro *untouched*.
        """ + "\n")

        // Reloading serialized Markdown recovers the exact alt text including trailing backslash.
        let reloadSession = EditorSession(assetStore: InMemoryAssetStore())
        reloadSession.load(markdown: savedMarkdown)
        #expect(reloadSession.blocks[1].kind == .image(ImageData(
            source: "assets/my shot.png",
            altText: "New [Alt] C:\\",
            title: nil,
            scale: 1.0
        )))

        // Backspace at offset 0 of the paragraph below selects the image first instead of deleting blindly.
        let outroID = session.blocks[2].id
        let focusedImagePos = session.deleteBackward(at: DocumentPosition(blockID: outroID, utf16Offset: 0))
        #expect(focusedImagePos == DocumentPosition(blockID: imageID, utf16Offset: 0))
        #expect(session.blocks.count == 3)

        // Backspace while focused on the image deletes it and merges adjacent Flow Segments.
        let afterDelete = session.deleteBackward(at: focusedImagePos)
        #expect(session.blocks.count == 2)
        #expect(session.canvasProjection.items.count == 1)
        #expect(session.canvasProjection.items[0].id == topSegmentID)
        #expect(afterDelete.blockID == session.blocks[0].id)
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[1].isDirty == false)
        #expect(session.serializeMarkdown() == "#   Kept Heading  ###\n\nOutro *untouched*.\n")
    }

    @Test("pasting screenshots stores into Asset Folder with deduplication and splits Flow Segment cleanly")
    func pasteScreenshotStoresInAssetFolderAndSplitsFlowSegment() throws {
        let store = InMemoryAssetStore()
        let docURL = URL(fileURLWithPath: "/Users/writer/Workspace/notes/draft.md")
        let workspaceURL = URL(fileURLWithPath: "/Users/writer/Workspace")
        let session = EditorSession(assetStore: store, documentURL: docURL, workspaceURL: workspaceURL)

        let original = "#   Header  ###\n\nFirst paragraph.\n\nLast *kept*.\n"
        session.load(markdown: original, documentURL: docURL)

        let firstParaID = session.blocks[1].id
        session.setSelection(.collapsed(at: DocumentPosition(blockID: firstParaID, utf16Offset: 5)))

        let shot1 = Data([0x89, 0x50, 0x4E, 0x47, 0x01])
        let shot2 = Data([0x89, 0x50, 0x4E, 0x47, 0x02])

        let img1ID = try session.insertPastedImage(data: shot1, suggestedFilename: "screenshot.png", altText: "First shot")
        let img2ID = try session.insertPastedImage(data: shot2, suggestedFilename: "screenshot.png", altText: "Second shot")

        #expect(store.storeCount == 2)
        #expect(try store.readAsset(relativePath: "assets/screenshot.png", relativeTo: docURL) == shot1)
        #expect(try store.readAsset(relativePath: "assets/screenshot-2.png", relativeTo: docURL) == shot2)

        #expect(session.blocks.count == 5)
        #expect(session.blocks[2].id == img1ID)
        #expect(session.blocks[2].kind == .image(ImageData(source: "assets/screenshot.png", altText: "First shot")))
        #expect(session.blocks[3].id == img2ID)
        #expect(session.blocks[3].kind == .image(ImageData(source: "assets/screenshot-2.png", altText: "Second shot")))
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[1].isDirty == false)
        #expect(session.blocks[4].isDirty == false)

        // Canvas splits into Flow(H1, P1), Image1, Image2, Flow(P3)
        #expect(session.canvasProjection.items.count == 4)
        #expect(session.serializeMarkdown() == """
        #   Header  ###

        First paragraph.

        ![First shot](assets/screenshot.png)

        ![Second shot](assets/screenshot-2.png)

        Last *kept*.
        """ + "\n")
    }

    @Test("dropping image inside Workspace references relative path without copying while external drop copies to Asset Folder")
    func dropImageWorkspaceRelativeVsExternalAssetFolderCopy() throws {
        let store = InMemoryAssetStore()
        let workspaceURL = URL(fileURLWithPath: "/Users/writer/Workspace")
        let docURL = URL(fileURLWithPath: "/Users/writer/Workspace/posts/2026/article.md")
        let session = EditorSession(assetStore: store, documentURL: docURL, workspaceURL: workspaceURL)

        session.load(markdown: "Intro\n", documentURL: docURL)

        // 1. Sibling folder inside Workspace -> relative `../../media/hero.png`, ZERO copies into AssetStore
        let siblingInWorkspace = URL(fileURLWithPath: "/Users/writer/Workspace/media/hero.png")
        let siblingBlockID = try session.insertDroppedImage(fileURL: siblingInWorkspace, altText: "Hero")
        #expect(store.storeCount == 0)
        #expect(session.blocks.first(where: { $0.id == siblingBlockID })?.kind == .image(ImageData(
            source: "../../media/hero.png",
            altText: "Hero"
        )))

        // 2. Existing file inside Document's own directory / assets -> direct relative path, ZERO copies
        let localInWorkspace = URL(fileURLWithPath: "/Users/writer/Workspace/posts/2026/assets/existing.png")
        let localBlockID = try session.insertDroppedImage(fileURL: localInWorkspace, altText: "Existing")
        #expect(store.storeCount == 0)
        #expect(session.blocks.first(where: { $0.id == localBlockID })?.kind == .image(ImageData(
            source: "assets/existing.png",
            altText: "Existing"
        )))

        // 3. Path with shared string prefix outside Workspace (`/Users/writer/Workspace-External/pic.png`) MUST be treated as external and copied!
        let prefixTrickExternal = URL(fileURLWithPath: "/Users/writer/Workspace-External/pic.png")
        let externalBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0A])
        store.registerExternalFile(at: prefixTrickExternal, data: externalBytes)

        let externalBlockID = try session.insertDroppedImage(fileURL: prefixTrickExternal, altText: "External")
        #expect(store.storeCount == 1)
        #expect(session.blocks.first(where: { $0.id == externalBlockID })?.kind == .image(ImageData(
            source: "assets/pic.png",
            altText: "External"
        )))
        #expect(try store.readAsset(relativePath: "assets/pic.png", relativeTo: docURL) == externalBytes)
    }

    @Test("typing standalone image Markdown and Enter converts to Image Heavy Block with IME gating and Enter exits below")
    func enterTriggeredImageRuleAndKeyboardExit() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "")

        let p0 = session.blocks[0].id
        // IME composing suppresses conversion
        session.setComposing(true)
        var caret = session.replaceText(in: .collapsed(at: DocumentPosition(blockID: p0, utf16Offset: 0)), with: "![图](assets/pic.png)")
        caret = session.insertParagraphBreak(at: caret)
        #expect(session.blocks[0].kind == .paragraph)

        // Non-composing Enter converts standalone image syntax into an Image Heavy Block
        session.load(markdown: "")
        let p1 = session.blocks[0].id
        session.setComposing(false)
        caret = session.replaceText(in: .collapsed(at: DocumentPosition(blockID: p1, utf16Offset: 0)), with: "![Chart](assets/chart.png \"Q1\")")
        caret = session.insertParagraphBreak(at: caret)

        #expect(session.blocks.count == 1)
        #expect(session.blocks[0].kind == .image(ImageData(source: "assets/chart.png", altText: "Chart", title: "Q1")))
        #expect(caret == DocumentPosition(blockID: p1, utf16Offset: 0))

        // Pressing Enter while focused on the image creates a paragraph below
        let belowPos = session.insertParagraphBreak(at: caret)
        #expect(session.blocks.count == 2)
        #expect(session.blocks[1].kind == .paragraph)
        #expect(belowPos == DocumentPosition(blockID: session.blocks[1].id, utf16Offset: 0))
        #expect(session.serializeMarkdown() == "![Chart](assets/chart.png \"Q1\")\n\n")
    }
}
