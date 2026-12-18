import AppKit
import XCTest
@testable import Leaf
import LeafCore

@MainActor
final class LeafIntegrationTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LeafIntegrationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        try super.tearDownWithError()
    }

    func testOpeningLocalDocumentRendersHeadingsAndParagraphsInTextKit2WithoutToolbar() throws {
        let original = "#   Welcome to Leaf  ###\n\nPlain body paragraph.\n\n## Subheading\n"
        let fileURL = tempDirectory.appendingPathComponent("sample.md")
        try original.write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()

        guard let windowController = document.windowControllers.first as? LeafWindowController,
              let window = windowController.window else {
            return XCTFail("Expected LeafWindowController with window")
        }

        // Clean canvas window: no persistent formatting toolbar, native macOS tabbing enabled.
        XCTAssertNil(window.toolbar)
        XCTAssertEqual(window.tabbingMode, .preferred)
        XCTAssertTrue(NSWindow.allowsAutomaticWindowTabbing)

        let host = windowController.canvasHost
        XCTAssertEqual(host.flowTextViews.count, 1)

        let flowView = host.flowTextViews[0]
        // Must stay on TextKit 2 (never fall back to TextKit 1).
        XCTAssertNotNil(flowView.textLayoutManager)
        XCTAssertNotNil(flowView.textContentStorage)

        // Rendered Mode hides Markdown `#` markers.
        XCTAssertEqual(flowView.string, "Welcome to Leaf\nPlain body paragraph.\nSubheading")

        // Verify heading typography is larger than paragraph typography.
        let attributed = flowView.attributedString()
        let h1Font = attributed.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let paragraphOffset = ("Welcome to Leaf\n" as NSString).length
        let bodyFont = attributed.attribute(.font, at: paragraphOffset, effectiveRange: nil) as? NSFont
        let h2Offset = ("Welcome to Leaf\nPlain body paragraph.\n" as NSString).length
        let h2Font = attributed.attribute(.font, at: h2Offset, effectiveRange: nil) as? NSFont

        XCTAssertNotNil(h1Font)
        XCTAssertNotNil(bodyFont)
        XCTAssertNotNil(h2Font)
        XCTAssertGreaterThan(h1Font?.pointSize ?? 0, h2Font?.pointSize ?? 0)
        XCTAssertGreaterThan(h2Font?.pointSize ?? 0, bodyFont?.pointSize ?? 0)

        // Untouched document serializes verbatim.
        let data = try document.data(ofType: "net.daringfireball.markdown")
        XCTAssertEqual(String(data: data, encoding: .utf8), original)
    }

    func testEditingAndCreatingParagraphInFlowCanvasSavesOnlyDirtyBlocksToDisk() throws {
        let original = "#   Welcome  ###\n\nInitial body.\n\n- item *kept*\n"
        let fileURL = tempDirectory.appendingPathComponent("edit-roundtrip.md")
        try original.write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()

        guard let windowController = document.windowControllers.first as? LeafWindowController else {
            return XCTFail("Expected LeafWindowController")
        }

        let flowView = windowController.canvasHost.flowTextViews[0]
        // Position caret at end of "Initial body." inside the rendered Flow Segment ("Welcome\nInitial body.\n- item *kept*")
        let bodyEndOffset = ("Welcome\nInitial body." as NSString).length
        flowView.setSelectedRange(NSRange(location: bodyEndOffset, length: 0))

        // Type into the paragraph and press Return to create a new paragraph.
        flowView.insertText(" Edited!", replacementRange: NSRange(location: NSNotFound, length: 0))
        flowView.deleteBackward(nil) // removes "!"
        flowView.insertNewline(nil)
        flowView.insertText("Second paragraph.", replacementRange: NSRange(location: NSNotFound, length: 0))

        XCTAssertTrue(document.isDocumentEdited)
        XCTAssertTrue(document.session.hasDirtyBlocks)
        XCTAssertEqual(
            flowView.string,
            "Welcome\nInitial body. Edited\nSecond paragraph.\nitem kept"
        )

        // Save back to disk and verify Dirty-Block byte-for-byte preservation.
        try document.write(
            to: fileURL,
            ofType: "net.daringfireball.markdown",
            for: .saveOperation,
            originalContentsURL: fileURL
        )

        let savedOnDisk = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertEqual(
            savedOnDisk,
            "#   Welcome  ###\n\nInitial body. Edited\n\nSecond paragraph.\n\n- item *kept*\n"
        )
        XCTAssertFalse(document.session.hasDirtyBlocks)
    }

    func testMultipleDocumentsMaintainIndependentWindowsAndSessions() throws {
        let urlA = tempDirectory.appendingPathComponent("docA.md")
        let urlB = tempDirectory.appendingPathComponent("docB.md")
        try "# Doc A\n\nAlpha\n".write(to: urlA, atomically: true, encoding: .utf8)
        try "# Doc B\n\nBeta\n".write(to: urlB, atomically: true, encoding: .utf8)

        let docA = try LeafDocument(contentsOf: urlA, ofType: "net.daringfireball.markdown")
        let docB = try LeafDocument(contentsOf: urlB, ofType: "net.daringfireball.markdown")
        docA.makeWindowControllers()
        docB.makeWindowControllers()

        guard let wcA = docA.windowControllers.first as? LeafWindowController,
              let wcB = docB.windowControllers.first as? LeafWindowController else {
            return XCTFail("Expected two independent LeafWindowControllers")
        }

        XCTAssertNotEqual(wcA.window, wcB.window)
        XCTAssertEqual(wcA.canvasHost.flowTextViews[0].string, "Doc A\nAlpha")
        XCTAssertEqual(wcB.canvasHost.flowTextViews[0].string, "Doc B\nBeta")

        // Editing docA leaves docB untouched.
        let endA = ("Doc A\nAlpha" as NSString).length
        wcA.canvasHost.flowTextViews[0].setSelectedRange(NSRange(location: endA, length: 0))
        wcA.canvasHost.flowTextViews[0].insertText(" One", replacementRange: NSRange(location: NSNotFound, length: 0))

        XCTAssertTrue(docA.session.hasDirtyBlocks)
        XCTAssertFalse(docB.session.hasDirtyBlocks)
        XCTAssertEqual(docB.session.serializeMarkdown(), "# Doc B\n\nBeta\n")
    }

    func testMidParagraphIMECompositionDoesNotEatFollowingCharacters() throws {
        let original = "Hello world\n"
        let fileURL = tempDirectory.appendingPathComponent("ime.md")
        try original.write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()

        guard let wc = document.windowControllers.first as? LeafWindowController else {
            return XCTFail("Expected LeafWindowController")
        }

        let flowView = wc.canvasHost.flowTextViews[0]
        XCTAssertTrue(wc.window?.initialFirstResponder === flowView)

        // Place caret between "He" and "llo world" (offset 2), compose 4-char pinyin "niha", then commit "你好"
        flowView.setSelectedRange(NSRange(location: 2, length: 0))
        flowView.setMarkedText(
            "niha",
            selectedRange: NSRange(location: 4, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        flowView.insertText("你好", replacementRange: flowView.markedRange())

        XCTAssertEqual(flowView.string, "He你好llo world")
        XCTAssertEqual(document.session.serializeMarkdown(), "He你好llo world\n")
    }

    func testSelectionMovementSyncsSessionAndTypingAttributesAndSaveAsUpdatesURL() throws {
        let original = "# Heading\n\nParagraph text\n"
        let fileURL = tempDirectory.appendingPathComponent("selection.md")
        try original.write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()

        guard let wc = document.windowControllers.first as? LeafWindowController else {
            return XCTFail("Expected LeafWindowController")
        }

        let flowView = wc.canvasHost.flowTextViews[0]
        let headingID = document.session.blocks[0].id
        let paraID = document.session.blocks[1].id

        // Move caret into heading
        flowView.setSelectedRange(NSRange(location: 2, length: 0))
        XCTAssertEqual(
            document.session.selection,
            .collapsed(at: DocumentPosition(blockID: headingID, utf16Offset: 2))
        )
        let headingTypingSize = (flowView.typingAttributes[.font] as? NSFont)?.pointSize ?? 0

        // Move caret into paragraph
        let paraOffset = ("Heading\nPara" as NSString).length
        flowView.setSelectedRange(NSRange(location: paraOffset, length: 0))
        XCTAssertEqual(
            document.session.selection,
            .collapsed(at: DocumentPosition(blockID: paraID, utf16Offset: 4))
        )
        let paraTypingSize = (flowView.typingAttributes[.font] as? NSFont)?.pointSize ?? 0
        XCTAssertGreaterThan(headingTypingSize, paraTypingSize)

        // Save As updates session.documentURL
        let saveAsURL = tempDirectory.appendingPathComponent("renamed.md")
        try document.write(
            to: saveAsURL,
            ofType: "net.daringfireball.markdown",
            for: .saveAsOperation,
            originalContentsURL: fileURL
        )
        XCTAssertEqual(document.session.documentURL, saveAsURL)
    }

    func testBlockInputRulesNestingAndBackspaceWorkEndToEndInFlowCanvas() throws {
        let fileURL = tempDirectory.appendingPathComponent("block-rules.md")
        try "".write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()

        guard let wc = document.windowControllers.first as? LeafWindowController else {
            return XCTFail("Expected LeafWindowController")
        }

        let flowView = wc.canvasHost.flowTextViews[0]
        let noRange = NSRange(location: NSNotFound, length: 0)

        // Type `## ` -> H2 with hidden markers
        for ch in "## Title" {
            flowView.insertText(String(ch), replacementRange: noRange)
        }
        XCTAssertEqual(document.session.blocks[0].kind, .heading(level: 2))
        XCTAssertEqual(flowView.string, "Title")

        // Moving caret back into rendered heading keeps markers hidden
        flowView.setSelectedRange(NSRange(location: 2, length: 0))
        XCTAssertEqual(flowView.string, "Title")

        // Move to end, Enter -> paragraph, then type `* Parent`, Enter, Tab, `[ ] Subtask`
        flowView.setSelectedRange(NSRange(location: 5, length: 0))
        flowView.insertNewline(nil)
        for ch in "* Parent" {
            flowView.insertText(String(ch), replacementRange: noRange)
        }
        flowView.insertNewline(nil)
        flowView.insertTab(nil)
        for ch in "[ ] Subtask" {
            flowView.insertText(String(ch), replacementRange: noRange)
        }

        XCTAssertEqual(document.session.blocks.count, 3)
        XCTAssertEqual(document.session.blocks[1].kind, .listItem(kind: .unordered, depth: 0))
        XCTAssertEqual(document.session.blocks[2].kind, .listItem(kind: .task(checked: false), depth: 1))
        XCTAssertEqual(flowView.string, "Title\nParent\nSubtask")
        XCTAssertEqual(document.session.serializeMarkdown(), "## Title\n\n* Parent\n  * [ ] Subtask")

        // Shift+Tab outdents depth 1 -> depth 0
        flowView.insertBacktab(nil)
        XCTAssertEqual(document.session.blocks[2].kind, .listItem(kind: .task(checked: false), depth: 0))

        // Backspace at offset 0 of depth-0 task exits to plain paragraph
        let subtaskStart = ("Title\nParent\n" as NSString).length
        flowView.setSelectedRange(NSRange(location: subtaskStart, length: 0))
        flowView.deleteBackward(nil)
        XCTAssertEqual(document.session.blocks[2].kind, .paragraph)
        XCTAssertEqual(document.session.blocks[2].plainText, "Subtask")
    }

    func testLayoutFragmentDecorationGeometryAndTaskCheckboxHitTestingNeverOverlapFirstGlyph() throws {
        let original = """
        > This is a deliberately long blockquote paragraph designed to wrap cleanly across multiple visual lines inside the TextKit 2 layout container so the left vertical bar hugs the entire wrapped height.
        >
        > > Nested second-level quote

        * Top bullet
          * Nested bullet

        12. Multi-digit ordered item

        * [ ] Toggleable task item
        * [x] Completed task item
        """ + "\n"

        let fileURL = tempDirectory.appendingPathComponent("geometry.md")
        try original.write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()

        guard let wc = document.windowControllers.first as? LeafWindowController else {
            return XCTFail("Expected LeafWindowController")
        }

        let host = wc.canvasHost
        host.frame = NSRect(x: 0, y: 0, width: 520, height: 800)
        host.layoutSubtreeIfNeeded()

        let flowView = host.flowTextViews[0]
        let geometries = flowView.blockDecorationGeometries()
        XCTAssertEqual(geometries.count, document.session.blocks.count)

        // 1. Multi-line wrapped blockquote: vertical bar spans multiple lines, left of first glyph, inside expanded surface bounds
        let wrappedQuote = geometries[0]
        XCTAssertEqual(wrappedQuote.kind, .blockquote(depth: 1))
        XCTAssertLessThan(wrappedQuote.renderingSurfaceBounds.minX, 0)
        XCTAssertEqual(wrappedQuote.decorationRects.count, 1)
        let quoteBar = wrappedQuote.decorationRects[0]
        XCTAssertGreaterThan(wrappedQuote.lastLineBounds.maxY, wrappedQuote.firstLineBounds.maxY + 8)
        XCTAssertGreaterThan(quoteBar.height, wrappedQuote.firstLineBounds.height * 1.4)
        XCTAssertLessThan(quoteBar.maxX, wrappedQuote.firstLineTextMinX)

        // 2. Depth-2 nested blockquote: two distinct bars, both strictly left of text
        let nestedQuote = geometries[1]
        XCTAssertEqual(nestedQuote.kind, .blockquote(depth: 2))
        XCTAssertEqual(nestedQuote.decorationRects.count, 2)
        XCTAssertGreaterThan(nestedQuote.firstLineTextMinX, wrappedQuote.firstLineTextMinX)
        for bar in nestedQuote.decorationRects {
            XCTAssertLessThan(bar.maxX, nestedQuote.firstLineTextMinX)
        }

        // 3. Nested unordered list: depth-1 indented further than depth-0, bullet strictly left of text
        let topBullet = geometries[2]
        let nestedBullet = geometries[3]
        XCTAssertGreaterThan(nestedBullet.firstLineTextMinX, topBullet.firstLineTextMinX)
        XCTAssertEqual(topBullet.decorationRects.count, 1)
        XCTAssertEqual(nestedBullet.decorationRects.count, 1)
        XCTAssertLessThan(topBullet.decorationRects[0].maxX, topBullet.firstLineTextMinX)
        XCTAssertLessThan(nestedBullet.decorationRects[0].maxX, nestedBullet.firstLineTextMinX)

        // 4. Multi-digit ordered item (`12.`): number box strictly left of first glyph
        let orderedItem = geometries[4]
        XCTAssertEqual(orderedItem.kind, .listItem(kind: .ordered(number: 12), depth: 0))
        XCTAssertEqual(orderedItem.decorationRects.count, 1)
        XCTAssertLessThan(orderedItem.decorationRects[0].maxX, orderedItem.firstLineTextMinX)

        // 5. Task checkbox: hit rect strictly left of first glyph; clicking hit rect toggles, clicking first glyph does NOT toggle
        let taskGeom = geometries[5]
        XCTAssertEqual(taskGeom.kind, .listItem(kind: .task(checked: false), depth: 0))
        guard let hitRect = taskGeom.taskCheckboxHitRect else {
            return XCTFail("Expected task checkbox hit rect")
        }
        XCTAssertLessThan(hitRect.maxX, taskGeom.firstLineTextMinX)

        // Clicking on the first character must NOT toggle the task item
        let firstCharPoint = NSPoint(x: taskGeom.firstLineTextMinX + 4, y: taskGeom.firstLineBounds.midY)
        XCTAssertFalse(flowView.handleTaskCheckboxClick(atViewPoint: firstCharPoint))
        XCTAssertEqual(document.session.blocks[5].kind, .listItem(kind: .task(checked: false), depth: 0))

        // Clicking inside the left checkbox hit rect toggles the task item and preserves `*` marker on save
        let checkboxCenter = NSPoint(x: hitRect.midX, y: hitRect.midY)
        XCTAssertTrue(flowView.handleTaskCheckboxClick(atViewPoint: checkboxCenter))
        XCTAssertEqual(document.session.blocks[5].kind, .listItem(kind: .task(checked: true), depth: 0))
        XCTAssertTrue(document.session.blocks[5].isDirty)
        XCTAssertFalse(document.session.blocks[6].isDirty)
        XCTAssertTrue(document.session.serializeMarkdown().contains("* [x] Toggleable task item"))

        // Exercise full TextKit 2 draw(at:in:) path into an offscreen bitmap
        guard let rep = flowView.bitmapImageRepForCachingDisplay(in: flowView.bounds) else {
            return XCTFail("Expected bitmap representation for FlowTextView")
        }
        flowView.cacheDisplay(in: flowView.bounds, to: rep)

        // Verify empty trailing task item right after typing `- [ ] ` stays inside positive X bounds and is clickable
        let emptyDocURL = tempDirectory.appendingPathComponent("empty-trailing.md")
        try "".write(to: emptyDocURL, atomically: true, encoding: .utf8)
        let emptyDoc = try LeafDocument(contentsOf: emptyDocURL, ofType: "net.daringfireball.markdown")
        emptyDoc.makeWindowControllers()
        guard let emptyWC = emptyDoc.windowControllers.first as? LeafWindowController else {
            return XCTFail("Expected LeafWindowController")
        }
        let emptyFlow = emptyWC.canvasHost.flowTextViews[0]
        emptyFlow.insertText("Intro", replacementRange: NSRange(location: NSNotFound, length: 0))
        emptyFlow.insertNewline(nil)
        for ch in "- [ ] " {
            emptyFlow.insertText(String(ch), replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        emptyWC.canvasHost.layoutSubtreeIfNeeded()

        let emptyGeoms = emptyFlow.blockDecorationGeometries()
        XCTAssertEqual(emptyGeoms.count, 2)
        XCTAssertEqual(emptyGeoms[1].kind, .listItem(kind: .task(checked: false), depth: 0))
        XCTAssertEqual(emptyGeoms[1].decorationRects.count, 1)
        XCTAssertGreaterThanOrEqual(emptyGeoms[1].decorationRects[0].minX, 0)
        XCTAssertLessThan(emptyGeoms[1].decorationRects[0].maxX, emptyGeoms[1].firstLineTextMinX)

        guard let emptyHitRect = emptyGeoms[1].taskCheckboxHitRect else {
            return XCTFail("Expected hit rect for empty trailing task item")
        }
        XCTAssertGreaterThanOrEqual(emptyHitRect.minX, 0)
        XCTAssertLessThan(emptyHitRect.maxX, emptyGeoms[1].firstLineTextMinX)
        XCTAssertTrue(emptyFlow.handleTaskCheckboxClick(atViewPoint: NSPoint(x: emptyHitRect.midX, y: emptyHitRect.midY)))
        XCTAssertEqual(emptyDoc.session.blocks[1].kind, .listItem(kind: .task(checked: true), depth: 0))
    }
}
