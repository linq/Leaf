import AppKit
import ImageIO
import UniformTypeIdentifiers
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
        WorkspaceCoordinator.shared.reset()
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        try super.tearDownWithError()
    }

    func testOpeningDocumentReplacesCleanUntitledWindow() async throws {
        let manager = NSDocumentController.shared
        let blank = try XCTUnwrap(try manager.openUntitledDocumentAndDisplay(true) as? LeafDocument)
        defer { if manager.documents.contains(blank) { blank.close() } }
        XCTAssertTrue(blank.isCleanUntitledPlaceholder)
        blank.session.setComposing(true)
        XCTAssertFalse(blank.isCleanUntitledPlaceholder)
        blank.session.setComposing(false)

        let url = tempDirectory.appendingPathComponent("opened.md")
        try "# Document".write(to: url, atomically: true, encoding: .utf8)
        let (opened, _) = try await manager.openDocument(withContentsOf: url, display: true)
        defer { opened.close() }
        XCTAssertFalse(manager.documents.contains(blank))
        XCTAssertTrue(manager.documents.contains(opened))
    }

    func testDroppedDocumentSupportsReopeningTypingSavingAndClosing() async throws {
        let manager = NSDocumentController.shared
        XCTAssertTrue(manager is LeafDocumentController)
        let blank = try XCTUnwrap(try manager.openUntitledDocumentAndDisplay(true) as? LeafDocument)
        defer { if manager.documents.contains(blank) { blank.close() } }
        let controller = try XCTUnwrap(blank.windowControllers.first as? LeafWindowController)
        let url = tempDirectory.appendingPathComponent("dropped.md")
        try "Body".write(to: url, atomically: true, encoding: .utf8)
        controller.openDroppedMarkdownFiles([url])
        let loaded = await waitForCondition {
            manager.document(for: url) != nil && !manager.documents.contains(blank)
        }
        XCTAssertTrue(loaded)
        let document = try XCTUnwrap(manager.document(for: url) as? LeafDocument)
        defer { if manager.documents.contains(document) { document.close() } }
        XCTAssertTrue(NSFileCoordinator.filePresenters.contains { $0 === document })
        let (same, alreadyOpen) = try await manager.openDocument(withContentsOf: url, display: true)
        XCTAssertTrue(alreadyOpen)
        XCTAssertTrue(same === document)
        let window = try XCTUnwrap(document.windowControllers.first?.window)
        XCTAssertTrue(manager.document(for: window) === document)
        let flow = try XCTUnwrap(window.firstResponder as? FlowTextView)
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "a",
            charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0
        ))
        window.sendEvent(event)
        XCTAssertNotNil(flow.inputContext)
        XCTAssertEqual(flow.string, "aBody")
        XCTAssertTrue(document.isDocumentEdited)
        XCTAssertTrue(manager.hasEditedDocuments)
        XCTAssertEqual(manager.documents.filter { $0 === document }.count, 1)
        XCTAssertTrue(manager.document(for: url) === document)
        try await document.save(to: url, ofType: "net.daringfireball.markdown", for: .saveOperation)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "aBody")
        document.close()
        XCTAssertNil(manager.document(for: url))
    }

    func testCleanDocumentsRemainDiscoverableWhenOneBecomesEdited() async throws {
        let manager = NSDocumentController.shared
        let firstURL = tempDirectory.appendingPathComponent("first.md")
        let secondURL = tempDirectory.appendingPathComponent("second.md")
        try "First".write(to: firstURL, atomically: true, encoding: .utf8)
        try "Second".write(to: secondURL, atomically: true, encoding: .utf8)
        let (first, _) = try await manager.openDocument(withContentsOf: firstURL, display: false)
        defer { first.close() }
        let (second, _) = try await manager.openDocument(withContentsOf: secondURL, display: false)
        defer { second.close() }
        first.updateChangeCount(.changeDone)
        XCTAssertTrue(manager.document(for: firstURL) === first)
        XCTAssertTrue(manager.document(for: secondURL) === second)
        XCTAssertFalse(second.isDocumentEdited)
        first.updateChangeCount(.changeCleared)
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

    func testInlineInputRulesRenderRoundedInlineCodeAndKeepMarkersHiddenInFlowCanvas() throws {
        let fileURL = tempDirectory.appendingPathComponent("inline-rules.md")
        try "".write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()

        guard let wc = document.windowControllers.first as? LeafWindowController else {
            return XCTFail("Expected LeafWindowController")
        }

        let host = wc.canvasHost
        host.frame = NSRect(x: 0, y: 0, width: 680, height: 600)
        host.layoutSubtreeIfNeeded()

        let flowView = host.flowTextViews[0]
        let noRange = NSRange(location: NSNotFound, length: 0)

        for ch in "**粗体** *斜体* ~~删除~~ `code` [Leaf](https://leaf.app) plain" {
            flowView.insertText(String(ch), replacementRange: noRange)
        }
        host.layoutSubtreeIfNeeded()

        XCTAssertEqual(flowView.string, "粗体 斜体 删除 code Leaf plain")

        // Verify attributed styling in FlowTextView
        let attributed = flowView.attributedString()
        let boldFont = attributed.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertTrue(boldFont?.fontDescriptor.symbolicTraits.contains(.bold) == true)

        let italicOffset = ("粗体 " as NSString).length
        let italicFont = attributed.attribute(.font, at: italicOffset, effectiveRange: nil) as? NSFont
        XCTAssertTrue(italicFont?.fontDescriptor.symbolicTraits.contains(.italic) == true)

        let strikeOffset = ("粗体 斜体 " as NSString).length
        let strikeStyle = attributed.attribute(.strikethroughStyle, at: strikeOffset, effectiveRange: nil) as? Int
        XCTAssertEqual(strikeStyle, NSUnderlineStyle.single.rawValue)

        let codeOffset = ("粗体 斜体 删除 " as NSString).length
        let codeFont = attributed.attribute(.font, at: codeOffset, effectiveRange: nil) as? NSFont
        XCTAssertTrue(codeFont?.isFixedPitch == true)

        // Inline code draws a rounded light background pill with valid positive dimensions
        let codePills = flowView.inlineCodePillRects()
        XCTAssertEqual(codePills.count, 1)
        XCTAssertGreaterThan(codePills[0].width, 16)
        XCTAssertGreaterThan(codePills[0].height, 12)

        // Link renders in theme link color with underline
        let linkOffset = ("粗体 斜体 删除 code " as NSString).length
        let linkColor = attributed.attribute(.foregroundColor, at: linkOffset, effectiveRange: nil) as? NSColor
        let linkUnderline = attributed.attribute(.underlineStyle, at: linkOffset, effectiveRange: nil) as? Int
        XCTAssertEqual(linkColor, host.themePalette.link)
        XCTAssertEqual(linkUnderline, NSUnderlineStyle.single.rawValue)

        // Subsequent text after link resets to plain styling
        let plainOffset = ("粗体 斜体 删除 code Leaf " as NSString).length
        let plainColor = attributed.attribute(.foregroundColor, at: plainOffset, effectiveRange: nil) as? NSColor
        XCTAssertEqual(plainColor, host.themePalette.primaryText)
        XCTAssertNil(attributed.attribute(.underlineStyle, at: plainOffset, effectiveRange: nil))

        // Moving caret back inside rendered bold and link edits in place without revealing markers
        flowView.setSelectedRange(NSRange(location: 1, length: 0))
        flowView.insertText("字", replacementRange: noRange)
        XCTAssertEqual(flowView.string, "粗字体 斜体 删除 code Leaf plain")
        XCTAssertFalse(flowView.string.contains("*"))

        // Exercise full TextKit 2 draw(at:in:) including inline code pill drawing
        guard let rep = flowView.bitmapImageRepForCachingDisplay(in: flowView.bounds) else {
            return XCTFail("Expected bitmap representation")
        }
        flowView.cacheDisplay(in: flowView.bounds, to: rep)
    }

    func testRealAppKitNSTextInputClientIMEFlowSuppressesBlockAndInlineRulesUntilCommit() throws {
        let fileURL = tempDirectory.appendingPathComponent("ime-rules.md")
        try "".write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()

        guard let wc = document.windowControllers.first as? LeafWindowController else {
            return XCTFail("Expected LeafWindowController")
        }

        let flowView = wc.canvasHost.flowTextViews[0]
        let noRange = NSRange(location: NSNotFound, length: 0)

        // 1. Block Input Rule suspended during IME setMarkedText, triggered only after insertText + unmarkText
        flowView.setMarkedText("# ", selectedRange: NSRange(location: 2, length: 0), replacementRange: noRange)
        XCTAssertTrue(flowView.hasMarkedText())
        XCTAssertTrue(document.session.isComposing)
        XCTAssertEqual(document.session.blocks[0].kind, .paragraph)

        flowView.insertText("# 标题", replacementRange: flowView.markedRange())
        flowView.unmarkText()
        XCTAssertFalse(flowView.hasMarkedText())
        XCTAssertFalse(document.session.isComposing)
        XCTAssertEqual(document.session.blocks[0].kind, .heading(level: 1))
        XCTAssertEqual(flowView.string, "标题")

        // 2. Inline Input Rule suspended during IME setMarkedText, triggered upon commit, subsequent IME text stays plain
        flowView.insertNewline(nil)
        flowView.setMarkedText("**zhongwen**", selectedRange: NSRange(location: 12, length: 0), replacementRange: noRange)
        XCTAssertTrue(document.session.isComposing)
        XCTAssertEqual(document.session.blocks[1].runs, [InlineRun(text: "")])

        flowView.insertText("**中文**", replacementRange: flowView.markedRange())
        flowView.unmarkText()
        XCTAssertFalse(document.session.isComposing)
        XCTAssertEqual(document.session.blocks[1].runs, [InlineRun(text: "中文", style: .bold)])
        XCTAssertEqual(document.session.currentTypingStyle, .plain)

        flowView.setMarkedText("zhengwen", selectedRange: NSRange(location: 8, length: 0), replacementRange: noRange)
        XCTAssertTrue(document.session.isComposing)
        flowView.insertText("正文", replacementRange: flowView.markedRange())
        flowView.unmarkText()
        XCTAssertEqual(document.session.blocks[1].runs, [
            InlineRun(text: "中文", style: .bold),
            InlineRun(text: "正文")
        ])

        // 3. Direct setMarkedText -> unmarkText() commits marked text and keeps model synced
        flowView.insertNewline(nil)
        flowView.setMarkedText("*斜体*", selectedRange: NSRange(location: 4, length: 0), replacementRange: noRange)
        XCTAssertTrue(document.session.isComposing)
        XCTAssertEqual(document.session.blocks[2].runs, [InlineRun(text: "")])

        flowView.unmarkText()
        XCTAssertFalse(document.session.isComposing)
        XCTAssertEqual(document.session.blocks[2].runs, [InlineRun(text: "斜体", style: .italic)])
        XCTAssertEqual(flowView.string, "标题\n中文正文\n斜体")
        XCTAssertEqual(document.session.serializeMarkdown(), "# 标题\n\n**中文**正文\n\n*斜体*")

        // 4. Cancelling IME over a non-empty selection restores FlowTextView in sync with EditorSession
        flowView.setSelectedRange(NSRange(location: 3, length: 2)) // selects "中文"
        flowView.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: noRange)
        XCTAssertTrue(document.session.isComposing)
        flowView.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: noRange)
        XCTAssertFalse(document.session.isComposing)
        XCTAssertEqual(flowView.string, "标题\n中文正文\n斜体")
    }

    func testClickingRenderedLinkAndCmdKOpenSwiftUIPopoverForEditRemoveAndOpenURL() throws {
        let original = """
        #   Kept Heading  ###

        Check [Leaf](https://old.example) today.

        - *untouched* item
        """ + "\n"
        let fileURL = tempDirectory.appendingPathComponent("links.md")
        try original.write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()

        guard let wc = document.windowControllers.first as? LeafWindowController else {
            return XCTFail("Expected LeafWindowController")
        }

        let host = wc.canvasHost
        host.frame = NSRect(x: 0, y: 0, width: 680, height: 600)
        host.layoutSubtreeIfNeeded()

        var openedURLs: [URL] = []
        host.urlOpener = { url in
            openedURLs.append(url)
            return true
        }

        let flowView = host.flowTextViews[0]
        let paraID = document.session.blocks[1].id
        let linkSelection = DocumentSelection(
            anchor: DocumentPosition(blockID: paraID, utf16Offset: 6),
            focus: DocumentPosition(blockID: paraID, utf16Offset: 10)
        )
        let linkRect = flowView.boundingRect(for: linkSelection)

        // 1. Clicking rendered link opens SwiftUI popover anchored to link with text & URL
        XCTAssertTrue(flowView.handleLinkClick(atViewPoint: NSPoint(x: linkRect.midX, y: linkRect.midY)))
        XCTAssertNotNil(host.activeLinkPopover)
        guard let clickModel = host.activeLinkPopoverModel else {
            return XCTFail("Expected active LinkPopoverModel after clicking link")
        }
        XCTAssertTrue(clickModel.isEditingExistingLink)
        XCTAssertEqual(clickModel.text, "Leaf")
        XCTAssertEqual(clickModel.destination, "https://old.example")
        XCTAssertEqual(host.activeLinkAnchorRect, linkRect)

        // Open target URL through popover action
        clickModel.openDestination()
        XCTAssertEqual(openedURLs, [URL(string: "https://old.example")!])
        XCTAssertNil(host.activeLinkPopover)

        // 2. Cmd+K (editLink selector) inside link opens popover to edit text & URL with Dirty-Block preservation
        let caretInLink = ("Kept Heading\nCheck Le" as NSString).length
        flowView.setSelectedRange(NSRange(location: caretInLink, length: 0))
        flowView.editLink(nil)

        guard let editModel = host.activeLinkPopoverModel else {
            return XCTFail("Expected active LinkPopoverModel after Cmd+K")
        }
        XCTAssertTrue(editModel.isEditingExistingLink)
        XCTAssertEqual(editModel.text, "Leaf")
        editModel.text = "Leaf App"
        editModel.destination = "https://leaf.app"
        editModel.save()

        XCTAssertNil(host.activeLinkPopover)
        XCTAssertEqual(document.session.blocks[0].isDirty, false)
        XCTAssertEqual(document.session.blocks[1].isDirty, true)
        XCTAssertEqual(document.session.blocks[2].isDirty, false)
        XCTAssertEqual(flowView.string, "Kept Heading\nCheck Leaf App today.\nuntouched item")
        XCTAssertEqual(document.session.serializeMarkdown(), """
        #   Kept Heading  ###

        Check [Leaf App](https://leaf.app) today.

        - *untouched* item
        """ + "\n")

        // 3. Remove link keeps text and clears destination
        flowView.editLink(nil)
        guard let removeModel = host.activeLinkPopoverModel else {
            return XCTFail("Expected active LinkPopoverModel to remove link")
        }
        removeModel.remove()
        XCTAssertNil(host.activeLinkPopover)
        XCTAssertNil(document.session.link(at: DocumentPosition(blockID: paraID, utf16Offset: 8)))
        XCTAssertEqual(document.session.serializeMarkdown(), """
        #   Kept Heading  ###

        Check Leaf App today.

        - *untouched* item
        """ + "\n")

        // 4. Cmd+K with plain selection creates a new link and resolves both domains and relative local paths properly
        let wordStart = ("Kept Heading\nCheck " as NSString).length
        flowView.setSelectedRange(NSRange(location: wordStart, length: 8))
        host.editLink(nil)
        guard let createModel = host.activeLinkPopoverModel else {
            return XCTFail("Expected active LinkPopoverModel to create link")
        }
        XCTAssertFalse(createModel.isEditingExistingLink)
        XCTAssertEqual(createModel.text, "Leaf App")
        createModel.destination = "./guide.md"
        XCTAssertEqual(
            createModel.resolvedURL,
            tempDirectory.appendingPathComponent("guide.md").standardizedFileURL
        )
        createModel.destination = "leaf.app"
        XCTAssertEqual(createModel.resolvedURL, URL(string: "https://leaf.app"))
        createModel.save()
        XCTAssertEqual(document.session.serializeMarkdown(), """
        #   Kept Heading  ###

        Check [Leaf App](leaf.app) today.

        - *untouched* item
        """ + "\n")
    }

    func testHybridCanvasSplitsAndMergesForThematicBreakWithReduceMotionAndUnclippedTextKit2Layout() throws {
        let original = """
        #   Top Heading  ###

        Middle trigger

        Bottom first paragraph.

        Bottom second paragraph with extra content to confirm full TextKit 2 height is preserved.
        """ + "\n"
        let fileURL = tempDirectory.appendingPathComponent("hr-split-merge.md")
        try original.write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()

        guard let wc = document.windowControllers.first as? LeafWindowController,
              let window = wc.window else {
            return XCTFail("Expected LeafWindowController with window")
        }

        let host = wc.canvasHost
        host.frame = NSRect(x: 0, y: 0, width: 760, height: 640)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.flowTextViews.count, 1)

        let initialFlow = host.flowTextViews[0]
        XCTAssertTrue(window.makeFirstResponder(initialFlow))

        // Select "Middle trigger", type "---", press Enter with Reduce Motion disabled -> 150ms animated split
        host.reduceMotionOverride = false
        let middleStart = ("Top Heading\n" as NSString).length
        let middleLen = ("Middle trigger" as NSString).length
        initialFlow.setSelectedRange(NSRange(location: middleStart, length: middleLen))
        initialFlow.insertText("---", replacementRange: NSRange(location: NSNotFound, length: 0))
        initialFlow.insertNewline(nil)

        XCTAssertTrue(host.lastLayoutUsedAnimation)
        XCTAssertEqual(host.lastAnimationDuration, 0.15, accuracy: 0.001)
        XCTAssertEqual(host.canvasItems.count, 3)
        XCTAssertEqual(host.flowTextViews.count, 2)
        XCTAssertEqual(host.thematicBreakViews.count, 1)

        let topFlow = host.flowTextViews[0]
        let hrView = host.thematicBreakViews[0]
        let bottomFlow = host.flowTextViews[1]

        // Upper FlowTextView is reused in place; focus lands directly on the new thematic break Heavy Block
        XCTAssertTrue(topFlow === initialFlow)
        XCTAssertTrue(window.firstResponder === hrView)
        XCTAssertEqual(topFlow.string, "Top Heading")
        XCTAssertEqual(
            bottomFlow.string,
            "Bottom first paragraph.\nBottom second paragraph with extra content to confirm full TextKit 2 height is preserved."
        )

        // Verify full target height is preserved during animation (no bottom-line clipping in either TextKit 2 segment)
        for flowView in [topFlow, bottomFlow] {
            let requiredHeight = flowView.computeRequiredHeight(forWidth: flowView.bounds.width)
            XCTAssertGreaterThanOrEqual(flowView.frame.height, requiredHeight - 0.5)
            guard let tlm = flowView.textLayoutManager else {
                return XCTFail("Expected TextKit 2 layout manager")
            }
            tlm.ensureLayout(for: tlm.documentRange)
            var maxFragmentY: CGFloat = 0
            tlm.enumerateTextLayoutFragments(from: tlm.documentRange.location, options: [.ensuresLayout]) { fragment in
                maxFragmentY = max(maxFragmentY, fragment.layoutFragmentFrame.maxY)
                return true
            }
            XCTAssertLessThanOrEqual(maxFragmentY + flowView.textContainerInset.height, flowView.frame.height + 0.5)
        }

        // Exercise ThematicBreakView drawing
        if let hrRep = hrView.bitmapImageRepForCachingDisplay(in: hrView.bounds) {
            hrView.cacheDisplay(in: hrView.bounds, to: hrRep)
        }

        // Delete the thematic break with animation enabled -> growing existing FlowTextView preserves full height from frame 0!
        hrView.deleteBackward(nil)

        XCTAssertTrue(host.lastLayoutUsedAnimation)
        XCTAssertEqual(host.lastAnimationDuration, 0.15, accuracy: 0.001)
        XCTAssertEqual(host.canvasItems.count, 1)
        XCTAssertEqual(host.flowTextViews.count, 1)
        XCTAssertEqual(host.thematicBreakViews.count, 0)
        XCTAssertTrue(host.flowTextViews[0] === initialFlow)
        XCTAssertTrue(window.firstResponder === initialFlow)

        let mergedHeight = initialFlow.computeRequiredHeight(forWidth: initialFlow.bounds.width)
        XCTAssertGreaterThanOrEqual(initialFlow.frame.height, mergedHeight - 0.5)

        // With Reduce Motion enabled, subsequent block height morph runs synchronously without animation
        host.reduceMotionOverride = true
        initialFlow.setSelectedRange(NSRange(location: (initialFlow.string as NSString).length, length: 0))
        initialFlow.insertNewline(nil)
        XCTAssertFalse(host.lastLayoutUsedAnimation)
        XCTAssertEqual(host.lastAnimationDuration, 0)
        // Undo the trailing newline for the final Dirty-Block serialization check
        initialFlow.deleteBackward(nil)

        // Untouched top and bottom blocks preserve exact original Markdown bytes
        XCTAssertEqual(document.session.serializeMarkdown(), """
        #   Top Heading  ###

        Bottom first paragraph.

        Bottom second paragraph with extra content to confirm full TextKit 2 height is preserved.
        """ + "\n")

        // Trailing thematic break: Down arrow at document end must NOT mutate document
        let trailingURL = tempDirectory.appendingPathComponent("trailing-hr.md")
        try "Intro\n\n---\n".write(to: trailingURL, atomically: true, encoding: .utf8)
        let trailingDoc = try LeafDocument(contentsOf: trailingURL, ofType: "net.daringfireball.markdown")
        trailingDoc.makeWindowControllers()
        guard let trailingWC = trailingDoc.windowControllers.first as? LeafWindowController,
              let trailingHR = trailingWC.canvasHost.thematicBreakViews.first else {
            return XCTFail("Expected trailing ThematicBreakView")
        }
        trailingHR.moveDown(nil)
        XCTAssertEqual(trailingDoc.session.blocks.count, 2)
        XCTAssertFalse(trailingDoc.session.hasDirtyBlocks)
    }

    func testFencedCodeBlockHighlightingKeyboardFlowAndSingleKeypressNavigationAcrossSegments() throws {
        let original = "Upper *kept*\n\nplaceholder\n\nLower **kept**\n"
        let fileURL = tempDirectory.appendingPathComponent("code-block.md")
        try original.write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()

        guard let wc = document.windowControllers.first as? LeafWindowController,
              let window = wc.window else {
            return XCTFail("Expected LeafWindowController with window")
        }

        let host = wc.canvasHost
        host.reduceMotionOverride = true
        host.frame = NSRect(x: 0, y: 0, width: 760, height: 640)
        host.layoutSubtreeIfNeeded()

        let initialFlow = host.flowTextViews[0]
        XCTAssertTrue(window.makeFirstResponder(initialFlow))

        // Trigger ```swift + Enter in the middle paragraph
        let midStart = ("Upper kept\n" as NSString).length
        let midLen = ("placeholder" as NSString).length
        initialFlow.setSelectedRange(NSRange(location: midStart, length: midLen))
        initialFlow.insertText("```swift", replacementRange: NSRange(location: NSNotFound, length: 0))
        initialFlow.insertNewline(nil)

        XCTAssertEqual(host.canvasItems.count, 3)
        XCTAssertEqual(host.flowTextViews.count, 2)
        XCTAssertEqual(host.codeBlockViews.count, 1)

        let topFlow = host.flowTextViews[0]
        let codeView = host.codeBlockViews[0]
        let bottomFlow = host.flowTextViews[1]

        // Focus landed directly inside the new code block editor
        XCTAssertTrue(window.firstResponder === codeView.codeTextView)

        // Language selector sits in top-right corner of header bar and selects Swift
        codeView.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(codeView.languagePopup.frame.minX, codeView.bounds.midX)
        XCTAssertEqual(codeView.languagePopup.selectedItem?.title, "Swift")

        // Line numbers default off in clean reading state and toggle cleanly
        XCTAssertFalse(codeView.showLineNumbers)
        codeView.setShowLineNumbers(true)
        XCTAssertTrue(codeView.showLineNumbers)
        codeView.setShowLineNumbers(false)
        XCTAssertFalse(codeView.showLineNumbers)

        // Type code + Tab indentation inside code block
        codeView.codeTextView.insertText("let count = 42", replacementRange: NSRange(location: NSNotFound, length: 0))
        codeView.codeTextView.setSelectedRange(NSRange(location: 0, length: 0))
        codeView.codeTextView.insertTab(nil)
        XCTAssertEqual(codeView.codeTextView.string, "    let count = 42")

        // Moving caret inside code block syncs EditorSession.selection, and IME composing does not leak marked text
        codeView.codeTextView.setSelectedRange(NSRange(location: 4, length: 3))
        XCTAssertEqual(
            document.session.selection,
            DocumentSelection(
                anchor: DocumentPosition(blockID: codeView.blockID, utf16Offset: 4),
                focus: DocumentPosition(blockID: codeView.blockID, utf16Offset: 7)
            )
        )
        codeView.codeTextView.setSelectedRange(NSRange(location: 18, length: 0))
        codeView.codeTextView.setMarkedText(
            "nihao",
            selectedRange: NSRange(location: 5, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(document.session.isComposing)
        XCTAssertEqual(document.session.blocks[1].plainText, "    let count = 42")
        codeView.codeTextView.setMarkedText(
            "",
            selectedRange: NSRange(location: 0, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertFalse(document.session.isComposing)
        XCTAssertEqual(document.session.blocks[1].plainText, "    let count = 42")

        // Verify syntax highlight colors are applied in codeTextView
        let attributed = codeView.codeTextView.attributedString()
        let keywordColor = attributed.attribute(.foregroundColor, at: 4, effectiveRange: nil) as? NSColor
        let numberColor = attributed.attribute(.foregroundColor, at: 16, effectiveRange: nil) as? NSColor
        XCTAssertEqual(keywordColor, host.themePalette.syntaxColor(for: .keyword))
        XCTAssertEqual(numberColor, host.themePalette.syntaxColor(for: .number))

        // Single-keypress navigation: single-line code block -> Up exits to topFlow on FIRST keypress (even from mid-line!)
        codeView.codeTextView.setSelectedRange(NSRange(location: 8, length: 0))
        codeView.codeTextView.moveUp(nil)
        XCTAssertTrue(window.firstResponder === topFlow)

        // Single-keypress navigation: topFlow (single visual line, mid-line caret) -> Down enters code block on FIRST keypress
        topFlow.setSelectedRange(NSRange(location: 3, length: 0))
        topFlow.moveDown(nil)
        XCTAssertTrue(window.firstResponder === codeView.codeTextView)
        XCTAssertEqual(codeView.codeTextView.selectedRange().location, 0)

        // Single-keypress navigation: single-line code block (mid-line) -> Down exits to bottomFlow on FIRST keypress
        codeView.codeTextView.setSelectedRange(NSRange(location: 6, length: 0))
        codeView.codeTextView.moveDown(nil)
        XCTAssertTrue(window.firstResponder === bottomFlow)
        XCTAssertEqual(bottomFlow.selectedRange().location, 0)

        // Single-keypress navigation: bottomFlow (first line, mid-line) -> Up enters code block at end on FIRST keypress
        bottomFlow.setSelectedRange(NSRange(location: 4, length: 0))
        bottomFlow.moveUp(nil)
        XCTAssertTrue(window.firstResponder === codeView.codeTextView)
        XCTAssertEqual(codeView.codeTextView.selectedRange().location, (codeView.codeTextView.string as NSString).length)

        // Switch language via language selector and verify Dirty-Block serialization preserves untouched siblings
        codeView.selectLanguage("python")
        XCTAssertEqual(codeView.languagePopup.selectedItem?.title, "Python")
        XCTAssertEqual(document.session.serializeMarkdown(), "Upper *kept*\n\n```python\n    let count = 42\n```\n\nLower **kept**\n")

        // Cmd+Enter exits code block into a new empty paragraph below
        guard let cmdEnter = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 36
        ) else {
            return XCTFail("Expected synthetic Cmd+Enter NSEvent")
        }
        codeView.codeTextView.keyDown(with: cmdEnter)
        XCTAssertTrue(window.firstResponder === host.flowTextViews[1])
        XCTAssertEqual(document.session.blocks.count, 4)
        XCTAssertEqual(document.session.blocks[2].kind, .paragraph)
        XCTAssertEqual(document.session.blocks[2].plainText, "")

        // Return to code block, clear its content, and press Backspace at offset 0 -> deletes code block and merges Flow Segments
        XCTAssertTrue(window.makeFirstResponder(codeView.codeTextView))
        codeView.codeTextView.setSelectedRange(NSRange(location: 0, length: (codeView.codeTextView.string as NSString).length))
        codeView.codeTextView.deleteBackward(nil)
        XCTAssertEqual(codeView.codeTextView.string, "")
        codeView.codeTextView.deleteBackward(nil)

        XCTAssertEqual(host.canvasItems.count, 1)
        XCTAssertEqual(host.flowTextViews.count, 1)
        XCTAssertEqual(host.codeBlockViews.count, 0)
        XCTAssertTrue(window.firstResponder === host.flowTextViews[0])
    }

    func testInteractiveGFMTableCreationFlippedOrderNavigationCmdEnterAndIncrementalReuse() throws {
        let original = "Upper *kept*\n\nplaceholder\n\nLower **kept**\n"
        let fileURL = tempDirectory.appendingPathComponent("table-nav.md")
        try original.write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()

        guard let wc = document.windowControllers.first as? LeafWindowController,
              let window = wc.window else {
            return XCTFail("Expected LeafWindowController with window")
        }

        let host = wc.canvasHost
        host.reduceMotionOverride = true
        host.frame = NSRect(x: 0, y: 0, width: 760, height: 680)
        host.layoutSubtreeIfNeeded()

        let initialFlow = host.flowTextViews[0]
        XCTAssertTrue(window.makeFirstResponder(initialFlow))

        // 1. Type `| 列1 | 列2 |` + Enter -> splits Flow Segment and creates flipped top-down GFM Table
        let midStart = ("Upper kept\n" as NSString).length
        let midLen = ("placeholder" as NSString).length
        initialFlow.setSelectedRange(NSRange(location: midStart, length: midLen))
        initialFlow.insertText("| 列1 | 列2 |", replacementRange: NSRange(location: NSNotFound, length: 0))
        initialFlow.insertNewline(nil)

        XCTAssertEqual(host.canvasItems.count, 3)
        XCTAssertEqual(host.flowTextViews.count, 2)
        XCTAssertEqual(host.tableBlockViews.count, 1)

        let topFlow = host.flowTextViews[0]
        let tableView = host.tableBlockViews[0]
        let bottomFlow = host.flowTextViews[1]

        XCTAssertTrue(topFlow === initialFlow)
        XCTAssertTrue(tableView.isFlipped)
        tableView.layoutSubtreeIfNeeded()

        // Visual row order: header row 0 is at the top (smaller minY in flipped coordinates)
        XCTAssertEqual(tableView.rowViews.count, 2)
        XCTAssertTrue(tableView.rowViews[0].isHeader)
        XCTAssertFalse(tableView.rowViews[1].isHeader)
        XCTAssertLessThan(tableView.rowViews[0].frame.minY, tableView.rowViews[1].frame.minY)
        XCTAssertEqual(tableView.cellView(at: TableCellCoordinate(row: 0, column: 0))?.string, "列1")
        XCTAssertEqual(tableView.cellView(at: TableCellCoordinate(row: 0, column: 1))?.string, "列2")

        // Focus landed in first body cell (row 1, col 0) because headers were pre-filled
        let row1Col0 = try XCTUnwrap(tableView.cellView(at: TableCellCoordinate(row: 1, column: 0)))
        let row1Col1 = try XCTUnwrap(tableView.cellView(at: TableCellCoordinate(row: 1, column: 1)))
        let row0View = tableView.rowViews[0]
        let row1View = tableView.rowViews[1]
        let headerCell0 = try XCTUnwrap(tableView.cellView(at: TableCellCoordinate(row: 0, column: 0)))
        XCTAssertTrue(window.firstResponder === row1Col0)

        // 2. Tab to last cell, then Tab on last cell -> appends row 2 incrementally reusing existing row & cell views
        row1Col0.insertTab(nil)
        XCTAssertTrue(window.firstResponder === row1Col1)

        row1Col1.insertTab(nil)
        tableView.layoutSubtreeIfNeeded()
        XCTAssertEqual(tableView.rowViews.count, 3)
        XCTAssertTrue(tableView.rowViews[0] === row0View)
        XCTAssertTrue(tableView.rowViews[1] === row1View)
        XCTAssertTrue(tableView.cellView(at: TableCellCoordinate(row: 0, column: 0)) === headerCell0)
        XCTAssertTrue(tableView.cellView(at: TableCellCoordinate(row: 1, column: 0)) === row1Col0)
        XCTAssertLessThan(tableView.rowViews[1].frame.minY, tableView.rowViews[2].frame.minY)

        let row2Col0 = try XCTUnwrap(tableView.cellView(at: TableCellCoordinate(row: 2, column: 0)))
        XCTAssertTrue(window.firstResponder === row2Col0)

        // 3. Shift+Tab steps backward
        row2Col0.insertBacktab(nil)
        XCTAssertTrue(window.firstResponder === row1Col1)

        // 4. Up from header row 0 exits to topFlow; Down from last row exits to bottomFlow
        tableView.focusCell(at: TableCellCoordinate(row: 0, column: 1), utf16Offset: 0)
        tableView.cellView(at: TableCellCoordinate(row: 0, column: 1))?.moveUp(nil)
        XCTAssertTrue(window.firstResponder === topFlow)

        // Down from topFlow re-enters table at (0, 0)
        topFlow.setSelectedRange(NSRange(location: 3, length: 0))
        topFlow.moveDown(nil)
        XCTAssertTrue(window.firstResponder === headerCell0)

        // Down from last row exits to bottomFlow
        tableView.focusCell(at: TableCellCoordinate(row: 2, column: 0), utf16Offset: 0)
        row2Col0.moveDown(nil)
        XCTAssertTrue(window.firstResponder === bottomFlow)

        // Up from bottomFlow re-enters table at bottom row
        bottomFlow.setSelectedRange(NSRange(location: 2, length: 0))
        bottomFlow.moveUp(nil)
        XCTAssertTrue(window.firstResponder === row2Col0)

        // 5. Cmd+Enter reliably intercepted via performKeyEquivalent -> focuses existing lower paragraph without adding redundant block
        let cmdEnter = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 36
        ))
        XCTAssertTrue(tableView.performKeyEquivalent(with: cmdEnter))
        XCTAssertTrue(window.firstResponder === bottomFlow)
        XCTAssertEqual(document.session.blocks.count, 3)

        // 6. Cmd+Option+T via performKeyEquivalent on bottomFlow creates a second table at document end; Cmd+Enter creates a new paragraph below it
        let cmdOptionT = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .option],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "t",
            charactersIgnoringModifiers: "t",
            isARepeat: false,
            keyCode: 17
        ))
        XCTAssertTrue(host.performKeyEquivalent(with: cmdOptionT))
        XCTAssertEqual(host.tableBlockViews.count, 2)
        let secondTable = host.tableBlockViews[1]
        XCTAssertTrue(window.firstResponder === secondTable.cellView(at: TableCellCoordinate(row: 0, column: 0)))

        XCTAssertTrue(secondTable.performKeyEquivalent(with: cmdEnter))
        XCTAssertEqual(document.session.blocks.count, 5)
        XCTAssertEqual(document.session.blocks[4].kind, .paragraph)
        XCTAssertEqual(document.session.blocks[4].plainText, "")
        XCTAssertTrue(window.firstResponder === host.flowTextViews.last)

        // 7. Keypad Cmd+Enter (with .numericPad modifier flag) is also intercepted cleanly
        secondTable.focusCell(at: TableCellCoordinate(row: 0, column: 0), utf16Offset: 0)
        let keypadCmdEnter = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .numericPad],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{03}",
            charactersIgnoringModifiers: "\u{03}",
            isARepeat: false,
            keyCode: 76
        ))
        XCTAssertTrue(secondTable.performKeyEquivalent(with: keypadCmdEnter))
        XCTAssertTrue(window.firstResponder === host.flowTextViews.last)
    }

    func testTableCellEditorsAndHoverControlsAreCreatedOnDemandAndReleasedOnBlur() async throws {
        let original = """
        Intro paragraph

        | Name | Value |
        | --- | --- |
        | alpha | one |
        | beta | two words |

        ```swift
        let x = 1
        ```

        Outro paragraph
        """ + "\n"
        let fileURL = tempDirectory.appendingPathComponent("lazy-cells.md")
        try original.write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        defer { document.close() }
        document.makeWindowControllers()
        guard let wc = document.windowControllers.first as? LeafWindowController,
              let window = wc.window else {
            return XCTFail("Expected LeafWindowController with window")
        }
        let host = wc.canvasHost
        host.reduceMotionOverride = true
        host.frame = NSRect(x: 0, y: 0, width: 760, height: 680)
        host.layoutSubtreeIfNeeded()

        let tableView = try XCTUnwrap(host.tableBlockViews.first)
        let codeView = try XCTUnwrap(host.codeBlockViews.first)
        tableView.layoutSubtreeIfNeeded()

        // Opening the document allocates no cell editors and no hover-only controls.
        XCTAssertEqual(tableView.liveEditorCount, 0)
        XCTAssertFalse(tableView.hasToolbarControls)
        XCTAssertFalse(codeView.isControlsVisible)
        XCTAssertGreaterThan(tableView.computeRequiredHeight(forWidth: 600), 3 * 34)
        XCTAssertEqual(tableView.liveEditorCount, 0)

        // A click on a display-only cell goes through canvas drag selection and lands in a fresh editor.
        let coordinate = TableCellCoordinate(row: 1, column: 0)
        let cellHost = try XCTUnwrap(tableView.cellHost(at: coordinate))
        let endRect = cellHost.boundingRect(forUTF16Range: 5..<5)
        let clickPoint = cellHost.convert(NSPoint(x: endRect.maxX + 40, y: endRect.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type,
                location: clickPoint,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            ))
            if type == .leftMouseDown {
                cellHost.mouseDown(with: event)
            } else {
                cellHost.mouseUp(with: event)
            }
        }
        let editor = try XCTUnwrap(cellHost.editor)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.string, "alpha")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 5, length: 0))
        XCTAssertEqual(tableView.liveEditorCount, 1)
        XCTAssertTrue(tableView.hasToolbarControls)
        XCTAssertFalse(tableView.toolbarView.isHidden)

        // Typing through the editor keeps the display text in sync once the editor is gone.
        editor.insertText("!", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(tableView.tableData.cell(at: coordinate)?.plainText, "alpha!")

        // Blur cleanup is queued on the main thread to allow focus changes between cells.
        XCTAssertTrue(window.makeFirstResponder(host.flowTextViews[0]))
        let releasedAfterTyping = await waitForCondition {
            tableView.liveEditorCount == 0 && !tableView.hasToolbarControls
        }
        XCTAssertTrue(releasedAfterTyping, "Leaving the table must release its editor and toolbar")
        XCTAssertEqual(cellHost.nearestUTF16Offset(atViewPoint: cellHost.convert(clickPoint, from: nil)), 6)

        // Hovering a cell prepares its editor so real clicks reach NSTextView; leaving releases it again.
        let hoverHost = try XCTUnwrap(tableView.cellHost(at: TableCellCoordinate(row: 1, column: 1)))
        hoverHost.pointerDidEnter(pressedMouseButtons: 1)
        XCTAssertNil(hoverHost.editor, "Dragging across a cell must not create an editor")
        hoverHost.pointerDidExit(pressedMouseButtons: 1)
        hoverHost.pointerDidEnter(pressedMouseButtons: 0)
        XCTAssertNotNil(hoverHost.editor)
        XCTAssertEqual(tableView.liveEditorCount, 1)
        tableView.releaseIdleCellEditors()
        XCTAssertNotNil(hoverHost.editor, "A hovered editor survives table blur")
        hoverHost.pointerDidExit(pressedMouseButtons: 1)
        XCTAssertNotNil(hoverHost.editor, "A drag must keep its editor until blur")
        hoverHost.pointerDidEnter(pressedMouseButtons: 0)
        hoverHost.pointerDidExit(pressedMouseButtons: 0)
        XCTAssertNil(hoverHost.editor)
        XCTAssertEqual(tableView.liveEditorCount, 0)

        // Double click whose first click hit the display-only cell still selects the word under the pointer.
        let wordsHost = try XCTUnwrap(tableView.cellHost(at: TableCellCoordinate(row: 2, column: 1)))
        let wordsRect = wordsHost.boundingRect(forUTF16Range: 5..<8)
        let wordsPoint = wordsHost.convert(NSPoint(x: wordsRect.midX, y: wordsRect.midY), to: nil)
        func click(_ count: Int, deliverTo target: NSView) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(
                    with: type,
                    location: wordsPoint,
                    modifierFlags: [],
                    timestamp: 0,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: 0,
                    clickCount: count,
                    pressure: 1
                ))
                if type == .leftMouseDown {
                    target.mouseDown(with: event)
                } else {
                    target.mouseUp(with: event)
                }
            }
        }
        try click(1, deliverTo: wordsHost)
        let wordsEditor = try XCTUnwrap(wordsHost.editor)
        XCTAssertTrue(window.firstResponder === wordsEditor)
        try click(2, deliverTo: wordsEditor)
        XCTAssertEqual(wordsEditor.selectedRange(), NSRange(location: 4, length: 5))
        XCTAssertEqual(
            document.session.activeTableCellSelection?.utf16Range,
            4..<9
        )
        XCTAssertTrue(window.makeFirstResponder(host.flowTextViews[0]))
        let releasedAfterSelection = await waitForCondition { tableView.liveEditorCount == 0 }
        XCTAssertTrue(releasedAfterSelection, "Leaving a selected cell must release its editor")

        // Focusing the code block shows its header; leaving it hides the header again.
        XCTAssertTrue(window.makeFirstResponder(codeView.codeTextView))
        XCTAssertTrue(codeView.isControlsVisible)
        XCTAssertEqual(codeView.languagePopup.selectedItem?.title, "Swift")
        XCTAssertTrue(window.makeFirstResponder(host.flowTextViews[0]))
        XCTAssertFalse(codeView.isControlsVisible)

        XCTAssertEqual(document.session.serializeMarkdown(), original.replacingOccurrences(of: "| alpha |", with: "| alpha! |"))
    }

    func testTableCellInlineRunsIMELinkPopoverToolbarReuseAndDeleteMerge() throws {
        let original = """
        #   Kept Title  ###

        | Col A | Col B |
        | --- | --- |
        |  |  |

        *Kept* outro.
        """ + "\n"
        let fileURL = tempDirectory.appendingPathComponent("table-rich.md")
        try original.write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()

        guard let wc = document.windowControllers.first as? LeafWindowController,
              let window = wc.window else {
            return XCTFail("Expected LeafWindowController with window")
        }

        let host = wc.canvasHost
        host.reduceMotionOverride = true
        host.frame = NSRect(x: 0, y: 0, width: 760, height: 680)
        host.layoutSubtreeIfNeeded()

        XCTAssertEqual(host.canvasItems.count, 3)
        let initialTopFlow = host.flowTextViews[0]
        let tableView = host.tableBlockViews[0]

        // 1. Floating top micro-bar is hidden until hover or focus
        XCTAssertFalse(tableView.isToolbarVisible)
        XCTAssertTrue(tableView.toolbarView.isHidden)
        tableView.setHovered(true)
        XCTAssertTrue(tableView.isToolbarVisible)
        XCTAssertFalse(tableView.toolbarView.isHidden)
        tableView.setHovered(false)
        XCTAssertFalse(tableView.isToolbarVisible)

        // Focus cell (1, 0) -> micro-bar becomes visible
        let cellA = try XCTUnwrap(tableView.cellView(at: TableCellCoordinate(row: 1, column: 0)))
        let cellB = try XCTUnwrap(tableView.cellView(at: TableCellCoordinate(row: 1, column: 1)))
        tableView.focusCell(at: TableCellCoordinate(row: 1, column: 0), utf16Offset: 0)
        XCTAssertTrue(tableView.isToolbarVisible)
        XCTAssertTrue(window.firstResponder === cellA)

        // 2. Type inline styles inside cell A (bold, italic, inline code, link) with hidden markers
        let noRange = NSRange(location: NSNotFound, length: 0)
        for ch in "**粗体** *斜体* `code` [Leaf](https://leaf.app) end" {
            cellA.insertText(String(ch), replacementRange: noRange)
        }
        XCTAssertEqual(cellA.string, "粗体 斜体 code Leaf end")
        let attrA = cellA.attributedString()
        let boldFont = attrA.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertTrue(boldFont?.fontDescriptor.symbolicTraits.contains(.bold) == true)
        let codeOffset = ("粗体 斜体 " as NSString).length
        let codeFont = attrA.attribute(.font, at: codeOffset, effectiveRange: nil) as? NSFont
        XCTAssertTrue(codeFont?.isFixedPitch == true)
        let linkOffset = ("粗体 斜体 code " as NSString).length
        XCTAssertEqual(attrA.attribute(.foregroundColor, at: linkOffset, effectiveRange: nil) as? NSColor, host.themePalette.link)

        // Exercise offscreen drawing of TableBlockView including TableCellLayoutManager inline code pills
        if let rep = tableView.bitmapImageRepForCachingDisplay(in: tableView.bounds) {
            tableView.cacheDisplay(in: tableView.bounds, to: rep)
        }

        // 3. Real AppKit NSTextInputClient IME flow inside cell B suppresses rules until commit
        tableView.focusCell(at: TableCellCoordinate(row: 1, column: 1), utf16Offset: 0)
        cellB.setMarkedText("**zhongwen**", selectedRange: NSRange(location: 12, length: 0), replacementRange: noRange)
        XCTAssertTrue(cellB.hasMarkedText())
        XCTAssertTrue(document.session.isComposing)
        if case .table(let t) = document.session.blocks[1].kind {
            XCTAssertEqual(t.cell(at: TableCellCoordinate(row: 1, column: 1))?.plainText, "")
        }
        cellB.insertText("**中文**", replacementRange: cellB.markedRange())
        cellB.unmarkText()
        XCTAssertFalse(cellB.hasMarkedText())
        XCTAssertFalse(document.session.isComposing)
        XCTAssertEqual(cellB.string, "中文")
        if case .table(let t) = document.session.blocks[1].kind {
            XCTAssertEqual(t.cell(at: TableCellCoordinate(row: 1, column: 1))?.runs, [InlineRun(text: "中文", style: .bold)])
        }

        // 4. Cmd+K inside table cell opens SwiftUI LinkPopoverView and updates link in place
        tableView.focusCell(at: TableCellCoordinate(row: 1, column: 0), utf16Offset: linkOffset + 1)
        cellA.editLink(nil)
        let linkModel = try XCTUnwrap(host.activeLinkPopoverModel)
        XCTAssertTrue(linkModel.isEditingExistingLink)
        XCTAssertEqual(linkModel.text, "Leaf")
        XCTAssertEqual(linkModel.destination, "https://leaf.app")
        linkModel.text = "Leaf Docs"
        linkModel.destination = "https://docs.leaf.app"
        linkModel.save()
        XCTAssertNil(host.activeLinkPopover)
        XCTAssertEqual(cellA.string, "粗体 斜体 code Leaf Docs end")
        // Typing immediately after saving a link in a table cell stays plain (does not bleed link destination)
        cellA.insertText("!", replacementRange: noRange)
        XCTAssertEqual(cellA.string, "粗体 斜体 code Leaf Docs! end")
        if case .table(let t) = document.session.blocks[1].kind {
            let bangRun = t.cell(at: TableCellCoordinate(row: 1, column: 0))?.runs.first { $0.text.contains("!") }
            XCTAssertNil(bangRun?.linkDestination)
        }
        cellA.deleteBackward(nil)

        // Edge Up on a top-of-document table keeps the micro-bar visible because focus never left
        let edgeURL = tempDirectory.appendingPathComponent("top-table.md")
        try "| A | B |\n| --- | --- |\n| 1 | 2 |\n".write(to: edgeURL, atomically: true, encoding: .utf8)
        let edgeDoc = try LeafDocument(contentsOf: edgeURL, ofType: "net.daringfireball.markdown")
        edgeDoc.makeWindowControllers()
        if let edgeWC = edgeDoc.windowControllers.first as? LeafWindowController,
           let edgeTable = edgeWC.canvasHost.tableBlockViews.first,
           let topCell = edgeTable.cellView(at: TableCellCoordinate(row: 0, column: 0)) {
            edgeTable.focusCell(at: TableCellCoordinate(row: 0, column: 0), utf16Offset: 0)
            topCell.moveUp(nil)
            XCTAssertTrue(edgeTable.isToolbarVisible)
        }

        // 5. Micro-bar alignment, add/delete column, add/delete row reuse existing views incrementally
        let row0View = tableView.rowViews[0]
        let row1View = tableView.rowViews[1]
        let header0 = try XCTUnwrap(tableView.cellView(at: TableCellCoordinate(row: 0, column: 0)))

        tableView.setActiveColumnAlignment(.center)
        XCTAssertTrue(tableView.rowViews[0] === row0View)
        XCTAssertTrue(tableView.rowViews[1] === row1View)
        XCTAssertTrue(tableView.cellView(at: TableCellCoordinate(row: 0, column: 0)) === header0)
        XCTAssertEqual(cellA.columnAlignment, .center)
        XCTAssertEqual(cellA.alignment, .center)
        XCTAssertEqual(tableView.alignmentControl.selectedSegment, 1)

        tableView.addColumnAction()
        XCTAssertEqual(tableView.tableData.columnCount, 3)
        XCTAssertTrue(tableView.rowViews[0] === row0View)
        XCTAssertTrue(tableView.cellView(at: TableCellCoordinate(row: 0, column: 0)) === header0)
        XCTAssertTrue(tableView.cellView(at: TableCellCoordinate(row: 1, column: 0)) === cellA)
        XCTAssertTrue(tableView.cellView(at: TableCellCoordinate(row: 1, column: 2)) === cellB)

        tableView.deleteColumnAction()
        XCTAssertEqual(tableView.tableData.columnCount, 2)
        XCTAssertTrue(tableView.cellView(at: TableCellCoordinate(row: 1, column: 0)) === cellA)
        XCTAssertTrue(tableView.cellView(at: TableCellCoordinate(row: 1, column: 1)) === cellB)

        tableView.addRowAction()
        XCTAssertEqual(tableView.rowViews.count, 3)
        XCTAssertTrue(tableView.rowViews[0] === row0View)
        XCTAssertTrue(tableView.rowViews[1] === row1View)

        tableView.deleteRowAction()
        XCTAssertEqual(tableView.rowViews.count, 2)
        XCTAssertTrue(tableView.rowViews[0] === row0View)
        XCTAssertTrue(tableView.rowViews[1] === row1View)

        // 6. Save to disk: only the dirty table is rewritten as canonical GFM; untouched siblings remain byte-for-byte intact
        try document.write(
            to: fileURL,
            ofType: "net.daringfireball.markdown",
            for: .saveOperation,
            originalContentsURL: fileURL
        )
        let savedOnDisk = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertEqual(savedOnDisk, """
        #   Kept Title  ###

        | Col A | Col B |
        | :---: | --- |
        | **粗体** *斜体* `code` [Leaf Docs](https://docs.leaf.app) end | **中文** |

        *Kept* outro.
        """ + "\n")

        // 7. Delete table via micro-bar merges adjacent Flow Segments back into one FlowTextView
        tableView.deleteTableAction()
        XCTAssertEqual(host.canvasItems.count, 1)
        XCTAssertEqual(host.tableBlockViews.count, 0)
        XCTAssertEqual(host.flowTextViews.count, 1)
        XCTAssertTrue(host.flowTextViews[0] === initialTopFlow)
        XCTAssertEqual(host.flowTextViews[0].string, "Kept Title\nKept outro.")
    }

    // MARK: - Image Heavy Block, ImageIO Downsampling, LRU Cache, Paste & Drag-Drop Tests

    private func makeTestPNGData(width: Int, height: Int, color: (CGFloat, CGFloat, CGFloat)) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "LeafTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create CGContext"])
        }
        ctx.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let cgImage = ctx.makeImage() else {
            throw NSError(domain: "LeafTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to make CGImage"])
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "LeafTests", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to create CGImageDestination"])
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "LeafTests", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG"])
        }
        return data as Data
    }

    private func waitForCondition(
        timeout: TimeInterval = 5.0,
        condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return condition()
    }

    func testLargeThumbnailHasBoundedPixelCountAndPreservesAspectRatio() throws {
        let png = try makeTestPNGData(width: 2400, height: 1600, color: (1, 0, 0))
        let image = try ImageIODownsampler.downsample(data: png, targetPixelWidth: 1600, maxPixelHeight: 1120)
        XCTAssertLessThanOrEqual(image.cgImage.width * image.cgImage.height, 3 * 1024 * 1024 / 4)
        XCTAssertEqual(Double(image.cgImage.width) / Double(image.cgImage.height), 1.5, accuracy: 0.01)
        XCTAssertEqual(image.intrinsicPixelSize, CGSize(width: 2400, height: 1600))
    }

    func testClearingImageCacheReleasesBitmapsWithMultipleEntries() throws {
        let cache = DownsampledImageLRUCache(maxMemoryBytes: 1024 * 1024)
        let png = try makeTestPNGData(width: 16, height: 16, color: (1, 0, 0))
        weak var retainedImage: DecodedImage?
        for source in ["first.png", "second.png"] {
            let image = try ImageIODownsampler.downsample(data: png, targetPixelWidth: 16, maxPixelHeight: 16)
            retainedImage = image
            cache.insert(image, for: ImageCacheKey(
                source: source, documentDirectoryPath: nil, maxPixelWidth: 16, maxPixelHeight: 16
            ))
        }
        XCTAssertNotNil(retainedImage)
        cache.removeAll()
        XCTAssertNil(retainedImage)
    }

    func testImageIODownsamplingRespectsDisplayPixelSizeScaleFactorAndStrictLRUCacheEviction() async throws {
        let docDir = tempDirectory.appendingPathComponent("image-cache-doc", isDirectory: true)
        let assetsDir = docDir.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)

        // Generate three large 2400x1200 high-resolution PNG images on disk.
        let pngA = try makeTestPNGData(width: 2400, height: 1200, color: (0.85, 0.25, 0.25))
        let pngB = try makeTestPNGData(width: 2400, height: 1200, color: (0.25, 0.75, 0.35))
        let pngC = try makeTestPNGData(width: 2400, height: 1200, color: (0.25, 0.45, 0.85))
        try pngA.write(to: assetsDir.appendingPathComponent("a.png"))
        try pngB.write(to: assetsDir.appendingPathComponent("b.png"))
        try pngC.write(to: assetsDir.appendingPathComponent("c.png"))

        let docURL = docDir.appendingPathComponent("gallery.md")
        let markdown = """
        Intro

        ![First](assets/a.png)

        Middle

        ![Second](assets/b.png)

        ![Third](assets/c.png)
        """ + "\n"
        try markdown.write(to: docURL, atomically: true, encoding: .utf8)

        let session = EditorSession(assetStore: FileSystemAssetStore(), documentURL: docURL)
        session.load(markdown: markdown, documentURL: docURL)

        // Strict LRU cache ceiling: at width 512pt (contentWidth = 512 - 112 = 400pt) & 1x scale,
        // each 2400x1200 image downsamples to 400x200 (~320 KB). Cap at 700 KB so at most 2 fit!
        let maxCacheBytes = 700 * 1024
        let pipeline = ImageAssetPipeline(maxMemoryBytes: maxCacheBytes)
        let host = EditorCanvasHost(session: session, imagePipeline: pipeline)
        host.imageBackingScaleOverride = 1.0
        host.frame = NSRect(x: 0, y: 0, width: 512, height: 800)
        host.layoutSubtreeIfNeeded()

        XCTAssertEqual(host.imageBlockViews.count, 3)

        let allLoaded = await waitForCondition {
            host.imageBlockViews.allSatisfy {
                if case .loaded = $0.loadState { return true }
                return false
            }
        }
        XCTAssertTrue(allLoaded, "Expected all 3 local images to finish ImageIO downsampling")

        // 1. Every image is downsampled to display pixel size (~400x200), never decoded at full 2400x1200.
        for imageView in host.imageBlockViews {
            guard let cgImage = imageView.renderedCGImage else {
                return XCTFail("Expected rendered CGImage")
            }
            XCTAssertEqual(cgImage.width, 400)
            XCTAssertEqual(cgImage.height, 200)
            if case .loaded(let decodedSize, let intrinsicSize) = imageView.loadState {
                XCTAssertEqual(decodedSize, CGSize(width: 400, height: 200))
                XCTAssertEqual(intrinsicSize, CGSize(width: 2400, height: 1200))
            } else {
                XCTFail("Expected loaded state")
            }
        }

        // 2. Strict byte ceiling holds and LRU eviction occurred for the 3rd image.
        XCTAssertLessThanOrEqual(pipeline.cache.currentMemoryBytes, maxCacheBytes)
        XCTAssertGreaterThanOrEqual(pipeline.cache.evictionCount, 1)
        XCTAssertLessThanOrEqual(pipeline.cache.entryCount, 2)

        // 3. Changing display scale to 50% via micro-bar downsamples further to 200x100 at 1x.
        let firstView = host.imageBlockViews[0]
        firstView.applyScalePreset(0.5)
        let rescaledLoaded = await waitForCondition {
            firstView.renderedCGImage?.width == 200
        }
        XCTAssertTrue(rescaledLoaded, "Expected 50% display scale to downsample to 200px width")
        XCTAssertEqual(firstView.renderedCGImage?.height, 100)

        // 4. Switching to 2x Retina triggers automatic re-downsampling via viewDidChangeBackingProperties().
        host.imageBackingScaleOverride = 2.0
        firstView.viewDidChangeBackingProperties()
        let retinaLoaded = await waitForCondition {
            firstView.renderedCGImage?.width == 400
        }
        XCTAssertTrue(retinaLoaded, "Expected 2x Retina backing scale to downsample 200pt to 400px width")
        XCTAssertEqual(firstView.renderedCGImage?.height, 200)
        XCTAssertLessThanOrEqual(pipeline.cache.currentMemoryBytes, maxCacheBytes)

        // 5. Tall portrait image (1600x3200) is bounded by maxRenderedImageHeight * backingScale instead of over-decoding.
        let portraitPNG = try makeTestPNGData(width: 1600, height: 3200, color: (0.6, 0.3, 0.7))
        try portraitPNG.write(to: assetsDir.appendingPathComponent("portrait.png"))
        let portraitSession = EditorSession(assetStore: FileSystemAssetStore(), documentURL: docURL)
        portraitSession.load(markdown: "![Tall](assets/portrait.png)\n", documentURL: docURL)
        let portraitHost = EditorCanvasHost(
            session: portraitSession,
            imagePipeline: ImageAssetPipeline(maxMemoryBytes: 8 * 1024 * 1024)
        )
        portraitHost.imageBackingScaleOverride = 1.0
        portraitHost.frame = NSRect(x: 0, y: 0, width: 680, height: 800)
        portraitHost.layoutSubtreeIfNeeded()

        let portraitView = portraitHost.imageBlockViews[0]
        let portraitLoaded = await waitForCondition {
            if case .loaded = portraitView.loadState { return true }
            return false
        }
        XCTAssertTrue(portraitLoaded)
        XCTAssertLessThanOrEqual(portraitView.renderedCGImage?.height ?? .max, Int(ImageBlockView.maxRenderedImageHeight))
        XCTAssertLessThanOrEqual(portraitView.renderedCGImage?.width ?? .max, 280)
    }

    func testRemoteImageAsyncFetchCancellationAndErrorPlaceholderWithRetry() async throws {
        let remotePNG = try makeTestPNGData(width: 1600, height: 800, color: (0.2, 0.5, 0.9))

        final class FetchTracker: @unchecked Sendable {
            private let lock = NSLock()
            var cancelledSlowFetch = false
            var shouldFailFlaky = true
            var slowStarted = false

            func markSlowStarted() {
                lock.lock()
                slowStarted = true
                lock.unlock()
            }

            func markSlowCancelled() {
                lock.lock()
                cancelledSlowFetch = true
                lock.unlock()
            }

            func readSlowStarted() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return slowStarted
            }

            func readSlowCancelled() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return cancelledSlowFetch
            }

            func readShouldFailFlaky() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return shouldFailFlaky
            }

            func setShouldFailFlaky(_ value: Bool) {
                lock.lock()
                shouldFailFlaky = value
                lock.unlock()
            }
        }

        let tracker = FetchTracker()
        let pipeline = ImageAssetPipeline(maxMemoryBytes: 8 * 1024 * 1024) { url in
            switch url.lastPathComponent {
            case "good.png":
                try await Task.sleep(nanoseconds: 25_000_000)
                return remotePNG
            case "slow.png":
                tracker.markSlowStarted()
                return try await withTaskCancellationHandler {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    return remotePNG
                } onCancel: {
                    tracker.markSlowCancelled()
                }
            case "flaky.png":
                if tracker.readShouldFailFlaky() {
                    throw ImageAssetError.httpError(404)
                }
                return remotePNG
            default:
                throw ImageAssetError.httpError(404)
            }
        }

        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: """
        ![Good](https://cdn.example.com/good.png)

        ![Slow](https://cdn.example.com/slow.png)

        ![Flaky](https://cdn.example.com/flaky.png)
        """)

        let host = EditorCanvasHost(session: session, imagePipeline: pipeline)
        host.imageBackingScaleOverride = 1.0
        host.frame = NSRect(x: 0, y: 0, width: 512, height: 800)
        host.layoutSubtreeIfNeeded()

        XCTAssertEqual(host.imageBlockViews.count, 3)
        let goodView = host.imageBlockViews[0]
        let slowView = host.imageBlockViews[1]
        let flakyView = host.imageBlockViews[2]

        // 1. Good remote image loads asynchronously and downsamples to 400x200.
        let goodLoaded = await waitForCondition {
            if case .loaded = goodView.loadState { return true }
            return false
        }
        XCTAssertTrue(goodLoaded)
        XCTAssertEqual(goodView.renderedCGImage?.width, 400)
        XCTAssertEqual(goodView.renderedCGImage?.height, 200)

        // 2. Flaky remote image shows failure placeholder on HTTP 404.
        let flakyFailed = await waitForCondition {
            if case .failed = flakyView.loadState { return true }
            return false
        }
        XCTAssertTrue(flakyFailed)

        // 3. Cancelling an in-flight load resets state to .idle (never stuck in .loading), and deleting cancels the fetch.
        let slowStarted = await waitForCondition { tracker.readSlowStarted() }
        XCTAssertTrue(slowStarted)
        slowView.cancelPendingLoad()
        XCTAssertEqual(slowView.loadState, .idle)

        let slowCancelled = await waitForCondition { tracker.readSlowCancelled() }
        XCTAssertTrue(slowCancelled, "Expected cancelling an in-flight remote image to cancel its fetch task")

        let slowBlockID = slowView.blockID
        _ = session.deleteHeavyBlock(at: slowBlockID)
        host.reloadFromSession(caretPosition: session.selection?.focus, animated: false)
        XCTAssertEqual(host.imageBlockViews.count, 2)

        // 4. Retrying the failed remote image after recovery loads it cleanly.
        tracker.setShouldFailFlaky(false)
        flakyView.retryLoad()
        let flakyRecovered = await waitForCondition {
            if case .loaded = flakyView.loadState { return true }
            return false
        }
        XCTAssertTrue(flakyRecovered)
        XCTAssertEqual(flakyView.renderedCGImage?.width, 400)
    }

    func testImageMicroBarPopoverKeyboardTraversalPasteAndWorkspaceDragDropEndToEnd() async throws {
        let workspaceDir = tempDirectory.appendingPathComponent("MyWorkspace", isDirectory: true)
        let notesDir = workspaceDir.appendingPathComponent("notes", isDirectory: true)
        let mediaDir = workspaceDir.appendingPathComponent("media", isDirectory: true)
        let externalDir = tempDirectory.appendingPathComponent("ExternalDownloads", isDirectory: true)
        try FileManager.default.createDirectory(at: notesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)

        let pngBytes = try makeTestPNGData(width: 800, height: 400, color: (0.4, 0.6, 0.3))
        let insideImageURL = mediaDir.appendingPathComponent("workspace-pic.png")
        let externalImageURL = externalDir.appendingPathComponent("outside-pic.png")
        try pngBytes.write(to: insideImageURL)
        try pngBytes.write(to: externalImageURL)

        let docURL = notesDir.appendingPathComponent("post.md")
        let initialMarkdown = """
        #   Kept Heading  ###

        Top paragraph.

        Bottom *kept*.
        """ + "\n"
        try initialMarkdown.write(to: docURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: docURL, ofType: "net.daringfireball.markdown")
        document.session.setWorkspaceURL(workspaceDir)
        document.makeWindowControllers()

        guard let wc = document.windowControllers.first as? LeafWindowController,
              let window = wc.window else {
            return XCTFail("Expected LeafWindowController with window")
        }

        let host = wc.canvasHost
        host.imageBackingScaleOverride = 1.0
        host.frame = NSRect(x: 0, y: 0, width: 760, height: 700)
        host.layoutSubtreeIfNeeded()

        let initialFlow = host.flowTextViews[0]
        XCTAssertTrue(window.makeFirstResponder(initialFlow))
        // Place caret in "Top paragraph." so inserted image splits Flow Segment into Top + Image + Bottom.
        let topParaOffset = ("Kept Heading\nTop" as NSString).length
        initialFlow.setSelectedRange(NSRange(location: topParaOffset, length: 0))

        // 1. Paste screenshot from custom NSPasteboard -> saved into notes/assets/screenshot.png
        let customPasteboard = NSPasteboard.withUniqueName()
        defer { customPasteboard.releaseGlobally() }
        customPasteboard.clearContents()
        customPasteboard.setData(pngBytes, forType: .png)

        XCTAssertTrue(host.handlePaste(from: customPasteboard))
        XCTAssertEqual(host.canvasItems.count, 3)
        XCTAssertEqual(host.flowTextViews.count, 2)
        XCTAssertEqual(host.imageBlockViews.count, 1)

        let savedScreenshotURL = notesDir.appendingPathComponent("assets/screenshot.png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedScreenshotURL.path))

        let imageView = host.imageBlockViews[0]
        let loaded = await waitForCondition {
            if case .loaded = imageView.loadState { return true }
            return false
        }
        XCTAssertTrue(loaded)

        // 2. Selecting image reveals edge context micro-bar; no-op/scale-only popover save does NOT falsely dirty document.
        imageView.selectImage()
        XCTAssertTrue(imageView.isSelected)
        XCTAssertTrue(imageView.isMicroBarVisible)
        XCTAssertGreaterThan(imageView.microBar.frame.width, 0)
        XCTAssertTrue(window.firstResponder === imageView)

        var editCallbackCount = 0
        let originalOnUserEdit = host.onUserEdit
        host.onUserEdit = {
            editCallbackCount += 1
            originalOnUserEdit?()
        }

        imageView.openPropertiesPopover()
        guard let scaleOnlyModel = host.activeImagePopoverModel else {
            return XCTFail("Expected active ImagePropertiesPopoverModel")
        }
        scaleOnlyModel.scale = 0.5
        scaleOnlyModel.save()
        XCTAssertEqual(editCallbackCount, 0, "Scale-only popover save should not mark document edited")
        XCTAssertEqual(imageView.imageData.scale, 0.5, accuracy: 0.001)

        imageView.openPropertiesPopover()
        guard let popoverModel = host.activeImagePopoverModel else {
            return XCTFail("Expected active ImagePropertiesPopoverModel")
        }
        popoverModel.altText = "Architecture Shot"
        popoverModel.scale = 0.75
        popoverModel.save()
        XCTAssertEqual(editCallbackCount, 1)

        XCTAssertNil(host.activeImagePopover)
        XCTAssertEqual(imageView.imageData.altText, "Architecture Shot")
        XCTAssertEqual(imageView.imageData.scale, 0.75, accuracy: 0.001)
        XCTAssertEqual(document.session.serializeMarkdown(), """
        #   Kept Heading  ###

        Top paragraph.

        ![Architecture Shot](assets/screenshot.png)

        Bottom *kept*.
        """ + "\n")

        // 3. Keyboard traversal: Up moves to upper FlowTextView, Down returns to image, Down moves to lower FlowTextView.
        imageView.moveUp(nil)
        XCTAssertTrue(window.firstResponder === host.flowTextViews[0])
        host.flowTextViews[0].moveDown(nil)
        XCTAssertTrue(window.firstResponder === imageView)
        imageView.moveDown(nil)
        XCTAssertTrue(window.firstResponder === host.flowTextViews[1])

        // 4. Backspace while focused on image deletes it and automatically merges adjacent Flow Segments.
        imageView.selectImage()
        imageView.deleteBackward(nil)
        XCTAssertEqual(host.canvasItems.count, 1)
        XCTAssertEqual(host.imageBlockViews.count, 0)
        XCTAssertEqual(host.flowTextViews.count, 1)
        XCTAssertTrue(host.flowTextViews[0] === initialFlow)
        XCTAssertEqual(host.flowTextViews[0].string, "Kept Heading\nTop paragraph.\nBottom kept.")

        // 5. Drag-drop from INSIDE Workspace creates relative `../media/workspace-pic.png` WITHOUT copying into assets/.
        let insideIDs = host.handleDroppedImageURLs([insideImageURL])
        XCTAssertEqual(insideIDs.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: notesDir.appendingPathComponent("assets/workspace-pic.png").path))
        XCTAssertEqual(
            document.session.blocks.first(where: { $0.id == insideIDs[0] })?.kind,
            .image(ImageData(source: "../media/workspace-pic.png"))
        )

        // 6. Drag-drop from OUTSIDE Workspace copies into notes/assets/outside-pic.png and references relative path.
        let outsideIDs = host.handleDroppedImageURLs([externalImageURL])
        XCTAssertEqual(outsideIDs.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: notesDir.appendingPathComponent("assets/outside-pic.png").path))
        XCTAssertEqual(
            document.session.blocks.first(where: { $0.id == outsideIDs[0] })?.kind,
            .image(ImageData(source: "assets/outside-pic.png"))
        )
    }

    func testSourceModeCrossfadeTransitionSyntaxHighlightingAndRoundTripSliceRefresh() throws {
        let original = """
        #   Kept Heading  ###

        Initial body paragraph.

        * untouched *item*
        """ + "\n"
        let fileURL = tempDirectory.appendingPathComponent("source-mode.md")
        try original.write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()
        defer { document.close() }

        guard let wc = document.windowControllers.first as? LeafWindowController,
              let window = wc.window else {
            return XCTFail("Expected LeafWindowController with window")
        }

        let host = wc.canvasHost
        host.frame = NSRect(x: 0, y: 0, width: 760, height: 640)
        host.layoutSubtreeIfNeeded()

        let flowView = host.flowTextViews[0]
        XCTAssertTrue(window.makeFirstResponder(flowView))

        // Edit only the middle paragraph in Rendered Mode
        let paraEnd = ("Kept Heading\nInitial body paragraph." as NSString).length
        flowView.setSelectedRange(NSRange(location: paraEnd, length: 0))
        flowView.insertText(" Edited", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(document.session.hasDirtyBlocks)
        XCTAssertTrue(document.isDocumentEdited)

        let expectedDirtyMarkdown = """
        #   Kept Heading  ###

        Initial body paragraph. Edited

        * untouched *item*
        """ + "\n"

        // Cmd+/ toggles into Source Mode with 150ms crossfade when Reduce Motion is off
        host.reduceMotionOverride = false
        guard let cmdSlash = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "/",
            charactersIgnoringModifiers: "/",
            isARepeat: false,
            keyCode: 44
        ) else {
            return XCTFail("Expected synthetic Cmd+/ NSEvent")
        }
        XCTAssertTrue(host.performKeyEquivalent(with: cmdSlash))
        XCTAssertEqual(document.session.mode, .source)
        XCTAssertTrue(host.lastModeTransitionUsedAnimation)
        XCTAssertEqual(host.lastModeTransitionDuration, 0.15, accuracy: 0.001)
        XCTAssertFalse(host.sourceEditorView.isHidden)
        XCTAssertTrue(window.firstResponder === host.sourceEditorView.textView)

        // Source Mode displays exact Dirty-Block serialized Markdown
        XCTAssertEqual(host.sourceEditorView.textView.string, expectedDirtyMarkdown)

        // Verify lightweight pure-Swift Markdown lexical coloring on Source Mode textStorage
        let sourceAttr = host.sourceEditorView.textView.attributedString()
        let headingColor = sourceAttr.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertEqual(headingColor, host.themePalette.syntaxColor(for: .keyword))

        // Menu validation reflects active Source Mode
        let toggleMenuItem = NSMenuItem(
            title: "Source Mode",
            action: #selector(EditorCanvasHost.toggleSourceMode(_:)),
            keyEquivalent: "/"
        )
        XCTAssertTrue(wc.validateMenuItem(toggleMenuItem))
        XCTAssertEqual(toggleMenuItem.state, .on)

        // Active IME composition in Source Mode must block Cmd+/ and View menu toggle so marked text is never dropped
        let sourceTextView = host.sourceEditorView.textView
        sourceTextView.setSelectedRange(NSRange(location: 0, length: 0))
        sourceTextView.setMarkedText(
            "nihao",
            selectedRange: NSRange(location: 5, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(sourceTextView.hasMarkedText())
        XCTAssertFalse(wc.validateMenuItem(toggleMenuItem))
        XCTAssertTrue(host.performKeyEquivalent(with: cmdSlash))
        XCTAssertEqual(document.session.mode, .source)
        host.toggleSourceMode(nil)
        XCTAssertEqual(document.session.mode, .source)
        XCTAssertTrue(sourceTextView.hasMarkedText())
        sourceTextView.unmarkText()
        XCTAssertFalse(sourceTextView.hasMarkedText())
        XCTAssertTrue(wc.validateMenuItem(toggleMenuItem))

        // Edit raw Markdown in Source Mode using Setext heading + `+` list marker + inline code
        let editedRaw = "Setext Heading\n==============\n\nBody with `code`.\n\n+ kept plus item\n"
        sourceTextView.setSelectedRange(
            NSRange(location: 0, length: (sourceTextView.string as NSString).length)
        )
        sourceTextView.insertText(editedRaw, replacementRange: sourceTextView.selectedRange())
        XCTAssertEqual(document.session.sourceText, editedRaw)
        XCTAssertEqual(document.session.serializeMarkdown(), editedRaw)

        // With Reduce Motion enabled, Cmd+/ returns synchronously to Rendered Mode, re-parses, refreshes raw slices, and clears dirty flags
        host.reduceMotionOverride = true
        XCTAssertTrue(host.performKeyEquivalent(with: cmdSlash))
        XCTAssertEqual(document.session.mode, .rendered)
        XCTAssertFalse(host.lastModeTransitionUsedAnimation)
        XCTAssertEqual(host.lastModeTransitionDuration, 0)
        XCTAssertFalse(host.lastLayoutUsedAnimation)
        XCTAssertTrue(host.sourceEditorView.isHidden)
        XCTAssertFalse(host.scrollView.isHidden)
        XCTAssertFalse(document.session.hasDirtyBlocks)
        XCTAssertTrue(document.session.blocks.allSatisfy { !$0.isDirty })
        XCTAssertTrue(document.isDocumentEdited, "Unsaved Source Mode edits must remain marked edited for NSDocument")

        let renderedFlow = host.flowTextViews[0]
        XCTAssertEqual(renderedFlow.string, "Setext Heading\nBody with code.\nkept plus item")

        // Editing only the middle paragraph afterward keeps refreshed Setext heading and `+` list marker verbatim
        let bodyEnd = ("Setext Heading\nBody with code." as NSString).length
        renderedFlow.setSelectedRange(NSRange(location: bodyEnd, length: 0))
        renderedFlow.insertText("!", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(
            document.session.serializeMarkdown(),
            "Setext Heading\n==============\n\nBody with `code`.!\n\n+ kept plus item\n"
        )
    }

    func testNativeAutosaveVersionsAndCleanExternalModificationSilentlyReloadsPreservingViewport() throws {
        XCTAssertTrue(LeafDocument.autosavesInPlace)
        XCTAssertTrue(LeafDocument.preservesVersions)

        let paragraphs = (1...24).map { "Paragraph \($0) with enough body copy to make the document comfortably scrollable inside the editor canvas." }
        let original = "# Long Document\n\n" + paragraphs.joined(separator: "\n\n") + "\n"
        let fileURL = tempDirectory.appendingPathComponent("autosave-reload.md")
        try original.write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()
        defer { document.close() }

        guard let wc = document.windowControllers.first as? LeafWindowController,
              let window = wc.window else {
            return XCTFail("Expected LeafWindowController with window")
        }

        let host = wc.canvasHost
        host.frame = NSRect(x: 0, y: 0, width: 760, height: 320)
        host.layoutSubtreeIfNeeded()

        // 1. Safe autosave-in-place (`writeSafely`) writes via temp staging URL, keeps `session.documentURL`
        //    pointing at the final destination URL, clears dirty flags, and does NOT trigger false external reload.
        let flowView = host.flowTextViews[0]
        XCTAssertTrue(window.makeFirstResponder(flowView))
        flowView.setSelectedRange(NSRange(location: ("Long Document" as NSString).length, length: 0))
        flowView.insertText(" V1", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(document.session.hasDirtyBlocks)

        try document.writeSafely(
            to: fileURL,
            ofType: "net.daringfireball.markdown",
            for: .autosaveInPlaceOperation
        )
        document.updateChangeCount(.changeAutosaved)
        XCTAssertEqual(document.session.documentURL?.standardizedFileURL, fileURL.standardizedFileURL)
        XCTAssertFalse(document.session.hasDirtyBlocks)
        XCTAssertFalse(document.hasUnautosavedChanges)
        XCTAssertEqual(document.checkForExternalDocumentChange(), .noChange)
        XCTAssertFalse(document.hasExternalChangeConflict)

        // 2. Scroll down, select a non-empty range in block 6, and move first responder outside canvas;
        //    simulate external `git checkout` / atomic write while clean.
        host.reduceMotionOverride = false
        let targetScrollY: CGFloat = 180
        host.scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetScrollY))
        host.scrollView.reflectScrolledClipView(host.scrollView.contentView)
        let block6ID = document.session.blocks[6].id
        document.session.setSelection(
            DocumentSelection(
                anchor: DocumentPosition(blockID: block6ID, utf16Offset: 10),
                focus: DocumentPosition(blockID: block6ID, utf16Offset: 20)
            )
        )
        // Move focus away from the canvas to verify silent reload does NOT steal focus.
        XCTAssertTrue(window.makeFirstResponder(window))

        var updatedParagraphs = paragraphs
        updatedParagraphs[0] = "Paragraph 1 updated externally by git checkout."
        let externalMarkdown = "# Long Document V2\n\n" + updatedParagraphs.joined(separator: "\n\n") + "\n"
        try externalMarkdown.write(to: fileURL, atomically: true, encoding: .utf8)

        // Trigger NSFilePresenter callback and verify automatic debounced silent reload
        document.presentedItemDidChange()
        let reloadDeadline = Date().addingTimeInterval(1.0)
        while Date() < reloadDeadline && document.session.blocks.first?.plainText != "Long Document V2" {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }

        XCTAssertFalse(document.hasExternalChangeConflict)
        XCTAssertFalse(host.isExternalChangeBannerVisible)
        XCTAssertFalse(host.lastLayoutUsedAnimation, "Silent reload should not animate layout")
        XCTAssertTrue(window.firstResponder === window, "Silent reload must not steal focus")
        XCTAssertEqual(document.session.blocks[0].plainText, "Long Document V2")
        XCTAssertEqual(document.session.blocks[1].plainText, "Paragraph 1 updated externally by git checkout.")
        XCTAssertEqual(host.scrollView.contentView.bounds.origin.y, targetScrollY, accuracy: 2.0)
        let reloadedBlock6ID = document.session.blocks[6].id
        XCTAssertEqual(
            document.session.selection,
            DocumentSelection(
                anchor: DocumentPosition(blockID: reloadedBlock6ID, utf16Offset: 10),
                focus: DocumentPosition(blockID: reloadedBlock6ID, utf16Offset: 20)
            )
        )
        let reloadedFlow = host.flowTextViews[0]
        XCTAssertEqual(reloadedFlow.selectedRange().length, 10)

        // 3. Clean external modification while in Source Mode also silently reloads and preserves selection & mode.
        host.setEditorMode(.source, animated: false)
        host.sourceEditorView.textView.setSelectedRange(NSRange(location: 25, length: 6))
        let externalV3 = "# Long Document V3\n\n" + updatedParagraphs.joined(separator: "\n\n") + "\n"
        try externalV3.write(to: fileURL, atomically: true, encoding: .utf8)

        XCTAssertEqual(document.checkForExternalDocumentChange(), .reloadedSilently)
        XCTAssertEqual(document.session.mode, .source)
        XCTAssertEqual(host.sourceEditorView.textView.string, externalV3)
        XCTAssertEqual(host.sourceEditorView.currentSelectedRange, NSRange(location: 25, length: 6))
    }

    func testExternalModificationWithUnsavedEditsShowsNonBlockingBannerAndResolvesKeepOrReload() throws {
        let original = "# Draft\n\nOriginal paragraph.\n"
        let fileURL = tempDirectory.appendingPathComponent("conflict.md")
        try original.write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()
        defer { document.close() }

        guard let wc = document.windowControllers.first as? LeafWindowController else {
            return XCTFail("Expected LeafWindowController")
        }

        let host = wc.canvasHost
        host.reduceMotionOverride = true
        host.frame = NSRect(x: 0, y: 0, width: 760, height: 500)
        host.layoutSubtreeIfNeeded()

        // Make unsaved local edits
        let flowView = host.flowTextViews[0]
        let endOffset = (flowView.string as NSString).length
        flowView.setSelectedRange(NSRange(location: endOffset, length: 0))
        flowView.insertText(" Local edit.", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(document.isDocumentEdited)
        XCTAssertEqual(document.session.serializeMarkdown(), "# Draft\n\nOriginal paragraph. Local edit.\n")

        // External tool modifies the file on disk while document has unsaved changes
        let externalV1 = "# Draft\n\nDisk version from git checkout.\n"
        try externalV1.write(to: fileURL, atomically: true, encoding: .utf8)

        XCTAssertEqual(document.checkForExternalDocumentChange(), .conflictDetected)
        XCTAssertTrue(document.hasExternalChangeConflict)
        XCTAssertTrue(host.isExternalChangeBannerVisible)
        XCTAssertFalse(host.externalChangeBanner.isHidden)
        // Local edits must remain untouched (non-blocking conflict prompt)
        XCTAssertEqual(document.session.serializeMarkdown(), "# Draft\n\nOriginal paragraph. Local edit.\n")

        // Implicit background autosave must defer (not clobber external disk file) while conflict banner is unresolved
        let autosaveDeferredExpectation = expectation(description: "Implicit autosave deferred during conflict")
        document.autosave(withImplicitCancellability: true) { error in
            let nsError = error as NSError?
            XCTAssertEqual(nsError?.domain, NSCocoaErrorDomain)
            XCTAssertEqual(nsError?.code, NSUserCancelledError)
            autosaveDeferredExpectation.fulfill()
        }
        wait(for: [autosaveDeferredExpectation], timeout: 1.0)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), externalV1)

        // Action 1: Click "保留当前编辑" — dismisses banner, preserves local edits, acknowledges externalV1
        host.externalChangeBanner.keepButton.performClick(nil)
        XCTAssertFalse(document.hasExternalChangeConflict)
        XCTAssertFalse(host.isExternalChangeBannerVisible)
        XCTAssertTrue(document.isDocumentEdited)
        XCTAssertEqual(document.session.serializeMarkdown(), "# Draft\n\nOriginal paragraph. Local edit.\n")
        XCTAssertEqual(document.checkForExternalDocumentChange(), .noChange)

        // A newer external change on disk re-surfaces the conflict banner
        let externalV2 = "# Draft\n\nNewer disk version from collaborator.\n"
        try externalV2.write(to: fileURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(document.checkForExternalDocumentChange(), .conflictDetected)
        XCTAssertTrue(document.hasExternalChangeConflict)
        XCTAssertTrue(host.isExternalChangeBannerVisible)

        // Action 2: Click "加载磁盘版本" — loads latest disk version, clears dirty state and hides banner
        host.externalChangeBanner.reloadButton.performClick(nil)
        XCTAssertFalse(document.hasExternalChangeConflict)
        XCTAssertFalse(host.isExternalChangeBannerVisible)
        XCTAssertFalse(document.isDocumentEdited)
        XCTAssertFalse(document.session.hasDirtyBlocks)
        XCTAssertEqual(document.session.serializeMarkdown(), externalV2)
        XCTAssertEqual(host.flowTextViews[0].string, "Draft\nNewer disk version from collaborator.")
    }

    func testMouseDragSelectionShiftArrowsCmdAAndCrossBlockDeleteMergeInCanvasHost() throws {
        let original = """
        Intro alpha

        | Col A | Col B |
        | --- | --- |
        | 1 | 2 |

        ![Pic](assets/pic.png)

        ---

        Outro omega
        """ + "\n"
        let fileURL = tempDirectory.appendingPathComponent("cross-select.md")
        try original.write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()
        defer { document.close() }

        guard let wc = document.windowControllers.first as? LeafWindowController,
              let window = wc.window else {
            return XCTFail("Expected LeafWindowController with window")
        }

        let host = wc.canvasHost
        host.reduceMotionOverride = true
        window.setContentSize(NSSize(width: 820, height: 760))
        host.frame = NSRect(x: 0, y: 0, width: 820, height: 760)
        host.layoutSubtreeIfNeeded()

        XCTAssertEqual(host.flowTextViews.count, 2)
        XCTAssertEqual(host.tableBlockViews.count, 1)
        XCTAssertEqual(host.imageBlockViews.count, 1)
        XCTAssertEqual(host.thematicBreakViews.count, 1)

        let topFlow = host.flowTextViews[0]
        let tableView = host.tableBlockViews[0]
        let imageView = host.imageBlockViews[0]
        let hrView = host.thematicBreakViews[0]
        let bottomFlow = host.flowTextViews[1]

        // 1. Real mouseDown -> mouseDragged -> mouseUp from topFlow across Table, Image, HR into bottomFlow
        let startWindowPt = topFlow.convert(NSPoint(x: 24, y: topFlow.bounds.midY), to: nil)
        let endWindowPt = bottomFlow.convert(NSPoint(x: 34, y: bottomFlow.bounds.midY), to: nil)

        guard let downEvent = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: startWindowPt,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1.0
        ), let dragEvent = NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: endWindowPt,
            modifierFlags: [],
            timestamp: 0.02,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1.0
        ), let upEvent = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: endWindowPt,
            modifierFlags: [],
            timestamp: 0.04,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 0.0
        ) else {
            return XCTFail("Expected synthetic mouse events")
        }

        topFlow.mouseDown(with: downEvent)
        topFlow.mouseDragged(with: dragEvent)
        topFlow.mouseUp(with: upEvent)

        XCTAssertTrue(document.session.hasCrossBlockSelection)
        XCTAssertNotNil(topFlow.crossBlockSelectedRange)
        XCTAssertTrue(tableView.isCrossBlockSelected)
        XCTAssertTrue(imageView.isCrossBlockSelected)
        XCTAssertTrue(hrView.isCrossBlockSelected)
        XCTAssertNotNil(bottomFlow.crossBlockSelectedRange)
        XCTAssertNotNil(topFlow.textLayoutManager, "Cross-block selection must stay on TextKit 2")

        // 2. Dragging inside a single Table cell stays in cell selection; dragging outside promotes to whole-table highlight
        guard let headerCell = tableView.cellView(at: TableCellCoordinate(row: 0, column: 0)) else {
            return XCTFail("Expected table header cell")
        }
        let cellStartDocPt = host.documentPoint(from: NSPoint(x: 10, y: headerCell.bounds.midY), in: headerCell)
        let cellInsideDocPt = host.documentPoint(from: NSPoint(x: 36, y: headerCell.bounds.midY), in: headerCell)
        let outsideTableDocPt = host.documentPoint(from: NSPoint(x: 24, y: bottomFlow.bounds.midY), in: bottomFlow)

        host.beginDragSelection(atDocumentPoint: cellStartDocPt)
        host.updateDragSelection(toDocumentPoint: cellInsideDocPt)
        XCTAssertFalse(tableView.isCrossBlockSelected)
        XCTAssertNotNil(document.session.activeTableCellSelection)

        host.updateDragSelection(toDocumentPoint: outsideTableDocPt)
        XCTAssertTrue(tableView.isCrossBlockSelected)
        XCTAssertNil(document.session.activeTableCellSelection)
        XCTAssertTrue(imageView.isCrossBlockSelected)
        XCTAssertTrue(hrView.isCrossBlockSelected)
        XCTAssertNotNil(bottomFlow.crossBlockSelectedRange)
        _ = host.endDragSelection()

        // 3. Shift+Down from topFlow crosses into Table and Image; Cmd+A selects whole Document
        XCTAssertTrue(window.makeFirstResponder(topFlow))
        topFlow.setSelectedRange(NSRange(location: 6, length: 0)) // "Intro |alpha"
        topFlow.moveDownAndModifySelection(nil)
        XCTAssertTrue(document.session.hasCrossBlockSelection)
        XCTAssertTrue(tableView.isCrossBlockSelected)
        XCTAssertFalse(imageView.isCrossBlockSelected)

        // Cmd+A via performKeyEquivalent selects entire Document
        guard let cmdA = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "a",
            charactersIgnoringModifiers: "a",
            isARepeat: false,
            keyCode: 0
        ) else {
            return XCTFail("Expected synthetic Cmd+A NSEvent")
        }
        XCTAssertTrue(host.performKeyEquivalent(with: cmdA))
        XCTAssertEqual(topFlow.crossBlockSelectedRange, 0..<("Intro alpha" as NSString).length)
        XCTAssertTrue(tableView.isCrossBlockSelected)
        XCTAssertTrue(imageView.isCrossBlockSelected)
        XCTAssertTrue(hrView.isCrossBlockSelected)
        XCTAssertEqual(bottomFlow.crossBlockSelectedRange, 0..<("Outro omega" as NSString).length)

        // 4. Selecting from "Intro |alpha" to "Outro |omega" and pressing Backspace deletes Heavy Blocks & merges into 1 Flow Segment
        let introID = document.session.blocks[0].id
        let outroID = document.session.blocks[4].id
        document.session.setSelection(
            DocumentSelection(
                anchor: DocumentPosition(blockID: introID, utf16Offset: 6),
                focus: DocumentPosition(blockID: outroID, utf16Offset: 6)
            )
        )
        host.applySessionSelectionToRenderedViews(makeFirstResponder: true)
        (window.firstResponder as? NSResponder)?.deleteBackward(nil)

        XCTAssertEqual(host.flowTextViews.count, 1)
        XCTAssertEqual(host.tableBlockViews.count, 0)
        XCTAssertEqual(host.imageBlockViews.count, 0)
        XCTAssertEqual(host.thematicBreakViews.count, 0)
        XCTAssertEqual(host.flowTextViews[0].string, "Intro omega")
        XCTAssertEqual(document.session.serializeMarkdown(), "Intro omega\n")
        XCTAssertTrue(window.firstResponder === host.flowTextViews[0])
    }

    func testGlobalUndoRedoRestoresCrossBlockDeletionTableFocusAndEditedState() throws {
        let original = """
        First block

        | H1 | H2 |
        | --- | --- |
        | A | B |

        Second block
        """ + "\n"
        let fileURL = tempDirectory.appendingPathComponent("global-undo.md")
        try original.write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()
        defer { document.close() }

        guard let wc = document.windowControllers.first as? LeafWindowController,
              let window = wc.window else {
            return XCTFail("Expected LeafWindowController with window")
        }

        let host = wc.canvasHost
        host.reduceMotionOverride = true
        window.setContentSize(NSSize(width: 820, height: 700))
        host.frame = NSRect(x: 0, y: 0, width: 820, height: 700)
        host.layoutSubtreeIfNeeded()

        let undoItem = NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        XCTAssertFalse(wc.validateMenuItem(undoItem))
        XCTAssertFalse(wc.validateMenuItem(redoItem))

        guard let cmdZ = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "z",
            charactersIgnoringModifiers: "z",
            isARepeat: false,
            keyCode: 6
        ), let cmdShiftZ = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "Z",
            charactersIgnoringModifiers: "z",
            isARepeat: false,
            keyCode: 6
        ) else {
            return XCTFail("Expected synthetic Undo/Redo key events")
        }

        // Step 1: Edit table cell (1, 0) ("A" -> "A1")
        let tableView = host.tableBlockViews[0]
        let cell10 = TableCellCoordinate(row: 1, column: 0)
        tableView.focusCell(at: cell10, utf16Offset: 1)
        tableView.cellView(at: cell10)?.insertText("1", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(tableView.cellView(at: cell10)?.string, "A1")
        XCTAssertTrue(document.isDocumentEdited)
        XCTAssertTrue(wc.validateMenuItem(undoItem))

        // Step 2: Drag across First block -> Table -> Second block and delete (merges into 1 Flow Segment)
        let topFlow = host.flowTextViews[0]
        let bottomFlow = host.flowTextViews[1]
        let startPt = host.documentPoint(from: NSPoint(x: 0, y: topFlow.bounds.midY), in: topFlow)
        let endPt = host.documentPoint(from: NSPoint(x: 500, y: bottomFlow.bounds.midY), in: bottomFlow)
        host.beginDragSelection(atDocumentPoint: startPt)
        host.updateDragSelection(toDocumentPoint: endPt)
        _ = host.endDragSelection()
        XCTAssertTrue(document.session.hasCrossBlockSelection)
        XCTAssertTrue(tableView.isCrossBlockSelected)

        host.deleteCrossBlockSelection()
        XCTAssertEqual(host.flowTextViews.count, 1)
        XCTAssertEqual(host.tableBlockViews.count, 0)
        XCTAssertEqual(host.flowTextViews[0].string, "")

        // Cmd+Z #1: Restores Table + both Flow Segments + pre-deletion cross-block highlight + canvas focus!
        XCTAssertTrue(host.performKeyEquivalent(with: cmdZ))
        XCTAssertEqual(host.flowTextViews.count, 2)
        XCTAssertEqual(host.tableBlockViews.count, 1)
        XCTAssertTrue(document.session.hasCrossBlockSelection)
        XCTAssertTrue(host.tableBlockViews[0].isCrossBlockSelected)
        XCTAssertTrue((window.firstResponder as? NSView)?.isDescendant(of: host) == true)
        XCTAssertTrue(wc.validateMenuItem(redoItem))

        // Cmd+Z #2: Undoes table cell edit ("A1" -> "A"), restores focus right into table cell (1, 0), and clears edited state!
        XCTAssertTrue(host.performKeyEquivalent(with: cmdZ))
        XCTAssertEqual(host.tableBlockViews[0].cellView(at: cell10)?.string, "A")
        XCTAssertTrue(window.firstResponder === host.tableBlockViews[0].cellView(at: cell10))
        XCTAssertEqual(document.session.serializeMarkdown(), original)
        XCTAssertFalse(document.session.hasDirtyBlocks)
        XCTAssertFalse(document.isDocumentEdited)
        XCTAssertFalse(wc.validateMenuItem(undoItem))

        // Active IME composition blocks Cmd+Shift+Z (Redo)
        let activeCellView = host.tableBlockViews[0].cellView(at: cell10)
        activeCellView?.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(wc.validateMenuItem(redoItem))
        XCTAssertTrue(host.performKeyEquivalent(with: cmdShiftZ))
        XCTAssertEqual(document.session.serializeMarkdown(), original)
        activeCellView?.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))

        // Cmd+Shift+Z #1 & #2: Re-applies cell edit and cross-block deletion cleanly
        XCTAssertTrue(host.performKeyEquivalent(with: cmdShiftZ))
        XCTAssertEqual(host.tableBlockViews[0].cellView(at: cell10)?.string, "A1")
        XCTAssertTrue(document.isDocumentEdited)

        XCTAssertTrue(host.performKeyEquivalent(with: cmdShiftZ))
        XCTAssertEqual(host.flowTextViews.count, 1)
        XCTAssertEqual(host.tableBlockViews.count, 0)
        XCTAssertEqual(host.flowTextViews[0].string, "")
    }

    func testIntraSegmentNativeSelectionTableRow0ShiftDownMarginExitCodeCaretAndIMEOverCrossBlock() throws {
        let original = """
        # Heading

        Paragraph body

        | H1 | H2 |
        | --- | --- |
        | A | B |

        ```swift
        let x = 1
        ```

        Tail paragraph
        """ + "\n"
        let fileURL = tempDirectory.appendingPathComponent("edge-cases.md")
        try original.write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()
        defer { document.close() }

        guard let wc = document.windowControllers.first as? LeafWindowController,
              let window = wc.window else {
            return XCTFail("Expected LeafWindowController with window")
        }

        let host = wc.canvasHost
        host.reduceMotionOverride = true
        window.setContentSize(NSSize(width: 820, height: 760))
        host.frame = NSRect(x: 0, y: 0, width: 820, height: 760)
        host.layoutSubtreeIfNeeded()

        // 1. Multi-block selection inside ONE Flow Segment stays on native TextKit 2 (no custom overlay)
        let topFlow = host.flowTextViews[0]
        XCTAssertTrue(window.makeFirstResponder(topFlow))
        topFlow.setSelectedRange(NSRange(location: 2, length: 12)) // spans Heading into Paragraph body
        XCTAssertFalse(document.session.usesCanvasCrossSegmentHighlight)
        XCTAssertNil(topFlow.crossBlockSelectedRange)
        XCTAssertEqual(topFlow.selectedRange().length, 12)

        // Pressing Return over intra-segment selection undoes in ONE step
        topFlow.insertNewline(nil)
        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(document.session.blocks[0].plainText, "Heading")
        XCTAssertEqual(document.session.blocks[1].plainText, "Paragraph body")
        XCTAssertFalse(document.session.canUndo)

        // 2. Shift+Down from Table header row (row 0) promotes to whole-table + CodeBlock
        let tableView = host.tableBlockViews[0]
        let row0Cell = try XCTUnwrap(tableView.cellView(at: TableCellCoordinate(row: 0, column: 0)))
        tableView.focusCell(at: TableCellCoordinate(row: 0, column: 0), utf16Offset: 2)
        row0Cell.moveDownAndModifySelection(nil)
        XCTAssertTrue(tableView.isCrossBlockSelected)
        XCTAssertNil(document.session.activeTableCellSelection)

        // 3. Dragging out of Table into horizontal left margin promotes to whole-table selection
        let cellDocPt = host.documentPoint(from: NSPoint(x: 10, y: row0Cell.bounds.midY), in: row0Cell)
        let leftMarginDocPt = NSPoint(x: 4, y: tableView.frame.midY)
        host.beginDragSelection(atDocumentPoint: cellDocPt)
        XCTAssertFalse(tableView.isCrossBlockSelected)
        host.updateDragSelection(toDocumentPoint: leftMarginDocPt)
        XCTAssertTrue(tableView.isCrossBlockSelected)
        XCTAssertNil(document.session.activeTableCellSelection)
        _ = host.endDragSelection()

        // 4. Selecting [Tail paragraph -> CodeBlock] focuses CodeBlock; IME commit replaces cross-segment selection and restores exact CodeBlock caret
        let codeView = host.codeBlockViews[0]
        let codeID = document.session.blocks[3].id
        let tailID = document.session.blocks[4].id
        document.session.setSelection(
            DocumentSelection(
                anchor: DocumentPosition(blockID: tailID, utf16Offset: 5),   // "Tail |paragraph"
                focus: DocumentPosition(blockID: codeID, utf16Offset: 4)     // "let |x = 1"
            )
        )
        host.applySessionSelectionToRenderedViews(makeFirstResponder: true)
        XCTAssertTrue(window.firstResponder === codeView.codeTextView)

        // Commit IME text over cross-segment selection while CodeEditorTextView has marked text
        codeView.codeTextView.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(codeView.codeTextView.hasMarkedText(), "Expected marked text after setMarkedText")
        XCTAssertTrue(document.session.usesCanvasCrossSegmentHighlight, "Expected cross-segment selection preserved during setMarkedText")
        XCTAssertEqual(document.session.blocks[3].plainText, "let x = 1", "setMarkedText must not commit into session")
        codeView.codeTextView.insertText("y = 2", replacementRange: codeView.codeTextView.markedRange())
        XCTAssertEqual(document.session.blocks[3].plainText, "let y = 2")
        XCTAssertEqual(document.session.blocks[4].plainText, "paragraph")
        XCTAssertEqual(codeView.codeTextView.selectedRange(), NSRange(location: 9, length: 0))
    }

    // MARK: - Clipboard Interop (Dual-Format Copy/Cut, Smart Markdown/HTML Paste, Cmd+Shift+V Plain Text)

    func testClipboardDualFormatCopyCutSmartPasteAndCommandShiftVPlainText() throws {
        let original = """
        #   标题 *重点*  ###

        正文含 **粗体** 与 [文档](https://leaf.app)。

        | 列1 | 列2 |
        | --- | ---: |
        | A | `42` |

        尾部段落
        """ + "\n"
        let fileURL = tempDirectory.appendingPathComponent("clipboard-interop.md")
        try original.write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()
        defer { document.close() }

        guard let wc = document.windowControllers.first as? LeafWindowController,
              let window = wc.window else {
            return XCTFail("Expected LeafWindowController with window")
        }

        let host = wc.canvasHost
        host.reduceMotionOverride = true
        window.setContentSize(NSSize(width: 820, height: 760))
        host.frame = NSRect(x: 0, y: 0, width: 820, height: 760)
        host.layoutSubtreeIfNeeded()

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        host.clipboardPasteboard = pb

        // 1. Single-segment selection Cmd+C writes BOTH public.utf8-plain-text (canonical Markdown) and public.html (UTF-8 HTML)
        let topFlow = host.flowTextViews[0]
        XCTAssertTrue(window.makeFirstResponder(topFlow))
        let topNS = topFlow.string as NSString
        let boldRange = topNS.range(of: "粗体")
        topFlow.setSelectedRange(boldRange)

        let copyItem = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        XCTAssertTrue(wc.validateMenuItem(copyItem))
        topFlow.copy(nil)

        XCTAssertEqual(pb.string(forType: .string), "**粗体**")
        let copiedHTML = try XCTUnwrap(pb.string(forType: .html))
        XCTAssertTrue(copiedHTML.contains("<meta charset=\"utf-8\">"))
        XCTAssertTrue(copiedHTML.contains("<strong>粗体</strong>"))

        // Verify macOS NSAttributedString HTML reader decodes UTF-8 CJK without mojibake
        let htmlData = try XCTUnwrap(copiedHTML.data(using: .utf8))
        let parsedAttr = try NSAttributedString(
            data: htmlData,
            options: [.documentType: NSAttributedString.DocumentType.html],
            documentAttributes: nil
        )
        XCTAssertEqual(parsedAttr.string, "粗体")

        // 2. Cross-segment Cmd+A + Cmd+C exports full canonical Markdown + HTML spanning Flow Segments and Table,
        //    and FlowTextView.validateUserInterfaceItem keeps Copy/Cut enabled even when native selectedRange is collapsed.
        host.selectAllDocument()
        let cutItem = NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        XCTAssertEqual(topFlow.selectedRange().length, 0)
        XCTAssertTrue(topFlow.validateUserInterfaceItem(copyItem))
        XCTAssertTrue(topFlow.validateUserInterfaceItem(cutItem))
        host.copy(nil)
        let fullMD = try XCTUnwrap(pb.string(forType: .string))
        let fullHTML = try XCTUnwrap(pb.string(forType: .html))
        XCTAssertTrue(fullMD.contains("# 标题 *重点*"))
        XCTAssertFalse(fullMD.contains("###"))
        XCTAssertTrue(fullMD.contains("| 列1 | 列2 |"))
        XCTAssertTrue(fullHTML.contains("<h1>标题 <em>重点</em></h1>"))
        XCTAssertTrue(fullHTML.contains("<table>"))

        // 3. Cross-segment Cmd+X cuts selection, updates canvas, and single Cmd+Z restores exact document & edited state
        host.cut(nil)
        XCTAssertEqual(host.canvasItems.count, 1)
        XCTAssertEqual(host.tableBlockViews.count, 0)
        XCTAssertTrue(document.isDocumentEdited)

        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(document.session.serializeMarkdown(), original)
        XCTAssertEqual(host.canvasItems.count, 3)
        XCTAssertEqual(host.tableBlockViews.count, 1)
        XCTAssertFalse(document.isDocumentEdited)

        // 4. Smart Cmd+V with web HTML + .tiff preview prefers sanitized HTML over flattened preview image,
        //    and splits Flow Segments with mounted Heavy Blocks; CodeEditorTextView validates HTML-only paste too.
        let tailFlow = host.flowTextViews[1]
        XCTAssertTrue(window.makeFirstResponder(tailFlow))
        tailFlow.setSelectedRange(NSRange(location: (tailFlow.string as NSString).length, length: 0))

        let previewPNG = try makeTestPNGData(width: 64, height: 64, color: (0.2, 0.4, 0.8))
        pb.clearContents()
        pb.declareTypes([.png, .string, .html], owner: nil)
        pb.setData(previewPNG, forType: .png)
        pb.setString("网页标题\n代码片段", forType: .string)
        pb.setString(
            """
            <meta charset="utf-8"><script>alert(1)</script>
            <h2 style="color:red">网页标题</h2>
            <pre><code class="language-swift">let v = 1</code></pre>
            """,
            forType: .html
        )
        tailFlow.paste(nil)

        XCTAssertEqual(host.imageBlockViews.count, 0, "HTML+text paste must not be hijacked by preview image data")
        XCTAssertEqual(host.codeBlockViews.count, 1)
        XCTAssertEqual(host.codeBlockViews[0].language, "swift")
        XCTAssertEqual(host.codeBlockViews[0].codeTextView.string, "let v = 1")
        XCTAssertFalse(document.session.serializeMarkdown().contains("alert"))
        XCTAssertTrue(document.isDocumentEdited)

        // HTML-only pasteboard validates Paste as enabled inside non-rich CodeEditorTextView
        let pasteItem = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        pb.clearContents()
        pb.declareTypes([.html], owner: nil)
        pb.setString("<pre><code>let w = 2</code></pre>", forType: .html)
        XCTAssertTrue(host.codeBlockViews[0].codeTextView.validateUserInterfaceItem(pasteItem))

        // Single Undo removes the pasted HTML blocks cleanly
        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(host.codeBlockViews.count, 0)
        XCTAssertEqual(document.session.serializeMarkdown(), original)
        XCTAssertFalse(document.isDocumentEdited)

        // 5. Explicit Cmd+Shift+V via performKeyEquivalent forces literal plain-text paste (no Markdown/HTML parsing)
        let freshTailFlow = host.flowTextViews[1]
        XCTAssertTrue(window.makeFirstResponder(freshTailFlow))
        freshTailFlow.setSelectedRange(NSRange(location: (freshTailFlow.string as NSString).length, length: 0))

        pb.clearContents()
        pb.declareTypes([.string, .html], owner: nil)
        pb.setString(" **字面量**\n# 非标题", forType: .string)
        pb.setString("<h1>不应被解析</h1><p><strong>粗体</strong></p>", forType: .html)

        let pastePlainItem = NSMenuItem(
            title: "Paste as Plain Text",
            action: #selector(NSTextView.pasteAsPlainText(_:)),
            keyEquivalent: "V"
        )
        XCTAssertTrue(wc.validateMenuItem(pastePlainItem))

        let cmdShiftV = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "V",
            charactersIgnoringModifiers: "v",
            isARepeat: false,
            keyCode: 9
        ))
        XCTAssertTrue(host.performKeyEquivalent(with: cmdShiftV))
        XCTAssertEqual(document.session.blocks.last?.kind, .paragraph)
        XCTAssertEqual(document.session.blocks.last?.runs, [InlineRun(text: "# 非标题")])
        XCTAssertEqual(document.session.blocks[document.session.blocks.count - 2].runs, [InlineRun(text: "尾部段落 **字面量**")])

        // Single Undo restores exact original document
        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(document.session.serializeMarkdown(), original)
        XCTAssertFalse(document.isDocumentEdited)
    }

    func testSidebarStartsCollapsedTogglesWith150msAnimationRespectsReduceMotionAndSwitchesTabs() throws {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "# Title\n\nBody text.\n")

        let coordinator = WorkspaceCoordinator()
        let wc = LeafWindowController(
            session: session,
            workspaceCoordinator: coordinator,
            onUserEdit: {}
        )
        let window = try XCTUnwrap(wc.window)
        window.layoutIfNeeded()

        // Canvas-first: no persistent NSToolbar and sidebar collapsed by default.
        XCTAssertNil(window.toolbar)
        XCTAssertFalse(wc.isSidebarVisible)

        // Toggle via sidebar button with animations enabled -> 150ms spring transition.
        wc.reduceMotionOverride = false
        wc.sidebarToggleButton.performClick(nil)
        XCTAssertTrue(wc.isSidebarVisible)
        XCTAssertTrue(wc.lastSidebarTransitionUsedAnimation)
        XCTAssertEqual(wc.lastSidebarTransitionDuration, 0.15, accuracy: 0.001)

        // Menu validation reflects open state and active tab.
        let toggleItem = NSMenuItem(
            title: "Show Sidebar",
            action: #selector(LeafWindowController.toggleSidebar(_:)),
            keyEquivalent: "s"
        )
        XCTAssertTrue(wc.validateMenuItem(toggleItem))
        XCTAssertEqual(toggleItem.title, "Hide Sidebar")

        // Keyboard shortcut Cmd+Control+2 switches to Outline tab; Cmd+Control+1 switches back to Files.
        let cmdCtrl2 = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .control],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "2",
            charactersIgnoringModifiers: "2",
            isARepeat: false,
            keyCode: 19
        ))
        XCTAssertTrue(window.contentView?.performKeyEquivalent(with: cmdCtrl2) == true)
        XCTAssertEqual(wc.sidebarModel.activeTab, .outline)

        let cmdCtrl1 = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .control],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "1",
            charactersIgnoringModifiers: "1",
            isARepeat: false,
            keyCode: 18
        ))
        XCTAssertTrue(window.contentView?.performKeyEquivalent(with: cmdCtrl1) == true)
        XCTAssertEqual(wc.sidebarModel.activeTab, .workspace)

        // Reduce Motion disables transition animation when collapsing via Cmd+Control+S.
        wc.reduceMotionOverride = true
        let cmdCtrlS = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .control],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "s",
            charactersIgnoringModifiers: "s",
            isARepeat: false,
            keyCode: 1
        ))
        XCTAssertTrue(window.contentView?.performKeyEquivalent(with: cmdCtrlS) == true)
        XCTAssertFalse(wc.isSidebarVisible)
        XCTAssertFalse(wc.lastSidebarTransitionUsedAnimation)
        XCTAssertEqual(wc.lastSidebarTransitionDuration, 0)
        wc.close()
    }

    func testWorkspaceWatcherDetectsFileCreatedBeforeStreamStarts() async throws {
        let queue = DispatchQueue(label: "app.leaf.tests.delayed-watcher")
        let watcher = WorkspaceDirectoryWatcher(queue: queue)
        defer { watcher.stop() }
        let changed = XCTestExpectation(description: "Creation during watcher startup")
        queue.suspend()
        do {
            defer { queue.resume() }
            watcher.watch(rootURL: tempDirectory) { changed.fulfill() }
            let file = tempDirectory.appendingPathComponent("created-at-open.md")
            try "# Created\n".write(to: file, atomically: true, encoding: .utf8)
            // Simulate a busy utility queue so the write is already in the FSEvents journal.
            try await Task.sleep(for: .milliseconds(300))
        }
        let result = await XCTWaiter.fulfillment(of: [changed], timeout: 3)
        XCTAssertEqual(result, .completed)
    }

    func testWorkspaceTreeFiltersMarkdownSupportsExpandSwitchAndWatchesFileCreationAndDeletion() async throws {
        let workspaceDir = tempDirectory.appendingPathComponent("MyWorkspace", isDirectory: true)
        let notesDir = workspaceDir.appendingPathComponent("Notes", isDirectory: true)
        let nestedDir = notesDir.appendingPathComponent("Deep", isDirectory: true)
        let assetsDir = workspaceDir.appendingPathComponent("assets", isDirectory: true)
        let hiddenDir = workspaceDir.appendingPathComponent(".git", isDirectory: true)

        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: hiddenDir, withIntermediateDirectories: true)

        let readmeURL = workspaceDir.appendingPathComponent("README.md")
        let guideURL = notesDir.appendingPathComponent("guide.md")
        let deepDocURL = nestedDir.appendingPathComponent("spec.markdown")
        let ignoredImageURL = assetsDir.appendingPathComponent("hero.png")
        let ignoredTxtURL = workspaceDir.appendingPathComponent("scratch.txt")
        let hiddenMDURL = workspaceDir.appendingPathComponent(".secret.md")
        let gitMDURL = hiddenDir.appendingPathComponent("COMMIT.md")

        try "# Readme\n".write(to: readmeURL, atomically: true, encoding: .utf8)
        try "# Guide\n".write(to: guideURL, atomically: true, encoding: .utf8)
        try "# Spec\n".write(to: deepDocURL, atomically: true, encoding: .utf8)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: ignoredImageURL)
        try "plain".write(to: ignoredTxtURL, atomically: true, encoding: .utf8)
        try "# Hidden\n".write(to: hiddenMDURL, atomically: true, encoding: .utf8)
        try "# Git\n".write(to: gitMDURL, atomically: true, encoding: .utf8)

        let session = EditorSession(assetStore: FileSystemAssetStore(), documentURL: deepDocURL)
        session.load(markdown: "# Spec\n", documentURL: deepDocURL)

        let coordinator = WorkspaceCoordinator()
        let wc = LeafWindowController(
            session: session,
            documentURL: deepDocURL,
            workspaceCoordinator: coordinator,
            onUserEdit: {}
        )
        defer { wc.close() }
        wc.reduceMotionOverride = true

        wc.openWorkspace(url: workspaceDir, revealSidebar: true, animated: false)

        XCTAssertTrue(wc.isSidebarVisible)
        XCTAssertEqual(wc.sidebarModel.activeTab, .workspace)
        XCTAssertEqual(
            session.workspaceURL.map { WorkspaceDirectoryScanner.canonicalURL($0) },
            WorkspaceDirectoryScanner.canonicalURL(workspaceDir)
        )

        // New untitled windows must remain canvas-first (collapsed sidebar, no forced workspace).
        let untitledSession = EditorSession(assetStore: InMemoryAssetStore())
        let untitledWC = LeafWindowController(
            session: untitledSession,
            documentURL: nil,
            workspaceCoordinator: coordinator,
            onUserEdit: {}
        )
        defer { untitledWC.close() }
        untitledWC.restoreWorkspacePresentationIfApplicable(for: nil)
        XCTAssertFalse(untitledWC.isSidebarVisible)
        XCTAssertNil(untitledWC.sidebarModel.workspaceStore.rootURL)

        // Tree contains only Markdown files & folders containing Markdown (assets/, .git/, .secret.md, scratch.txt excluded).
        let store = wc.sidebarModel.workspaceStore
        XCTAssertEqual(store.nodes.map(\.name), ["Notes", "README.md"])
        XCTAssertTrue(store.nodes[0].isFolder)
        XCTAssertEqual(store.nodes[0].children.map(\.name), ["Deep", "guide.md"])
        XCTAssertEqual(store.nodes[0].children[0].children.map(\.name), ["spec.markdown"])

        // Ancestors of active document auto-expanded; toggling collapses and re-expands cleanly.
        XCTAssertTrue(store.isFolderExpanded(notesDir))
        XCTAssertTrue(store.isFolderExpanded(nestedDir))
        store.toggleFolderExpanded(notesDir)
        XCTAssertFalse(store.isFolderExpanded(notesDir))
        store.toggleFolderExpanded(notesDir)
        XCTAssertTrue(store.isFolderExpanded(notesDir))

        // Active document highlight and quick document switching callback.
        XCTAssertTrue(wc.sidebarModel.isActiveDocument(deepDocURL))
        XCTAssertFalse(wc.sidebarModel.isActiveDocument(guideURL))

        var openedURLs: [URL] = []
        wc.onOpenDocumentURL = { url in
            openedURLs.append(url)
        }
        wc.sidebarModel.selectDocument(at: guideURL)
        XCTAssertEqual(openedURLs, [WorkspaceDirectoryScanner.canonicalURL(guideURL)])

        // Live FSEvents detection: adding a new .md file in a nested folder refreshes the tree automatically.
        let addedDocURL = notesDir.appendingPathComponent("alpha.md")
        try "# Alpha\n".write(to: addedDocURL, atomically: true, encoding: .utf8)

        let addedDetected = await waitUntil(timeoutSeconds: 3.0) {
            store.nodes.first(where: { $0.name == "Notes" })?.children.contains(where: { $0.name == "alpha.md" }) == true
        }
        XCTAssertTrue(addedDetected, "Workspace watcher should detect newly created Markdown document")

        // Live FSEvents detection: deleting a .md file removes it from the tree automatically.
        try FileManager.default.removeItem(at: addedDocURL)

        let deletedDetected = await waitUntil(timeoutSeconds: 3.0) {
            store.nodes.first(where: { $0.name == "Notes" })?.children.contains(where: { $0.name == "alpha.md" }) == false
        }
        XCTAssertTrue(deletedDetected, "Workspace watcher should detect deleted Markdown document")
    }

    func testLiveOutlineSyncsEditsSmoothScrollsToHeadingFocusesCaretAndTracksReadingScroll() throws {
        var lines: [String] = []
        lines.append("# Chapter One")
        for i in 1...18 {
            lines.append("")
            lines.append("Chapter one filler paragraph number \(i) with enough text to push subsequent chapters below the viewport.")
        }
        lines.append("")
        lines.append("## Chapter Two")
        for i in 1...18 {
            lines.append("")
            lines.append("Chapter two filler paragraph number \(i) extending the scrollable canvas height cleanly.")
        }
        lines.append("")
        lines.append("### Chapter Three")
        for i in 1...12 {
            lines.append("")
            lines.append("Chapter three closing paragraph \(i).")
        }
        let markdown = lines.joined(separator: "\n") + "\n"

        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: markdown)

        let coordinator = WorkspaceCoordinator()
        let wc = LeafWindowController(
            session: session,
            workspaceCoordinator: coordinator,
            onUserEdit: {}
        )
        defer { wc.close() }
        let window = try XCTUnwrap(wc.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 880, height: 520), display: true)
        window.layoutIfNeeded()
        wc.canvasHost.layoutSubtreeIfNeeded()

        // Initial outline populated immediately with 3 headings.
        XCTAssertEqual(wc.sidebarModel.outline.items.map(\.title), ["Chapter One", "Chapter Two", "Chapter Three"])
        XCTAssertEqual(wc.sidebarModel.outline.items.map(\.depth), [0, 1, 2])

        // 1. Live update: editing first heading updates sidebar Outline immediately.
        let flowView = try XCTUnwrap(wc.canvasHost.flowTextViews.first)
        XCTAssertTrue(window.makeFirstResponder(flowView))
        flowView.setSelectedRange(NSRange(location: 11, length: 0))
        flowView.insertText(" Revised", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(wc.sidebarModel.outline.items.map(\.title), ["Chapter One Revised", "Chapter Two", "Chapter Three"])

        // 2. Clicking Chapter Two in Outline scrolls canvas smoothly, moves caret to heading start, and highlights it.
        wc.reduceMotionOverride = true
        wc.canvasHost.reduceMotionOverride = true
        let chapterTwoItem = wc.sidebarModel.outline.items[1]
        let chapterTwoY = try XCTUnwrap(wc.canvasHost.headingVerticalOffset(for: chapterTwoItem.id))
        XCTAssertGreaterThan(chapterTwoY, 300)

        wc.sidebarModel.selectOutlineItem(chapterTwoItem)
        XCTAssertFalse(wc.canvasHost.lastOutlineScrollUsedAnimation)
        XCTAssertEqual(wc.canvasHost.lastOutlineScrollDuration, 0)
        XCTAssertEqual(
            session.selection,
            .collapsed(at: DocumentPosition(blockID: chapterTwoItem.id, utf16Offset: 0))
        )
        XCTAssertEqual(wc.sidebarModel.activeOutlineHeadingID, chapterTwoItem.id)
        XCTAssertGreaterThan(wc.canvasHost.scrollView.contentView.bounds.minY, 150)

        // With Reduce Motion off, outline jump uses 150ms smooth scroll animation.
        wc.reduceMotionOverride = false
        wc.canvasHost.reduceMotionOverride = false
        let chapterThreeItem = wc.sidebarModel.outline.items[2]
        wc.sidebarModel.selectOutlineItem(chapterThreeItem)
        XCTAssertTrue(wc.canvasHost.lastOutlineScrollUsedAnimation)
        XCTAssertEqual(wc.canvasHost.lastOutlineScrollDuration, 0.15, accuracy: 0.001)
        XCTAssertEqual(
            session.selection,
            .collapsed(at: DocumentPosition(blockID: chapterThreeItem.id, utf16Offset: 0))
        )
        XCTAssertEqual(wc.sidebarModel.activeOutlineHeadingID, chapterThreeItem.id)

        // 3. Reading scroll updates active section highlight automatically.
        wc.canvasHost.reduceMotionOverride = true
        wc.canvasHost.scrollToOutlineItem(blockID: wc.sidebarModel.outline.items[0].id, animated: false)
        XCTAssertEqual(wc.sidebarModel.activeOutlineHeadingID, wc.sidebarModel.outline.items[0].id)

        let targetReadY = chapterTwoY - 10
        wc.canvasHost.scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetReadY))
        wc.canvasHost.scrollView.reflectScrolledClipView(wc.canvasHost.scrollView.contentView)
        XCTAssertEqual(wc.sidebarModel.activeOutlineHeadingID, chapterTwoItem.id)

        // Scrolling all the way to the bottom highlights the final heading.
        let maxY = max(0, wc.canvasHost.documentContainer.frame.height - wc.canvasHost.scrollView.contentSize.height)
        wc.canvasHost.scrollView.contentView.scroll(to: NSPoint(x: 0, y: maxY))
        wc.canvasHost.scrollView.reflectScrolledClipView(wc.canvasHost.scrollView.contentView)
        XCTAssertEqual(wc.sidebarModel.activeOutlineHeadingID, chapterThreeItem.id)

        // 4. Outline navigation and reading-scroll highlight also work in Source Mode,
        //    and empty Source Mode documents never crash when scrolling.
        wc.canvasHost.setEditorMode(.source, animated: false)
        let sourceChapterTwo = wc.sidebarModel.outline.items[1]
        let sourceChapterThree = wc.sidebarModel.outline.items[2]
        wc.sidebarModel.selectOutlineItem(sourceChapterTwo)
        let expectedOffset = (session.sourceText as NSString).range(of: "## Chapter Two").location
        XCTAssertEqual(wc.canvasHost.sourceEditorView.currentSelectedRange.location, expectedOffset)

        // Source Mode reading scroll to bottom updates active section to Chapter Three.
        let srcTextView = wc.canvasHost.sourceEditorView.textView
        let srcScroll = wc.canvasHost.sourceEditorView.scrollView
        let srcMaxY = max(0, srcTextView.frame.height - srcScroll.contentSize.height)
        srcScroll.contentView.scroll(to: NSPoint(x: 0, y: srcMaxY))
        srcScroll.reflectScrolledClipView(srcScroll.contentView)
        XCTAssertEqual(wc.sidebarModel.activeOutlineHeadingID, sourceChapterThree.id)

        // Empty Source Mode scroll safety check (must not throw NSRangeException).
        wc.canvasHost.sourceEditorView.loadSourceText("", preservingScrollAndSelection: false)
        wc.canvasHost.sourceEditorView.scrollToUTF16Offset(0, animated: false)
    }

    func testFindBarShortcutsHighlightsWrapNavigationScrollAndEscFocusRestoration() throws {
        var lines: [String] = []
        lines.append("# Needle Intro")
        lines.append("")
        lines.append("First needle and NEEDLE in leading prose.")
        for i in 1...14 {
            lines.append("")
            lines.append("Spacer paragraph \(i) pushing heavy blocks and lower prose below the viewport.")
        }
        lines.append("")
        lines.append("| Column | Notes |")
        lines.append("| --- | --- |")
        lines.append("| Row 1 | Table needle cell |")
        lines.append("")
        lines.append("```swift")
        lines.append("let value = \"needle\"")
        lines.append("```")
        lines.append("")
        lines.append("Trailing NEEDLE paragraph at bottom.")
        let markdown = lines.joined(separator: "\n") + "\n"

        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: markdown)

        let wc = LeafWindowController(
            session: session,
            workspaceCoordinator: WorkspaceCoordinator(),
            onUserEdit: {}
        )
        defer { wc.close() }
        let host = wc.canvasHost
        host.reduceMotionOverride = true
        wc.reduceMotionOverride = true

        let window = try XCTUnwrap(wc.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 880, height: 480), display: true)
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()

        let initialFlow = try XCTUnwrap(host.flowTextViews.first)
        XCTAssertTrue(window.makeFirstResponder(initialFlow))
        XCTAssertFalse(host.isFindBarVisible)

        // 1. Cmd+F opens compact find bar (replace row collapsed) and focuses findField.
        let cmdF = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "f",
            charactersIgnoringModifiers: "f",
            isARepeat: false,
            keyCode: 3
        ))
        XCTAssertTrue(window.contentView?.performKeyEquivalent(with: cmdF) == true)
        XCTAssertTrue(host.isFindBarVisible)
        XCTAssertFalse(host.isReplaceBarExpanded)
        XCTAssertTrue(host.findReplaceBar.replaceRowContainer.isHidden)

        // 2. Typing query highlights all 6 case-insensitive matches across Flow 1, Table, Code, and Flow 2.
        host.updateFindQuery("needle")
        XCTAssertEqual(host.findMatches.count, 6)
        XCTAssertEqual(host.currentFindMatchIndex, 0)
        XCTAssertEqual(host.findReplaceBar.matchCountLabel.stringValue, "1 / 6")

        // Verify TextKit 2 preserved on FlowTextViews and highlights populated across all 3 block types.
        XCTAssertEqual(host.flowTextViews.count, 2)
        XCTAssertNotNil(host.flowTextViews[0].textLayoutManager)
        XCTAssertEqual(host.flowTextViews[0].findMatchRanges.count, 3)
        XCTAssertEqual(host.flowTextViews[0].activeFindMatchRange, host.flowTextViews[0].findMatchRanges[0])
        XCTAssertEqual(host.flowTextViews[1].findMatchRanges.count, 1)
        XCTAssertNil(host.flowTextViews[1].activeFindMatchRange)

        let tableView = try XCTUnwrap(host.tableBlockViews.first)
        let tableCell = try XCTUnwrap(tableView.cellView(at: TableCellCoordinate(row: 1, column: 1)))
        XCTAssertEqual(tableCell.findMatchRanges.count, 1)
        XCTAssertNil(tableCell.activeFindMatchRange)

        let codeView = try XCTUnwrap(host.codeBlockViews.first)
        XCTAssertEqual(codeView.findMatchRanges.count, 1)
        XCTAssertNil(codeView.activeFindMatchRange)

        // 3. Cmd+G advances through matches into the off-screen table, code block, and trailing Flow Segment, scrolling smoothly into view.
        let cmdG = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "g",
            charactersIgnoringModifiers: "g",
            isARepeat: false,
            keyCode: 5
        ))
        let cmdShiftG = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "G",
            charactersIgnoringModifiers: "g",
            isARepeat: false,
            keyCode: 5
        ))

        XCTAssertTrue(window.contentView?.performKeyEquivalent(with: cmdG) == true) // -> index 1
        XCTAssertTrue(window.contentView?.performKeyEquivalent(with: cmdG) == true) // -> index 2
        XCTAssertTrue(window.contentView?.performKeyEquivalent(with: cmdG) == true) // -> index 3 (Table cell!)
        XCTAssertEqual(host.currentFindMatchIndex, 3)
        XCTAssertEqual(host.findReplaceBar.matchCountLabel.stringValue, "4 / 6")
        XCTAssertNotNil(tableCell.activeFindMatchRange)
        XCTAssertGreaterThan(host.scrollView.contentView.bounds.minY, 80, "Navigating to lower table match should scroll canvas into view")

        XCTAssertTrue(window.contentView?.performKeyEquivalent(with: cmdG) == true) // -> index 4 (Code block!)
        XCTAssertEqual(host.currentFindMatchIndex, 4)
        XCTAssertNotNil(codeView.activeFindMatchRange)
        XCTAssertNil(tableCell.activeFindMatchRange)

        XCTAssertTrue(window.contentView?.performKeyEquivalent(with: cmdG) == true) // -> index 5 (Flow 2!)
        XCTAssertEqual(host.currentFindMatchIndex, 5)
        XCTAssertNotNil(host.flowTextViews[1].activeFindMatchRange)

        // Wrap around forward: index 5 -> 0
        XCTAssertTrue(window.contentView?.performKeyEquivalent(with: cmdG) == true)
        XCTAssertEqual(host.currentFindMatchIndex, 0)
        XCTAssertEqual(host.findReplaceBar.matchCountLabel.stringValue, "1 / 6")

        // Wrap around backward: index 0 -> 5
        XCTAssertTrue(window.contentView?.performKeyEquivalent(with: cmdShiftG) == true)
        XCTAssertEqual(host.currentFindMatchIndex, 5)
        XCTAssertEqual(host.findReplaceBar.matchCountLabel.stringValue, "6 / 6")

        // 3b. Enter in findField advances forward cleanly; Esc during IME marked text does NOT dismiss the bar.
        host.findReplaceBar.focusFindField(selectAll: false)
        if let findEditor = host.findReplaceBar.findField.currentEditor() as? NSTextView {
            // Verify Enter advances from index 5 -> 0 (wrap around).
            XCTAssertTrue(
                host.findReplaceBar.control(
                    host.findReplaceBar.findField,
                    textView: findEditor,
                    doCommandBy: #selector(NSResponder.insertNewline(_:))
                )
            )
            XCTAssertEqual(host.currentFindMatchIndex, 0)

            // Verify Esc while composing IME marked text in findField keeps the find bar open.
            findEditor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertTrue(findEditor.hasMarkedText())
            let escDuringIME = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "\u{1B}",
                charactersIgnoringModifiers: "\u{1B}",
                isARepeat: false,
                keyCode: 53
            ))
            XCTAssertFalse(host.handleFindKeyEquivalent(escDuringIME))
            XCTAssertFalse(
                host.findReplaceBar.control(
                    host.findReplaceBar.findField,
                    textView: findEditor,
                    doCommandBy: #selector(NSResponder.cancelOperation(_:))
                )
            )
            XCTAssertTrue(host.isFindBarVisible)
            findEditor.unmarkText()
            host.updateFindQuery("needle")
        }

        // 4. Case-sensitive toggle narrows to lowercase "needle" only (3 matches: P1, Table, Code).
        host.setFindCaseSensitive(true)
        XCTAssertEqual(host.findMatches.count, 3)

        // 5. Cmd+Option+F expands replace row.
        let cmdOptionF = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .option],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "f",
            charactersIgnoringModifiers: "f",
            isARepeat: false,
            keyCode: 3
        ))
        XCTAssertTrue(window.contentView?.performKeyEquivalent(with: cmdOptionF) == true)
        XCTAssertTrue(host.isReplaceBarExpanded)
        XCTAssertFalse(host.findReplaceBar.replaceRowContainer.isHidden)

        // Move active match to code block (index 2 of 3) and dismiss with Esc -> clears highlights and focuses codeTextView!
        host.findNext(nil) // -> 1 (table)
        host.findNext(nil) // -> 2 (code)
        XCTAssertEqual(host.currentFindMatchIndex, 2)

        let escEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))
        XCTAssertTrue(window.contentView?.performKeyEquivalent(with: escEvent) == true)
        XCTAssertFalse(host.isFindBarVisible)
        XCTAssertTrue(host.findReplaceBar.isHidden)
        XCTAssertTrue(host.flowTextViews[0].findMatchRanges.isEmpty)
        XCTAssertTrue(tableCell.findMatchRanges.isEmpty)
        XCTAssertTrue(codeView.findMatchRanges.isEmpty)
        XCTAssertTrue(window.firstResponder === codeView.codeTextView, "Esc should restore canvas focus to active match's view")

        // 6. Re-invoking Cmd+G from a closed bar with existing query lands on the first match at/after caret without skipping it.
        let firstBlockID = session.blocks[0].id
        session.setSelection(.collapsed(at: DocumentPosition(blockID: firstBlockID, utf16Offset: 0)))
        XCTAssertTrue(window.contentView?.performKeyEquivalent(with: cmdG) == true)
        XCTAssertTrue(host.isFindBarVisible)
        XCTAssertEqual(host.currentFindMatchIndex, 0, "Cmd+G from closed bar must land on first match without skipping")
    }

    func testFindReplaceSingleAndReplaceAllDirtyBlocksAndSingleStepUndoInCanvasAndSourceMode() throws {
        let original = """
        #   Untouched Heading  ###

        Lead token in paragraph.

        | Col | Value |
        | --- | --- |
        | A | token cell |

        ```swift
        let token = 1
        ```

        - preserved *footer* item
        """ + "\n"

        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: original)

        let wc = LeafWindowController(
            session: session,
            workspaceCoordinator: WorkspaceCoordinator(),
            onUserEdit: {}
        )
        defer { wc.close() }
        let host = wc.canvasHost
        host.reduceMotionOverride = true
        let window = try XCTUnwrap(wc.window)
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()

        // Open Find & Replace, search "token" (3 matches: P1, Table, Code).
        host.showFindAndReplaceBar(nil)
        host.updateFindQuery("token")
        host.updateReplaceText("symbol")
        XCTAssertEqual(host.findMatches.count, 3)

        // Single replace replaces P1 match and advances to Table match.
        XCTAssertEqual(host.replaceCurrentFindMatch(), 1)
        XCTAssertEqual(host.flowTextViews[0].string, "Untouched Heading\nLead symbol in paragraph.")
        XCTAssertEqual(host.findMatches.count, 2)
        XCTAssertEqual(host.currentFindMatchIndex, 0)
        XCTAssertEqual(session.blocks.map(\.isDirty), [false, true, false, false, false])

        // Replace All replaces remaining Table + Code matches in one atomic Undo step.
        XCTAssertEqual(host.replaceAllFindMatches(), 2)
        XCTAssertEqual(host.findMatches.count, 0)
        XCTAssertEqual(host.findReplaceBar.matchCountLabel.stringValue, "0 / 0")
        XCTAssertEqual(session.blocks.map(\.isDirty), [false, true, true, true, false])

        let tableCell = try XCTUnwrap(host.tableBlockViews.first?.cellView(at: TableCellCoordinate(row: 1, column: 1)))
        let codeView = try XCTUnwrap(host.codeBlockViews.first)
        XCTAssertEqual(tableCell.string, "symbol cell")
        XCTAssertEqual(codeView.codeTextView.string, "let symbol = 1")

        // Untouched heading and footer retain exact original bytes.
        let serialized = session.serializeMarkdown()
        XCTAssertTrue(serialized.hasPrefix("#   Untouched Heading  ###\n\nLead symbol in paragraph.\n\n"))
        XCTAssertTrue(serialized.hasSuffix("\n\n- preserved *footer* item\n"))

        // Single Cmd+Z right after Replace All — even while focus is still inside replaceField — reverts BOTH Table and Code in one step!
        host.findReplaceBar.focusReplaceField(selectAll: false)
        let cmdZ = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "z",
            charactersIgnoringModifiers: "z",
            isARepeat: false,
            keyCode: 6
        ))
        XCTAssertTrue(window.contentView?.performKeyEquivalent(with: cmdZ) == true)
        XCTAssertEqual(tableCell.string, "token cell")
        XCTAssertEqual(codeView.codeTextView.string, "let token = 1")
        XCTAssertEqual(host.findMatches.count, 2)
        XCTAssertEqual(host.findReplaceBar.matchCountLabel.stringValue, "1 / 2")

        // Second Undo reverts the initial single replacement, restoring exact original Markdown cleanly.
        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(session.serializeMarkdown(), original)
        XCTAssertFalse(session.hasDirtyBlocks)

        // Source Mode find, highlights, replaceAll, and native Cmd+Z undo.
        host.setEditorMode(.source, animated: false)
        XCTAssertEqual(host.sourceEditorView.findMatchRanges.count, 3)
        XCTAssertEqual(host.replaceAllFindMatches(), 3)
        XCTAssertEqual(host.sourceEditorView.findMatchRanges.count, 0)
        XCTAssertFalse(session.sourceText.contains("token"))
        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(session.sourceText, original)
        XCTAssertEqual(host.sourceEditorView.findMatchRanges.count, 3)
    }

    // MARK: - Issue #12: macOS 26 Adaptive Themes, Typography Preferences, Smooth Caret & Motion Audit

    func testMidnightSyntaxColorsRemainReadableOnCodeBlocks() throws {
        let palette = LeafTheme.palette(for: .midnight)
        let appearance = try XCTUnwrap(palette.forcedAppearance)
        let kinds: [SyntaxTokenKind] = [.keyword, .type, .string, .number, .comment, .attribute, .property]
        for kind in kinds {
            let ratio = LeafTheme.contrastRatio(
                foreground: palette.syntaxColor(for: kind),
                background: palette.codeBlockBackground,
                appearance: appearance
            )
            XCTAssertGreaterThanOrEqual(ratio, 4.5, "Low contrast for Midnight \(kind)")
        }
    }

    func testAdaptiveThemesMaintainAccessibleContrastAndPropagateAcrossAllSurfaces() throws {
        let lightAppearance = try XCTUnwrap(NSAppearance(named: .aqua))
        let darkAppearance = try XCTUnwrap(NSAppearance(named: .darkAqua))

        // 1. Verify every curated preset meets WCAG AA text contrast in its supported appearances.
        for preset in ThemePreset.allCases {
            let palette = LeafTheme.palette(for: preset)
            let appearances: [NSAppearance]
            if preset.forcesLightAppearance {
                appearances = [lightAppearance]
            } else if preset.forcesDarkAppearance {
                appearances = [darkAppearance]
            } else {
                appearances = [lightAppearance, darkAppearance]
            }

            for appearance in appearances {
                let primaryRatio = LeafTheme.contrastRatio(
                    foreground: palette.primaryText,
                    background: palette.canvasBackground,
                    appearance: appearance
                )
                XCTAssertGreaterThanOrEqual(
                    primaryRatio,
                    7.0,
                    "Expected comfortable primary contrast for \(preset) in \(appearance.name.rawValue)"
                )

                let secondaryRatio = LeafTheme.contrastRatio(
                    foreground: palette.secondaryText,
                    background: palette.canvasBackground,
                    appearance: appearance
                )
                XCTAssertGreaterThanOrEqual(
                    secondaryRatio,
                    3.0,
                    "Expected readable secondary contrast for \(preset) in \(appearance.name.rawValue)"
                )

                let linkRatio = LeafTheme.contrastRatio(
                    foreground: palette.link,
                    background: palette.canvasBackground,
                    appearance: appearance
                )
                XCTAssertGreaterThanOrEqual(
                    linkRatio,
                    3.0,
                    "Expected readable link contrast for \(preset) in \(appearance.name.rawValue)"
                )
            }
        }

        // Verify Auto (`.system`) dynamically switches between Light and Midnight (Catppuccin Macchiato).
        let autoPalette = LeafTheme.palette(for: .system)
        let lightPalette = LeafTheme.palette(for: .light)
        let midnightPalette = LeafTheme.palette(for: .midnight)

        var autoLightBG: NSColor?
        var expectedLightBG: NSColor?
        lightAppearance.performAsCurrentDrawingAppearance {
            autoLightBG = autoPalette.canvasBackground.usingColorSpace(.sRGB)
            expectedLightBG = lightPalette.canvasBackground.usingColorSpace(.sRGB)
        }
        var autoDarkBG: NSColor?
        var expectedDarkBG: NSColor?
        darkAppearance.performAsCurrentDrawingAppearance {
            autoDarkBG = autoPalette.canvasBackground.usingColorSpace(.sRGB)
            expectedDarkBG = midnightPalette.canvasBackground.usingColorSpace(.sRGB)
        }
        XCTAssertEqual(autoLightBG?.redComponent ?? -1, expectedLightBG?.redComponent ?? -2, accuracy: 0.01)
        XCTAssertEqual(autoLightBG?.greenComponent ?? -1, expectedLightBG?.greenComponent ?? -2, accuracy: 0.01)
        XCTAssertEqual(autoLightBG?.blueComponent ?? -1, expectedLightBG?.blueComponent ?? -2, accuracy: 0.01)
        XCTAssertEqual(autoDarkBG?.redComponent ?? -1, expectedDarkBG?.redComponent ?? -2, accuracy: 0.01)
        XCTAssertEqual(autoDarkBG?.greenComponent ?? -1, expectedDarkBG?.greenComponent ?? -2, accuracy: 0.01)
        XCTAssertEqual(autoDarkBG?.blueComponent ?? -1, expectedDarkBG?.blueComponent ?? -2, accuracy: 0.01)

        // 2. Verify switching presets propagates consistently across Window, Flow Segment, Heavy Blocks, Sidebar & Source Mode.
        let suiteName = "dev.leaf.tests.theme.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = AppearanceSettingsStore(userDefaults: defaults)

        let markdown = """
        # Heading

        Paragraph with `code` and [link](https://leaf.app).

        ---

        | Col A | Col B |
        | --- | --- |
        | Cell 1 | Cell 2 |

        ```swift
        let x = 42
        ```
        """
        let session = EditorSession()
        session.load(markdown: markdown)
        let controller = LeafWindowController(
            session: session,
            appearanceStore: store,
            onUserEdit: {}
        )
        let window = try XCTUnwrap(controller.window)
        let host = controller.canvasHost
        window.setContentSize(NSSize(width: 1120, height: 760))
        window.layoutIfNeeded()

        // Default `.system`: follows macOS Light/Dark automatically (`window.appearance == nil`).
        XCTAssertNil(window.appearance)
        XCTAssertEqual(host.flowTextViews.count, 1)
        XCTAssertEqual(host.thematicBreakViews.count, 1)
        XCTAssertEqual(host.tableBlockViews.count, 1)
        XCTAssertEqual(host.codeBlockViews.count, 1)

        // Switch to Light: locks window to `.aqua` and propagates `.light` across surfaces.
        store.themePreset = .light
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(window.appearance?.name, .aqua)
        XCTAssertEqual(host.themePalette.preset, .light)
        XCTAssertEqual(controller.sidebarModel.appearanceStore.themePreset, .light)
        XCTAssertEqual(host.flowTextViews[0].themePalette.preset, .light)
        XCTAssertEqual(host.tableBlockViews[0].rowViews[0].themePalette.preset, .light)

        // Switch to Midnight: locks window to `.darkAqua` and propagates the preset to the editor.
        store.themePreset = .midnight
        XCTAssertEqual(window.appearance?.name, .darkAqua)
        XCTAssertEqual(host.themePalette.preset, .midnight)
        XCTAssertEqual(host.flowTextViews[0].themePalette.preset, .midnight)

        // Open a link popover in Midnight, then switch back to Auto (`.system`): both window and open popover clear `.darkAqua`.
        let linkOffset = ("Heading\nParagraph with code and li" as NSString).length
        host.flowTextViews[0].setSelectedRange(NSRange(location: linkOffset, length: 0))
        XCTAssertTrue(host.presentLinkPopoverForCurrentSelection())
        XCTAssertEqual(host.activeLinkPopover?.appearance?.name, .darkAqua)
        store.themePreset = .system
        XCTAssertNil(window.appearance)
        XCTAssertNil(host.activeLinkPopover?.appearance)
        host.dismissLinkPopover()
        XCTAssertFalse(session.hasDirtyBlocks)
    }

    func testPreferencesPersistenceAndLiveTypographyUpdatesWithoutDirtyingOrScrollJump() throws {
        let suiteName = "dev.leaf.tests.prefs.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AppearanceSettingsStore(userDefaults: defaults)
        let bodyLines = (1...30).map { "Paragraph line \($0) with **bold** and *italic* typography verification." }.joined(separator: "\n\n")
        let markdown = "# Title\n\n\(bodyLines)\n\n| Key | Value |\n| --- | --- |\n| Font | Test |\n\n```swift\nlet v = 1\n```\n"
        let session = EditorSession()
        session.load(markdown: markdown)
        let controller = LeafWindowController(
            session: session,
            appearanceStore: store,
            onUserEdit: {}
        )
        let window = try XCTUnwrap(controller.window)
        let host = controller.canvasHost
        window.setContentSize(NSSize(width: 1200, height: 640))
        window.layoutIfNeeded()

        // Present SwiftUI Preferences window cleanly.
        let prefsController = PreferencesWindowController(store: store)
        prefsController.present()
        XCTAssertNotNil(prefsController.window)
        XCTAssertEqual(prefsController.window?.title, "设置")

        let flowView = try XCTUnwrap(host.flowTextViews.first)
        let initialWidth = flowView.frame.width
        XCTAssertEqual(initialWidth, 800, accuracy: 1.0)

        // Scroll partway down and place caret in the middle to verify live updates preserve scroll & selection.
        host.scrollView.contentView.scroll(to: NSPoint(x: 0, y: 180))
        host.scrollView.reflectScrolledClipView(host.scrollView.contentView)
        flowView.setSelectedRange(NSRange(location: 12, length: 4))

        // Adjust font family, font size, line height, reading width, and smooth caret live.
        store.bodyFontFamily = .serif
        store.fontSize = 20
        store.lineHeightMultiple = 1.75
        store.maxReadingWidth = 900
        store.smoothCaretEnabled = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))

        // Verify live canvas reaction without dirtying the Document or losing selection/scroll.
        XCTAssertFalse(session.hasDirtyBlocks)
        XCTAssertEqual(flowView.frame.width, 900, accuracy: 1.0)
        XCTAssertEqual(flowView.selectedRange(), NSRange(location: 12, length: 4))
        XCTAssertEqual(host.scrollView.contentView.bounds.minY, 180, accuracy: 2.0)

        let bodyOffset = ("Title\n" as NSString).length
        let bodyFont = flowView.attributedString().attribute(.font, at: bodyOffset, effectiveRange: nil) as? NSFont
        let bodyPara = flowView.attributedString().attribute(.paragraphStyle, at: bodyOffset, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(Double(bodyFont?.pointSize ?? 0), 20.0, accuracy: 0.1)
        XCTAssertEqual(Double(bodyPara?.lineHeightMultiple ?? 0), 1.75, accuracy: 0.01)

        // Verify monospace family also applies cleanly.
        store.bodyFontFamily = .monospace
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        let monoFont = flowView.attributedString().attribute(.font, at: bodyOffset, effectiveRange: nil) as? NSFont
        XCTAssertTrue(monoFont?.fontDescriptor.symbolicTraits.contains(.monoSpace) == true)

        // Verify persistence round-trip into a brand-new AppearanceSettingsStore backed by the same UserDefaults.
        let reloadedStore = AppearanceSettingsStore(userDefaults: defaults)
        XCTAssertEqual(reloadedStore.preferences, store.preferences)
        XCTAssertEqual(reloadedStore.bodyFontFamily, .monospace)
        XCTAssertEqual(reloadedStore.fontSize, 20.0)
        XCTAssertEqual(reloadedStore.lineHeightMultiple, 1.75)
        XCTAssertEqual(reloadedStore.maxReadingWidth, 900.0)
        XCTAssertFalse(reloadedStore.smoothCaretEnabled)

        // Verify reset restores defaults.
        store.resetToDefaults()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(store.preferences, .default)
        XCTAssertEqual(flowView.frame.width, 800, accuracy: 1.0)
        prefsController.close()
    }

    func testMotionBudgetSmoothCaretInterruptibilityAndReduceMotionCompliance() throws {
        // 1. All centralized motion constants stay strictly within 120–180ms.
        XCTAssertTrue(LeafMotion.allowedDurationRange.contains(LeafMotion.standardDuration))
        XCTAssertTrue(LeafMotion.allowedDurationRange.contains(LeafMotion.compactDuration))
        XCTAssertTrue(LeafMotion.allowedDurationRange.contains(LeafMotion.dismissDuration))
        XCTAssertTrue(LeafMotion.allowedDurationRange.contains(LeafMotion.caretDuration))

        let suiteName = "dev.leaf.tests.motion.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = AppearanceSettingsStore(userDefaults: defaults)
        store.smoothCaretEnabled = true

        let session = EditorSession()
        session.load(markdown: "# Intro\n\nAlpha\n\n## Next\n\nBeta")
        let controller = LeafWindowController(
            session: session,
            appearanceStore: store,
            onUserEdit: {}
        )
        let window = try XCTUnwrap(controller.window)
        let host = controller.canvasHost
        window.setContentSize(NSSize(width: 960, height: 640))
        window.layoutIfNeeded()
        controller.reduceMotionOverride = false
        host.reduceMotionOverride = false

        let flowView = try XCTUnwrap(host.flowTextViews.first)
        window.makeFirstResponder(flowView)
        flowView.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertTrue(flowView.isSmoothCaretActive)

        // 2. Rapid continuous typing triggers 135ms smooth caret animation, interrupts cleanly, and drops zero keys.
        let rapidText = "FastTyping1234567890"
        let startPos = ("Intro\nAlpha" as NSString).length
        flowView.setSelectedRange(NSRange(location: startPos, length: 0))
        for ch in rapidText {
            flowView.insertText(String(ch), replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        XCTAssertTrue(flowView.string.contains("Alpha\(rapidText)"))
        XCTAssertTrue(flowView.lastCaretAnimationUsedAnimation)
        XCTAssertTrue(LeafMotion.allowedDurationRange.contains(flowView.lastCaretAnimationDuration))

        // IME composing suspends smooth caret; both insertText commit and direct unmarkText restore it.
        flowView.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(flowView.isSmoothCaretActive)
        flowView.insertText("你", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(flowView.isSmoothCaretActive)

        flowView.setMarkedText("hao", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(flowView.isSmoothCaretActive)
        flowView.unmarkText()
        XCTAssertTrue(flowView.isSmoothCaretActive)

        // 3. Verify sidebar, mode crossfade, block morph, and split/merge animate within 120–180ms when Reduce Motion is OFF.
        controller.setSidebarVisible(true, animated: true)
        XCTAssertTrue(controller.lastSidebarTransitionUsedAnimation)
        XCTAssertTrue(LeafMotion.allowedDurationRange.contains(controller.lastSidebarTransitionDuration))

        host.setEditorMode(.source, animated: true)
        XCTAssertTrue(host.lastModeTransitionUsedAnimation)
        XCTAssertTrue(LeafMotion.allowedDurationRange.contains(host.lastModeTransitionDuration))
        host.setEditorMode(.rendered, animated: true)

        // Trigger Heavy Block split via `---` + Enter.
        let activeFlow = try XCTUnwrap(host.flowTextViews.first)
        window.makeFirstResponder(activeFlow)
        let endLoc = (activeFlow.string as NSString).length
        activeFlow.setSelectedRange(NSRange(location: endLoc, length: 0))
        activeFlow.insertNewline(nil)
        activeFlow.insertText("---", replacementRange: NSRange(location: NSNotFound, length: 0))
        activeFlow.insertNewline(nil)
        XCTAssertEqual(host.thematicBreakViews.count, 1)
        XCTAssertTrue(host.lastLayoutUsedAnimation)
        XCTAssertTrue(LeafMotion.allowedDurationRange.contains(host.lastAnimationDuration))

        // 4. Turning Reduce Motion ON immediately degrades ALL transitions & smooth caret to instant zero-displacement switches.
        controller.reduceMotionOverride = true
        host.reduceMotionOverride = true
        let upperFlow = try XCTUnwrap(host.flowTextViews.first)
        window.makeFirstResponder(upperFlow)
        upperFlow.setSelectedRange(NSRange(location: 0, length: 0))
        upperFlow.setSelectedRange(NSRange(location: 3, length: 0))
        XCTAssertFalse(upperFlow.isSmoothCaretActive)
        XCTAssertFalse(upperFlow.lastCaretAnimationUsedAnimation)
        XCTAssertEqual(upperFlow.lastCaretAnimationDuration, 0)

        controller.setSidebarVisible(false, animated: true)
        XCTAssertFalse(controller.lastSidebarTransitionUsedAnimation)
        XCTAssertEqual(controller.lastSidebarTransitionDuration, 0)

        host.setEditorMode(.source, animated: true)
        XCTAssertFalse(host.lastModeTransitionUsedAnimation)
        XCTAssertEqual(host.lastModeTransitionDuration, 0)
        host.setEditorMode(.rendered, animated: true)

        let hrView = try XCTUnwrap(host.thematicBreakViews.first)
        window.makeFirstResponder(hrView)
        hrView.deleteBackward(nil)
        XCTAssertFalse(host.lastLayoutUsedAnimation)
        XCTAssertEqual(host.lastAnimationDuration, 0)
    }

    func testWindowControllerCanvasAndHeavyBlocksDeallocateWithoutRetainCycles() throws {
        let suiteName = "dev.leaf.tests.leaks.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let imageURL = tempDirectory.appendingPathComponent("diagram.png")
        let pngData = try makeTestPNGData(width: 1200, height: 800, color: (0.2, 0.6, 0.7))
        try pngData.write(to: imageURL)

        let docURL = tempDirectory.appendingPathComponent("leak-check.md")
        let markdown = """
        # Architecture

        Overview paragraph.

        | Module | Responsibility |
        | --- | --- |
        | Core | AST & Dirty Blocks |

        ```swift
        struct Node { let id: Int }
        ```

        ![Diagram](diagram.png)

        ---

        Closing paragraph.
        """
        try markdown.write(to: docURL, atomically: true, encoding: .utf8)

        weak var weakSession: EditorSession?
        weak var weakController: LeafWindowController?
        weak var weakHost: EditorCanvasHost?
        weak var weakFlow: FlowTextView?
        weak var weakTable: TableBlockView?
        weak var weakCode: CodeBlockView?
        weak var weakImage: ImageBlockView?

        autoreleasepool {
            let store = AppearanceSettingsStore(userDefaults: defaults)
            let session = EditorSession(assetStore: FileSystemAssetStore(), documentURL: docURL)
            session.load(markdown: markdown, documentURL: docURL)
            let controller = LeafWindowController(
                session: session,
                documentURL: docURL,
                appearanceStore: store,
                onUserEdit: {}
            )
            controller.window?.setContentSize(NSSize(width: 960, height: 680))
            controller.window?.layoutIfNeeded()
            controller.setSidebarVisible(true, animated: false)
            controller.canvasHost.showFindBar(nil)
            controller.canvasHost.updateFindQuery("Architecture")
            controller.canvasHost.dismissFindBar(nil)

            weakSession = session
            weakController = controller
            weakHost = controller.canvasHost
            weakFlow = controller.canvasHost.flowTextViews.first
            weakTable = controller.canvasHost.tableBlockViews.first
            weakCode = controller.canvasHost.codeBlockViews.first
            weakImage = controller.canvasHost.imageBlockViews.first

            controller.close()
        }

        RunLoop.main.run(until: Date().addingTimeInterval(0.20))
        XCTAssertNil(weakSession, "EditorSession leaked after close")
        XCTAssertNil(weakController, "LeafWindowController leaked after close")
        XCTAssertNil(weakHost, "EditorCanvasHost leaked after close")
        XCTAssertNil(weakTable, "TableBlockView leaked after close")
        XCTAssertNil(weakCode, "CodeBlockView leaked after close")
        XCTAssertNil(weakImage, "ImageBlockView leaked after close")
        // Even if macOS AppKit defers deallocation of base NSTextView instances, FlowTextView must release all
        // document text, block references, and closures immediately on teardown.
        if let residualFlow = weakFlow {
            XCTAssertTrue(residualFlow.string.isEmpty)
            XCTAssertTrue(residualFlow.currentSegment.blocks.isEmpty)
            XCTAssertNil(residualFlow.onReplaceText)
            XCTAssertNil(residualFlow.selectionCoordinator)
        }
    }

    func testTenThousandWordTechnicalDocumentMemoryAndScrollPerformance() async throws {
        let suiteName = "dev.leaf.tests.perf.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Create 4 high-resolution 4K (3840x2160) PNG assets on disk inside an autoreleasepool
        // so fixture creation buffers do not skew document footprint measurements.
        let assetsDir = tempDirectory.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)
        try autoreleasepool {
            for idx in 1...4 {
                let png = try makeTestPNGData(
                    width: 3840,
                    height: 2160,
                    color: (CGFloat(idx) * 0.2, 0.45, 0.75)
                )
                try png.write(to: assetsDir.appendingPathComponent("arch-\(idx).png"))
            }
        }

        // Synthesize a ~10,000-word technical Document with 260+ blocks, 6 GFM tables,
        // 8 fenced code blocks, 4 high-resolution images, headings, lists, and blockquotes.
        var sections: [String] = ["# Leaf Architecture Technical Specification"]
        let proseChunk = "Native macOS typography relies on TextKit 2 layout fragments, Core Animation compositing, and dirty-block incremental Markdown serialization so large technical documents stay responsive at 120Hz without inflating resident memory."

        for sec in 1...12 {
            sections.append("## \(sec). Subsystem Design and Memory Invariants")
            for p in 1...10 {
                sections.append("Paragraph \(sec).\(p): \(proseChunk) \(proseChunk) \(proseChunk)")
            }
            sections.append("> Note \(sec): Keep TextKit 2 layout bounded and never retain uncompressed 4K source bitmaps.")
            sections.append("- Item \(sec).1 with **bold** and `inlineCode()`\n- Item \(sec).2 with [reference](https://leaf.app/docs/\(sec))\n- [x] Verified invariant \(sec)")
            if sec % 2 == 0 {
                sections.append("""
                | Metric | Target | Observed | Notes |
                | --- | :---: | ---: | --- |
                | Frame budget | 8.33 ms | 1.8 ms | 120Hz ProMotion |
                | Downsample cache | <= 32 MB | 14 MB | ImageIO LRU |
                | Dirty save | O(dirty) | 0.4 ms | Byte-preserving |
                """)
            }
            if sec <= 8 {
                let lang = ["swift", "python", "typescript", "rust", "go", "sql", "json", "bash"][sec - 1]
                sections.append("""
                ```\(lang)
                // Section \(sec) sample implementation
                struct BenchmarkSample\(sec) {
                    let id: Int = \(sec)
                    let budgetMs: Double = 8.33
                    func compute(_ input: Int) -> Int { input * 2 + id }
                }
                ```
                """)
            }
            if sec % 3 == 0 {
                let imgIdx = sec / 3
                sections.append("![Architecture Diagram \(imgIdx)](assets/arch-\(imgIdx).png)")
            }
            if sec % 4 == 0 {
                sections.append("---")
            }
        }

        let markdown = sections.joined(separator: "\n\n") + "\n"
        let wordCount = markdown.split(whereSeparator: { $0.isWhitespace }).count
        XCTAssertGreaterThanOrEqual(wordCount, 9000, "Expected ~10,000-word technical Document (got \(wordCount) words)")

        let docURL = tempDirectory.appendingPathComponent("ten-thousand-words.md")
        try markdown.write(to: docURL, atomically: true, encoding: .utf8)

        let store = AppearanceSettingsStore(userDefaults: defaults)
        // Warm up AppKit/SwiftUI/TextKit 2 one-time framework caches before capturing steady-state baseline.
        autoreleasepool {
            let warmupSession = EditorSession()
            warmupSession.load(markdown: "# Warmup\n\nBody.\n")
            let warmupController = LeafWindowController(
                session: warmupSession,
                appearanceStore: store,
                onUserEdit: {}
            )
            warmupController.window?.setContentSize(NSSize(width: 800, height: 600))
            warmupController.window?.layoutIfNeeded()
            warmupController.close()
        }
        try? await Task.sleep(for: .milliseconds(50))

        let baselineBytes = currentPhysicalMemoryFootprintBytes()
        let session = EditorSession(assetStore: FileSystemAssetStore(), documentURL: docURL)
        session.load(markdown: markdown, documentURL: docURL)
        let afterParseBytes = currentPhysicalMemoryFootprintBytes()
        XCTAssertGreaterThanOrEqual(session.blocks.count, 200)

        let controller = LeafWindowController(
            session: session,
            documentURL: docURL,
            appearanceStore: store,
            onUserEdit: {}
        )
        let window = try XCTUnwrap(controller.window)
        let host = controller.canvasHost
        window.setContentSize(NSSize(width: 1080, height: 760))
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        let afterMountBytes = currentPhysicalMemoryFootprintBytes()

        // Distant images stay unmounted. Visit each image to exercise real on-demand decoding.
        let imageIDs = session.blocks.compactMap { block -> BlockID? in
            if case .image = block.kind { return block.id }
            return nil
        }
        XCTAssertEqual(imageIDs.count, 4)
        XCTAssertTrue(host.imageBlockViews.isEmpty)
        for id in imageIDs {
            let frame = try XCTUnwrap(host.itemFrames[id.rawValue])
            host.scrollView.contentView.scroll(to: NSPoint(x: 0, y: frame.minY))
            host.scrollView.reflectScrolledClipView(host.scrollView.contentView)
            let loaded = await waitUntil(timeoutSeconds: 5) {
                host.imageBlockViews.contains { $0.blockID == id && $0.renderedCGImage != nil }
            }
            XCTAssertTrue(loaded)
            let view = try XCTUnwrap(host.imageBlockViews.first { $0.blockID == id })
            XCTAssertFalse(view.isSelected)
            XCTAssertNil(view.microBar.superview, "Scrolling to an image should not build editing controls")
            XCTAssertEqual(view.intrinsicPixelSize?.width, 3840)
            XCTAssertLessThan(try XCTUnwrap(view.renderedCGImage).width, 3840)
        }
        let afterImagesBytes = currentPhysicalMemoryFootprintBytes()

        // Sweep full scroll range in 120 discrete steps and measure per-step scroll dispatch time.
        let maxY = max(1, host.documentContainer.frame.height - host.scrollView.contentSize.height)
        XCTAssertGreaterThan(maxY, 2000)

        let steps = 120
        var stepDurationsMs: [Double] = []
        stepDurationsMs.reserveCapacity(steps)
        for step in 0..<steps {
            let targetY = maxY * CGFloat(step) / CGFloat(steps - 1)
            let start = CFAbsoluteTimeGetCurrent()
            host.scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
            host.scrollView.reflectScrolledClipView(host.scrollView.contentView)
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            stepDurationsMs.append(elapsedMs)
        }

        let sortedDurations = stepDurationsMs.sorted()
        let p95Ms = sortedDurations[Int(Double(sortedDurations.count - 1) * 0.95)]
        let meanMs = stepDurationsMs.reduce(0, +) / Double(stepDurationsMs.count)

        let loadedBytes = currentPhysicalMemoryFootprintBytes()
        let toMB: (UInt64) -> Double = { Double(Int64($0) - Int64(baselineBytes)) / (1024.0 * 1024.0) }
        let deltaMB = toMB(loadedBytes)
        let totalMB = Double(loadedBytes) / (1024.0 * 1024.0)
        let cacheMB = Double(host.imagePipeline.cache.currentMemoryBytes) / (1024.0 * 1024.0)

        print(
            String(
                format: "[Leaf Perf] words=%d blocks=%d images=4(4K) total=%.2fMB deltaParse=%.2fMB deltaMount=%.2fMB deltaImages=%.2fMB deltaScroll=%.2fMB imageCache=%.2fMB scrollMean=%.3fms scrollP95=%.3fms",
                wordCount,
                session.blocks.count,
                totalMB,
                toMB(afterParseBytes),
                toMB(afterMountBytes),
                toMB(afterImagesBytes),
                deltaMB,
                cacheMB,
                meanMs,
                p95Ms
            )
        )

        // Incremental memory delta for a 10,000-word doc + 4x 4K images should stay in tens of MB,
        // LRU cache strictly under 8 MB, and P95 scroll step well under the 8.33 ms 120Hz frame budget.
        XCTAssertLessThan(deltaMB, 85.0, "Steady-state memory delta for 10k-word + 4x4K document should remain in tens of MB")
        XCTAssertLessThanOrEqual(host.imagePipeline.cache.currentMemoryBytes, 8 * 1024 * 1024)
        XCTAssertLessThan(p95Ms, 8.33, "Scroll P95 step duration must stay within the 8.33 ms 120Hz frame budget")

        controller.close()
    }

    func testSaveCommandPathPreservesVersionsOffMainThreadWithoutCrashing() async throws {
        // 1. Verify AppKit's background version-preservation queue can query +preservesVersions
        //    and +autosavesInPlace on LeafDocument without triggering a Swift @MainActor executor trap.
        let backgroundFlags: (autosaves: Bool, preserves: Bool) = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .default).async {
                let docClass: AnyClass = LeafDocument.self
                let autosavesSel = NSSelectorFromString("autosavesInPlace")
                let preservesSel = NSSelectorFromString("preservesVersions")
                typealias BoolClassMethod = @convention(c) (AnyClass, Selector) -> ObjCBool
                let autosavesIMP = class_getMethodImplementation(object_getClass(docClass), autosavesSel)
                let preservesIMP = class_getMethodImplementation(object_getClass(docClass), preservesSel)
                let autosaves = autosavesIMP.map { unsafeBitCast($0, to: BoolClassMethod.self)(docClass, autosavesSel).boolValue } ?? false
                let preserves = preservesIMP.map { unsafeBitCast($0, to: BoolClassMethod.self)(docClass, preservesSel).boolValue } ?? false
                continuation.resume(returning: (autosaves, preserves))
            }
        }
        XCTAssertTrue(backgroundFlags.autosaves)
        XCTAssertTrue(backgroundFlags.preserves)

        // 2. Exercise the full AppKit NSDocument save path (⌘S -> save(to:ofType:for:completionHandler:))
        //    so AppKit dispatches background version preservation after writing to disk.
        let fileURL = tempDirectory.appendingPathComponent("cmd-s-versions.md")
        try "# Save Test\n\nInitial body.\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()
        defer { document.close() }

        let wc = try XCTUnwrap(document.windowControllers.first as? LeafWindowController)
        let window = try XCTUnwrap(wc.window)
        window.layoutIfNeeded()

        let flowView = try XCTUnwrap(wc.canvasHost.flowTextViews.first)
        XCTAssertTrue(window.makeFirstResponder(flowView))

        for editIndex in 1...2 {
            let endLoc = (flowView.string as NSString).length
            flowView.setSelectedRange(NSRange(location: endLoc, length: 0))
            flowView.insertText(" Edit\(editIndex)", replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertTrue(document.session.hasDirtyBlocks)

            let saveError: (any Error)? = await withCheckedContinuation { continuation in
                document.save(
                    to: fileURL,
                    ofType: "net.daringfireball.markdown",
                    for: .saveOperation
                ) { error in
                    continuation.resume(returning: error)
                }
            }
            XCTAssertNil(saveError, "Expected native NSDocument save #\(editIndex) to succeed")
            // Allow AppKit's background version-preservation block on com.apple.root.default-qos to finish.
            try? await Task.sleep(for: .milliseconds(250))
        }

        let diskText = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertEqual(diskText, "# Save Test\n\nInitial body. Edit1 Edit2\n")
        XCTAssertFalse(document.session.hasDirtyBlocks)
    }

    func testTitlebarKeepsScrolledContentAndSidebarToggleClearOfWindowTitle() throws {
        let longBody = (1...60).map { "Paragraph \($0): Enough content to scroll well past the top of the viewport." }
            .joined(separator: "\n\n")
        let markdown = "# Long Document\n\n\(longBody)\n"

        func findTitlebarTitleViews(in root: NSView, matching title: String) -> [NSView] {
            var matches: [NSView] = []
            if let field = root as? NSTextField, field.stringValue == title {
                matches.append(field)
            }
            if String(describing: type(of: root)).contains("DocumentButton") {
                matches.append(root)
            }
            for child in root.subviews {
                matches.append(contentsOf: findTitlebarTitleViews(in: child, matching: title))
            }
            return matches
        }

        // Check both an Untitled window and a saved document window at default and minimum widths.
        let fileURL = tempDirectory.appendingPathComponent("long-title-check.md")
        try markdown.write(to: fileURL, atomically: true, encoding: .utf8)

        let cases: [(title: String, url: URL?)] = [
            ("Untitled", nil),
            ("long-title-check.md", fileURL)
        ]

        for testCase in cases {
            let session = EditorSession(assetStore: InMemoryAssetStore(), documentURL: testCase.url)
            session.load(markdown: markdown, documentURL: testCase.url)
            let wc = LeafWindowController(session: session, documentURL: testCase.url, onUserEdit: {})
            defer { wc.close() }

            let window = try XCTUnwrap(wc.window)
            window.title = testCase.title
            window.representedURL = testCase.url
            XCTAssertNil(window.toolbar)

            for width in [CGFloat(880), CGFloat(480)] {
                window.setContentSize(NSSize(width: width, height: 600))
                window.layoutIfNeeded()

                let contentView = try XCTUnwrap(window.contentView)
                let titlebarSafeTop = contentView.safeAreaInsets.top
                XCTAssertGreaterThan(titlebarSafeTop, 20, "Expected non-zero titlebar safe area inset")

                // 1. Sidebar toggle button must never overlap the window title or document proxy icon.
                let toggleRectInWindow = wc.sidebarToggleButton.convert(wc.sidebarToggleButton.bounds, to: nil)
                let themeFrame = try XCTUnwrap(contentView.superview)
                let titleViews = findTitlebarTitleViews(in: themeFrame, matching: testCase.title)
                XCTAssertFalse(titleViews.isEmpty, "Expected system title view for \(testCase.title)")
                for titleView in titleViews {
                    let titleRectInWindow = titleView.convert(titleView.bounds, to: nil)
                    XCTAssertFalse(
                        toggleRectInWindow.intersects(titleRectInWindow),
                        "Sidebar toggle \(toggleRectInWindow) overlapped title view \(titleRectInWindow) for \(testCase.title) at width \(width)"
                    )
                }

                // 2. Rendered scrollView and SourceModeEditorView must stay strictly below the titlebar.
                let host = wc.canvasHost
                let contentLayoutMaxY = window.contentLayoutRect.maxY
                let scrollRectInWindow = host.scrollView.convert(host.scrollView.bounds, to: nil)
                let sourceRectInWindow = host.sourceEditorView.convert(host.sourceEditorView.bounds, to: nil)
                XCTAssertLessThanOrEqual(
                    scrollRectInWindow.maxY,
                    contentLayoutMaxY + 0.5,
                    "Rendered scrollView extended into titlebar region"
                )
                XCTAssertLessThanOrEqual(
                    sourceRectInWindow.maxY,
                    contentLayoutMaxY + 0.5,
                    "Source editor extended into titlebar region"
                )

                // 3. Scrolling down keeps the visible clip rect strictly below the titlebar, even after banner toggle.
                host.scrollView.contentView.scroll(to: NSPoint(x: 0, y: 400))
                host.scrollView.reflectScrolledClipView(host.scrollView.contentView)
                let scrolledRectInWindow = host.scrollView.contentView.convert(host.scrollView.contentView.bounds, to: nil)
                XCTAssertLessThanOrEqual(scrolledRectInWindow.maxY, contentLayoutMaxY + 0.5)

                host.setExternalChangeBannerVisible(true, animated: false)
                window.layoutIfNeeded()
                host.setExternalChangeBannerVisible(false, animated: false)
                window.layoutIfNeeded()
                let restoredScrollRect = host.scrollView.convert(host.scrollView.bounds, to: nil)
                XCTAssertLessThanOrEqual(restoredScrollRect.maxY, contentLayoutMaxY + 0.5)
            }
        }
    }

    func testListMarkersAndInlineCodePillsAlignWithTextBaselineAndVisualCenter() throws {
        let markdown = """
        1. Download the latest `MiaoYan.dmg` installation package from GitHub Releases and double-click `MiaoYan.app` to install it.
        2. You can create a `MiaoYan` folder in iCloud.

        - Bullet item with `code()`
        - [ ] Task item
        """ + "\n"

        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: markdown)
        let host = EditorCanvasHost(session: session)
        host.frame = NSRect(x: 0, y: 0, width: 620, height: 480)
        host.layoutSubtreeIfNeeded()

        let flowView = try XCTUnwrap(host.flowTextViews.first)
        let layoutManager = try XCTUnwrap(flowView.textLayoutManager)
        let textOrigin = flowView.textContainerOrigin

        var firstLineBaselines: [BlockID: CGFloat] = [:]
        var codePillsAndBaselines: [(pill: CGRect, baselineY: CGFloat, font: NSFont)] = []

        layoutManager.enumerateTextLayoutFragments(
            from: layoutManager.documentRange.location,
            options: [.ensuresLayout]
        ) { fragment in
            guard let leafFrag = fragment as? LeafTextLayoutFragment,
                  let descriptor = leafFrag.resolvedDescriptor(),
                  let firstLine = leafFrag.textLineFragments.first else {
                return true
            }
            let viewOrigin = CGPoint(
                x: leafFrag.layoutFragmentFrame.origin.x + textOrigin.x,
                y: leafFrag.layoutFragmentFrame.origin.y + textOrigin.y
            )
            firstLineBaselines[descriptor.blockID] = viewOrigin.y + firstLine.typographicBounds.minY + firstLine.glyphOrigin.y

            let pills = leafFrag.inlineCodePillRects(origin: viewOrigin)
            if !pills.isEmpty, let paragraph = leafFrag.textElement as? NSTextParagraph {
                let attr = paragraph.attributedString
                var pillIdx = 0
                attr.enumerateAttribute(.leafInlineCode, in: NSRange(location: 0, length: attr.length), options: []) { value, range, _ in
                    guard (value as? Bool) == true, range.length > 0 else { return }
                    let font = (attr.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)
                        ?? NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
                    for line in leafFrag.textLineFragments {
                        let overlapStart = max(range.location, line.characterRange.location)
                        let overlapEnd = min(NSMaxRange(range), NSMaxRange(line.characterRange))
                        guard overlapStart < overlapEnd, pillIdx < pills.count else { continue }
                        let lineBaseline = viewOrigin.y + line.typographicBounds.minY + line.glyphOrigin.y
                        codePillsAndBaselines.append((pills[pillIdx], lineBaseline, font))
                        pillIdx += 1
                    }
                }
            }
            return true
        }

        let geoms = flowView.blockDecorationGeometries()
        let bodyFont = LeafTypography.bodyFont(
            family: host.editorPreferences.bodyFontFamily,
            size: CGFloat(host.editorPreferences.fontSize),
            weight: .regular
        )
        let numberFont = LeafTextLayoutFragment.orderedMarkerFont(for: host.editorPreferences)

        // 1. Ordered list markers align their typographic baseline with the item's first text line.
        let orderedGeoms = geoms.filter {
            if case .listItem(.ordered, _) = $0.kind { return true }
            return false
        }
        XCTAssertEqual(orderedGeoms.count, 2)
        for geom in orderedGeoms {
            let lineBaseline = try XCTUnwrap(firstLineBaselines[geom.blockID])
            let markerRect = try XCTUnwrap(geom.decorationRects.first)
            let markerBaseline = markerRect.minY + numberFont.ascender
            XCTAssertEqual(markerBaseline, lineBaseline, accuracy: 0.5, "Ordered list number baseline must match item text baseline")
        }

        // 2. Unordered bullets and task checkboxes are optically centered on the text cap height (not shifted up into line leading).
        let bulletGeom = try XCTUnwrap(geoms.first {
            if case .listItem(.unordered, _) = $0.kind { return true }
            return false
        })
        let bulletBaseline = try XCTUnwrap(firstLineBaselines[bulletGeom.blockID])
        let expectedVisualCenterY = bulletBaseline - bodyFont.capHeight * 0.5
        XCTAssertEqual(bulletGeom.decorationRects[0].midY, expectedVisualCenterY, accuracy: 0.5)

        let taskGeom = try XCTUnwrap(geoms.first {
            if case .listItem(.task, _) = $0.kind { return true }
            return false
        })
        let taskBaseline = try XCTUnwrap(firstLineBaselines[taskGeom.blockID])
        XCTAssertEqual(taskGeom.decorationRects[0].midY, taskBaseline - bodyFont.capHeight * 0.5, accuracy: 0.5)

        // 3. Inline code pills are vertically centered around the monospace glyphs and enclose descenders on both line 1 and wrapped lines.
        XCTAssertGreaterThanOrEqual(codePillsAndBaselines.count, 4)
        for entry in codePillsAndBaselines {
            let capTop = entry.baselineY - entry.font.capHeight
            let descenderBottom = entry.baselineY - entry.font.descender
            let topPadAboveCap = capTop - entry.pill.minY
            let bottomPadBelowBaseline = entry.pill.maxY - entry.baselineY
            XCTAssertGreaterThan(entry.pill.maxY, descenderBottom + 0.5, "Inline code pill must clear glyph descenders")
            XCTAssertEqual(topPadAboveCap, bottomPadBelowBaseline, accuracy: 1.0, "Inline code pill should be vertically balanced around text")
            XCTAssertLessThan(entry.pill.height, entry.font.capHeight + 10.5, "Inline code pill must not inflate into extra line-height leading")
        }
    }

    func testTyporaBodyParityLayoutDecorationsHTMLBlocksAndCodeBlocks() throws {
        let markdown = """
        <p align="center">
            <img src="https://example.com/logo.png" width="138" />
            <h2 align="center">MiaoYan</h2>
            <p align="center"><a href="https://miaoyan.app">English</a> | <a href="https://miaoyan.app/cn">简体中文</a></p>
        </p>

        # First Slide

        ---

        # Second Slide

        - Use `command + 1`: quick toggle and <a href="https://github.com/tw93/MiaoYan/releases">GitHub Releases</a> <!-- .element: class="fragment" -->

        <!-- .slide: data-background="#ff0000" -->

        <p class="fragment">Fade in</p>
        <p class="fragment fade-out">Fade out</p>

        ```javascript
        function hello(name) {
          const msg = "hi";
          return msg;
        }
        ```
        """ + "\n"

        let suiteName = "dev.leaf.tests.typora-parity.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = AppearanceSettingsStore(userDefaults: defaults)

        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: markdown)
        let host = EditorCanvasHost(session: session, appearanceStore: store)
        host.frame = NSRect(x: 0, y: 0, width: 960, height: 1050)
        host.layoutSubtreeIfNeeded()

        // 01: Reading column width matches 800pt in a 960pt window.
        let firstFlow = try XCTUnwrap(host.flowTextViews.first)
        XCTAssertEqual(firstFlow.frame.width, 800, accuracy: 1.0)

        // 03: H1 renders at 36pt and draws a full-width bottom rule.
        let h1Font = firstFlow.attributedString().attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertEqual(Double(h1Font?.pointSize ?? 0), 36.0, accuracy: 0.5)
        let firstFlowGeoms = firstFlow.blockDecorationGeometries()
        let h1Geom = try XCTUnwrap(firstFlowGeoms.first)
        XCTAssertEqual(h1Geom.decorationRects.count, 1)
        XCTAssertEqual(h1Geom.decorationRects[0].height, 1.0, accuracy: 0.1)
        XCTAssertGreaterThanOrEqual(h1Geom.decorationRects[0].width, 795.0)

        // 04 & 05: Thematic break uses compact 18pt height and keeps consecutive H1 top spacing close to Typora (~156pt).
        let hrView = try XCTUnwrap(host.thematicBreakViews.first)
        XCTAssertEqual(hrView.frame.height, 18.0, accuracy: 0.5)
        let secondFlow = host.flowTextViews[1]
        let headingTopDistance = secondFlow.frame.minY - firstFlow.frame.minY
        XCTAssertLessThan(headingTopDistance, 140.0)

        // 06: List text indents 30pt from the body left edge.
        let listGeom = try XCTUnwrap(secondFlow.blockDecorationGeometries().first {
            if case .listItem = $0.kind { return true }
            return false
        })
        XCTAssertEqual(listGeom.firstLineTextMinX, 30.0, accuracy: 1.0)

        // 09, 12, 13: Inline HTML link, inline comment, and standalone comment render with expected attributes.
        let secondAttr = secondFlow.attributedString()
        let secondStr = secondFlow.string as NSString
        let linkLoc = secondStr.range(of: "GitHub Releases").location
        XCTAssertNotEqual(linkLoc, NSNotFound)
        XCTAssertEqual(
            secondAttr.attribute(.leafLinkDestination, at: linkLoc, effectiveRange: nil) as? String,
            "https://github.com/tw93/MiaoYan/releases"
        )
        let inlineCommentLoc = secondStr.range(of: "<!-- .element").location
        XCTAssertNotEqual(inlineCommentLoc, NSNotFound)
        let inlineCommentFont = secondAttr.attribute(.font, at: inlineCommentLoc, effectiveRange: nil) as? NSFont
        XCTAssertTrue(inlineCommentFont?.fontDescriptor.symbolicTraits.contains(.monoSpace) == true)

        // 11 & 14: Both HTML header and fragment HTML block mount as HTMLBlockView previews and toggle to HTML editing.
        XCTAssertEqual(host.htmlBlockViews.count, 2)
        let headerHTMLView = host.htmlBlockViews[0]
        let fragmentHTMLView = host.htmlBlockViews[1]
        XCTAssertFalse(headerHTMLView.isEditingSource)
        XCTAssertFalse(headerHTMLView.usesSubtlePanelFrame)
        let headerImgSize = try XCTUnwrap(headerHTMLView.resolvedImageDisplaySize(forWidth: 800, atImageIndex: 0))
        XCTAssertEqual(headerImgSize.width, 138, accuracy: 1.0)
        XCTAssertFalse(fragmentHTMLView.isEditingSource)
        XCTAssertTrue(fragmentHTMLView.usesSubtlePanelFrame)
        fragmentHTMLView.setEditingSource(true, focusEditor: false, notifyHeight: false)
        XCTAssertTrue(fragmentHTMLView.isEditingSource)

        // Percentage width in HTML header resolves proportionally to reading width (e.g. 20% of 800pt = 160pt).
        let pctSession = EditorSession(assetStore: InMemoryAssetStore())
        pctSession.load(markdown: "<p align=\"center\"><img src=\"https://example.com/logo.png\" width=\"20%\" /></p>\n")
        let pctHost = EditorCanvasHost(session: pctSession, appearanceStore: store)
        pctHost.frame = NSRect(x: 0, y: 0, width: 960, height: 400)
        pctHost.layoutSubtreeIfNeeded()
        let pctHTMLView = try XCTUnwrap(pctHost.htmlBlockViews.first)
        let pctImgSize = try XCTUnwrap(pctHTMLView.resolvedImageDisplaySize(forWidth: 800, atImageIndex: 0))
        XCTAssertEqual(pctImgSize.width, 160, accuracy: 1.0)

        // 15: Fenced JS code block defaults to clean reading state (3px radius, no line numbers, hidden controls).
        let codeView = try XCTUnwrap(host.codeBlockViews.first)
        XCTAssertEqual(codeView.codeBoxView.layer?.cornerRadius ?? 0, 3.0, accuracy: 0.1)
        XCTAssertFalse(codeView.showLineNumbers)
        XCTAssertFalse(codeView.isControlsVisible)

        // Untouched document round-trips byte-for-byte.
        XCTAssertEqual(session.serializeMarkdown(), markdown)
    }

    func testTableToolbarAlignmentButtonsSyncSelectionAndStyle() throws {
        let markdown = """
        A small table:

        | Key | Action |
        | --- | --- |
        | ⌘N | New note |
        """ + "\n"

        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: markdown)
        let host = EditorCanvasHost(session: session)
        host.frame = NSRect(x: 0, y: 0, width: 800, height: 400)
        host.layoutSubtreeIfNeeded()

        let flowView = try XCTUnwrap(host.flowTextViews.first)
        let tableView = try XCTUnwrap(host.tableBlockViews.first)

        // Visible table top border sits compactly below the preceding paragraph (~6pt past FlowTextView.maxY,
        // i.e. ~16-22pt below the preceding line's text rather than an extra 42pt gap).
        let visibleTableTopY = tableView.frame.minY + tableView.toolbarStripHeight
        XCTAssertEqual(visibleTableTopY - flowView.frame.maxY, 6.0, accuracy: 0.5)

        // Transparent toolbar strip above the table passes clicks through when toolbar is hidden.
        let leftStripPoint = NSPoint(x: tableView.frame.minX + 12, y: tableView.frame.minY + 8)
        XCTAssertNil(tableView.hitTest(leftStripPoint))

        XCTAssertTrue(tableView.alignmentControl.isHidden)
        XCTAssertFalse(tableView.alignLeftButton.isHidden)
        XCTAssertFalse(tableView.alignCenterButton.isHidden)
        XCTAssertFalse(tableView.alignRightButton.isHidden)
        XCTAssertEqual(tableView.alignmentControl.selectedSegment, 0)

        tableView.alignCenterAction(nil)
        XCTAssertEqual(tableView.alignmentControl.selectedSegment, 1)
        XCTAssertEqual(tableView.tableData.alignments[0], .center)
        XCTAssertNotEqual(tableView.alignCenterButton.layer?.backgroundColor, NSColor.clear.cgColor)
        XCTAssertEqual(tableView.alignLeftButton.layer?.backgroundColor, NSColor.clear.cgColor)

        tableView.alignRightAction(nil)
        XCTAssertEqual(tableView.alignmentControl.selectedSegment, 2)
        XCTAssertEqual(tableView.tableData.alignments[0], .right)
        XCTAssertNotEqual(tableView.alignRightButton.layer?.backgroundColor, NSColor.clear.cgColor)
        XCTAssertEqual(tableView.alignCenterButton.layer?.backgroundColor, NSColor.clear.cgColor)
    }

    func testDraggingMarkdownFileOntoWindowAndCanvasOpensDocumentInsteadOfInsertingText() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("leaf-drop-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let droppedMD = tempDir.appendingPathComponent("dropped-note.md")
        try "# Dropped Note\n".write(to: droppedMD, atomically: true, encoding: .utf8)

        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "Original content\n")

        let controller = LeafWindowController(
            session: session,
            documentURL: nil,
            onUserEdit: {}
        )
        defer { controller.close() }

        var openedURLs: [URL] = []
        controller.onOpenDocumentURL = { url in
            openedURLs.append(url)
        }

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("dev.leaf.test.mddrop.\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.writeObjects([droppedMD as NSURL])
        let draggingInfo = MockFileDraggingInfo(pasteboard: pasteboard)

        // 1. FlowTextView intercepts Markdown file drop and opens document without altering text.
        let flowView = try XCTUnwrap(controller.canvasHost.flowTextViews.first)
        XCTAssertEqual(flowView.draggingEntered(draggingInfo), .copy)
        XCTAssertTrue(flowView.performDragOperation(draggingInfo))
        XCTAssertEqual(openedURLs, [WorkspaceDirectoryScanner.canonicalURL(droppedMD)])
        XCTAssertEqual(session.serializeMarkdown(), "Original content\n")

        // 2. SourceModeTextView also intercepts Markdown file drop without inserting path text.
        openedURLs.removeAll()
        let sourceTextView = controller.canvasHost.sourceEditorView.textView
        XCTAssertEqual(sourceTextView.draggingEntered(draggingInfo), .copy)
        XCTAssertTrue(sourceTextView.performDragOperation(draggingInfo))
        XCTAssertEqual(openedURLs, [WorkspaceDirectoryScanner.canonicalURL(droppedMD)])

        // 3. Window root view accepts Markdown file drops anywhere in the window frame.
        openedURLs.removeAll()
        let rootView = try XCTUnwrap(controller.window?.contentView)
        XCTAssertEqual(rootView.draggingEntered(draggingInfo), .copy)
        XCTAssertTrue(rootView.performDragOperation(draggingInfo))
        XCTAssertEqual(openedURLs, [WorkspaceDirectoryScanner.canonicalURL(droppedMD)])
    }

    func testMouseClickWithinSameParagraphSnapsBlueCompactCaretImmediately() throws {
        let suiteName = "dev.leaf.tests.caret.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = AppearanceSettingsStore(userDefaults: defaults)
        store.smoothCaretEnabled = true

        let markdown = """
        # Introduction to MiaoYan

        MiaoYan is a lightweight Markdown notebook, and every note is a plain `.md` file. On the Mac, `⌘3` switches between the source and the typeset page, and `⌘\\` puts the source on the left and the page on the right.
        """ + "\n"
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: markdown)
        let controller = LeafWindowController(
            session: session,
            appearanceStore: store,
            onUserEdit: {}
        )
        defer { controller.close() }

        let window = try XCTUnwrap(controller.window)
        let host = controller.canvasHost
        host.reduceMotionOverride = false
        window.setContentSize(NSSize(width: 960, height: 600))
        window.layoutIfNeeded()

        let flowView = try XCTUnwrap(host.flowTextViews.first)
        window.makeFirstResponder(flowView)
        flowView.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertTrue(flowView.isSmoothCaretActive)

        // 1. Default system light caret uses Typora/macOS blue (#007AFF).
        let lightAppearance = try XCTUnwrap(NSAppearance(named: .aqua))
        var resolvedBlue: NSColor?
        lightAppearance.performAsCurrentDrawingAppearance {
            resolvedBlue = LeafTheme.palette(for: .system).caretColor.usingColorSpace(.sRGB)
        }
        XCTAssertLessThan(resolvedBlue?.redComponent ?? 1.0, 0.1)
        XCTAssertGreaterThan(resolvedBlue?.blueComponent ?? 0.0, 0.9)

        // 2. H1 and body caret heights stay tight around the text glyphs (not inflated by line-height leading).
        let h1CaretRect = try XCTUnwrap(flowView.caretRect(forSegmentUTF16Offset: 0))
        XCTAssertLessThanOrEqual(h1CaretRect.height, 42.0)
        XCTAssertGreaterThanOrEqual(h1CaretRect.height, 34.0)

        let bodyOffset = ("Introduction to MiaoYan\n" as NSString).length
        let bodyCaretRect = try XCTUnwrap(flowView.caretRect(forSegmentUTF16Offset: bodyOffset))
        XCTAssertLessThanOrEqual(bodyCaretRect.height, 20.0)
        XCTAssertGreaterThanOrEqual(bodyCaretRect.height, 15.0)

        // 3. Clicking another position in the SAME heading immediately moves smooth caret.
        let initialX = flowView.smoothCaret.currentFrame.minX
        let targetInSameHeading = try XCTUnwrap(flowView.caretRect(forSegmentUTF16Offset: 16))
        let clickPointInDoc = host.documentContainer.convert(
            NSPoint(x: targetInSameHeading.minX + 1.0, y: targetInSameHeading.midY),
            from: flowView
        )
        host.beginDragSelection(atDocumentPoint: clickPointInDoc, extending: false)
        _ = host.endDragSelection()

        XCTAssertTrue(flowView.isSmoothCaretActive)
        XCTAssertFalse(flowView.lastCaretAnimationUsedAnimation)
        XCTAssertGreaterThan(flowView.smoothCaret.currentFrame.minX, initialX + 40.0)
        XCTAssertEqual(flowView.smoothCaret.currentFrame.minX, floor(targetInSameHeading.minX), accuracy: 8.0)

        // 4. Clicking on wrapped Line 2 ("typeset") and Line 3 ("right") of the same paragraph lands on the exact line & word.
        let nsFlowText = flowView.string as NSString
        let typesetOffset = nsFlowText.range(of: "typeset").location
        XCTAssertNotEqual(typesetOffset, NSNotFound)
        let typesetRect = try XCTUnwrap(flowView.caretRect(forSegmentUTF16Offset: typesetOffset))
        XCTAssertGreaterThan(typesetRect.minY, bodyCaretRect.maxY, "Expected 'typeset' to wrap onto line 2+")

        let clickLine2InDoc = host.documentContainer.convert(
            NSPoint(x: typesetRect.minX + 1.0, y: typesetRect.midY),
            from: flowView
        )
        host.beginDragSelection(atDocumentPoint: clickLine2InDoc, extending: false)
        _ = host.endDragSelection()

        XCTAssertEqual(flowView.selectedRange().location, typesetOffset, accuracy: 1)
        XCTAssertEqual(flowView.smoothCaret.currentFrame.minY, floor(typesetRect.minY), accuracy: 2.0)
        XCTAssertEqual(flowView.smoothCaret.currentFrame.minX, floor(typesetRect.minX), accuracy: 10.0)

        let rightOffset = nsFlowText.range(of: "right").location
        XCTAssertNotEqual(rightOffset, NSNotFound)
        let rightRect = try XCTUnwrap(flowView.caretRect(forSegmentUTF16Offset: rightOffset))
        let clickLine3InDoc = host.documentContainer.convert(
            NSPoint(x: rightRect.minX + 1.0, y: rightRect.midY),
            from: flowView
        )
        host.beginDragSelection(atDocumentPoint: clickLine3InDoc, extending: false)
        _ = host.endDragSelection()

        XCTAssertEqual(flowView.selectedRange().location, rightOffset, accuracy: 1)
        XCTAssertEqual(flowView.smoothCaret.currentFrame.minY, floor(rightRect.minY), accuracy: 2.0)
        XCTAssertEqual(flowView.smoothCaret.currentFrame.minX, floor(rightRect.minX), accuracy: 10.0)
    }

    func testIMEComposingInListItemResizesFlowTextViewWithoutClipping() throws {
        let suiteName = "dev.leaf.tests.ime-list.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = AppearanceSettingsStore(userDefaults: defaults)

        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "")
        let host = EditorCanvasHost(session: session, appearanceStore: store)
        host.reduceMotionOverride = true
        host.frame = NSRect(x: 0, y: 0, width: 960, height: 600)
        host.layoutSubtreeIfNeeded()

        let flowView = try XCTUnwrap(host.flowTextViews.first)
        // Create an empty paragraph followed by an empty unordered list item (`\n` + `- `).
        flowView.insertNewline(nil)
        flowView.insertText("-", replacementRange: NSRange(location: NSNotFound, length: 0))
        flowView.insertText(" ", replacementRange: NSRange(location: NSNotFound, length: 0))
        host.layoutSubtreeIfNeeded()

        let heightBeforeIME = flowView.frame.height

        // Start Chinese Pinyin IME composition (`ni ho ma` -> `你好ma`).
        let markedPinyin = NSAttributedString(
            string: "ni ho ma",
            attributes: [.underlineStyle: NSUnderlineStyle.single.rawValue]
        )
        flowView.setMarkedText(
            markedPinyin,
            selectedRange: NSRange(location: markedPinyin.length, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        let layoutManager = try XCTUnwrap(flowView.textLayoutManager)
        var maxFragmentY: CGFloat = 0
        layoutManager.enumerateTextLayoutFragments(
            from: layoutManager.documentRange.location,
            options: [.ensuresLayout]
        ) { frag in
            maxFragmentY = max(maxFragmentY, frag.layoutFragmentFrame.maxY)
            return true
        }
        XCTAssertGreaterThan(flowView.frame.height, heightBeforeIME)
        XCTAssertGreaterThanOrEqual(
            flowView.frame.height,
            ceil(maxFragmentY) + flowView.textContainerInset.height * 2,
            "FlowTextView must grow immediately during IME setMarkedText so list item text and bullet are not clipped"
        )

        // Updating marked text with CJK glyphs (taller PingFang SC metrics) also keeps full height unclipped.
        let markedCJK = NSAttributedString(
            string: "你好吗",
            attributes: [.underlineStyle: NSUnderlineStyle.single.rawValue]
        )
        flowView.setMarkedText(
            markedCJK,
            selectedRange: NSRange(location: markedCJK.length, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        var maxCJKFragmentY: CGFloat = 0
        layoutManager.enumerateTextLayoutFragments(
            from: layoutManager.documentRange.location,
            options: [.ensuresLayout]
        ) { frag in
            maxCJKFragmentY = max(maxCJKFragmentY, frag.layoutFragmentFrame.maxY)
            return true
        }
        XCTAssertGreaterThanOrEqual(
            flowView.frame.height,
            ceil(maxCJKFragmentY) + flowView.textContainerInset.height * 2
        )

        // Cancelling IME restores clean state without leaving stale marked text.
        flowView.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(flowView.hasMarkedText())
    }

    func testDormantChromeIsLazyAndLargeDocumentVirtualizesOffscreenItems() throws {
        var sections: [String] = []
        for idx in 1...80 {
            sections.append("## Section \(idx)\n\nParagraph \(idx) with **bold** and `code\(idx)` content.")
            if idx % 2 == 0 {
                sections.append("| Key | Val |\n| --- | --- |\n| k\(idx) | v\(idx) |")
            }
        }
        sections.append("## Final Target\n\nUniqueFindNeedleToken at the end.")
        let markdown = sections.joined(separator: "\n\n") + "\n"

        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: markdown)

        let wc = LeafWindowController(
            session: session,
            workspaceCoordinator: WorkspaceCoordinator(),
            onUserEdit: {}
        )
        defer { wc.close() }

        let host = wc.canvasHost
        host.reduceMotionOverride = true
        wc.reduceMotionOverride = true
        let window = try XCTUnwrap(wc.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 880, height: 680), display: true)
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()

        // 1. Dormant chrome is not created until first used.
        XCTAssertNil(host._sourceEditorView)
        XCTAssertNil(host._findReplaceBar)
        XCTAssertNil(host._externalChangeBanner)

        // 2. Large document virtualizes offscreen items instead of mounting all 80+ items.
        XCTAssertGreaterThan(host.canvasItems.count, 60)
        XCTAssertLessThan(host.mountedViews.count, host.canvasItems.count / 2)

        // 3. Outline jump mounts and focuses an off-screen heading at the bottom of the document.
        let finalHeading = try XCTUnwrap(wc.sidebarModel.outline.items.last)
        XCTAssertEqual(finalHeading.title, "Final Target")
        XCTAssertTrue(host.scrollToOutlineItem(blockID: finalHeading.id, animated: false))
        XCTAssertEqual(
            session.selection,
            .collapsed(at: DocumentPosition(blockID: finalHeading.id, utf16Offset: 0))
        )
        XCTAssertGreaterThan(host.scrollView.contentView.bounds.minY, 1000)

        // 4. Scrolling back to top releases bottom off-screen views while keeping mounted count bounded.
        host.scrollView.contentView.scroll(to: .zero)
        host.scrollView.reflectScrolledClipView(host.scrollView.contentView)
        XCTAssertLessThan(host.mountedViews.count, host.canvasItems.count / 2)

        // 5. Find & Replace locates and scrolls to an off-screen match in a virtualized item.
        host.showFindBar(nil)
        host.updateFindQuery("UniqueFindNeedleToken")
        XCTAssertEqual(host.findMatches.count, 1)
        XCTAssertGreaterThan(host.scrollView.contentView.bounds.minY, 1000)
    }

    func testArrowKeysUpdateSmoothCaretSessionSelectionAndScrollViewport() throws {
        let suiteName = "dev.leaf.tests.arrow-caret.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = AppearanceSettingsStore(userDefaults: defaults)
        store.smoothCaretEnabled = true

        let markdown = """
        # Hello World

        First line of paragraph one with enough words to wrap onto a second visual line inside this narrow editor window width for testing keyboard navigation.

        Second paragraph here.
        """ + "\n"

        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: markdown)
        let wc = LeafWindowController(session: session, appearanceStore: store, onUserEdit: {})
        defer { wc.close() }
        let window = try XCTUnwrap(wc.window)
        let host = wc.canvasHost
        host.reduceMotionOverride = false
        window.setContentSize(NSSize(width: 720, height: 420))
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()

        let flow0 = try XCTUnwrap(host.flowTextViews.first)
        window.makeFirstResponder(flow0)
        flow0.setSelectedRange(NSRange(location: 0, length: 0))

        func arrowEvent(
            keyCode: UInt16,
            scalar: Int,
            modifiers: NSEvent.ModifierFlags = [.numericPad, .function]
        ) throws -> NSEvent {
            let str = String(UnicodeScalar(scalar)!)
            return try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: str,
                charactersIgnoringModifiers: str,
                isARepeat: false,
                keyCode: keyCode
            ))
        }

        let rightKey = try arrowEvent(keyCode: 124, scalar: NSRightArrowFunctionKey)
        let leftKey = try arrowEvent(keyCode: 123, scalar: NSLeftArrowFunctionKey)
        let downKey = try arrowEvent(keyCode: 125, scalar: NSDownArrowFunctionKey)
        let upKey = try arrowEvent(keyCode: 126, scalar: NSUpArrowFunctionKey)
        let shiftRightKey = try arrowEvent(
            keyCode: 124,
            scalar: NSRightArrowFunctionKey,
            modifiers: [.shift, .numericPad, .function]
        )

        let initialFrame = flow0.smoothCaret.currentFrame
        XCTAssertTrue(flow0.isSmoothCaretActive)

        // 1. Right / Left update selectedRange, smoothCaret frame, and EditorSession.selection.
        flow0.keyDown(with: rightKey)
        XCTAssertEqual(flow0.selectedRange(), NSRange(location: 1, length: 0))
        XCTAssertGreaterThan(flow0.smoothCaret.currentFrame.minX, initialFrame.minX + 4.0)
        XCTAssertEqual(session.selection?.focus.utf16Offset, 1)

        let afterRight1X = flow0.smoothCaret.currentFrame.minX
        flow0.keyDown(with: rightKey)
        XCTAssertEqual(flow0.selectedRange(), NSRange(location: 2, length: 0))
        XCTAssertGreaterThan(flow0.smoothCaret.currentFrame.minX, afterRight1X + 4.0)
        XCTAssertEqual(session.selection?.focus.utf16Offset, 2)

        flow0.keyDown(with: leftKey)
        XCTAssertEqual(flow0.selectedRange(), NSRange(location: 1, length: 0))
        XCTAssertEqual(flow0.smoothCaret.currentFrame.minX, afterRight1X, accuracy: 1.0)
        XCTAssertEqual(session.selection?.focus.utf16Offset, 1)

        // 2. Down / Up move vertically across blocks and wrapped visual lines, syncing caret Y and session blockID.
        let headingY = flow0.smoothCaret.currentFrame.minY
        flow0.keyDown(with: downKey)
        let para1Line1Y = flow0.smoothCaret.currentFrame.minY
        XCTAssertGreaterThan(para1Line1Y, headingY + 20.0)
        XCTAssertEqual(session.selection?.focus.blockID, session.blocks[1].id)

        // Move to end of wrapped line 1 via moveToEndOfLine: smooth caret must stay on line 1 (upstream affinity).
        flow0.moveToEndOfLine(nil)
        XCTAssertEqual(flow0.smoothCaret.currentFrame.minY, para1Line1Y, accuracy: 2.0)
        XCTAssertGreaterThan(flow0.smoothCaret.currentFrame.minX, 200.0)

        flow0.keyDown(with: downKey)
        let para1Line2Y = flow0.smoothCaret.currentFrame.minY
        XCTAssertGreaterThan(para1Line2Y, para1Line1Y + 12.0)

        flow0.keyDown(with: upKey)
        XCTAssertEqual(flow0.smoothCaret.currentFrame.minY, para1Line1Y, accuracy: 2.0)

        // 3. Shift+Right deactivates smooth caret while selecting, and Right restores it at selection end.
        let beforeShiftRange = flow0.selectedRange()
        flow0.keyDown(with: shiftRightKey)
        XCTAssertEqual(flow0.selectedRange().length, 1)
        XCTAssertFalse(flow0.isSmoothCaretActive)
        XCTAssertNotEqual(session.selection?.anchor, session.selection?.focus)

        flow0.keyDown(with: rightKey)
        XCTAssertEqual(flow0.selectedRange(), NSRange(location: beforeShiftRange.location + 1, length: 0))
        XCTAssertTrue(flow0.isSmoothCaretActive)

        // 4. Moving Down/Up past the visible viewport scrolls the canvas to keep the caret visible.
        let tallLines = (1...36).map { "Line \($0) of a tall scrolling document." }.joined(separator: "\n\n") + "\n"
        let tallSession = EditorSession(assetStore: InMemoryAssetStore())
        tallSession.load(markdown: tallLines)
        let tallWC = LeafWindowController(session: tallSession, appearanceStore: store, onUserEdit: {})
        defer { tallWC.close() }
        let tallWin = try XCTUnwrap(tallWC.window)
        let tallHost = tallWC.canvasHost
        tallHost.reduceMotionOverride = true
        tallWin.setContentSize(NSSize(width: 720, height: 240))
        tallWin.layoutIfNeeded()
        tallHost.layoutSubtreeIfNeeded()

        let tallFlow = try XCTUnwrap(tallHost.flowTextViews.first)
        tallWin.makeFirstResponder(tallFlow)
        tallFlow.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertEqual(tallHost.scrollView.contentView.bounds.minY, 0, accuracy: 1.0)

        for _ in 0..<18 {
            tallFlow.keyDown(with: downKey)
        }
        let scrolledDownBounds = tallHost.scrollView.contentView.bounds
        XCTAssertGreaterThan(scrolledDownBounds.minY, 200.0)
        let caretAtBottom = try XCTUnwrap(tallFlow.caretRect(forSegmentUTF16Offset: tallFlow.selectedRange().location))
        let caretInDocDown = tallHost.documentContainer.convert(caretAtBottom, from: tallFlow)
        XCTAssertTrue(
            scrolledDownBounds.contains(NSPoint(x: scrolledDownBounds.midX, y: caretInDocDown.midY)),
            "Expected scrolled viewport \(scrolledDownBounds) to contain caret \(caretInDocDown)"
        )

        for _ in 0..<18 {
            tallFlow.keyDown(with: upKey)
        }
        let scrolledUpBounds = tallHost.scrollView.contentView.bounds
        XCTAssertLessThan(scrolledUpBounds.minY, 40.0)
    }

    func testLeftAndRightArrowsCrossFlowSegmentsAndHeavyBlocks() throws {
        let suiteName = "dev.leaf.tests.arrow-cross.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = AppearanceSettingsStore(userDefaults: defaults)
        store.smoothCaretEnabled = true

        let markdown = """
        Intro text.

        ```swift
        let a = 1
        ```

        Middle text.

        | H1 | H2 |
        | --- | --- |
        | C1 | C2 |

        Outro text.
        """ + "\n"

        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: markdown)
        let wc = LeafWindowController(session: session, appearanceStore: store, onUserEdit: {})
        defer { wc.close() }
        let window = try XCTUnwrap(wc.window)
        let host = wc.canvasHost
        host.reduceMotionOverride = true
        window.setContentSize(NSSize(width: 720, height: 600))
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()

        let introFlow = host.flowTextViews[0]
        let codeView = try XCTUnwrap(host.codeBlockViews.first)
        let middleFlow = host.flowTextViews[1]
        let tableView = try XCTUnwrap(host.tableBlockViews.first)
        let outroFlow = host.flowTextViews[2]

        // 1. FlowSegment end -> Right -> CodeBlock start -> Left -> FlowSegment end.
        window.makeFirstResponder(introFlow)
        introFlow.setSelectedRange(NSRange(location: (introFlow.string as NSString).length, length: 0))
        introFlow.moveRight(nil)
        XCTAssertTrue(window.firstResponder === codeView.codeTextView)
        XCTAssertEqual(codeView.codeTextView.selectedRange(), NSRange(location: 0, length: 0))

        codeView.codeTextView.moveLeft(nil)
        XCTAssertTrue(window.firstResponder === introFlow)
        XCTAssertEqual(introFlow.selectedRange(), NSRange(location: (introFlow.string as NSString).length, length: 0))

        // 2. CodeBlock end -> Right -> Middle FlowSegment start.
        codeView.focusFromBelow()
        XCTAssertTrue(window.firstResponder === codeView.codeTextView)
        codeView.codeTextView.moveRight(nil)
        XCTAssertTrue(window.firstResponder === middleFlow)
        XCTAssertEqual(middleFlow.selectedRange(), NSRange(location: 0, length: 0))

        // 3. FlowSegment end -> Right -> Table (0,0) -> traverse cells with Right -> exit to Outro without adding rows.
        middleFlow.setSelectedRange(NSRange(location: (middleFlow.string as NSString).length, length: 0))
        middleFlow.moveRight(nil)
        XCTAssertEqual(tableView.activeCell, TableCellCoordinate(row: 0, column: 0))
        XCTAssertEqual(tableView.cellView(at: TableCellCoordinate(row: 0, column: 0))?.selectedRange(), NSRange(location: 0, length: 0))

        let c00 = try XCTUnwrap(tableView.cellView(at: TableCellCoordinate(row: 0, column: 0)))
        c00.setSelectedRange(NSRange(location: (c00.string as NSString).length, length: 0))
        c00.moveRight(nil)
        XCTAssertEqual(tableView.activeCell, TableCellCoordinate(row: 0, column: 1))

        let c01 = try XCTUnwrap(tableView.cellView(at: TableCellCoordinate(row: 0, column: 1)))
        c01.setSelectedRange(NSRange(location: (c01.string as NSString).length, length: 0))
        c01.moveRight(nil)
        XCTAssertEqual(tableView.activeCell, TableCellCoordinate(row: 1, column: 0))

        let c10 = try XCTUnwrap(tableView.cellView(at: TableCellCoordinate(row: 1, column: 0)))
        c10.setSelectedRange(NSRange(location: (c10.string as NSString).length, length: 0))
        c10.moveRight(nil)
        XCTAssertEqual(tableView.activeCell, TableCellCoordinate(row: 1, column: 1))

        // Right at end of last cell exits below to Outro without appending a new row.
        let c11 = try XCTUnwrap(tableView.cellView(at: TableCellCoordinate(row: 1, column: 1)))
        c11.setSelectedRange(NSRange(location: (c11.string as NSString).length, length: 0))
        c11.moveRight(nil)
        XCTAssertTrue(window.firstResponder === outroFlow)
        XCTAssertEqual(outroFlow.selectedRange(), NSRange(location: 0, length: 0))
        XCTAssertEqual(tableView.rowViews.count, 2)

        // Left at start of (0,1) moves to end of (0,0), and Left at start of (0,0) exits above to Middle FlowSegment.
        tableView.focusCell(at: TableCellCoordinate(row: 0, column: 1), utf16Offset: 0)
        tableView.cellView(at: TableCellCoordinate(row: 0, column: 1))?.moveLeft(nil)
        XCTAssertEqual(tableView.activeCell, TableCellCoordinate(row: 0, column: 0))
        XCTAssertEqual(
            tableView.cellView(at: TableCellCoordinate(row: 0, column: 0))?.selectedRange(),
            NSRange(location: ("H1" as NSString).length, length: 0)
        )
        tableView.focusCell(at: TableCellCoordinate(row: 0, column: 0), utf16Offset: 0)
        tableView.cellView(at: TableCellCoordinate(row: 0, column: 0))?.moveLeft(nil)
        XCTAssertTrue(window.firstResponder === middleFlow)
        XCTAssertEqual(middleFlow.selectedRange(), NSRange(location: (middleFlow.string as NSString).length, length: 0))

        // 4. Split contiguous FlowSegments (50 paragraphs) cross seamlessly with Left / Right.
        let longMarkdown = (1...50).map { "Paragraph \($0)." }.joined(separator: "\n\n") + "\n"
        let longSession = EditorSession(assetStore: InMemoryAssetStore())
        longSession.load(markdown: longMarkdown)
        let longWC = LeafWindowController(session: longSession, appearanceStore: store, onUserEdit: {})
        defer { longWC.close() }
        let longWin = try XCTUnwrap(longWC.window)
        let longHost = longWC.canvasHost
        longHost.reduceMotionOverride = true
        longWin.setContentSize(NSSize(width: 720, height: 600))
        longWin.layoutIfNeeded()
        longHost.layoutSubtreeIfNeeded()

        XCTAssertGreaterThanOrEqual(longHost.canvasItems.count, 2)
        let seg0View = try XCTUnwrap(longHost.ensureMountedView(for: longHost.canvasItems[0]) as? FlowTextView)
        let seg1View = try XCTUnwrap(longHost.ensureMountedView(for: longHost.canvasItems[1]) as? FlowTextView)

        longWin.makeFirstResponder(seg0View)
        seg0View.setSelectedRange(NSRange(location: (seg0View.string as NSString).length, length: 0))
        seg0View.moveRight(nil)
        XCTAssertTrue(longWin.firstResponder === seg1View)
        XCTAssertEqual(seg1View.selectedRange(), NSRange(location: 0, length: 0))

        seg1View.moveLeft(nil)
        XCTAssertTrue(longWin.firstResponder === seg0View)
        XCTAssertEqual(seg0View.selectedRange(), NSRange(location: (seg0View.string as NSString).length, length: 0))
    }

    @MainActor
    private final class MockFileDraggingInfo: NSObject, NSDraggingInfo {
        let draggingPasteboard: NSPasteboard

        init(pasteboard: NSPasteboard) {
            self.draggingPasteboard = pasteboard
        }

        var draggingDestinationWindow: NSWindow? { nil }
        var draggingSourceOperationMask: NSDragOperation { .copy }
        var draggingLocation: NSPoint { .zero }
        var draggedImageLocation: NSPoint { .zero }
        nonisolated var draggedImage: NSImage? { nil }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 0 }
        var draggingFormation: NSDraggingFormation {
            get { .default }
            set {}
        }
        var animatesToDestination: Bool {
            get { false }
            set {}
        }
        var numberOfValidItemsForDrop: Int {
            get { 1 }
            set {}
        }
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }

        func slideDraggedImage(to screenPoint: NSPoint) {}
        override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
        func enumerateDraggingItems(
            options enumOpts: NSDraggingItemEnumerationOptions,
            for view: NSView?,
            classes classArray: [AnyClass],
            searchOptions: [NSPasteboard.ReadingOptionKey: Any],
            using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
        ) {}
        func resetSpringLoading() {}
    }

    private func currentPhysicalMemoryFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return info.phys_footprint
    }

    private func waitUntil(
        timeoutSeconds: TimeInterval,
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    func testOpeningCleanMarkdownDocumentRecordsOpenRecent() async throws {
        let controller = LeafDocumentController()

        // A blank untitled document must not add an entry to Open Recent.
        let recentBeforeBlank = controller.recentDocumentURLs
        let blank = try XCTUnwrap(try controller.openUntitledDocumentAndDisplay(false) as? LeafDocument)
        defer { if controller.documents.contains(blank) { blank.close() } }
        XCTAssertEqual(controller.recentDocumentURLs, recentBeforeBlank)

        // Opening a Markdown file without editing it must still record it in Open Recent
        // even while AppKit registration is deferred.
        let fileURL = tempDirectory.appendingPathComponent("recent-check.md").standardizedFileURL
        try "# Recent Check".write(to: fileURL, atomically: true, encoding: .utf8)
        let (opened, _) = try await controller.openDocument(withContentsOf: fileURL, display: false)
        XCTAssertFalse(opened.isDocumentEdited)
        let targetPath = fileURL.resolvingSymlinksInPath()
        XCTAssertTrue(
            controller.recentDocumentURLs.contains { $0.standardizedFileURL.resolvingSymlinksInPath() == targetPath },
            "Expected clean opened Markdown document to appear in recentDocumentURLs, got: \(controller.recentDocumentURLs)"
        )
        opened.close()

        // Closing the clean document without editing must keep it in Open Recent.
        XCTAssertTrue(
            controller.recentDocumentURLs.contains { $0.standardizedFileURL.resolvingSymlinksInPath() == targetPath }
        )

        // Also verify the shared controller and File -> Open Recent menu receive the entry.
        let shared = NSDocumentController.shared
        let (sharedDoc, _) = try await shared.openDocument(withContentsOf: fileURL, display: true)
        defer { sharedDoc.close() }
        XCTAssertTrue(
            shared.recentDocumentURLs.contains { $0.standardizedFileURL.resolvingSymlinksInPath() == targetPath }
        )

        let fileMenu = try XCTUnwrap(
            NSApplication.shared.mainMenu?.items.first(where: { $0.submenu?.title == "File" })?.submenu
        )
        let recentMenu = try XCTUnwrap(
            fileMenu.items.first(where: { $0.title == "Open Recent" })?.submenu
        )
        if let delegate = recentMenu.delegate {
            typealias UpdateMenuFn = @convention(c) (AnyObject, Selector, NSMenu, NSEvent?, UInt64) -> Void
            let sel = Selector(("updateMenu:withEvent:withFlags:"))
            if let imp = class_getMethodImplementation(type(of: delegate), sel) {
                unsafeBitCast(imp, to: UpdateMenuFn.self)(delegate, sel, recentMenu, nil, 0)
            }
        }
        XCTAssertTrue(
            recentMenu.items.contains { $0.title == fileURL.lastPathComponent && $0.isEnabled },
            "Expected File -> Open Recent to list \(fileURL.lastPathComponent), got: \(recentMenu.items.map(\.title))"
        )
    }

    func testSVGImagesLocalAndRemoteDecodeAtRetinaScaleAndRespectPixelBudget() async throws {
        let diagramSVG = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <svg width="811" height="501" viewBox="0 0 811 501" fill="none" xmlns="http://www.w3.org/2000/svg">
            <rect width="811" height="501" rx="16" fill="#F2F2F2"/>
            <path d="M40 420 L760 80" stroke="#1A1A1A" stroke-width="6"/>
        </svg>
        """.utf8)
        let badgeSVG = Data("""
        <svg viewBox="0 0 90 20" xmlns="http://www.w3.org/2000/svg">
            <rect width="90" height="20" fill="#2EA043"/>
        </svg>
        """.utf8)
        let hugeSVG = Data("""
        <svg width="20000" height="10000" xmlns="http://www.w3.org/2000/svg">
            <rect width="20000" height="10000" fill="#5533CC"/>
        </svg>
        """.utf8)
        let emptySVG = Data("""
        <svg width="0" height="0" xmlns="http://www.w3.org/2000/svg"></svg>
        """.utf8)

        // 1. Direct downsampler checks: 1x, 2x Retina, small badge (not upscaled), huge SVG (pixel budget), invalid/empty SVG.
        let decoded1x = try ImageIODownsampler.downsample(
            data: diagramSVG,
            targetPixelWidth: 648,
            maxPixelHeight: 560,
            backingScale: 1.0
        )
        XCTAssertEqual(decoded1x.decodedPixelSize, CGSize(width: 648, height: 400))
        XCTAssertEqual(decoded1x.intrinsicPixelSize, CGSize(width: 811, height: 501))

        let decoded2x = try ImageIODownsampler.downsample(
            data: diagramSVG,
            targetPixelWidth: 1296,
            maxPixelHeight: 1120,
            backingScale: 2.0
        )
        XCTAssertGreaterThan(decoded2x.decodedPixelSize.width, 811)
        XCTAssertLessThanOrEqual(decoded2x.memoryBytes, 3 * 1024 * 1024 + 65_536)
        XCTAssertEqual(decoded2x.intrinsicPixelSize, CGSize(width: 1622, height: 1002))

        let badge2x = try ImageIODownsampler.downsample(
            data: badgeSVG,
            targetPixelWidth: 1296,
            maxPixelHeight: 1120,
            backingScale: 2.0
        )
        XCTAssertEqual(badge2x.decodedPixelSize, CGSize(width: 180, height: 40))

        let hugeDecoded = try ImageIODownsampler.downsample(
            data: hugeSVG,
            targetPixelWidth: 1296,
            maxPixelHeight: 1120,
            backingScale: 2.0
        )
        XCTAssertLessThanOrEqual(hugeDecoded.memoryBytes, 3 * 1024 * 1024 + 65_536)

        XCTAssertThrowsError(try ImageIODownsampler.downsample(
            data: emptySVG,
            targetPixelWidth: 400,
            maxPixelHeight: 400
        )) { error in
            XCTAssertEqual(error as? ImageAssetError, .decodeFailed)
        }
        XCTAssertThrowsError(try ImageIODownsampler.downsample(
            data: Data("<html><body>Not an image</body></html>".utf8),
            targetPixelWidth: 400,
            maxPixelHeight: 400
        )) { error in
            XCTAssertEqual(error as? ImageAssetError, .decodeFailed)
        }

        // 2. End-to-end EditorCanvasHost loading both local and remote SVG images at 2x Retina.
        let docDir = tempDirectory.appendingPathComponent("svg-doc", isDirectory: true)
        let assetsDir = docDir.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)
        try diagramSVG.write(to: assetsDir.appendingPathComponent("local-chart.svg"))

        let docURL = docDir.appendingPathComponent("mindset.md")
        let markdown = """
        ![Remote SVG](https://cdn.example.com/chart.svg)

        ![Local SVG](assets/local-chart.svg)
        """ + "\n"
        try markdown.write(to: docURL, atomically: true, encoding: .utf8)

        let pipeline = ImageAssetPipeline(maxMemoryBytes: 8 * 1024 * 1024) { url in
            if url.lastPathComponent == "chart.svg" {
                return diagramSVG
            }
            throw ImageAssetError.httpError(404)
        }

        let session = EditorSession(assetStore: FileSystemAssetStore(), documentURL: docURL)
        session.load(markdown: markdown, documentURL: docURL)

        let host = EditorCanvasHost(session: session, imagePipeline: pipeline)
        host.imageBackingScaleOverride = 2.0
        host.frame = NSRect(x: 0, y: 0, width: 760, height: 800)
        host.layoutSubtreeIfNeeded()

        XCTAssertEqual(host.imageBlockViews.count, 2)
        let loaded = await waitUntil(timeoutSeconds: 5) {
            host.imageBlockViews.allSatisfy {
                if case .loaded = $0.loadState { return true }
                return false
            }
        }
        XCTAssertTrue(loaded, "Expected both SVG images to load; states: \(host.imageBlockViews.map(\.loadState))")
        for view in host.imageBlockViews {
            XCTAssertNotNil(view.renderedCGImage)
            // Content width is 760 - 112 = 648pt; an 811x501 SVG at 2x Retina should display at full 648pt width (~401pt tall), not shrunk to 405pt.
            let requiredHeight = view.computeRequiredHeight(forWidth: 648)
            XCTAssertGreaterThan(requiredHeight, 380)
        }
    }

    func testAppBundleAllowsCleartextHTTPImageLoading() {
        let ats = Bundle.main.object(forInfoDictionaryKey: "NSAppTransportSecurity") as? [String: Any]
        XCTAssertEqual(ats?["NSAllowsArbitraryLoads"] as? Bool, true)
    }

    // MARK: - Mermaid Rendering, Interaction, Language Switching & Export

    @MainActor
    private final class MockMermaidRenderer: MermaidRendering {
        var renderRequests: [(source: String, theme: MermaidThemeTokens)] = []
        var failSourcesContaining: String?

        func render(
            source: String,
            theme: MermaidThemeTokens,
            scale: CGFloat,
            preferredWidth: CGFloat
        ) async throws -> MermaidRenderOutput {
            renderRequests.append((source, theme))
            if let needle = failSourcesContaining, source.contains(needle) {
                throw MermaidRenderError.syntaxError(message: "Parse error on line 2: unexpected token", line: 2)
            }
            let width: CGFloat = source.contains("WIDE") ? 1200 : 320
            let height: CGFloat = 180
            let cg = Self.makeSolidCGImage(width: Int(width * scale), height: Int(height * scale), alpha: 0.0)
            return MermaidRenderOutput(
                image: cg,
                logicalSize: CGSize(width: width, height: height),
                svg: "<svg width=\"\(Int(width))\" height=\"\(Int(height))\"><a href=\"javascript:alert(1)\">ok</a></svg>",
                scale: scale,
                theme: theme
            )
        }

        func exportPNGData(
            from output: MermaidRenderOutput,
            backgroundColor: NSColor,
            padding: CGFloat
        ) -> Data? {
            SharedWebKitMermaidRenderer.shared.exportPNGData(
                from: output,
                backgroundColor: backgroundColor,
                padding: padding
            )
        }

        func sanitizedSVG(from rawSVG: String) -> String {
            SharedWebKitMermaidRenderer.sanitizeSVGString(rawSVG)
        }

        private static func makeSolidCGImage(width: Int, height: Int, alpha: CGFloat) -> CGImage {
            let ctx = CGContext(
                data: nil,
                width: max(1, width),
                height: max(1, height),
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )!
            ctx.setFillColor(NSColor(srgbRed: 0.2, green: 0.5, blue: 0.9, alpha: alpha).cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            return ctx.makeImage()!
        }
    }

    func testMermaidBlockViewInteractionStatesErrorPreservationLanguageSwitchFindAndExport() async throws {
        let mock = MockMermaidRenderer()
        let markdown = """
        ```mermaid
        flowchart TD
            A[开始] --> B[结束]
        ```

        正文段落
        """ + "\n"

        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: markdown)

        let host = EditorCanvasHost(session: session, mermaidRenderer: mock)
        host.reduceMotionOverride = true
        host.imageBackingScaleOverride = 2.0

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 880, height: 720),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer {
            host.teardown()
            window.close()
        }
        host.frame = NSRect(x: 0, y: 0, width: 880, height: 720)
        host.layoutSubtreeIfNeeded()

        // 1. Opening a document starting with Mermaid keeps it in View mode and prefers the first Flow Segment for initial focus.
        XCTAssertEqual(host.mermaidBlockViews.count, 1)
        XCTAssertEqual(host.codeBlockViews.count, 0)
        let mermaidView = host.mermaidBlockViews[0]
        XCTAssertFalse(mermaidView.isEditingSource)
        XCTAssertTrue(host.initialFocusView is FlowTextView)

        let renderedInitial = await waitUntil(timeoutSeconds: 2) {
            mermaidView.lastValidOutput != nil
        }
        XCTAssertTrue(renderedInitial)
        XCTAssertNil(mermaidView.latestErrorMessage)

        // 2. Single-click selects the diagram (Option 2) WITHOUT entering edit mode; Enter enters edit mode.
        mermaidView.selectDiagram()
        XCTAssertTrue(mermaidView.isDiagramSelected)
        XCTAssertFalse(mermaidView.isEditingSource)
        XCTAssertTrue(mermaidView.isViewControlsVisible)
        XCTAssertTrue(window.firstResponder === mermaidView.diagramSurfaceView)

        mermaidView.diagramSurfaceView.insertNewline(nil)
        XCTAssertTrue(mermaidView.isEditingSource)
        XCTAssertFalse(mermaidView.isDiagramSelected)
        XCTAssertTrue(window.firstResponder === mermaidView.codeTextView)

        // 3. Invalid syntax while typing keeps last valid rendered output and surfaces error message.
        mock.failSourcesContaining = "BROKEN"
        mermaidView.codeTextView.string = "flowchart TD\n    BROKEN -->"
        mermaidView.textDidChange(Notification(name: NSText.didChangeNotification, object: mermaidView.codeTextView))

        let errored = await waitUntil(timeoutSeconds: 2) {
            mermaidView.latestErrorMessage != nil
        }
        XCTAssertTrue(errored)
        XCTAssertNotNil(mermaidView.lastValidOutput, "Last valid diagram must stay visible (dimmed) during syntax error")
        XCTAssertTrue(mermaidView.latestErrorMessage?.contains("第 2 行") == true)

        // Fixing syntax clears error and refreshes preview.
        mock.failSourcesContaining = nil
        mermaidView.codeTextView.string = "flowchart TD\n    A[更新] --> B[完成]"
        mermaidView.textDidChange(Notification(name: NSText.didChangeNotification, object: mermaidView.codeTextView))

        let recovered = await waitUntil(timeoutSeconds: 2) {
            mermaidView.latestErrorMessage == nil && mermaidView.rawSource.contains("更新")
        }
        XCTAssertTrue(recovered)

        // 4. Esc collapses edit mode back to view mode (diagram selected).
        mermaidView.cancelOperation(nil)
        XCTAssertFalse(mermaidView.isEditingSource)
        XCTAssertTrue(mermaidView.isDiagramSelected)

        // 5. Find match inside Mermaid source auto-expands edit mode and highlights match.
        host.showFindBar(nil)
        host.updateFindQuery("更新")
        XCTAssertTrue(mermaidView.isEditingSource)
        XCTAssertEqual(mermaidView.findMatchRanges.count, 1)
        host.dismissFindBar(nil)

        // 6. Export PNG fills theme background (non-transparent pixel at corner) and SVG strips javascript: URI.
        let pngData = try XCTUnwrap(mermaidView.makeExportPNGData())
        let pngImage = try XCTUnwrap(NSBitmapImageRep(data: pngData))
        let cornerColor = try XCTUnwrap(pngImage.colorAt(x: 2, y: 2))
        XCTAssertGreaterThan(cornerColor.alphaComponent, 0.95, "Exported PNG must have opaque theme background fill")

        let exportedSVG = try XCTUnwrap(mermaidView.makeExportSVGString())
        XCTAssertFalse(exportedSVG.lowercased().contains("javascript:"))

        // 7. Two-way language switching: Mermaid -> Swift swaps to CodeBlockView; Undo restores MermaidBlockView.
        mermaidView.selectLanguage("swift")
        XCTAssertEqual(host.mermaidBlockViews.count, 0)
        XCTAssertEqual(host.codeBlockViews.count, 1)
        XCTAssertEqual(host.codeBlockViews[0].language, "swift")

        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(host.mermaidBlockViews.count, 1)
        XCTAssertEqual(host.codeBlockViews.count, 0)

        // Switch Swift -> Mermaid via CodeBlockView language selector.
        host.mermaidBlockViews[0].selectLanguage("swift")
        XCTAssertEqual(host.codeBlockViews.count, 1)
        host.codeBlockViews[0].selectLanguage("mermaid")
        XCTAssertEqual(host.mermaidBlockViews.count, 1)
        XCTAssertEqual(host.codeBlockViews.count, 0)

        // 8. Pressing Delete while selected in View mode removes the Mermaid block cleanly.
        let currentMermaid = host.mermaidBlockViews[0]
        currentMermaid.setEditingSource(false, focusEditor: false, notifyHeight: false)
        currentMermaid.selectDiagram()
        currentMermaid.diagramSurfaceView.deleteBackward(nil)
        XCTAssertEqual(host.mermaidBlockViews.count, 0)
        XCTAssertEqual(session.blocks.map(\.plainText), ["正文段落"])
    }

    func testSharedWebKitMermaidRendererRendersEndToEndSanitizesSVGAndReclaimsIdleWebView() async throws {
        // Ensure bundled mermaid.min.js is packaged into Leaf.app/Contents/Resources
        let scriptURL = Bundle.main.url(forResource: "mermaid.min", withExtension: "js")
        XCTAssertNotNil(scriptURL, "mermaid.min.js must be bundled in Leaf.app Resources")

        let renderer = SharedWebKitMermaidRenderer(idleTeardownDelay: .milliseconds(400))
        defer { renderer.teardownNow() }
        XCTAssertFalse(renderer.hasActiveWebView, "WebView must stay unallocated before first Mermaid render")

        let appearance = NSAppearance(named: .darkAqua) ?? NSAppearance.currentDrawing()
        let midnightTokens = MermaidThemeTokens.from(palette: LeafTheme.palette(for: .midnight), appearance: appearance)

        // 1. Real Flowchart + CJK render
        let flowOutput = try await renderer.render(
            source: "flowchart TD\n    A[开始] --> B{判断}\n    B -->|是| C[完成]",
            theme: midnightTokens,
            scale: 2.0,
            preferredWidth: 720
        )
        XCTAssertGreaterThan(flowOutput.logicalSize.width, 80)
        XCTAssertGreaterThan(flowOutput.logicalSize.height, 80)
        XCTAssertTrue(flowOutput.svg.contains("<svg"))
        XCTAssertTrue(renderer.hasActiveWebView)

        // 2. Real syntax error throws structured MermaidRenderError.syntaxError
        do {
            _ = try await renderer.render(
                source: "flowchart TD\n    A[坏语法] -->",
                theme: midnightTokens,
                scale: 2.0,
                preferredWidth: 720
            )
            XCTFail("Expected syntax error for incomplete Mermaid diagram")
        } catch let err as MermaidRenderError {
            if case .syntaxError(let msg, _) = err {
                XCTAssertFalse(msg.isEmpty)
            } else {
                XCTFail("Expected MermaidRenderError.syntaxError, got \(err)")
            }
        }

        // 3. SVG sanitization removes script tags, event handlers, and javascript: hrefs
        let dirtySVG = "<svg><script>alert(1)</script><a onclick=\"bad()\" href=\"javascript:alert(2)\">x</a></svg>"
        let cleanSVG = renderer.sanitizedSVG(from: dirtySVG)
        XCTAssertFalse(cleanSVG.contains("<script"))
        XCTAssertFalse(cleanSVG.contains("onclick"))
        XCTAssertFalse(cleanSVG.lowercased().contains("javascript:"))

        // 4. Idle teardown automatically releases WKWebView after grace period
        let tornDown = await waitUntil(timeoutSeconds: 3.0) {
            !renderer.hasActiveWebView
        }
        XCTAssertTrue(tornDown, "Shared WKWebView should automatically tear down after idle timeout")
    }

    func testCodeMermaidAndHTMLHeaderControlsDoNotOccludeFirstLineText() throws {
        // 1. Standalone code block at top of document: header sits above the box without clipping or overlapping text.
        let topMarkdown = """
        ```text
        /pr 请基于当前分支相对于 main 的所有改动 (git diff main...HEAD), 结合 recon-integrity-bulk-triage 的 spec 和 tickets，生成完整的 PR 描述。
        ```
        """ + "\n"
        let topSession = EditorSession(assetStore: InMemoryAssetStore())
        topSession.load(markdown: topMarkdown)
        let topWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let topHost = EditorCanvasHost(session: topSession)
        topHost.frame = NSRect(x: 0, y: 0, width: 820, height: 480)
        topWindow.contentView = topHost
        topHost.layoutSubtreeIfNeeded()

        let topCodeView = try XCTUnwrap(topHost.codeBlockViews.first)
        XCTAssertGreaterThanOrEqual(topCodeView.frame.minY, 6.0)
        XCTAssertTrue(topWindow.makeFirstResponder(topCodeView.codeTextView))
        topCodeView.layoutSubtreeIfNeeded()
        XCTAssertTrue(topCodeView.isControlsVisible)
        XCTAssertLessThanOrEqual(topCodeView.languagePopup.frame.maxY, topCodeView.codeBoxView.frame.minY)
        XCTAssertLessThanOrEqual(topCodeView.lineNumbersButton.frame.maxY, topCodeView.codeBoxView.frame.minY)

        let firstLineRect = topCodeView.boundingRectInSelf(forUTF16Range: 0..<10)
        XCTAssertFalse(
            topCodeView.languagePopup.frame.intersects(firstLineRect),
            "Code block language selector must not intersect first-line code text"
        )
        XCTAssertGreaterThanOrEqual(firstLineRect.minY, topCodeView.codeBoxView.frame.minY)

        // Transparent header strip passes clicks through on the left, while hitting the visible controls on the right.
        let leftStripPoint = NSPoint(x: topCodeView.frame.minX + 12, y: topCodeView.frame.minY + 8)
        XCTAssertNil(topCodeView.hitTest(leftStripPoint))
        let popupHitPoint = NSPoint(
            x: topCodeView.frame.minX + topCodeView.languagePopup.frame.midX,
            y: topCodeView.frame.minY + topCodeView.languagePopup.frame.midY
        )
        XCTAssertNotNil(topCodeView.hitTest(popupHitPoint))

        // 2. Code block following a paragraph preserves the visible 12pt margin and keeps controls above the box.
        let multiMarkdown = """
        Preceding paragraph line.

        ```swift
        let longLine = "abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz0123456789"
        ```

        ```mermaid
        flowchart TD
            A[Start] --> B[End]
        ```

        <div class="card"><p>Hello HTML block</p></div>
        """ + "\n"
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: multiMarkdown)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let host = EditorCanvasHost(session: session)
        host.frame = NSRect(x: 0, y: 0, width: 820, height: 640)
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        let flowView = try XCTUnwrap(host.flowTextViews.first)
        let codeView = try XCTUnwrap(host.codeBlockViews.first)
        let visibleCodeTopY = codeView.frame.minY + codeView.headerStripHeight
        XCTAssertEqual(visibleCodeTopY - flowView.frame.maxY, 12.0, accuracy: 0.5)

        // When hidden, clicking anywhere in the header strip passes through.
        XCTAssertFalse(codeView.isControlsVisible)
        let hiddenRightStripPoint = NSPoint(x: codeView.frame.maxX - 24, y: codeView.frame.minY + 8)
        XCTAssertNil(codeView.hitTest(hiddenRightStripPoint))

        // 3. Mermaid edit mode places its header controls strictly above editorBox.
        let mermaidView = try XCTUnwrap(host.mermaidBlockViews.first)
        mermaidView.setEditingSource(true, focusEditor: true, notifyHeight: true)
        host.layoutSubtreeIfNeeded()
        mermaidView.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(mermaidView.languagePopup.frame.maxY, mermaidView.editorBox.frame.minY)
        let mermaidFirstLine = mermaidView.boundingRectInSelf(forUTF16Range: 0..<8)
        XCTAssertFalse(mermaidView.languagePopup.frame.intersects(mermaidFirstLine))
        let mermaidLeftStrip = NSPoint(x: mermaidView.frame.minX + 12, y: mermaidView.frame.minY + 8)
        XCTAssertNil(mermaidView.hitTest(mermaidLeftStrip))

        // 4. HTML edit mode places the HTML toggle badge strictly above editorBoxView.
        let htmlView = try XCTUnwrap(host.htmlBlockViews.first)
        htmlView.setEditingSource(true, focusEditor: true, notifyHeight: true)
        host.layoutSubtreeIfNeeded()
        htmlView.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(htmlView.htmlToggleButton.frame.maxY, htmlView.editorBoxView.frame.minY)
        let htmlFirstLine = htmlView.boundingRectInSelf(forUTF16Range: 0..<8)
        XCTAssertFalse(htmlView.htmlToggleButton.frame.intersects(htmlFirstLine))
        let htmlLeftStrip = NSPoint(x: htmlView.frame.minX + 12, y: htmlView.frame.minY + 8)
        XCTAssertNil(htmlView.hitTest(htmlLeftStrip))
    }

    func testCodeBlockIMECommitPreservesCmdACXVZAndTwoStageSelectAll() throws {
        let markdown = """
        Leading paragraph.

        ```text
        hello
        ```

        Trailing paragraph.
        """ + "\n"
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: markdown)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 520),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let host = EditorCanvasHost(session: session)
        let pb = NSPasteboard(name: NSPasteboard.Name("leaf.test.code-shortcuts.\(UUID().uuidString)"))
        pb.clearContents()
        host.clipboardPasteboard = pb
        host.frame = NSRect(x: 0, y: 0, width: 820, height: 520)
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        let codeView = try XCTUnwrap(host.codeBlockViews.first)
        XCTAssertTrue(window.makeFirstResponder(codeView.codeTextView))
        codeView.codeTextView.setSelectedRange(NSRange(location: 5, length: 0))

        // 1. Simulate real macOS Chinese IME composition + commit via insertText (without explicit unmarkText).
        codeView.codeTextView.setMarkedText(
            "nihao",
            selectedRange: NSRange(location: 5, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(session.isComposing)
        codeView.codeTextView.insertText(" 你好", replacementRange: codeView.codeTextView.markedRange())
        XCTAssertFalse(codeView.codeTextView.hasMarkedText())
        XCTAssertFalse(session.isComposing, "Committing IME text in CodeEditorTextView must clear session.isComposing")
        XCTAssertEqual(codeView.codeTextView.string, "hello 你好")

        // 2. First Cmd+A inside the code block selects all code inside that block (not the whole document).
        let cmdA = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "a",
            charactersIgnoringModifiers: "a",
            isARepeat: false,
            keyCode: 0
        ))
        XCTAssertTrue(host.performKeyEquivalent(with: cmdA))
        let expectedLen = ("hello 你好" as NSString).length
        XCTAssertEqual(codeView.codeTextView.selectedRange(), NSRange(location: 0, length: expectedLen))
        XCTAssertFalse(session.hasCrossBlockSelection)

        // 3. Copy / Cut / Paste / Select All menu validation & actions work right after IME commit.
        let copyItem = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        let cutItem = NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        let selectAllItem = NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        XCTAssertTrue(codeView.codeTextView.validateUserInterfaceItem(copyItem))
        XCTAssertTrue(codeView.codeTextView.validateUserInterfaceItem(cutItem))
        XCTAssertTrue(codeView.codeTextView.validateUserInterfaceItem(selectAllItem))

        codeView.codeTextView.copy(nil)
        let copied = try XCTUnwrap(pb.string(forType: .string))
        XCTAssertTrue(copied.contains("hello 你好"))

        // Partial selection copies exact raw code substring.
        codeView.codeTextView.setSelectedRange(NSRange(location: 6, length: 2))
        codeView.codeTextView.copy(nil)
        XCTAssertEqual(pb.string(forType: .string), "你好")

        // 4. Pressing Cmd+A twice expands from code-block selection to full-document selection.
        XCTAssertTrue(host.performKeyEquivalent(with: cmdA))
        XCTAssertEqual(codeView.codeTextView.selectedRange(), NSRange(location: 0, length: expectedLen))
        XCTAssertFalse(session.hasCrossBlockSelection)

        XCTAssertTrue(host.performKeyEquivalent(with: cmdA))
        XCTAssertTrue(session.hasCrossBlockSelection)
        XCTAssertEqual(host.flowTextViews[0].crossBlockSelectedRange, 0..<("Leading paragraph." as NSString).length)
        XCTAssertEqual(host.flowTextViews[1].crossBlockSelectedRange, 0..<("Trailing paragraph." as NSString).length)
    }

    func testClickingBelowTrailingCodeBlockCreatesAndFocusesNewParagraphWhileDragStillSelects() throws {
        let markdown = """
        ```swift
        let answer = 42
        ```
        """ + "\n"
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: markdown)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 520),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let host = EditorCanvasHost(session: session)
        host.frame = NSRect(x: 0, y: 0, width: 820, height: 520)
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        XCTAssertEqual(host.codeBlockViews.count, 1)
        XCTAssertEqual(host.flowTextViews.count, 0)
        let codeView = host.codeBlockViews[0]

        // 1. Dragging upward from empty space below the code block selects text instead of inserting a paragraph.
        let belowPoint = NSPoint(x: codeView.frame.midX, y: codeView.frame.maxY + 40)
        let insideCodePoint = NSPoint(x: codeView.frame.minX + 16, y: codeView.frame.maxY - 12)
        host.beginDragSelection(atDocumentPoint: belowPoint, extending: false)
        host.updateDragSelection(toDocumentPoint: insideCodePoint)
        _ = host.endDragSelection()
        XCTAssertEqual(host.flowTextViews.count, 0, "Dragging from below a trailing code block must not create an empty paragraph")
        XCTAssertEqual(session.blocks.count, 1)

        // 2. Simple click below the trailing code block inserts a new empty paragraph below and focuses it.
        host.beginDragSelection(atDocumentPoint: belowPoint, extending: false)
        _ = host.endDragSelection()
        host.layoutSubtreeIfNeeded()

        XCTAssertEqual(session.blocks.count, 2)
        XCTAssertEqual(session.blocks[1].kind, .paragraph)
        XCTAssertEqual(host.flowTextViews.count, 1)
        let newFlow = host.flowTextViews[0]
        XCTAssertTrue(window.firstResponder === newFlow)
        XCTAssertEqual(newFlow.selectedRange(), NSRange(location: 0, length: 0))

        // 3. Clicking below again does NOT add duplicate empty paragraphs.
        let belowNewFlow = NSPoint(x: newFlow.frame.midX, y: newFlow.frame.maxY + 40)
        host.beginDragSelection(atDocumentPoint: belowNewFlow, extending: false)
        _ = host.endDragSelection()
        XCTAssertEqual(session.blocks.count, 2)

        // 4. User can immediately type in the newly created trailing paragraph.
        newFlow.insertText("New line after code", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(session.blocks[1].plainText, "New line after code")
    }

    private func findOpenLeafDocument(at url: URL) -> LeafDocument? {
        let canonical = WorkspaceDirectoryScanner.canonicalURL(url)
        return NSDocumentController.shared.documents.compactMap { $0 as? LeafDocument }.first { doc in
            guard let fileURL = doc.fileURL else { return false }
            return WorkspaceDirectoryScanner.canonicalURL(fileURL) == canonical
        }
    }

    private func openProseLink(
        named label: String,
        in sourceDoc: LeafDocument,
        host: EditorCanvasHost
    ) throws {
        let paraBlock = sourceDoc.session.blocks[0]
        let nsText = paraBlock.plainText as NSString
        let range = nsText.range(of: label)
        XCTAssertNotEqual(range.location, NSNotFound, "Missing prose link label \(label)")
        let flowView = try XCTUnwrap(host.flowTextViews.first)
        flowView.setSelectedRange(NSRange(location: range.location + 1, length: 0))
        flowView.editLink(nil)
        let model = try XCTUnwrap(host.activeLinkPopoverModel)
        XCTAssertTrue(model.isEditingExistingLink)
        XCTAssertTrue(model.canOpen)
        model.openDestination()
        XCTAssertNil(host.activeLinkPopover)
    }

    func testLinkPopoverResolvesLocalMarkdownTargetsFragmentsEncodingsAndExternalURLs() throws {
        let subDir = tempDirectory.appendingPathComponent("sub", isDirectory: true)
        let sourceURL = subDir.appendingPathComponent("index.md")
        let dummySelection = DocumentSelection.collapsed(at: DocumentPosition(blockID: BlockID(), utf16Offset: 0))

        func makeModel(destination: String, documentURL: URL? = sourceURL) -> LinkPopoverModel {
            LinkPopoverModel(
                targetSelection: dummySelection,
                isEditingExistingLink: true,
                text: "Link",
                destination: destination,
                documentURL: documentURL
            )
        }

        // Bare Markdown filename resolves to sibling local Markdown, never https://guide.md.
        let sibling = makeModel(destination: "guide.md")
        XCTAssertTrue(sibling.canOpen)
        XCTAssertEqual(
            sibling.resolvedTarget,
            .localMarkdown(LocalMarkdownLinkTarget(
                url: subDir.appendingPathComponent("guide.md").standardizedFileURL,
                fragment: nil,
                rawDestination: "guide.md"
            ))
        )
        XCTAssertEqual(sibling.resolvedURL, subDir.appendingPathComponent("guide.md").standardizedFileURL)

        // Relative path with %20 and fragment splits on first literal '#' and decodes each part once.
        let parentEncoded = makeModel(destination: "../guide%20name.md#intro%201")
        XCTAssertEqual(
            parentEncoded.resolvedTarget,
            .localMarkdown(LocalMarkdownLinkTarget(
                url: tempDirectory.appendingPathComponent("guide name.md").standardizedFileURL,
                fragment: "intro 1",
                rawDestination: "../guide%20name.md#intro%201"
            ))
        )

        // %23 stays part of the filename; %2520 decodes once to literal %20; trailing empty '#' yields nil fragment.
        let encodedHash = makeModel(destination: "a%23b.md#sec%231")
        XCTAssertEqual(
            encodedHash.resolvedTarget,
            .localMarkdown(LocalMarkdownLinkTarget(
                url: subDir.appendingPathComponent("a#b.md").standardizedFileURL,
                fragment: "sec#1",
                rawDestination: "a%23b.md#sec%231"
            ))
        )

        let doubleEncodedSpace = makeModel(destination: "a%2520b.md#")
        XCTAssertEqual(
            doubleEncodedSpace.resolvedTarget,
            .localMarkdown(LocalMarkdownLinkTarget(
                url: subDir.appendingPathComponent("a%20b.md").standardizedFileURL,
                fragment: nil,
                rawDestination: "a%2520b.md#"
            ))
        )

        // Chinese filename with literal space and Chinese fragment.
        let chinese = makeModel(destination: "中文 指南.markdown#概述")
        XCTAssertEqual(
            chinese.resolvedTarget,
            .localMarkdown(LocalMarkdownLinkTarget(
                url: subDir.appendingPathComponent("中文 指南.markdown").standardizedFileURL,
                fragment: "概述",
                rawDestination: "中文 指南.markdown#概述"
            ))
        )

        // Explicit file:// URL pointing to Markdown opens as local Markdown with fragment preserved.
        let fileURLRaw = "file://\(tempDirectory.path)/guide%20name.md#intro"
        let explicitFile = makeModel(destination: fileURLRaw, documentURL: nil)
        XCTAssertEqual(
            explicitFile.resolvedTarget,
            .localMarkdown(LocalMarkdownLinkTarget(
                url: tempDirectory.appendingPathComponent("guide name.md").standardizedFileURL,
                fragment: "intro",
                rawDestination: fileURLRaw
            ))
        )

        // Absolute path works even from an untitled document.
        let absPath = tempDirectory.appendingPathComponent("abs.md").path
        let absoluteModel = makeModel(destination: absPath, documentURL: nil)
        XCTAssertEqual(
            absoluteModel.resolvedTarget,
            .localMarkdown(LocalMarkdownLinkTarget(
                url: tempDirectory.appendingPathComponent("abs.md").standardizedFileURL,
                fragment: nil,
                rawDestination: absPath
            ))
        )

        // Relative Markdown path from an untitled document still enables Open so Leaf can prompt to save.
        let untitledRelative = makeModel(destination: "guide.md", documentURL: nil)
        XCTAssertTrue(untitledRelative.canOpen)
        XCTAssertEqual(untitledRelative.resolvedTarget, .requiresSavedDocument(rawDestination: "guide.md"))
        XCTAssertNil(untitledRelative.resolvedURL)

        // Fragment-only destinations target the current document; non-empty fragments are navigable, lone '#' is not.
        let headingOnly = makeModel(destination: "#%E6%A6%82%E8%BF%B0", documentURL: nil)
        XCTAssertTrue(headingOnly.canOpen)
        XCTAssertEqual(headingOnly.resolvedTarget, .currentDocument(fragment: "概述"))

        let loneHash = makeModel(destination: "#", documentURL: sourceURL)
        XCTAssertFalse(loneHash.canOpen)
        XCTAssertEqual(loneHash.resolvedTarget, .currentDocument(fragment: nil))

        // Arbitrary whitespace-containing non-Markdown text does not resolve to an openable file URL.
        XCTAssertNil(makeModel(destination: "hello world").resolvedTarget)

        // Explicit https:// even ending in .md, bare domains like leaf.app, mailto:, and non-Markdown attachments stay external.
        XCTAssertEqual(
            makeModel(destination: "https://guide.md").resolvedTarget,
            .external(URL(string: "https://guide.md")!)
        )
        XCTAssertEqual(
            makeModel(destination: "leaf.app").resolvedTarget,
            .external(URL(string: "https://leaf.app")!)
        )
        XCTAssertEqual(
            makeModel(destination: "mailto:hello@leaf.app").resolvedTarget,
            .external(URL(string: "mailto:hello@leaf.app")!)
        )
        XCTAssertEqual(
            makeModel(destination: "./diagram.png").resolvedTarget,
            .external(subDir.appendingPathComponent("diagram.png").standardizedFileURL)
        )
        XCTAssertEqual(
            makeModel(destination: "file://remote-host/image.png").resolvedTarget,
            .external(URL(string: "file://remote-host/image.png")!)
        )
    }

    func testOpeningLocalMarkdownLinksFromProseAndTablePopoversOpensDocumentsAndExternalURLs() async throws {
        let manager = NSDocumentController.shared
        let subDir = tempDirectory.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let siblingURL = subDir.appendingPathComponent("guide.md")
        let parentSpacedURL = tempDirectory.appendingPathComponent("guide name.md")
        let hashFileURL = subDir.appendingPathComponent("a#b.md")
        let literalPercentURL = subDir.appendingPathComponent("a%20b.md")
        let chineseURL = subDir.appendingPathComponent("中文 指南.md")
        let absFileURL = tempDirectory.appendingPathComponent("abs.md")
        let tableTargetURL = subDir.appendingPathComponent("table-target.md")
        let diagramURL = subDir.appendingPathComponent("diagram.png")

        try "# Sibling Guide\n".write(to: siblingURL, atomically: true, encoding: .utf8)
        try "# Parent Guide\n\n## Intro\n".write(to: parentSpacedURL, atomically: true, encoding: .utf8)
        try "# Hash File\n".write(to: hashFileURL, atomically: true, encoding: .utf8)
        try "# Literal Percent\n".write(to: literalPercentURL, atomically: true, encoding: .utf8)
        try "# 中文指南\n\n## 概述\n".write(to: chineseURL, atomically: true, encoding: .utf8)
        try "# Absolute Target\n".write(to: absFileURL, atomically: true, encoding: .utf8)
        try "# Table Target\n".write(to: tableTargetURL, atomically: true, encoding: .utf8)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: diagramURL)

        let fileURLDestination = "file://\(absFileURL.path)"
        let sourceURL = subDir.appendingPathComponent("index.md")
        let sourceMarkdown = """
        [Sibling](guide.md) [Parent](../guide%20name.md#intro) [Hash](a%23b.md) [Percent](a%2520b.md#) [Chinese](<中文 指南.md#概述>) [FileURL](\(fileURLDestination)) [Abs](\(absFileURL.path)) [WebMD](https://guide.md) [Domain](leaf.app) [Mail](mailto:hello@leaf.app) [Asset](./diagram.png)

        | 名称 | 链接 |
        | --- | --- |
        | 新文档 | [表内新页](table-target.md) |
        | 复用 | [表内指南](guide.md) |
        | 缺失 | [不存在](missing.md) |
        """ + "\n"
        try sourceMarkdown.write(to: sourceURL, atomically: true, encoding: .utf8)

        let (openedSource, _) = try await manager.openDocument(withContentsOf: sourceURL, display: true)
        let sourceDoc = try XCTUnwrap(openedSource as? LeafDocument)
        var docsToClose: [NSDocument] = [sourceDoc]
        defer {
            for doc in docsToClose where manager.documents.contains(doc) {
                doc.close()
            }
        }

        let sourceWC = try XCTUnwrap(sourceDoc.windowControllers.first as? LeafWindowController)
        let host = sourceWC.canvasHost
        host.frame = NSRect(x: 0, y: 0, width: 820, height: 600)
        host.layoutSubtreeIfNeeded()

        var externalURLs: [URL] = []
        host.urlOpener = { url in
            externalURLs.append(url)
            return true
        }

        // Open all local Markdown variants from the prose link popover.
        let expectedLocalTargets: [(label: String, url: URL)] = [
            ("Sibling", siblingURL),
            ("Parent", parentSpacedURL),
            ("Hash", hashFileURL),
            ("Percent", literalPercentURL),
            ("Chinese", chineseURL),
            ("FileURL", absFileURL),
            ("Abs", absFileURL)
        ]

        for (label, targetURL) in expectedLocalTargets {
            try openProseLink(named: label, in: sourceDoc, host: host)
            let opened = await waitForCondition {
                self.findOpenLeafDocument(at: targetURL) != nil
            }
            XCTAssertTrue(opened, "Expected Leaf to open local Markdown target for \(label): \(targetURL.path)")
            if let targetDoc = findOpenLeafDocument(at: targetURL), !docsToClose.contains(where: { $0 === targetDoc }) {
                docsToClose.append(targetDoc)
            }
        }
        XCTAssertTrue(externalURLs.isEmpty, "Opening local Markdown documents must never invoke system urlOpener")
        XCTAssertFalse(sourceDoc.session.hasDirtyBlocks)
        XCTAssertFalse(sourceDoc.session.canUndo)

        // Open a brand-new not-yet-open Markdown Document from a table cell popover.
        let tableView = try XCTUnwrap(host.tableBlockViews.first)
        tableView.focusCell(at: TableCellCoordinate(row: 1, column: 1), utf16Offset: 1)
        let newTargetCell = try XCTUnwrap(tableView.cellView(at: TableCellCoordinate(row: 1, column: 1)))
        newTargetCell.editLink(nil)
        let tableNewModel = try XCTUnwrap(host.activeLinkPopoverModel)
        XCTAssertEqual(tableNewModel.destination, "table-target.md")
        tableNewModel.openDestination()
        XCTAssertNil(host.activeLinkPopover)
        let openedFromTable = await waitForCondition {
            self.findOpenLeafDocument(at: tableTargetURL) != nil
        }
        XCTAssertTrue(openedFromTable, "Expected table cell link popover to open a new local Markdown document")
        if let tableTargetDoc = findOpenLeafDocument(at: tableTargetURL) {
            docsToClose.append(tableTargetDoc)
        }
        XCTAssertTrue(externalURLs.isEmpty)

        // Reuse an already-open local Markdown Document from a table cell popover.
        tableView.focusCell(at: TableCellCoordinate(row: 2, column: 1), utf16Offset: 1)
        let localCell = try XCTUnwrap(tableView.cellView(at: TableCellCoordinate(row: 2, column: 1)))
        localCell.editLink(nil)
        let tableLocalModel = try XCTUnwrap(host.activeLinkPopoverModel)
        XCTAssertEqual(tableLocalModel.destination, "guide.md")
        tableLocalModel.openDestination()
        XCTAssertNil(host.activeLinkPopover)
        XCTAssertTrue(externalURLs.isEmpty)
        XCTAssertEqual(
            manager.documents.compactMap { $0 as? LeafDocument }.filter {
                $0.fileURL.map(WorkspaceDirectoryScanner.canonicalURL) == WorkspaceDirectoryScanner.canonicalURL(siblingURL)
            }.count,
            1
        )

        // Open missing local Markdown link from a table cell popover: reports error, preserves selection, never calls urlOpener.
        let missingURL = subDir.appendingPathComponent("missing.md")
        tableView.focusCell(at: TableCellCoordinate(row: 3, column: 1), utf16Offset: 1)
        let missingCell = try XCTUnwrap(tableView.cellView(at: TableCellCoordinate(row: 3, column: 1)))
        missingCell.editLink(nil)
        let tableMissingModel = try XCTUnwrap(host.activeLinkPopoverModel)
        XCTAssertEqual(tableMissingModel.destination, "missing.md")
        tableMissingModel.openDestination()
        XCTAssertNil(host.activeLinkPopover)
        XCTAssertEqual(host.lastLinkNavigationError, .documentNotFound(url: missingURL.standardizedFileURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingURL.path))
        XCTAssertTrue(externalURLs.isEmpty)
        XCTAssertEqual(sourceDoc.session.activeTableCellSelection?.coordinate, TableCellCoordinate(row: 3, column: 1))
        XCTAssertFalse(sourceDoc.session.hasDirtyBlocks)
        XCTAssertFalse(sourceDoc.session.canUndo)

        // External URLs (including https://guide.md, bare domain leaf.app, mailto:, and non-Markdown local attachment)
        // each invoke urlOpener exactly once.
        try openProseLink(named: "WebMD", in: sourceDoc, host: host)
        try openProseLink(named: "Domain", in: sourceDoc, host: host)
        try openProseLink(named: "Mail", in: sourceDoc, host: host)
        try openProseLink(named: "Asset", in: sourceDoc, host: host)
        XCTAssertEqual(externalURLs, [
            URL(string: "https://guide.md")!,
            URL(string: "https://leaf.app")!,
            URL(string: "mailto:hello@leaf.app")!,
            diagramURL.standardizedFileURL
        ])
        XCTAssertFalse(sourceDoc.session.hasDirtyBlocks)
        XCTAssertFalse(sourceDoc.session.canUndo)
    }

    func testLocalMarkdownLinkNavigationFailuresPreserveSourceDocumentAndSelection() async throws {
        let manager = NSDocumentController.shared

        // 1. Untitled document opening a relative Markdown path prompts to save first.
        let untitled = try XCTUnwrap(try manager.openUntitledDocumentAndDisplay(true) as? LeafDocument)
        defer { if manager.documents.contains(untitled) { untitled.close() } }
        let untitledWC = try XCTUnwrap(untitled.windowControllers.first as? LeafWindowController)
        let untitledHost = untitledWC.canvasHost
        var untitledExternalURLs: [URL] = []
        untitledHost.urlOpener = { url in
            untitledExternalURLs.append(url)
            return true
        }
        untitled.session.load(markdown: "Read [Guide](guide.md) here.\n", documentURL: nil)
        untitledHost.reloadFromSession(caretPosition: nil, animated: false)
        let untitledFlow = try XCTUnwrap(untitledHost.flowTextViews.first)
        untitledFlow.setSelectedRange(NSRange(location: 6, length: 4))
        untitledFlow.editLink(nil)
        let untitledModel = try XCTUnwrap(untitledHost.activeLinkPopoverModel)
        XCTAssertTrue(untitledModel.canOpen)
        untitledModel.openDestination()
        XCTAssertEqual(untitledHost.lastLinkNavigationError, .requiresSavedDocument(destination: "guide.md"))
        XCTAssertTrue(untitledExternalURLs.isEmpty)
        XCTAssertEqual(untitledFlow.selectedRange(), NSRange(location: 6, length: 4))
        XCTAssertFalse(untitled.session.hasDirtyBlocks)
        XCTAssertFalse(untitled.session.canUndo)

        // 2. Saved document testing missing file, directory path, invalid file:// URL, unreadable file, and unreadable parent dir.
        let dirAsMD = tempDirectory.appendingPathComponent("folder.md", isDirectory: true)
        try FileManager.default.createDirectory(at: dirAsMD, withIntermediateDirectories: true)

        let secretURL = tempDirectory.appendingPathComponent("secret.md")
        try "# Secret\n".write(to: secretURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: secretURL.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: secretURL.path)
        }

        let lockedDir = tempDirectory.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        let lockedDocURL = lockedDir.appendingPathComponent("inside.md")
        try "# Locked\n".write(to: lockedDocURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path)
        }

        let sourceURL = tempDirectory.appendingPathComponent("errors.md")
        try "[Missing](missing.md) [Folder](folder.md) [BadFile](file://remote-host/doc.md) [Secret](secret.md) [Locked](locked/inside.md)\n"
            .write(to: sourceURL, atomically: true, encoding: .utf8)

        let (opened, _) = try await manager.openDocument(withContentsOf: sourceURL, display: true)
        let sourceDoc = try XCTUnwrap(opened as? LeafDocument)
        defer { if manager.documents.contains(sourceDoc) { sourceDoc.close() } }
        let sourceWC = try XCTUnwrap(sourceDoc.windowControllers.first as? LeafWindowController)
        let host = sourceWC.canvasHost
        var externalURLs: [URL] = []
        host.urlOpener = { url in
            externalURLs.append(url)
            return true
        }

        let flowView = try XCTUnwrap(host.flowTextViews.first)
        func triggerLink(_ label: String) throws -> NSRange {
            let nsText = sourceDoc.session.blocks[0].plainText as NSString
            let range = nsText.range(of: label)
            let selection = NSRange(location: range.location + 1, length: 2)
            flowView.setSelectedRange(selection)
            flowView.editLink(nil)
            let model = try XCTUnwrap(host.activeLinkPopoverModel)
            model.openDestination()
            return selection
        }

        let missingSel = try triggerLink("Missing")
        XCTAssertEqual(
            host.lastLinkNavigationError,
            .documentNotFound(url: tempDirectory.appendingPathComponent("missing.md").standardizedFileURL)
        )
        XCTAssertEqual(flowView.selectedRange(), missingSel)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDirectory.appendingPathComponent("missing.md").path))

        let folderSel = try triggerLink("Folder")
        XCTAssertEqual(host.lastLinkNavigationError, .invalidPath(destination: "folder.md"))
        XCTAssertEqual(flowView.selectedRange(), folderSel)

        let badFileSel = try triggerLink("BadFile")
        XCTAssertEqual(host.lastLinkNavigationError, .invalidPath(destination: "file://remote-host/doc.md"))
        XCTAssertEqual(flowView.selectedRange(), badFileSel)

        // Only assert permissionDenied when the current process cannot read 0o000 paths (non-root).
        if !FileManager.default.isReadableFile(atPath: secretURL.path) {
            let secretSel = try triggerLink("Secret")
            XCTAssertEqual(host.lastLinkNavigationError, .permissionDenied(url: secretURL.standardizedFileURL))
            XCTAssertEqual(flowView.selectedRange(), secretSel)

            let lockedSel = try triggerLink("Locked")
            XCTAssertEqual(host.lastLinkNavigationError, .permissionDenied(url: lockedDocURL.standardizedFileURL))
            XCTAssertEqual(flowView.selectedRange(), lockedSel)
        }

        XCTAssertTrue(externalURLs.isEmpty)
        XCTAssertFalse(sourceDoc.session.hasDirtyBlocks)
        XCTAssertFalse(sourceDoc.session.canUndo)
    }

    func testLocalMarkdownLinkNavigationReusesOpenDocumentsPreservesLayoutAndRespectsWorkspaceBoundaries() async throws {
        let manager = NSDocumentController.shared
        let workspaceDir = tempDirectory.appendingPathComponent("workspace", isDirectory: true)
        let subDir = workspaceDir.appendingPathComponent("sub", isDirectory: true)
        let outsideDir = tempDirectory.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let sourceURL = subDir.appendingPathComponent("source.md")
        let inWorkspaceSubGuideURL = subDir.appendingPathComponent("guide.md")
        let inWorkspaceRootGuideURL = workspaceDir.appendingPathComponent("guide.md")
        let alreadyOpenURL = workspaceDir.appendingPathComponent("already-open.md")
        let outsideDocURL = outsideDir.appendingPathComponent("external-doc.md")
        let symlinkAliasURL = subDir.appendingPathComponent("alias-open.md")

        try "# Sub Guide (expected)\n".write(to: inWorkspaceSubGuideURL, atomically: true, encoding: .utf8)
        try "# Root Guide (must not be chosen over source directory)\n".write(to: inWorkspaceRootGuideURL, atomically: true, encoding: .utf8)
        try "# Already Open\n\nOriginal body.\n".write(to: alreadyOpenURL, atomically: true, encoding: .utf8)
        try "# Outside Workspace\n".write(to: outsideDocURL, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: symlinkAliasURL, withDestinationURL: alreadyOpenURL)

        let sourceMarkdown = """
        [Self](./source.md) [OpenRel](../already-open.md) [OpenAlias](alias-open.md) [InWorkspace](guide.md) [Outside](../../outside/external-doc.md)
        """ + "\n"
        try sourceMarkdown.write(to: sourceURL, atomically: true, encoding: .utf8)

        // Open `already-open.md` first in its own standalone window, switch it to Source Mode, and add unsaved edits.
        let (openedExisting, _) = try await manager.openDocument(withContentsOf: alreadyOpenURL, display: true)
        let existingDoc = try XCTUnwrap(openedExisting as? LeafDocument)
        let existingWC = try XCTUnwrap(existingDoc.windowControllers.first as? LeafWindowController)
        let existingWindow = try XCTUnwrap(existingWC.window)
        existingWC.canvasHost.setEditorMode(.source, animated: false)
        existingDoc.session.updateSourceText("# Already Open\n\nUnsaved draft in source mode.\n")
        existingDoc.updateChangeCount(.changeDone)

        // Open `source.md` in a separate window (not tabbed with `already-open.md`) and attach the Workspace.
        let (openedSource, _) = try await manager.openDocument(withContentsOf: sourceURL, display: true)
        let sourceDoc = try XCTUnwrap(openedSource as? LeafDocument)
        let sourceWC = try XCTUnwrap(sourceDoc.windowControllers.first as? LeafWindowController)
        let sourceWindow = try XCTUnwrap(sourceWC.window)
        if sourceWindow.tabGroup === existingWindow.tabGroup {
            sourceWindow.moveTabToNewWindow(nil)
        }
        XCTAssertFalse(sourceWindow.tabGroup === existingWindow.tabGroup)
        sourceWC.openWorkspace(url: workspaceDir, revealSidebar: true, animated: false)

        var docsToClose: [NSDocument] = [existingDoc, sourceDoc]
        defer {
            for doc in docsToClose where manager.documents.contains(doc) {
                doc.updateChangeCount(.changeCleared)
                doc.close()
            }
        }

        let host = sourceWC.canvasHost
        var externalURLs: [URL] = []
        host.urlOpener = { url in
            externalURLs.append(url)
            return true
        }

        // 1. Self-link reuses current document without duplicating windows or dirtying state.
        let countBeforeSelf = manager.documents.count
        try openProseLink(named: "Self", in: sourceDoc, host: host)
        XCTAssertEqual(manager.documents.count, countBeforeSelf)
        XCTAssertFalse(sourceDoc.session.hasDirtyBlocks)

        // 2. Different relative path and symlink to `already-open.md` both reuse the exact existing document,
        // preserving its Source Mode, unsaved edits, and separate side-by-side window layout.
        for label in ["OpenRel", "OpenAlias"] {
            try openProseLink(named: label, in: sourceDoc, host: host)
            XCTAssertEqual(
                manager.documents.compactMap { $0 as? LeafDocument }.filter {
                    $0.fileURL.map(WorkspaceDirectoryScanner.canonicalURL) == WorkspaceDirectoryScanner.canonicalURL(alreadyOpenURL)
                }.count,
                1,
                "Opening \(label) must reuse already-open document"
            )
            XCTAssertEqual(existingDoc.session.mode, .source)
            XCTAssertEqual(existingDoc.session.sourceText, "# Already Open\n\nUnsaved draft in source mode.\n")
            XCTAssertTrue(existingDoc.isDocumentEdited)
            XCTAssertFalse(existingWindow.tabGroup === sourceWindow.tabGroup, "Must preserve existing side-by-side window layout")
            XCTAssertNil(existingWC.sidebarModel.workspaceStore.rootURL)
        }

        // 3. Relative `guide.md` inside a Workspace resolves against source document's directory (`sub/guide.md`),
        // tabs into source window, and inherits the Workspace.
        try openProseLink(named: "InWorkspace", in: sourceDoc, host: host)
        let openedInWorkspace = await waitForCondition {
            guard let doc = self.findOpenLeafDocument(at: inWorkspaceSubGuideURL),
                  let win = doc.windowControllers.first?.window else {
                return false
            }
            return win.tabGroup === sourceWindow.tabGroup
        }
        XCTAssertTrue(openedInWorkspace, "Expected in-workspace link target to open and tab into source window")
        let inWsDoc = try XCTUnwrap(findOpenLeafDocument(at: inWorkspaceSubGuideURL))
        docsToClose.append(inWsDoc)
        XCTAssertNil(findOpenLeafDocument(at: inWorkspaceRootGuideURL), "Relative path must use source directory, not workspace root")
        let inWsWC = try XCTUnwrap(inWsDoc.windowControllers.first as? LeafWindowController)
        let inWsWindow = try XCTUnwrap(inWsWC.window)
        XCTAssertTrue(inWsWindow.tabGroup === sourceWindow.tabGroup)
        XCTAssertEqual(
            inWsWC.sidebarModel.workspaceStore.rootURL.map(WorkspaceDirectoryScanner.canonicalURL),
            WorkspaceDirectoryScanner.canonicalURL(workspaceDir)
        )

        // 4. Target outside the Workspace opens in the tab group without inheriting the source Workspace.
        try openProseLink(named: "Outside", in: sourceDoc, host: host)
        let openedOutside = await waitForCondition {
            guard let doc = self.findOpenLeafDocument(at: outsideDocURL),
                  let win = doc.windowControllers.first?.window else {
                return false
            }
            return win.tabGroup === sourceWindow.tabGroup
        }
        XCTAssertTrue(openedOutside, "Expected outside-workspace link target to open and tab into source window")
        let outsideDoc = try XCTUnwrap(findOpenLeafDocument(at: outsideDocURL))
        docsToClose.append(outsideDoc)
        let outsideWC = try XCTUnwrap(outsideDoc.windowControllers.first as? LeafWindowController)
        let outsideWindow = try XCTUnwrap(outsideWC.window)
        XCTAssertTrue(outsideWindow.tabGroup === sourceWindow.tabGroup)
        XCTAssertNil(outsideWC.sidebarModel.workspaceStore.rootURL)
        XCTAssertFalse(outsideWC.isSidebarVisible)

        XCTAssertTrue(externalURLs.isEmpty)
    }

    func testCurrentDocumentHeadingNavigationFromProseAndTablePopoversIncludingUntitledDocument() throws {
        let manager = NSDocumentController.shared
        let untitled = try XCTUnwrap(try manager.openUntitledDocumentAndDisplay(true) as? LeafDocument)
        defer { if manager.documents.contains(untitled) { untitled.close() } }

        var lines: [String] = []
        lines.append("[Intro](#intro) [EncodedSecond](#%E6%A6%82%E8%BF%B0-1) [Third](#概述-1-1) [Formatted](#section-11) [LoneHash](#) [Missing](#non-existent)")
        lines.append("")
        lines.append("| 章节 | 链接 |")
        lines.append("| --- | --- |")
        lines.append("| 第三项 | [表跳概述](#概述-1-1) |")
        lines.append("| 缺失 | [表缺失](#no-such-heading) |")
        for i in 1...14 {
            lines.append("")
            lines.append("Leading filler paragraph \(i) pushing target headings well below the initial viewport.")
        }
        lines.append("")
        lines.append("## Intro")
        for i in 1...10 {
            lines.append("")
            lines.append("Intro filler paragraph \(i).")
        }
        lines.append("")
        lines.append("## Section `1.1`")
        for i in 1...10 {
            lines.append("")
            lines.append("Section filler paragraph \(i).")
        }
        lines.append("")
        lines.append("## 概述")
        for i in 1...8 {
            lines.append("")
            lines.append("First overview filler paragraph \(i).")
        }
        lines.append("")
        lines.append("## 概述")
        for i in 1...8 {
            lines.append("")
            lines.append("Second overview filler paragraph \(i).")
        }
        lines.append("")
        lines.append("## 概述-1")
        for i in 1...8 {
            lines.append("")
            lines.append("Third overview filler paragraph \(i).")
        }

        untitled.session.load(markdown: lines.joined(separator: "\n") + "\n", documentURL: nil)
        let wc = try XCTUnwrap(untitled.windowControllers.first as? LeafWindowController)
        let window = try XCTUnwrap(wc.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 880, height: 500), display: true)
        let host = wc.canvasHost
        host.reduceMotionOverride = true
        wc.reduceMotionOverride = true
        host.reloadFromSession(caretPosition: nil, animated: false)
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()

        var externalURLs: [URL] = []
        host.urlOpener = { url in
            externalURLs.append(url)
            return true
        }

        let outlineItems = untitled.session.outline.items
        XCTAssertEqual(outlineItems.map(\.title), ["Intro", "Section 1.1", "概述", "概述", "概述-1"])

        // 1. Lone '#' is disabled and does not jump or error.
        let topFlow = try XCTUnwrap(host.flowTextViews.first)
        let topNS = untitled.session.blocks[0].plainText as NSString
        let loneRange = topNS.range(of: "LoneHash")
        topFlow.setSelectedRange(NSRange(location: loneRange.location + 1, length: 0))
        topFlow.editLink(nil)
        let loneModel = try XCTUnwrap(host.activeLinkPopoverModel)
        XCTAssertEqual(loneModel.destination, "#")
        XCTAssertFalse(loneModel.canOpen)
        loneModel.openDestination()
        XCTAssertNotNil(host.activeLinkPopover)
        loneModel.cancel()
        XCTAssertNil(host.activeLinkPopover)
        XCTAssertNil(host.lastLinkNavigationError)
        XCTAssertEqual(host.scrollView.contentView.bounds.minY, 0, accuracy: 2)

        // 2. Prose links jump to Intro, formatted Section 1.1, encoded 概述-1, and 概述-1-1.
        let proseChecks: [(label: String, expectedItem: OutlineItem)] = [
            ("Intro", outlineItems[0]),
            ("Formatted", outlineItems[1]),
            ("EncodedSecond", outlineItems[3]),
            ("Third", outlineItems[4])
        ]
        for (label, expected) in proseChecks {
            host.scrollView.contentView.scroll(to: .zero)
            host.scrollView.reflectScrolledClipView(host.scrollView.contentView)
            try openProseLink(named: label, in: untitled, host: host)
            XCTAssertNil(host.lastLinkNavigationError)
            XCTAssertEqual(
                untitled.session.selection,
                .collapsed(at: DocumentPosition(blockID: expected.id, utf16Offset: 0)),
                "Expected prose link \(label) to place caret at heading \(expected.title)"
            )
            XCTAssertEqual(wc.sidebarModel.activeOutlineHeadingID, expected.id)
            XCTAssertGreaterThan(host.scrollView.contentView.bounds.minY, 120)
            XCTAssertTrue(window.firstResponder is FlowTextView)
        }

        // 3. Table cell link jumps to 概述-1-1, clears table selection, and focuses heading FlowTextView.
        host.scrollView.contentView.scroll(to: .zero)
        host.scrollView.reflectScrolledClipView(host.scrollView.contentView)
        let tableView = try XCTUnwrap(host.tableBlockViews.first)
        tableView.focusCell(at: TableCellCoordinate(row: 1, column: 1), utf16Offset: 1)
        let jumpCell = try XCTUnwrap(tableView.cellView(at: TableCellCoordinate(row: 1, column: 1)))
        jumpCell.editLink(nil)
        let tableJumpModel = try XCTUnwrap(host.activeLinkPopoverModel)
        XCTAssertTrue(tableJumpModel.canOpen)
        tableJumpModel.openDestination()
        XCTAssertNil(host.activeLinkPopover)
        XCTAssertNil(host.lastLinkNavigationError)
        XCTAssertNil(untitled.session.activeTableCellSelection)
        XCTAssertEqual(
            untitled.session.selection,
            .collapsed(at: DocumentPosition(blockID: outlineItems[4].id, utf16Offset: 0))
        )
        XCTAssertGreaterThan(host.scrollView.contentView.bounds.minY, 200)
        XCTAssertTrue(window.firstResponder is FlowTextView)

        // 4. Missing heading from prose preserves scroll/selection and reports distinct headingNotFound error.
        host.scrollView.contentView.scroll(to: .zero)
        host.scrollView.reflectScrolledClipView(host.scrollView.contentView)
        let missingRange = topNS.range(of: "Missing")
        let preservedSelection = NSRange(location: missingRange.location + 1, length: 0)
        let scrollBeforeMissing = host.scrollView.contentView.bounds.minY
        topFlow.setSelectedRange(preservedSelection)
        topFlow.editLink(nil)
        let missingModel = try XCTUnwrap(host.activeLinkPopoverModel)
        XCTAssertTrue(missingModel.canOpen)
        missingModel.openDestination()
        XCTAssertNil(host.activeLinkPopover)
        XCTAssertEqual(host.lastLinkNavigationError, .headingNotFound(fragment: "non-existent", documentURL: nil))
        XCTAssertNotEqual(
            host.lastLinkNavigationError?.title,
            LinkNavigationError.documentNotFound(url: tempDirectory.appendingPathComponent("x.md")).title
        )
        XCTAssertEqual(host.scrollView.contentView.bounds.minY, scrollBeforeMissing, accuracy: 2)
        XCTAssertEqual(topFlow.selectedRange(), preservedSelection)

        // 5. Missing heading from table cell preserves table cell selection and scroll position.
        tableView.focusCell(at: TableCellCoordinate(row: 2, column: 1), utf16Offset: 1)
        let missingCell = try XCTUnwrap(tableView.cellView(at: TableCellCoordinate(row: 2, column: 1)))
        let scrollBeforeTableMissing = host.scrollView.contentView.bounds.minY
        missingCell.editLink(nil)
        let tableMissingModel = try XCTUnwrap(host.activeLinkPopoverModel)
        tableMissingModel.openDestination()
        XCTAssertEqual(host.lastLinkNavigationError, .headingNotFound(fragment: "no-such-heading", documentURL: nil))
        XCTAssertEqual(host.scrollView.contentView.bounds.minY, scrollBeforeTableMissing, accuracy: 2)
        XCTAssertEqual(untitled.session.activeTableCellSelection?.coordinate, TableCellCoordinate(row: 2, column: 1))

        XCTAssertTrue(externalURLs.isEmpty)
        XCTAssertFalse(untitled.session.hasDirtyBlocks)
        XCTAssertFalse(untitled.session.canUndo)
        XCTAssertFalse(untitled.isDocumentEdited)
    }

    func testCrossDocumentHeadingNavigationToNewRenderedAndUnsavedSourceWindowsFromProseAndTable() async throws {
        let manager = NSDocumentController.shared

        var guideLines: [String] = ["# Guide Top"]
        for i in 1...14 {
            guideLines.append("")
            guideLines.append("Guide leading filler \(i) pushing Intro below the initial viewport.")
        }
        guideLines.append("")
        guideLines.append("## Intro")
        for i in 1...10 {
            guideLines.append("")
            guideLines.append("Guide intro body \(i).")
        }
        guideLines.append("")
        guideLines.append("## 概述")
        for i in 1...8 {
            guideLines.append("")
            guideLines.append("Guide first overview \(i).")
        }
        guideLines.append("")
        guideLines.append("## 概述")
        for i in 1...8 {
            guideLines.append("")
            guideLines.append("Guide second overview \(i).")
        }
        guideLines.append("")
        guideLines.append("## 概述-1")
        guideLines.append("")
        guideLines.append("Guide tail.")

        var draftDiskLines: [String] = ["# Draft Top"]
        for i in 1...16 {
            draftDiskLines.append("")
            draftDiskLines.append("Draft filler line \(i) pushing headings below the initial viewport.")
        }
        draftDiskLines.append("")
        draftDiskLines.append("## Old Title")
        for i in 1...14 {
            draftDiskLines.append("")
            draftDiskLines.append("Draft middle line \(i).")
        }
        draftDiskLines.append("")
        draftDiskLines.append("## Bottom Section")
        draftDiskLines.append("")
        draftDiskLines.append("Draft tail.")

        var indexLines: [String] = []
        indexLines.append("[SelfHeading](./index.md#self-target) [GuideIntro](guide.md#intro) [GuideMissing](guide.md#missing-anchor) [SourceLive](draft.md#live-renamed-heading) [SourceOld](draft.md#old-title)")
        indexLines.append("")
        indexLines.append("| 类型 | 链接 |")
        indexLines.append("| --- | --- |")
        indexLines.append("| 渲染目标 | [表跳指南](guide.md#%E6%A6%82%E8%BF%B0-1) |")
        indexLines.append("| 源码目标 | [表跳源码](draft.md#bottom-section) |")
        for i in 1...14 {
            indexLines.append("")
            indexLines.append("Index filler paragraph \(i) pushing Self Target below viewport.")
        }
        indexLines.append("")
        indexLines.append("## Self Target")
        indexLines.append("")
        indexLines.append("Index tail.")

        let guideURL = tempDirectory.appendingPathComponent("guide.md")
        let draftURL = tempDirectory.appendingPathComponent("draft.md")
        let indexURL = tempDirectory.appendingPathComponent("index.md")
        try (guideLines.joined(separator: "\n") + "\n").write(to: guideURL, atomically: true, encoding: .utf8)
        try (draftDiskLines.joined(separator: "\n") + "\n").write(to: draftURL, atomically: true, encoding: .utf8)
        try (indexLines.joined(separator: "\n") + "\n").write(to: indexURL, atomically: true, encoding: .utf8)

        // Open draft.md first in its own standalone window, switch to Source Mode, and rename heading without saving.
        let (openedDraft, _) = try await manager.openDocument(withContentsOf: draftURL, display: true)
        let draftDoc = try XCTUnwrap(openedDraft as? LeafDocument)
        let draftWC = try XCTUnwrap(draftDoc.windowControllers.first as? LeafWindowController)
        let draftWindow = try XCTUnwrap(draftWC.window)
        draftWindow.setFrame(NSRect(x: 40, y: 40, width: 820, height: 460), display: true)
        draftWC.reduceMotionOverride = true
        draftWC.canvasHost.reduceMotionOverride = true
        draftWC.canvasHost.setEditorMode(.source, animated: false)
        let unsavedDraftSource = draftDoc.session.sourceText.replacingOccurrences(
            of: "## Old Title",
            with: "## Live Renamed Heading"
        )
        draftDoc.session.updateSourceText(unsavedDraftSource)
        draftWC.canvasHost.sourceEditorView.loadSourceText(unsavedDraftSource, preservingScrollAndSelection: false)
        draftDoc.updateChangeCount(.changeDone)

        // Open index.md in a separate window.
        let (openedIndex, _) = try await manager.openDocument(withContentsOf: indexURL, display: true)
        let indexDoc = try XCTUnwrap(openedIndex as? LeafDocument)
        let indexWC = try XCTUnwrap(indexDoc.windowControllers.first as? LeafWindowController)
        let indexWindow = try XCTUnwrap(indexWC.window)
        if indexWindow.tabGroup === draftWindow.tabGroup {
            indexWindow.moveTabToNewWindow(nil)
        }
        indexWindow.setFrame(NSRect(x: 120, y: 120, width: 820, height: 460), display: true)
        indexWC.reduceMotionOverride = true
        indexWC.canvasHost.reduceMotionOverride = true
        indexWindow.layoutIfNeeded()
        indexWC.canvasHost.layoutSubtreeIfNeeded()

        var docsToClose: [LeafDocument] = [draftDoc, indexDoc]
        defer {
            for doc in docsToClose where manager.documents.contains(doc) {
                doc.updateChangeCount(.changeCleared)
                doc.close()
            }
        }

        let host = indexWC.canvasHost
        var externalURLs: [URL] = []
        host.urlOpener = { url in
            externalURLs.append(url)
            return true
        }

        // 1. Self-document file link with fragment (`./index.md#self-target`) jumps in place without opening a new window.
        let selfTargetHeading = try XCTUnwrap(indexDoc.session.outline.items.first(where: { $0.title == "Self Target" }))
        try openProseLink(named: "SelfHeading", in: indexDoc, host: host)
        XCTAssertEqual(
            indexDoc.session.selection,
            .collapsed(at: DocumentPosition(blockID: selfTargetHeading.id, utf16Offset: 0))
        )
        XCTAssertGreaterThan(host.scrollView.contentView.bounds.minY, 120)
        XCTAssertFalse(indexDoc.session.hasDirtyBlocks)
        XCTAssertFalse(indexDoc.session.canUndo)

        // Reset index scroll to top before opening cross-document links.
        host.scrollView.contentView.scroll(to: .zero)
        host.scrollView.reflectScrolledClipView(host.scrollView.contentView)

        // 2. Cross-document prose link `guide.md#intro` opens new Rendered Mode document and scrolls to Intro.
        try openProseLink(named: "GuideIntro", in: indexDoc, host: host)
        let guideOpened = await waitForCondition {
            guard let doc = self.findOpenLeafDocument(at: guideURL),
                  let wc = doc.windowControllers.first as? LeafWindowController else {
                return false
            }
            return wc.canvasHost.scrollView.contentView.bounds.minY > 100
        }
        XCTAssertTrue(guideOpened, "Expected guide.md#intro to open guide.md and scroll to Intro")
        let guideDoc = try XCTUnwrap(findOpenLeafDocument(at: guideURL))
        docsToClose.append(guideDoc)
        let guideWC = try XCTUnwrap(guideDoc.windowControllers.first as? LeafWindowController)
        guideWC.reduceMotionOverride = true
        guideWC.canvasHost.reduceMotionOverride = true
        let guideIntroItem = try XCTUnwrap(guideDoc.session.outline.items.first(where: { $0.title == "Intro" }))
        XCTAssertEqual(guideDoc.session.mode, .rendered)
        XCTAssertEqual(
            guideDoc.session.selection,
            .collapsed(at: DocumentPosition(blockID: guideIntroItem.id, utf16Offset: 0))
        )
        XCTAssertEqual(guideWC.sidebarModel.activeOutlineHeadingID, guideIntroItem.id)
        XCTAssertTrue(guideWC.window?.firstResponder is FlowTextView)
        XCTAssertFalse(guideDoc.session.hasDirtyBlocks)
        XCTAssertFalse(guideDoc.session.canUndo)

        // 3. Table cell link `guide.md#%E6%A6%82%E8%BF%B0-1` reuses guide.md and lands on the second "概述".
        let tableView = try XCTUnwrap(host.tableBlockViews.first)
        tableView.focusCell(at: TableCellCoordinate(row: 1, column: 1), utf16Offset: 1)
        let tableGuideCell = try XCTUnwrap(tableView.cellView(at: TableCellCoordinate(row: 1, column: 1)))
        tableGuideCell.editLink(nil)
        let tableGuideModel = try XCTUnwrap(host.activeLinkPopoverModel)
        tableGuideModel.openDestination()
        let guideSecondOverview = guideDoc.session.outline.items[3]
        XCTAssertEqual(guideSecondOverview.title, "概述")
        XCTAssertEqual(
            guideDoc.session.selection,
            .collapsed(at: DocumentPosition(blockID: guideSecondOverview.id, utf16Offset: 0))
        )
        let guideScrollAfterSecondOverview = guideWC.canvasHost.scrollView.contentView.bounds.minY
        XCTAssertGreaterThan(guideScrollAfterSecondOverview, 150)

        // 4. `guide.md#missing-anchor` keeps guide.md open at its existing reading position and reports headingNotFound.
        try openProseLink(named: "GuideMissing", in: indexDoc, host: host)
        XCTAssertEqual(
            guideWC.canvasHost.lastLinkNavigationError,
            .headingNotFound(fragment: "missing-anchor", documentURL: guideURL.standardizedFileURL)
        )
        XCTAssertEqual(
            guideDoc.session.selection,
            .collapsed(at: DocumentPosition(blockID: guideSecondOverview.id, utf16Offset: 0))
        )
        XCTAssertEqual(
            guideWC.canvasHost.scrollView.contentView.bounds.minY,
            guideScrollAfterSecondOverview,
            accuracy: 2
        )

        // 5. `draft.md#live-renamed-heading` activates already-open unsaved Source Mode window at exact UTF-16 offset.
        try openProseLink(named: "SourceLive", in: indexDoc, host: host)
        let expectedLiveOffset = (unsavedDraftSource as NSString).range(of: "## Live Renamed Heading").location
        XCTAssertEqual(draftDoc.session.mode, .source)
        XCTAssertTrue(draftDoc.isDocumentEdited)
        XCTAssertEqual(draftDoc.session.sourceText, unsavedDraftSource)
        XCTAssertEqual(draftWC.canvasHost.sourceEditorView.currentSelectedRange, NSRange(location: expectedLiveOffset, length: 0))
        XCTAssertTrue(draftWindow.firstResponder === draftWC.canvasHost.sourceEditorView.textView)
        XCTAssertGreaterThan(draftWC.canvasHost.sourceEditorView.currentScrollOrigin.y, 100)
        XCTAssertFalse(draftWindow.tabGroup === indexWindow.tabGroup)
        XCTAssertEqual(
            manager.documents.compactMap { $0 as? LeafDocument }.filter {
                $0.fileURL.map(WorkspaceDirectoryScanner.canonicalURL) == WorkspaceDirectoryScanner.canonicalURL(draftURL)
            }.count,
            1
        )

        // 6. Table cell link `draft.md#bottom-section` lands on Bottom Section in Source Mode.
        tableView.focusCell(at: TableCellCoordinate(row: 2, column: 1), utf16Offset: 1)
        let tableSourceCell = try XCTUnwrap(tableView.cellView(at: TableCellCoordinate(row: 2, column: 1)))
        tableSourceCell.editLink(nil)
        let tableSourceModel = try XCTUnwrap(host.activeLinkPopoverModel)
        tableSourceModel.openDestination()
        let expectedBottomOffset = (unsavedDraftSource as NSString).range(of: "## Bottom Section").location
        XCTAssertEqual(draftWC.canvasHost.sourceEditorView.currentSelectedRange, NSRange(location: expectedBottomOffset, length: 0))
        XCTAssertTrue(draftWindow.firstResponder === draftWC.canvasHost.sourceEditorView.textView)
        let draftScrollAtBottom = draftWC.canvasHost.sourceEditorView.currentScrollOrigin.y
        XCTAssertGreaterThan(draftScrollAtBottom, 150)

        // 7. Old renamed heading `draft.md#old-title` reports headingNotFound while keeping Source Mode, edits, and scroll intact.
        try openProseLink(named: "SourceOld", in: indexDoc, host: host)
        XCTAssertEqual(
            draftWC.canvasHost.lastLinkNavigationError,
            .headingNotFound(fragment: "old-title", documentURL: draftURL.standardizedFileURL)
        )
        XCTAssertEqual(draftDoc.session.mode, .source)
        XCTAssertTrue(draftDoc.isDocumentEdited)
        XCTAssertEqual(draftDoc.session.sourceText, unsavedDraftSource)
        XCTAssertEqual(draftWC.canvasHost.sourceEditorView.currentSelectedRange, NSRange(location: expectedBottomOffset, length: 0))
        XCTAssertEqual(draftWC.canvasHost.sourceEditorView.currentScrollOrigin.y, draftScrollAtBottom, accuracy: 2)

        // Verify disk was never forcibly saved and index.md remained completely clean.
        let diskDraft = try String(contentsOf: draftURL, encoding: .utf8)
        XCTAssertTrue(diskDraft.contains("## Old Title"))
        XCTAssertFalse(diskDraft.contains("## Live Renamed Heading"))
        XCTAssertFalse(indexDoc.session.hasDirtyBlocks)
        XCTAssertFalse(indexDoc.session.canUndo)
        XCTAssertTrue(externalURLs.isEmpty)
    }

    func testStaleDelayedCrossDocumentNavigationCallbackDoesNotStealFocusFromLaterNavigation() async throws {
        let manager = NSDocumentController.shared

        var slowLines: [String] = ["# Slow Top"]
        for i in 1...12 {
            slowLines.append("")
            slowLines.append("Slow filler \(i).")
        }
        slowLines.append("")
        slowLines.append("## Slow First")
        for i in 1...10 {
            slowLines.append("")
            slowLines.append("Slow middle \(i).")
        }
        slowLines.append("")
        slowLines.append("## Slow Target")

        var indexLines: [String] = ["[SlowFirst](slow.md#slow-first) [SlowSecond](slow.md#slow-target) [Local](#local-target)"]
        for i in 1...14 {
            indexLines.append("")
            indexLines.append("Index filler \(i).")
        }
        indexLines.append("")
        indexLines.append("## Local Target")

        let slowURL = tempDirectory.appendingPathComponent("slow.md")
        let indexURL = tempDirectory.appendingPathComponent("stale-index.md")
        try (slowLines.joined(separator: "\n") + "\n").write(to: slowURL, atomically: true, encoding: .utf8)
        try (indexLines.joined(separator: "\n") + "\n").write(to: indexURL, atomically: true, encoding: .utf8)

        let (openedIndex, _) = try await manager.openDocument(withContentsOf: indexURL, display: true)
        let indexDoc = try XCTUnwrap(openedIndex as? LeafDocument)
        defer {
            for doc in manager.documents where doc === indexDoc || doc.fileURL.map(WorkspaceDirectoryScanner.canonicalURL) == WorkspaceDirectoryScanner.canonicalURL(slowURL) {
                doc.close()
            }
        }
        let indexWC = try XCTUnwrap(indexDoc.windowControllers.first as? LeafWindowController)
        let indexWindow = try XCTUnwrap(indexWC.window)
        indexWindow.setFrame(NSRect(x: 80, y: 80, width: 820, height: 480), display: true)
        indexWC.reduceMotionOverride = true
        indexWC.canvasHost.reduceMotionOverride = true
        indexWindow.layoutIfNeeded()
        indexWC.canvasHost.layoutSubtreeIfNeeded()

        var heldCompletions: [() -> Void] = []
        indexWC.localMarkdownDocumentOpener = { url, completion in
            manager.openDocument(withContentsOf: url, display: false) { opened, wasAlreadyOpen, error in
                let finish: @MainActor () -> Void = {
                    heldCompletions.append {
                        completion(opened as? LeafDocument, wasAlreadyOpen, error)
                    }
                }
                if Thread.isMainThread {
                    MainActor.assumeIsolated(finish)
                } else {
                    Task { @MainActor in finish() }
                }
            }
        }

        // 1. Trigger slow.md#slow-target first; its open completion is held back.
        try openProseLink(named: "SlowSecond", in: indexDoc, host: indexWC.canvasHost)
        let firstHeld = await waitForCondition { heldCompletions.count == 1 }
        XCTAssertTrue(firstHeld, "Expected slow.md open callback to be captured")

        // 2. Before slow.md completes, user navigates via Outline sidebar to Local Target in index.md.
        let localHeading = try XCTUnwrap(indexDoc.session.outline.items.first(where: { $0.title == "Local Target" }))
        indexWC.sidebarModel.selectOutlineItem(localHeading)
        XCTAssertEqual(
            indexDoc.session.selection,
            .collapsed(at: DocumentPosition(blockID: localHeading.id, utf16Offset: 0))
        )
        let scrollAfterOutline = indexWC.canvasHost.scrollView.contentView.bounds.minY
        XCTAssertGreaterThan(scrollAfterOutline, 100)
        let responderAfterOutline = indexWindow.firstResponder

        // 3. Fire the stale delayed slow.md completion callback: must not steal focus or leak slow.md.
        heldCompletions.removeFirst()()
        XCTAssertTrue(indexWindow.firstResponder === responderAfterOutline)
        XCTAssertEqual(
            indexDoc.session.selection,
            .collapsed(at: DocumentPosition(blockID: localHeading.id, utf16Offset: 0))
        )
        XCTAssertEqual(indexWC.canvasHost.scrollView.contentView.bounds.minY, scrollAfterOutline, accuracy: 2)
        XCTAssertNil(findOpenLeafDocument(at: slowURL))

        // 4. Coalesced same-file requests (slow.md#slow-first then slow.md#slow-target):
        //    stale callback for slow-first must NOT close the shared undisplayed document before slow-target displays it.
        indexWC.canvasHost.scrollView.contentView.scroll(to: .zero)
        indexWC.canvasHost.scrollView.reflectScrolledClipView(indexWC.canvasHost.scrollView.contentView)
        var coalescedCompletions: [LeafWindowController.LocalMarkdownDocumentOpenCompletion] = []
        var sharedOpenedDoc: LeafDocument?
        indexWC.localMarkdownDocumentOpener = { url, completion in
            coalescedCompletions.append(completion)
            if sharedOpenedDoc == nil {
                manager.openDocument(withContentsOf: url, display: false) { opened, _, _ in
                    let finish: @MainActor () -> Void = {
                        sharedOpenedDoc = opened as? LeafDocument
                    }
                    if Thread.isMainThread {
                        MainActor.assumeIsolated(finish)
                    } else {
                        Task { @MainActor in finish() }
                    }
                }
            }
        }
        try openProseLink(named: "SlowFirst", in: indexDoc, host: indexWC.canvasHost)
        try openProseLink(named: "SlowSecond", in: indexDoc, host: indexWC.canvasHost)
        let loadedShared = await waitForCondition { sharedOpenedDoc != nil && coalescedCompletions.count == 2 }
        XCTAssertTrue(loadedShared)

        // Fire stale callback #1 first, then current callback #2.
        coalescedCompletions[0](sharedOpenedDoc, false, nil)
        coalescedCompletions[1](sharedOpenedDoc, false, nil)

        let slowDoc = try XCTUnwrap(findOpenLeafDocument(at: slowURL))
        let slowTargetHeading = try XCTUnwrap(slowDoc.session.outline.items.first(where: { $0.title == "Slow Target" }))
        XCTAssertEqual(
            slowDoc.session.selection,
            .collapsed(at: DocumentPosition(blockID: slowTargetHeading.id, utf16Offset: 0))
        )
    }

    func testDelayedLocalMarkdownOpenDoesNotStealFocusAfterTabSwitchExternalOpenOrSourceClose() async throws {
        let manager = NSDocumentController.shared

        var targetLines: [String] = ["# Target B Top"]
        for i in 1...12 {
            targetLines.append("")
            targetLines.append("Target filler \(i).")
        }
        targetLines.append("")
        targetLines.append("## Target Heading")

        var otherLines: [String] = ["# Doc C Top"]
        for i in 1...14 {
            otherLines.append("")
            otherLines.append("Other filler \(i).")
        }
        otherLines.append("")
        otherLines.append("## Other Section")

        let sourceAURL = tempDirectory.appendingPathComponent("focus-a.md")
        let targetBURL = tempDirectory.appendingPathComponent("focus-b.md")
        let otherCURL = tempDirectory.appendingPathComponent("focus-c.md")
        let otherDURL = tempDirectory.appendingPathComponent("focus-d.md")

        try "[OpenB](focus-b.md#target-heading)\n".write(to: sourceAURL, atomically: true, encoding: .utf8)
        try (targetLines.joined(separator: "\n") + "\n").write(to: targetBURL, atomically: true, encoding: .utf8)
        try (otherLines.joined(separator: "\n") + "\n").write(to: otherCURL, atomically: true, encoding: .utf8)
        try (otherLines.joined(separator: "\n") + "\n").write(to: otherDURL, atomically: true, encoding: .utf8)

        let managedURLs = [sourceAURL, targetBURL, otherCURL, otherDURL].map(WorkspaceDirectoryScanner.canonicalURL)
        defer {
            for doc in manager.documents {
                if let url = doc.fileURL.map(WorkspaceDirectoryScanner.canonicalURL), managedURLs.contains(url) {
                    doc.close()
                }
            }
        }

        func installHeldOpener(
            on controller: LeafWindowController,
            held: @escaping @MainActor (@escaping () -> Void) -> Void
        ) {
            controller.localMarkdownDocumentOpener = { url, completion in
                manager.openDocument(withContentsOf: url, display: false) { opened, wasAlreadyOpen, error in
                    let finish: @MainActor () -> Void = {
                        held {
                            completion(opened as? LeafDocument, wasAlreadyOpen, error)
                        }
                    }
                    if Thread.isMainThread {
                        MainActor.assumeIsolated(finish)
                    } else {
                        Task { @MainActor in finish() }
                    }
                }
            }
        }

        // 1. Native tab switch: A and C share a tab group; A requests B, user switches to tab C, then B completes.
        let (openedA, _) = try await manager.openDocument(withContentsOf: sourceAURL, display: true)
        let docA = try XCTUnwrap(openedA as? LeafDocument)
        let wcA = try XCTUnwrap(docA.windowControllers.first as? LeafWindowController)
        let winA = try XCTUnwrap(wcA.window)
        winA.setFrame(NSRect(x: 80, y: 80, width: 820, height: 480), display: true)
        wcA.reduceMotionOverride = true
        wcA.canvasHost.reduceMotionOverride = true

        let (openedC, _) = try await manager.openDocument(withContentsOf: otherCURL, display: true)
        let docC = try XCTUnwrap(openedC as? LeafDocument)
        let wcC = try XCTUnwrap(docC.windowControllers.first as? LeafWindowController)
        let winC = try XCTUnwrap(wcC.window)
        winC.setFrame(NSRect(x: 80, y: 80, width: 820, height: 480), display: true)
        wcC.reduceMotionOverride = true
        wcC.canvasHost.reduceMotionOverride = true
        if winC.tabGroup !== winA.tabGroup {
            winA.addTabbedWindow(winC, ordered: .above)
        }

        // Scroll C to a non-zero position so we can verify C's scroll is untouched later.
        let otherHeading = try XCTUnwrap(docC.session.outline.items.first(where: { $0.title == "Other Section" }))
        wcC.sidebarModel.selectOutlineItem(otherHeading)
        let scrollC = wcC.canvasHost.scrollView.contentView.bounds.minY
        XCTAssertGreaterThan(scrollC, 80)

        // Switch back to tab A and initiate delayed open of B.
        winA.tabGroup?.selectedWindow = winA
        winA.makeKeyAndOrderFront(nil)

        var heldCompletions: [() -> Void] = []
        installHeldOpener(on: wcA) { callback in
            heldCompletions.append(callback)
        }

        try openProseLink(named: "OpenB", in: docA, host: wcA.canvasHost)
        let capturedTabSwitch = await waitForCondition { heldCompletions.count == 1 }
        XCTAssertTrue(capturedTabSwitch)

        // User switches native tab to C before B finishes loading.
        winC.tabGroup?.selectedWindow = winC
        winC.makeKeyAndOrderFront(nil)
        let responderC = winC.firstResponder

        // Release delayed B completion: must NOT steal tab selection/focus or leave B open.
        try XCTUnwrap(heldCompletions.first)()
        heldCompletions.removeFirst()
        XCTAssertTrue(winC.tabGroup?.selectedWindow === winC, "Delayed B must not steal active native tab from C")
        XCTAssertTrue(winC.firstResponder === responderC)
        XCTAssertEqual(wcC.canvasHost.scrollView.contentView.bounds.minY, scrollC, accuracy: 2)
        XCTAssertNil(findOpenLeafDocument(at: targetBURL), "Undisplayed B should be cleaned up after tab switch")

        // 2. External open (⌘O / NSDocumentController display:true): A requests B, user opens D, then B completes.
        winA.tabGroup?.selectedWindow = winA
        winA.makeKeyAndOrderFront(nil)
        try openProseLink(named: "OpenB", in: docA, host: wcA.canvasHost)
        let capturedExternalOpen = await waitForCondition { heldCompletions.count == 1 }
        XCTAssertTrue(capturedExternalOpen)

        let (openedD, _) = try await manager.openDocument(withContentsOf: otherDURL, display: true)
        let docD = try XCTUnwrap(openedD as? LeafDocument)
        let wcD = try XCTUnwrap(docD.windowControllers.first as? LeafWindowController)
        let winD = try XCTUnwrap(wcD.window)
        let responderD = winD.firstResponder

        try XCTUnwrap(heldCompletions.first)()
        heldCompletions.removeFirst()
        XCTAssertTrue(winD.firstResponder === responderD)
        if let tabGroupD = winD.tabGroup {
            XCTAssertTrue(tabGroupD.selectedWindow === winD, "Delayed B must not steal focus from document opened via ⌘O")
        }
        XCTAssertNil(findOpenLeafDocument(at: targetBURL), "Undisplayed B should be cleaned up after ⌘O open")

        // 3. Popover open/dismiss focus churn on A itself must NOT falsely invalidate A's own in-flight request to B.
        winA.tabGroup?.selectedWindow = winA
        winA.makeKeyAndOrderFront(nil)
        try openProseLink(named: "OpenB", in: docA, host: wcA.canvasHost)
        let capturedPopoverChurn = await waitForCondition { heldCompletions.count == 1 }
        XCTAssertTrue(capturedPopoverChurn)
        if let flowA = wcA.canvasHost.flowTextViews.first {
            winA.makeFirstResponder(flowA)
            flowA.setSelectedRange(NSRange(location: 0, length: 0))
            flowA.editLink(nil)
            wcA.canvasHost.dismissLinkPopover()
        }
        try XCTUnwrap(heldCompletions.first)()
        heldCompletions.removeFirst()
        let openedBDoc = try XCTUnwrap(findOpenLeafDocument(at: targetBURL), "A's own popover focus churn must not cancel B")
        let targetHeading = try XCTUnwrap(openedBDoc.session.outline.items.first(where: { $0.title == "Target Heading" }))
        XCTAssertEqual(
            openedBDoc.session.selection,
            .collapsed(at: DocumentPosition(blockID: targetHeading.id, utf16Offset: 0))
        )
        openedBDoc.close()
        XCTAssertNil(findOpenLeafDocument(at: targetBURL))

        // 4. Closing source window A (and releasing controller) while B is in flight: delayed B must not pop open or leak.
        winA.tabGroup?.selectedWindow = winA
        winA.makeKeyAndOrderFront(nil)
        try openProseLink(named: "OpenB", in: docA, host: wcA.canvasHost)
        let capturedSourceClose = await waitForCondition { heldCompletions.count == 1 }
        XCTAssertTrue(capturedSourceClose)

        docA.close()
        try XCTUnwrap(heldCompletions.first)()
        heldCompletions.removeFirst()
        XCTAssertNil(findOpenLeafDocument(at: targetBURL), "Delayed B must not open or leak after source window A closes")
    }

    // MARK: - Heading Picker in Link Popover

    private struct ActiveLinkPopoverDestinationContext {
        let popover: NSPopover
        let model: LinkPopoverModel
        let rootView: NSView
        let popoverWindow: NSWindow
        let destinationField: LinkPopoverNSTextField
        let editor: LinkPopoverFieldEditor
    }

    private func findLinkPopoverTextField(
        identifier: String,
        in rootView: NSView
    ) -> LinkPopoverNSTextField? {
        if let field = rootView as? LinkPopoverNSTextField,
           field.accessibilityIdentifier() == identifier {
            return field
        }
        for subview in rootView.subviews {
            if let found = findLinkPopoverTextField(identifier: identifier, in: subview) {
                return found
            }
        }
        return nil
    }

    private func findHeadingCandidateButton(
        identifier: String,
        in rootView: NSView
    ) -> LinkPopoverHeadingCandidateButton? {
        if let button = rootView as? LinkPopoverHeadingCandidateButton,
           button.accessibilityIdentifier() == identifier {
            return button
        }
        for subview in rootView.subviews {
            if let found = findHeadingCandidateButton(identifier: identifier, in: subview) {
                return found
            }
        }
        return nil
    }

    private func focusLinkPopoverDestinationField(
        in host: EditorCanvasHost
    ) throws -> ActiveLinkPopoverDestinationContext {
        let popover = try XCTUnwrap(host.activeLinkPopover)
        let model = try XCTUnwrap(host.activeLinkPopoverModel)
        let rootView = try XCTUnwrap(popover.contentViewController?.view)
        rootView.layoutSubtreeIfNeeded()
        let destField = try XCTUnwrap(
            findLinkPopoverTextField(identifier: "leaf.linkPopover.destinationField", in: rootView)
        )
        let popoverWindow = try XCTUnwrap(destField.window)
        popoverWindow.makeFirstResponder(destField)
        let editor = try XCTUnwrap(destField.currentEditor() as? LinkPopoverFieldEditor)
        return ActiveLinkPopoverDestinationContext(
            popover: popover,
            model: model,
            rootView: rootView,
            popoverWindow: popoverWindow,
            destinationField: destField,
            editor: editor
        )
    }

    private func clickHeadingCandidateButton(
        anchor: String,
        in rootView: NSView
    ) throws {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        rootView.layoutSubtreeIfNeeded()
        let identifier = "leaf.linkPopover.headingCandidate.\(anchor)"
        let button = try XCTUnwrap(
            findHeadingCandidateButton(identifier: identifier, in: rootView),
            "Expected rendered heading candidate button with identifier \(identifier)"
        )
        button.performClick(nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        rootView.layoutSubtreeIfNeeded()
    }

    private func makeKeyDownEvent(
        window: NSWindow,
        characters: String,
        keyCode: UInt16
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    func testLinkPopoverHeadingPickerInProseCreateEditKeyboardMouseIMELayeredEscapeAndOpen() async throws {
        let document = LeafDocument()
        document.makeWindowControllers()
        defer {
            document.updateChangeCount(.changeCleared)
            document.close()
        }

        var lines: [String] = [
            "#   Untouched Top  ###",
            "",
            "Start  自定义文本 [旧链接](https://old.example) end.",
            "",
            "| 栏目 | 入口 |",
            "| --- | --- |",
            "| 空单元格 |  |",
            "| 已有链接 | [保留文字](https://table.old) |"
        ]
        for i in 1...12 {
            lines.append("")
            lines.append("Leading filler paragraph \(i) pushing headings below viewport.")
        }
        lines.append("")
        lines.append("## Section `1.1`")
        for i in 1...10 {
            lines.append("")
            lines.append("Middle filler paragraph \(i).")
        }
        lines.append("")
        lines.append("## 概述")
        for i in 1...8 {
            lines.append("")
            lines.append("First overview filler \(i).")
        }
        lines.append("")
        lines.append("## 概述")
        for i in 1...8 {
            lines.append("")
            lines.append("Second overview filler \(i).")
        }
        lines.append("")
        lines.append("## 概述-1")
        lines.append("")
        lines.append("* untouched *tail*")

        let initialMarkdown = lines.joined(separator: "\n") + "\n"
        document.session.load(markdown: initialMarkdown, documentURL: nil)
        let wc = try XCTUnwrap(document.windowControllers.first as? LeafWindowController)
        let window = try XCTUnwrap(wc.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 880, height: 500), display: true)
        window.makeKeyAndOrderFront(nil)
        let host = wc.canvasHost
        host.reduceMotionOverride = true
        wc.reduceMotionOverride = true
        host.reloadFromSession(caretPosition: nil, animated: false)
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()

        var externalURLs: [URL] = []
        host.urlOpener = { url in
            externalURLs.append(url)
            return true
        }

        // Rename `## Section \`1.1\`` in memory without saving to verify live unsaved headings appear in candidates.
        let sectionHeadingID = document.session.outline.items[1].id
        _ = document.session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: sectionHeadingID, utf16Offset: 0),
                focus: DocumentPosition(blockID: sectionHeadingID, utf16Offset: 11)
            ),
            with: "实时草稿标题"
        )
        host.reloadFromSession(caretPosition: nil, animated: false)
        let markdownAfterHeadingEdit = document.session.serializeMarkdown()

        let topFlow = try XCTUnwrap(host.flowTextViews.first)
        let topTextNS = topFlow.string as NSString
        let emptyInsertOffset = topTextNS.range(of: "Start ").location + 6

        // 1. Prose create with empty text: filter, suppress non-local, Chinese IME composition,
        //    keyboard arrows + Return (fill only, no auto-save), second Return (save), open jump, Undo/Redo.
        window.makeFirstResponder(topFlow)
        topFlow.setSelectedRange(NSRange(location: emptyInsertOffset, length: 0))
        topFlow.editLink(nil)

        let createCtx = try focusLinkPopoverDestinationField(in: host)
        let createModel = createCtx.model
        let createEditor = createCtx.editor
        let createPopoverWindow = createCtx.popoverWindow
        XCTAssertFalse(createModel.isEditingExistingLink)
        XCTAssertEqual(createModel.text, "")
        XCTAssertFalse(createModel.isHeadingPickerVisible)

        // Cross-document paths and external URLs must NOT trigger current-document heading candidates.
        for nonLocal in ["guide.md#概述", "./guide.md#概述", "https://example.com#概述"] {
            createEditor.string = ""
            createEditor.insertText(nonLocal, replacementRange: NSRange(location: 0, length: 0))
            XCTAssertFalse(createModel.isHeadingPickerVisible, "Unexpected picker for \(nonLocal)")
            XCTAssertTrue(createModel.headingCandidates.isEmpty)
        }

        // Type `#`: picker opens with all live headings (including unsaved `实时草稿标题`).
        createEditor.string = ""
        createEditor.insertText("#", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(createModel.isHeadingPickerVisible)
        XCTAssertEqual(
            createModel.headingCandidates.map(\.fragment),
            ["#untouched-top", "#实时草稿标题", "#概述", "#概述-1", "#概述-1-1"]
        )
        let initialSelectedID = createModel.selectedHeadingCandidate?.id
        XCTAssertEqual(initialSelectedID, createModel.headingCandidates.first?.id)

        // Chinese IME composition: arrows, Return, and Esc must NOT move picker, pick heading, save, or close.
        createEditor.setMarkedText(
            "gaishu",
            selectedRange: NSRange(location: 6, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(createEditor.hasMarkedText())
        XCTAssertTrue(createModel.isComposingDestination)
        XCTAssertEqual(createModel.headingCandidates.count, 5, "Composing raw pinyin must not drop candidates prematurely")

        let downDuringIME = try makeKeyDownEvent(window: createPopoverWindow, characters: String(UnicodeScalar(NSDownArrowFunctionKey)!), keyCode: 125)
        let upDuringIME = try makeKeyDownEvent(window: createPopoverWindow, characters: String(UnicodeScalar(NSUpArrowFunctionKey)!), keyCode: 126)
        let returnDuringIME = try makeKeyDownEvent(window: createPopoverWindow, characters: "\r", keyCode: 36)
        let escDuringIME = try makeKeyDownEvent(window: createPopoverWindow, characters: "\u{1B}", keyCode: 53)

        createEditor.keyDown(with: downDuringIME)
        XCTAssertEqual(createModel.selectedHeadingCandidate?.id, initialSelectedID)
        createEditor.keyDown(with: upDuringIME)
        XCTAssertEqual(createModel.selectedHeadingCandidate?.id, initialSelectedID)
        createEditor.keyDown(with: returnDuringIME)
        XCTAssertNotNil(host.activeLinkPopover)
        XCTAssertTrue(createModel.isHeadingPickerVisible)
        XCTAssertEqual(document.session.serializeMarkdown(), markdownAfterHeadingEdit)
        createEditor.keyDown(with: escDuringIME)
        XCTAssertNotNil(host.activeLinkPopover)
        XCTAssertTrue(createModel.isHeadingPickerVisible)

        // Commit IME candidate `概述`: does NOT pick a heading or submit; filters candidates to matching headings.
        createEditor.insertText("概述", replacementRange: createEditor.markedRange())
        XCTAssertFalse(createEditor.hasMarkedText())
        XCTAssertFalse(createModel.isComposingDestination)
        XCTAssertNotNil(host.activeLinkPopover)
        XCTAssertTrue(createModel.isHeadingPickerVisible)
        XCTAssertEqual(createModel.destination, "#概述")
        XCTAssertEqual(createModel.headingCandidates.map(\.fragment), ["#概述", "#概述-1", "#概述-1-1"])
        XCTAssertEqual(document.session.serializeMarkdown(), markdownAfterHeadingEdit)

        // Also verify `setMarkedText` -> `unmarkText()` commits filter cleanly without picking or saving.
        createEditor.setMarkedText(
            "-1",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(createEditor.hasMarkedText())
        XCTAssertEqual(createModel.headingCandidates.map(\.fragment), ["#概述", "#概述-1", "#概述-1-1"])
        createEditor.unmarkText()
        XCTAssertFalse(createEditor.hasMarkedText())
        XCTAssertEqual(createModel.destination, "#概述-1")
        XCTAssertEqual(createModel.headingCandidates.map(\.fragment), ["#概述-1", "#概述-1-1"])
        XCTAssertNotNil(host.activeLinkPopover)

        // Navigate back to `#概述`, then use Down -> Down -> Up to highlight `#概述-1`, press Return (fills only, no save).
        createEditor.string = ""
        createEditor.insertText("#概述", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(createModel.selectedHeadingCandidate?.fragment, "#概述")

        let downEvent = try makeKeyDownEvent(window: createPopoverWindow, characters: String(UnicodeScalar(NSDownArrowFunctionKey)!), keyCode: 125)
        let upEvent = try makeKeyDownEvent(window: createPopoverWindow, characters: String(UnicodeScalar(NSUpArrowFunctionKey)!), keyCode: 126)
        let returnEvent = try makeKeyDownEvent(window: createPopoverWindow, characters: "\r", keyCode: 36)

        createEditor.keyDown(with: downEvent)
        XCTAssertEqual(createModel.selectedHeadingCandidate?.fragment, "#概述-1")
        createEditor.keyDown(with: downEvent)
        XCTAssertEqual(createModel.selectedHeadingCandidate?.fragment, "#概述-1-1")
        createEditor.keyDown(with: upEvent)
        XCTAssertEqual(createModel.selectedHeadingCandidate?.fragment, "#概述-1")

        // First Return selects candidate into destination + fills empty text, closes picker, does NOT save.
        createEditor.keyDown(with: returnEvent)
        XCTAssertNotNil(host.activeLinkPopover)
        XCTAssertFalse(createModel.isHeadingPickerVisible)
        XCTAssertEqual(createModel.destination, "#概述-1")
        XCTAssertEqual(createModel.text, "概述")
        XCTAssertEqual(document.session.serializeMarkdown(), markdownAfterHeadingEdit)

        // Second Return commits the link, closes popover, preserves untouched top/tail blocks, and omits BlockIDs.
        createEditor.keyDown(with: returnEvent)
        XCTAssertNil(host.activeLinkPopover)
        let savedAfterProseCreate = document.session.serializeMarkdown()
        XCTAssertTrue(savedAfterProseCreate.hasPrefix("#   Untouched Top  ###\n"))
        XCTAssertTrue(savedAfterProseCreate.hasSuffix("* untouched *tail*\n"))
        XCTAssertTrue(savedAfterProseCreate.contains("[概述](#概述-1)"))
        for item in document.session.outline.items {
            XCTAssertFalse(savedAfterProseCreate.contains(item.id.rawValue.uuidString))
        }

        // Opening the newly saved prose link through the popover jumps to the 2nd "概述" heading.
        let secondOverview = document.session.outline.items[3]
        XCTAssertEqual(secondOverview.title, "概述")
        let flowAfterSave = try XCTUnwrap(host.flowTextViews.first)
        let savedLinkRange = (flowAfterSave.string as NSString).range(of: "概述")
        XCTAssertNotEqual(savedLinkRange.location, NSNotFound)
        flowAfterSave.setSelectedRange(NSRange(location: savedLinkRange.location + 1, length: 0))
        flowAfterSave.editLink(nil)
        let openSavedProseModel = try XCTUnwrap(host.activeLinkPopoverModel)
        XCTAssertTrue(openSavedProseModel.isEditingExistingLink)
        XCTAssertTrue(openSavedProseModel.canOpen)
        openSavedProseModel.openDestination()
        XCTAssertNil(host.activeLinkPopover)
        XCTAssertNil(host.lastLinkNavigationError)
        XCTAssertEqual(
            document.session.selection,
            .collapsed(at: DocumentPosition(blockID: secondOverview.id, utf16Offset: 0))
        )
        XCTAssertGreaterThan(host.scrollView.contentView.bounds.minY, 150)

        // Single-step Undo restores pre-link state; Redo restores `[概述](#概述-1)`.
        host.scrollView.contentView.scroll(to: .zero)
        host.scrollView.reflectScrolledClipView(host.scrollView.contentView)
        XCTAssertTrue(document.session.undo())
        host.reloadFromSession(caretPosition: nil, animated: false)
        XCTAssertEqual(document.session.serializeMarkdown(), markdownAfterHeadingEdit)
        XCTAssertTrue(document.session.redo())
        host.reloadFromSession(caretPosition: nil, animated: false)
        XCTAssertEqual(document.session.serializeMarkdown(), savedAfterProseCreate)

        // 2. Prose create with selected text + mouse click rendered candidate while IME marked text is active
        //    (verifying marked text is cleared, selected text is preserved, and subsequent Esc works) + layered Esc cancel.
        let refreshedFlow = try XCTUnwrap(host.flowTextViews.first)
        let customRange = (refreshedFlow.string as NSString).range(of: "自定义文本")
        window.makeFirstResponder(refreshedFlow)
        refreshedFlow.setSelectedRange(customRange)
        refreshedFlow.editLink(nil)

        let selectCtx = try focusLinkPopoverDestinationField(in: host)
        let selectModel = selectCtx.model
        let selectEditor = selectCtx.editor
        let selectPopoverWindow = selectCtx.popoverWindow
        XCTAssertEqual(selectModel.text, "自定义文本")

        selectEditor.insertText("#概述", replacementRange: NSRange(location: 0, length: 0))
        // Start IME marked text, then click the real rendered candidate button for `#概述-1-1`.
        selectEditor.setMarkedText(
            "yi",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(selectEditor.hasMarkedText())
        XCTAssertTrue(selectModel.isComposingDestination)
        XCTAssertTrue(selectModel.isHeadingPickerVisible)

        try clickHeadingCandidateButton(anchor: "概述-1-1", in: selectCtx.rootView)
        XCTAssertEqual(selectModel.destination, "#概述-1-1")
        XCTAssertEqual(selectCtx.destinationField.stringValue, "#概述-1-1")
        XCTAssertFalse(selectModel.isComposingDestination)
        XCTAssertFalse(selectEditor.hasMarkedText())
        XCTAssertEqual(selectModel.text, "自定义文本", "Mouse selection must preserve selected text")
        XCTAssertFalse(selectModel.isHeadingPickerVisible)
        XCTAssertNotNil(host.activeLinkPopover)
        XCTAssertEqual(document.session.serializeMarkdown(), savedAfterProseCreate)

        // Verify pressing Esc from Text field closes only the picker without shifting focus away from Text field,
        // and Esc when first responder is outside the text fields still closes only the picker first.
        selectPopoverWindow.makeFirstResponder(selectCtx.destinationField)
        let reopenedSelectEditor = try XCTUnwrap(selectCtx.destinationField.currentEditor() as? LinkPopoverFieldEditor)
        reopenedSelectEditor.string = ""
        reopenedSelectEditor.insertText("#概述", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(selectModel.isHeadingPickerVisible)

        let selectTextField = try XCTUnwrap(
            findLinkPopoverTextField(identifier: "leaf.linkPopover.textField", in: selectCtx.rootView)
        )
        selectPopoverWindow.makeFirstResponder(selectTextField)
        let escEvent = try makeKeyDownEvent(window: selectPopoverWindow, characters: "\u{1B}", keyCode: 53)
        selectPopoverWindow.sendEvent(escEvent)
        XCTAssertFalse(selectModel.isHeadingPickerVisible, "First Esc from Text field should close picker only")
        XCTAssertNotNil(host.activeLinkPopover)
        XCTAssertTrue(selectPopoverWindow.firstResponder === selectTextField.currentEditor())

        // Reopen picker by editing destination query, move focus to popover hosting controller,
        // and verify LinkPopoverHostingController handles layered Esc outside text fields.
        selectPopoverWindow.makeFirstResponder(selectCtx.destinationField)
        let reopenedForHostEsc = try XCTUnwrap(selectCtx.destinationField.currentEditor() as? LinkPopoverFieldEditor)
        reopenedForHostEsc.string = ""
        reopenedForHostEsc.insertText("#概述-1", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(selectModel.isHeadingPickerVisible)
        selectPopoverWindow.makeFirstResponder(selectCtx.popover.contentViewController)
        selectPopoverWindow.sendEvent(escEvent)
        XCTAssertFalse(selectModel.isHeadingPickerVisible, "First Esc outside text field should close picker only")
        XCTAssertNotNil(host.activeLinkPopover)

        // Second Esc cancels popover and restores focus, selection, and exact undo history (no new undo entry).
        let canRedoBeforeCancel = document.session.canRedo
        selectPopoverWindow.sendEvent(escEvent)
        XCTAssertNil(host.activeLinkPopover, "Second Esc should close link popover")
        XCTAssertTrue(window.firstResponder === refreshedFlow, "Cancelling popover must restore focus to FlowTextView")
        XCTAssertEqual(refreshedFlow.selectedRange(), customRange, "Cancelling popover must preserve original selection")
        XCTAssertEqual(document.session.serializeMarkdown(), savedAfterProseCreate)
        XCTAssertEqual(document.session.canRedo, canRedoBeforeCancel)
        XCTAssertTrue(document.session.undo())
        XCTAssertEqual(document.session.serializeMarkdown(), markdownAfterHeadingEdit, "Cancel must not push an undo record")
        XCTAssertTrue(document.session.redo())
        host.reloadFromSession(caretPosition: nil, animated: false)

        // 3. Edit existing prose link via field editor + key events: preserves existing link text; saving updates & jumps.
        let flowForEdit = try XCTUnwrap(host.flowTextViews.first)
        let oldLinkRange = (flowForEdit.string as NSString).range(of: "旧链接")
        flowForEdit.setSelectedRange(NSRange(location: oldLinkRange.location + 1, length: 0))
        flowForEdit.editLink(nil)
        let editCtx = try focusLinkPopoverDestinationField(in: host)
        let editModel = editCtx.model
        XCTAssertTrue(editModel.isEditingExistingLink)
        XCTAssertEqual(editModel.text, "旧链接")
        XCTAssertEqual(editModel.destination, "https://old.example")
        XCTAssertFalse(editModel.isHeadingPickerVisible)

        editCtx.editor.string = ""
        editCtx.editor.insertText("#概述-1-1", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(editModel.isHeadingPickerVisible)
        XCTAssertEqual(editModel.headingCandidates.map(\.fragment), ["#概述-1-1"])

        let editReturn = try makeKeyDownEvent(window: editCtx.popoverWindow, characters: "\r", keyCode: 36)
        editCtx.editor.keyDown(with: editReturn)
        XCTAssertEqual(editModel.text, "旧链接")
        XCTAssertEqual(editModel.destination, "#概述-1-1")
        XCTAssertFalse(editModel.isHeadingPickerVisible)
        XCTAssertNotNil(host.activeLinkPopover)

        editCtx.editor.keyDown(with: editReturn)
        XCTAssertNil(host.activeLinkPopover)
        XCTAssertTrue(document.session.serializeMarkdown().contains("[旧链接](#概述-1-1)"))

        let thirdOverview = document.session.outline.items[4]
        XCTAssertEqual(thirdOverview.title, "概述-1")
        let flowAfterEdit = try XCTUnwrap(host.flowTextViews.first)
        let editedLinkRange = (flowAfterEdit.string as NSString).range(of: "旧链接")
        XCTAssertNotEqual(editedLinkRange.location, NSNotFound)
        flowAfterEdit.setSelectedRange(NSRange(location: editedLinkRange.location + 1, length: 0))
        flowAfterEdit.editLink(nil)
        let openEditedModel = try XCTUnwrap(host.activeLinkPopoverModel)
        XCTAssertTrue(openEditedModel.canOpen)
        openEditedModel.openDestination()
        XCTAssertNil(host.activeLinkPopover)
        XCTAssertEqual(
            document.session.selection,
            .collapsed(at: DocumentPosition(blockID: thirdOverview.id, utf16Offset: 0))
        )
        XCTAssertTrue(externalURLs.isEmpty)
    }

    func testLinkPopoverHeadingPickerInTableCellCreateEditLayeredEscapeHandwrittenAndOpen() throws {
        let document = LeafDocument()
        document.makeWindowControllers()
        defer {
            document.updateChangeCount(.changeCleared)
            document.close()
        }

        var lines: [String] = [
            "#   Untouched Table Top  ###",
            "",
            "| 场景 | 链接 |",
            "| --- | --- |",
            "| 新建空单元格 |  |",
            "| 编辑已有链接 | [保留表文字](https://table.old) |",
            "| 选区取消 | 保留选区内容 |"
        ]
        for i in 1...14 {
            lines.append("")
            lines.append("Table filler paragraph \(i) pushing headings below viewport.")
        }
        lines.append("")
        lines.append("## 概述")
        for i in 1...8 {
            lines.append("")
            lines.append("First overview body \(i).")
        }
        lines.append("")
        lines.append("## 概述")
        for i in 1...8 {
            lines.append("")
            lines.append("Second overview body \(i).")
        }
        lines.append("")
        lines.append("## 概述-1")
        lines.append("")
        lines.append("* untouched *table tail*")

        let initialMarkdown = lines.joined(separator: "\n") + "\n"
        document.session.load(markdown: initialMarkdown, documentURL: nil)
        let wc = try XCTUnwrap(document.windowControllers.first as? LeafWindowController)
        let window = try XCTUnwrap(wc.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 880, height: 500), display: true)
        window.makeKeyAndOrderFront(nil)
        let host = wc.canvasHost
        host.reduceMotionOverride = true
        wc.reduceMotionOverride = true
        host.reloadFromSession(caretPosition: nil, animated: false)
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()

        var externalURLs: [URL] = []
        host.urlOpener = { url in
            externalURLs.append(url)
            return true
        }

        let tableView = try XCTUnwrap(host.tableBlockViews.first)

        // 1. Table cell non-empty selection + IME composition + layered Escape restores cell focus, selection & clean history.
        let selCoord = TableCellCoordinate(row: 3, column: 1)
        tableView.focusCell(at: selCoord, utf16Offset: 0)
        let selCell = try XCTUnwrap(tableView.cellView(at: selCoord))
        let nonEmptyRange = NSRange(location: 0, length: 4)
        selCell.setSelectedRange(nonEmptyRange)
        selCell.editLink(nil)

        let cancelCtx = try focusLinkPopoverDestinationField(in: host)
        XCTAssertEqual(cancelCtx.model.text, "保留选区")
        cancelCtx.editor.insertText("#", replacementRange: NSRange(location: 0, length: 0))
        cancelCtx.editor.setMarkedText(
            "gaishu",
            selectedRange: NSRange(location: 6, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        let tableReturnDuringIME = try makeKeyDownEvent(window: cancelCtx.popoverWindow, characters: "\r", keyCode: 36)
        let tableEscEvent = try makeKeyDownEvent(window: cancelCtx.popoverWindow, characters: "\u{1B}", keyCode: 53)
        cancelCtx.editor.keyDown(with: tableReturnDuringIME)
        cancelCtx.editor.keyDown(with: tableEscEvent)
        XCTAssertNotNil(host.activeLinkPopover)
        XCTAssertTrue(cancelCtx.model.isHeadingPickerVisible)

        // Commit IME text `概述` in table popover -> filters candidates without selecting or saving.
        cancelCtx.editor.insertText("概述", replacementRange: cancelCtx.editor.markedRange())
        XCTAssertEqual(cancelCtx.model.headingCandidates.map(\.fragment), ["#概述", "#概述-1", "#概述-1-1"])
        XCTAssertFalse(document.session.hasDirtyBlocks)

        // Layered Escape: first closes picker, second closes popover and restores non-empty cell selection & clean history.
        cancelCtx.popoverWindow.sendEvent(tableEscEvent)
        XCTAssertFalse(cancelCtx.model.isHeadingPickerVisible)
        XCTAssertNotNil(host.activeLinkPopover)
        cancelCtx.popoverWindow.sendEvent(tableEscEvent)
        XCTAssertNil(host.activeLinkPopover)
        XCTAssertTrue(window.firstResponder === selCell, "Table popover cancel must restore focus to TableCellTextView")
        XCTAssertEqual(selCell.selectedRange(), nonEmptyRange, "Table popover cancel must preserve non-empty selection")
        XCTAssertFalse(document.session.hasDirtyBlocks)
        XCTAssertFalse(document.session.canUndo)
        XCTAssertEqual(document.session.serializeMarkdown(), initialMarkdown)

        // 2. Table cell create (empty text) with keyboard selection fills empty text, saves on second Return, and jumps on open.
        let emptyCoord = TableCellCoordinate(row: 1, column: 1)
        tableView.focusCell(at: emptyCoord, utf16Offset: 0)
        let emptyCell = try XCTUnwrap(tableView.cellView(at: emptyCoord))
        emptyCell.editLink(nil)
        let createCtx = try focusLinkPopoverDestinationField(in: host)
        createCtx.editor.insertText("#概述", replacementRange: NSRange(location: 0, length: 0))

        let downEvent = try makeKeyDownEvent(window: createCtx.popoverWindow, characters: String(UnicodeScalar(NSDownArrowFunctionKey)!), keyCode: 125)
        let returnEvent = try makeKeyDownEvent(window: createCtx.popoverWindow, characters: "\r", keyCode: 36)
        createCtx.editor.keyDown(with: downEvent)
        createCtx.editor.keyDown(with: downEvent)
        XCTAssertEqual(createCtx.model.selectedHeadingCandidate?.fragment, "#概述-1-1")

        // First Return fills destination & empty text without saving.
        createCtx.editor.keyDown(with: returnEvent)
        XCTAssertNotNil(host.activeLinkPopover)
        XCTAssertEqual(createCtx.model.destination, "#概述-1-1")
        XCTAssertEqual(createCtx.model.text, "概述-1")
        XCTAssertFalse(document.session.hasDirtyBlocks)

        // Second Return saves link in table cell while untouched blocks stay byte-exact.
        createCtx.editor.keyDown(with: returnEvent)
        XCTAssertNil(host.activeLinkPopover)
        let savedAfterTableCreate = document.session.serializeMarkdown()
        XCTAssertTrue(savedAfterTableCreate.hasPrefix("#   Untouched Table Top  ###\n"))
        XCTAssertTrue(savedAfterTableCreate.hasSuffix("* untouched *table tail*\n"))
        XCTAssertTrue(savedAfterTableCreate.contains("[概述-1](#概述-1-1)"))

        // Open the newly created table cell link through popover -> jumps to 3rd overview heading.
        tableView.focusCell(at: emptyCoord, utf16Offset: 1)
        emptyCell.editLink(nil)
        let openCreatedModel = try XCTUnwrap(host.activeLinkPopoverModel)
        XCTAssertTrue(openCreatedModel.canOpen)
        openCreatedModel.openDestination()
        XCTAssertNil(host.activeLinkPopover)
        let thirdOverview = document.session.outline.items[3]
        XCTAssertEqual(thirdOverview.title, "概述-1")
        XCTAssertEqual(
            document.session.selection,
            .collapsed(at: DocumentPosition(blockID: thirdOverview.id, utf16Offset: 0))
        )
        XCTAssertGreaterThan(host.scrollView.contentView.bounds.minY, 150)

        // 3. Table cell edit existing link by mouse-clicking a rendered heading candidate: preserves text, saves, jumps.
        host.scrollView.contentView.scroll(to: .zero)
        host.scrollView.reflectScrolledClipView(host.scrollView.contentView)
        host.layoutSubtreeIfNeeded()
        let tableViewForEdit = try XCTUnwrap(host.tableBlockViews.first)
        let existingCoord = TableCellCoordinate(row: 2, column: 1)
        tableViewForEdit.focusCell(at: existingCoord, utf16Offset: 1)
        let existingCell = try XCTUnwrap(tableViewForEdit.cellView(at: existingCoord))
        existingCell.editLink(nil)

        let editClickCtx = try focusLinkPopoverDestinationField(in: host)
        XCTAssertEqual(editClickCtx.model.text, "保留表文字")
        editClickCtx.editor.string = ""
        editClickCtx.editor.insertText("#概述", replacementRange: NSRange(location: 0, length: 0))
        try clickHeadingCandidateButton(anchor: "概述-1", in: editClickCtx.rootView)
        XCTAssertEqual(editClickCtx.model.destination, "#概述-1")
        XCTAssertEqual(editClickCtx.model.text, "保留表文字")
        XCTAssertFalse(editClickCtx.model.isHeadingPickerVisible)
        XCTAssertNotNil(host.activeLinkPopover)

        let editClickReturn = try makeKeyDownEvent(window: editClickCtx.popoverWindow, characters: "\r", keyCode: 36)
        editClickCtx.editor.keyDown(with: editClickReturn)
        XCTAssertNil(host.activeLinkPopover)
        let savedAfterTableMousePick = document.session.serializeMarkdown()
        XCTAssertTrue(savedAfterTableMousePick.contains("[保留表文字](#概述-1)"))

        tableViewForEdit.focusCell(at: existingCoord, utf16Offset: 1)
        existingCell.editLink(nil)
        let openEditedTableModel = try XCTUnwrap(host.activeLinkPopoverModel)
        XCTAssertTrue(openEditedTableModel.canOpen)
        openEditedTableModel.openDestination()
        let secondOverview = document.session.outline.items[2]
        XCTAssertEqual(secondOverview.title, "概述")
        XCTAssertEqual(
            document.session.selection,
            .collapsed(at: DocumentPosition(blockID: secondOverview.id, utf16Offset: 0))
        )

        // 4. Table cell edit with handwritten non-matching `#future-section` saves immediately, Undo/Redo restores cleanly.
        host.scrollView.contentView.scroll(to: .zero)
        host.scrollView.reflectScrolledClipView(host.scrollView.contentView)
        host.layoutSubtreeIfNeeded()
        let tableViewForHandwritten = try XCTUnwrap(host.tableBlockViews.first)
        tableViewForHandwritten.focusCell(at: existingCoord, utf16Offset: 1)
        let existingCellForHandwritten = try XCTUnwrap(tableViewForHandwritten.cellView(at: existingCoord))
        existingCellForHandwritten.editLink(nil)

        let handwrittenCtx = try focusLinkPopoverDestinationField(in: host)
        handwrittenCtx.editor.string = ""
        handwrittenCtx.editor.insertText("#future-section", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertFalse(handwrittenCtx.model.isHeadingPickerVisible)
        XCTAssertTrue(handwrittenCtx.model.headingCandidates.isEmpty)
        XCTAssertTrue(handwrittenCtx.model.canSave)

        let saveHandwrittenReturn = try makeKeyDownEvent(window: handwrittenCtx.popoverWindow, characters: "\r", keyCode: 36)
        handwrittenCtx.editor.keyDown(with: saveHandwrittenReturn)
        XCTAssertNil(host.activeLinkPopover)
        let savedAfterHandwritten = document.session.serializeMarkdown()
        XCTAssertTrue(savedAfterHandwritten.contains("[保留表文字](#future-section)"))

        // Single-step Undo restores previous table cell link; Redo brings back handwritten fragment.
        XCTAssertTrue(document.session.undo())
        XCTAssertEqual(document.session.serializeMarkdown(), savedAfterTableMousePick)
        XCTAssertTrue(document.session.redo())
        XCTAssertEqual(document.session.serializeMarkdown(), savedAfterHandwritten)
        XCTAssertTrue(externalURLs.isEmpty)
    }

    func testLinkPopoverHeadingPickerInEmptyHeadingReanchorsTargetAndRespectsHandwrittenOverride() throws {
        let document = LeafDocument()
        document.makeWindowControllers()
        defer {
            document.updateChangeCount(.changeCleared)
            document.close()
        }

        let initialMarkdown = "# \n\n## Intro\n"
        document.session.load(markdown: initialMarkdown, documentURL: nil)
        let originalIntroID = document.session.blocks[1].id

        let wc = try XCTUnwrap(document.windowControllers.first as? LeafWindowController)
        let window = try XCTUnwrap(wc.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 880, height: 500), display: true)
        window.makeKeyAndOrderFront(nil)
        let host = wc.canvasHost
        host.reduceMotionOverride = true
        wc.reduceMotionOverride = true
        host.reloadFromSession(caretPosition: nil, animated: false)
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()

        // 1. Place caret at start of empty H1, press ⌘K, pick `## Intro` candidate, confirm save.
        let topFlow = try XCTUnwrap(host.flowTextViews.first)
        window.makeFirstResponder(topFlow)
        topFlow.setSelectedRange(NSRange(location: 0, length: 0))
        topFlow.editLink(nil)

        let ctx = try focusLinkPopoverDestinationField(in: host)
        ctx.editor.string = ""
        ctx.editor.insertText("#intro", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(ctx.model.isHeadingPickerVisible)
        XCTAssertEqual(ctx.model.headingCandidates.map(\.id), [originalIntroID])

        let returnEvent = try makeKeyDownEvent(window: ctx.popoverWindow, characters: "\r", keyCode: 36)
        ctx.editor.keyDown(with: returnEvent)
        XCTAssertEqual(ctx.model.text, "Intro")
        XCTAssertEqual(ctx.model.destination, "#intro")
        XCTAssertFalse(ctx.model.isHeadingPickerVisible)
        XCTAssertNotNil(host.activeLinkPopover)

        ctx.editor.keyDown(with: returnEvent)
        XCTAssertNil(host.activeLinkPopover)

        // Post-edit anchor for the originally picked H2 `Intro` is now `#intro-1`; no internal BlockID leaks.
        let savedMarkdown = document.session.serializeMarkdown()
        XCTAssertEqual(savedMarkdown, "# [Intro](#intro-1)\n\n## Intro\n")
        for block in document.session.blocks {
            XCTAssertFalse(savedMarkdown.contains(block.id.rawValue.uuidString))
        }

        // Reloading from serialized Markdown resolves the saved link to outline index 1 (`## Intro`), not itself.
        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: savedMarkdown)
        let savedLink = try XCTUnwrap(reloaded.link(at: DocumentPosition(blockID: reloaded.blocks[0].id, utf16Offset: 1)))
        XCTAssertEqual(savedLink.destination, "#intro-1")
        let resolvedTarget = try XCTUnwrap(reloaded.resolveHeading(forRawFragment: savedLink.destination))
        XCTAssertEqual(resolvedTarget.outlineIndex, 1)
        XCTAssertEqual(resolvedTarget.blockID, reloaded.blocks[1].id)

        // Opening the saved link in the live window jumps caret to H2 `Intro` (index 1), not H1 (index 0).
        let flowAfterSave = try XCTUnwrap(host.flowTextViews.first)
        flowAfterSave.setSelectedRange(NSRange(location: 1, length: 0))
        flowAfterSave.editLink(nil)
        let openModel = try XCTUnwrap(host.activeLinkPopoverModel)
        XCTAssertEqual(openModel.destination, "#intro-1")
        openModel.openDestination()
        XCTAssertEqual(
            document.session.selection,
            .collapsed(at: DocumentPosition(blockID: originalIntroID, utf16Offset: 0))
        )

        // Single-step Undo restores original empty heading; single-step Redo restores `#intro-1`.
        XCTAssertTrue(document.session.undo())
        XCTAssertEqual(document.session.serializeMarkdown(), initialMarkdown)
        XCTAssertFalse(document.session.canUndo)
        XCTAssertTrue(document.session.redo())
        XCTAssertEqual(document.session.serializeMarkdown(), savedMarkdown)

        // 2. Picking a candidate and then hand-editing the destination respects the handwritten value.
        XCTAssertTrue(document.session.undo())
        host.reloadFromSession(caretPosition: nil, animated: false)
        let flowForHandwritten = try XCTUnwrap(host.flowTextViews.first)
        window.makeFirstResponder(flowForHandwritten)
        flowForHandwritten.setSelectedRange(NSRange(location: 0, length: 0))
        flowForHandwritten.editLink(nil)

        let manualCtx = try focusLinkPopoverDestinationField(in: host)
        manualCtx.editor.string = ""
        manualCtx.editor.insertText("#intro", replacementRange: NSRange(location: 0, length: 0))
        let manualReturn = try makeKeyDownEvent(window: manualCtx.popoverWindow, characters: "\r", keyCode: 36)
        manualCtx.editor.keyDown(with: manualReturn)
        XCTAssertEqual(manualCtx.model.text, "Intro")
        XCTAssertEqual(manualCtx.model.destination, "#intro")

        // Hand-edit destination after picking (type and replace back to `#intro`): must respect handwritten `#intro`.
        manualCtx.editor.insertText("x", replacementRange: NSRange(location: 6, length: 0))
        manualCtx.editor.insertText("", replacementRange: NSRange(location: 6, length: 1))
        XCTAssertEqual(manualCtx.model.destination, "#intro")
        // Dismiss re-opened candidate picker with Esc, then submit handwritten `#intro`.
        let escEvent = try makeKeyDownEvent(window: manualCtx.popoverWindow, characters: "\u{1B}", keyCode: 53)
        manualCtx.editor.keyDown(with: escEvent)
        XCTAssertFalse(manualCtx.model.isHeadingPickerVisible)
        manualCtx.editor.keyDown(with: manualReturn)
        XCTAssertNil(host.activeLinkPopover)
        XCTAssertEqual(document.session.serializeMarkdown(), "# [Intro](#intro)\n\n## Intro\n")
    }

    func testEscapedHashFilenamesAndNonMarkdownFileURLsAcrossRawMarkdownPopoverAndSaveReload() async throws {
        let manager = NSDocumentController.shared
        let subDir = tempDirectory.appendingPathComponent("hash-nav", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let sourceURL = subDir.appendingPathComponent("index.md")
        let dummySelection = DocumentSelection.collapsed(at: DocumentPosition(blockID: BlockID(), utf16Offset: 0))

        func makeModel(destination: String, documentURL: URL? = sourceURL) -> LinkPopoverModel {
            LinkPopoverModel(
                targetSelection: dummySelection,
                isEditingExistingLink: true,
                text: "Link",
                destination: destination,
                documentURL: documentURL
            )
        }

        // 1. Resolution matrix: odd/even backslashes before `#`, percent-encoded `%23` and `%2520`, and file: URLs.
        XCTAssertEqual(
            makeModel(destination: ##"guide\#v2.md#intro"##).resolvedTarget,
            .localMarkdown(LocalMarkdownLinkTarget(
                url: subDir.appendingPathComponent("guide#v2.md").standardizedFileURL,
                fragment: "intro",
                rawDestination: ##"guide\#v2.md#intro"##
            ))
        )
        XCTAssertEqual(
            makeModel(destination: ##"guide\\\#v2.md#intro"##).resolvedTarget,
            .localMarkdown(LocalMarkdownLinkTarget(
                url: subDir.appendingPathComponent(##"guide\#v2.md"##).standardizedFileURL,
                fragment: "intro",
                rawDestination: ##"guide\\\#v2.md#intro"##
            ))
        )
        // Even backslashes leave `#` unescaped: `guide\\#v2.md` splits at `#` and is not misclassified as local Markdown.
        XCTAssertEqual(
            makeModel(destination: ##"guide\\#v2.md"##).resolvedTarget,
            .external(subDir.appendingPathComponent(#"guide\"#).standardizedFileURL)
        )
        XCTAssertEqual(
            makeModel(destination: ##"a\\\\#intro"##).resolvedTarget,
            .external(subDir.appendingPathComponent(#"a\\"#).standardizedFileURL)
        )
        // Existing `%23` and `%2520` behaviors remain intact.
        XCTAssertEqual(
            makeModel(destination: "a%23b.md#intro").resolvedTarget,
            .localMarkdown(LocalMarkdownLinkTarget(
                url: subDir.appendingPathComponent("a#b.md").standardizedFileURL,
                fragment: "intro",
                rawDestination: "a%23b.md#intro"
            ))
        )
        XCTAssertEqual(
            makeModel(destination: "a%2520b.md#").resolvedTarget,
            .localMarkdown(LocalMarkdownLinkTarget(
                url: subDir.appendingPathComponent("a%20b.md").standardizedFileURL,
                fragment: nil,
                rawDestination: "a%2520b.md#"
            ))
        )

        // Non-Markdown `file:` URLs pass through verbatim with fragment, query, and directory trailing slash intact.
        let pdfURL = try XCTUnwrap(URL(string: "file:///tmp/doc.pdf#page=2"))
        XCTAssertEqual(makeModel(destination: "file:///tmp/doc.pdf#page=2").resolvedTarget, .external(pdfURL))
        let queriedPdfURL = try XCTUnwrap(URL(string: "file:///tmp/doc.pdf?q=1#page=2"))
        XCTAssertEqual(makeModel(destination: "file:///tmp/doc.pdf?q=1#page=2").resolvedTarget, .external(queriedPdfURL))
        let pdfWithMdQueryURL = try XCTUnwrap(URL(string: "file:///tmp/doc.pdf?file=a.md"))
        XCTAssertEqual(makeModel(destination: "file:///tmp/doc.pdf?file=a.md").resolvedTarget, .external(pdfWithMdQueryURL))
        let assetsDirURL = try XCTUnwrap(URL(string: "file:///tmp/assets/"))
        XCTAssertEqual(makeModel(destination: "file:///tmp/assets/").resolvedTarget, .external(assetsDirURL))
        // Local Markdown `file:` URLs with query parameters classify by path, opening the local Markdown Document without appending `?q=1`.
        XCTAssertEqual(
            makeModel(destination: "file:///tmp/a.md?q=1#intro").resolvedTarget,
            .localMarkdown(LocalMarkdownLinkTarget(
                url: URL(fileURLWithPath: "/tmp/a.md").standardizedFileURL,
                fragment: "intro",
                rawDestination: "file:///tmp/a.md?q=1#intro"
            ))
        )
        XCTAssertEqual(
            makeModel(destination: "file://localhost/tmp/a.md?foo=bar.txt#intro").resolvedTarget,
            .localMarkdown(LocalMarkdownLinkTarget(
                url: URL(fileURLWithPath: "/tmp/a.md").standardizedFileURL,
                fragment: "intro",
                rawDestination: "file://localhost/tmp/a.md?foo=bar.txt#intro"
            ))
        )
        XCTAssertEqual(
            makeModel(destination: "file:///tmp/guide.md/?q=1").resolvedTarget,
            .invalidLocalMarkdown(rawDestination: "file:///tmp/guide.md/?q=1")
        )
        XCTAssertEqual(
            makeModel(destination: "file://remote-host/tmp/a.md?q=1#intro").resolvedTarget,
            .invalidLocalMarkdown(rawDestination: "file://remote-host/tmp/a.md?q=1#intro")
        )
        let explicitHTTPSURL = try XCTUnwrap(URL(string: "https://example.com/a.md?q=1#intro"))
        XCTAssertEqual(
            makeModel(destination: "https://example.com/a.md?q=1#intro").resolvedTarget,
            .external(explicitHTTPSURL)
        )
        // Shared RFC 3986 scheme recognition consistency: uppercase/mixed schemes, schemeless paths, and escaped colons.
        let upperHTTPSURL = try XCTUnwrap(URL(string: "HTTPS://guide.md#intro"))
        XCTAssertEqual(makeModel(destination: "HTTPS://guide.md#intro").resolvedTarget, .external(upperHTTPSURL))
        XCTAssertEqual(
            makeModel(destination: "FILE:///tmp/a.md#intro").resolvedTarget,
            .localMarkdown(LocalMarkdownLinkTarget(
                url: URL(fileURLWithPath: "/tmp/a.md").standardizedFileURL,
                fragment: "intro",
                rawDestination: "FILE:///tmp/a.md#intro"
            ))
        )
        XCTAssertEqual(
            makeModel(destination: "./a:b.md#intro").resolvedTarget,
            .localMarkdown(LocalMarkdownLinkTarget(
                url: subDir.appendingPathComponent("a:b.md").standardizedFileURL,
                fragment: "intro",
                rawDestination: "./a:b.md#intro"
            ))
        )
        XCTAssertEqual(
            makeModel(destination: #"a\:b.md"#).resolvedTarget,
            .localMarkdown(LocalMarkdownLinkTarget(
                url: subDir.appendingPathComponent(#"a\:b.md"#).standardizedFileURL,
                fragment: nil,
                rawDestination: #"a\:b.md"#
            ))
        )
        // Non-Markdown `file:` URLs with escaped `\#` unescape cleanly without leaking `%5C#`.
        let escapedPdfURL = try XCTUnwrap(URL(string: "file:///tmp/doc%231.pdf"))
        XCTAssertEqual(makeModel(destination: ##"file:///tmp/doc\#1.pdf"##).resolvedTarget, .external(escapedPdfURL))
        XCTAssertEqual(escapedPdfURL.path, "/tmp/doc#1.pdf")
        let escapedPdfPageURL = try XCTUnwrap(URL(string: "file:///tmp/doc%231.pdf#page=2"))
        XCTAssertEqual(makeModel(destination: ##"file:///tmp/doc\#1.pdf#page=2"##).resolvedTarget, .external(escapedPdfPageURL))
        // Markdown-specific trailing-slash validation still applies to `.md/` file URLs.
        XCTAssertEqual(
            makeModel(destination: "file:///tmp/guide.md/").resolvedTarget,
            .invalidLocalMarkdown(rawDestination: "file:///tmp/guide.md/")
        )

        // 2. End-to-end raw Markdown, popover input, save/reload, and external URL callback verification.
        let hashGuideURL = subDir.appendingPathComponent("guide#v2.md")
        let slashHashGuideURL = subDir.appendingPathComponent(##"guide\#v2.md"##)
        let pctHashURL = subDir.appendingPathComponent("a#b.md")
        let targetBody = "# Top\n\nFiller.\n\n## Intro\n\nContent.\n"
        try targetBody.write(to: hashGuideURL, atomically: true, encoding: .utf8)
        try targetBody.write(to: slashHashGuideURL, atomically: true, encoding: .utf8)
        try targetBody.write(to: pctHashURL, atomically: true, encoding: .utf8)

        let indexMarkdown =
            "[Odd1](guide\\#v2.md#intro) [Odd3](guide\\\\\\#v2.md#intro) [Pct](a%23b.md#intro) "
            + "[PDF](file:///tmp/doc.pdf#page=2) [Assets](file:///tmp/assets/) [BadMdDir](file:///tmp/guide.md/) "
            + "EditHere\n"
        try indexMarkdown.write(to: sourceURL, atomically: true, encoding: .utf8)

        let managedURLs = [sourceURL, hashGuideURL, slashHashGuideURL, pctHashURL].map(WorkspaceDirectoryScanner.canonicalURL)
        defer {
            for doc in manager.documents {
                if let url = doc.fileURL.map(WorkspaceDirectoryScanner.canonicalURL), managedURLs.contains(url) {
                    doc.updateChangeCount(.changeCleared)
                    doc.close()
                }
            }
        }

        let (openedIndex, _) = try await manager.openDocument(withContentsOf: sourceURL, display: true)
        let indexDoc = try XCTUnwrap(openedIndex as? LeafDocument)
        let indexWC = try XCTUnwrap(indexDoc.windowControllers.first as? LeafWindowController)
        let host = indexWC.canvasHost
        indexWC.reduceMotionOverride = true
        host.reduceMotionOverride = true

        var externalURLs: [URL] = []
        host.urlOpener = { url in
            externalURLs.append(url)
            return true
        }

        // Open raw-Markdown escaped-hash links (1 backslash, 3 backslashes, and %23).
        try openProseLink(named: "Odd1", in: indexDoc, host: host)
        let openedOdd1 = await waitForCondition { self.findOpenLeafDocument(at: hashGuideURL) != nil }
        XCTAssertTrue(openedOdd1, "Raw Markdown guide\\#v2.md#intro should open guide#v2.md")
        let odd1Doc = try XCTUnwrap(findOpenLeafDocument(at: hashGuideURL))
        XCTAssertEqual(
            odd1Doc.session.selection,
            .collapsed(at: DocumentPosition(blockID: odd1Doc.session.outline.items[1].id, utf16Offset: 0))
        )
        odd1Doc.close()

        try openProseLink(named: "Odd3", in: indexDoc, host: host)
        let openedOdd3 = await waitForCondition { self.findOpenLeafDocument(at: slashHashGuideURL) != nil }
        XCTAssertTrue(openedOdd3, "Raw Markdown guide\\\\\\#v2.md#intro should open guide\\#v2.md")
        let odd3Doc = try XCTUnwrap(findOpenLeafDocument(at: slashHashGuideURL))
        XCTAssertEqual(
            odd3Doc.session.selection,
            .collapsed(at: DocumentPosition(blockID: odd3Doc.session.outline.items[1].id, utf16Offset: 0))
        )
        odd3Doc.close()

        try openProseLink(named: "Pct", in: indexDoc, host: host)
        let openedPct = await waitForCondition { self.findOpenLeafDocument(at: pctHashURL) != nil }
        XCTAssertTrue(openedPct)
        findOpenLeafDocument(at: pctHashURL)?.close()
        XCTAssertTrue(externalURLs.isEmpty, "Local Markdown links must not invoke external urlOpener")

        // Open non-Markdown file: URLs via popover and inspect full URL, call count, and trailing slash.
        try openProseLink(named: "PDF", in: indexDoc, host: host)
        XCTAssertEqual(externalURLs.count, 1)
        XCTAssertEqual(externalURLs[0].absoluteString, "file:///tmp/doc.pdf#page=2")
        XCTAssertEqual(externalURLs[0].fragment, "page=2")
        XCTAssertNil(host.lastLinkNavigationError)

        try openProseLink(named: "Assets", in: indexDoc, host: host)
        XCTAssertEqual(externalURLs.count, 2)
        XCTAssertEqual(externalURLs[1].absoluteString, "file:///tmp/assets/")
        XCTAssertTrue(externalURLs[1].hasDirectoryPath)
        XCTAssertNil(host.lastLinkNavigationError)

        try openProseLink(named: "BadMdDir", in: indexDoc, host: host)
        XCTAssertEqual(externalURLs.count, 2, "Invalid Markdown directory URL must not fall back to urlOpener")
        XCTAssertEqual(host.lastLinkNavigationError, .invalidPath(destination: "file:///tmp/guide.md/"))

        // Popover handwritten `guide\#v2.md#intro` -> save -> reload from disk -> open still targets guide#v2.md#intro.
        let flow = try XCTUnwrap(host.flowTextViews.first)
        let editRange = (flow.string as NSString).range(of: "EditHere")
        XCTAssertNotEqual(editRange.location, NSNotFound)
        indexWC.window?.makeFirstResponder(flow)
        flow.setSelectedRange(editRange)
        flow.editLink(nil)
        let editCtx = try focusLinkPopoverDestinationField(in: host)
        editCtx.editor.string = ""
        editCtx.editor.insertText(##"guide\#v2.md#intro"##, replacementRange: NSRange(location: 0, length: 0))
        let saveReturn = try makeKeyDownEvent(window: editCtx.popoverWindow, characters: "\r", keyCode: 36)
        editCtx.editor.keyDown(with: saveReturn)
        XCTAssertNil(host.activeLinkPopover)

        let savedMarkdown = indexDoc.session.serializeMarkdown()
        XCTAssertTrue(savedMarkdown.contains(##"[EditHere](guide\#v2.md#intro)"##))
        indexDoc.updateChangeCount(.changeCleared)
        indexDoc.close()

        try savedMarkdown.write(to: sourceURL, atomically: true, encoding: .utf8)
        let (reopenedDoc, _) = try await manager.openDocument(withContentsOf: sourceURL, display: true)
        let reopened = try XCTUnwrap(reopenedDoc as? LeafDocument)
        let reopenedWC = try XCTUnwrap(reopened.windowControllers.first as? LeafWindowController)
        reopenedWC.reduceMotionOverride = true
        reopenedWC.canvasHost.reduceMotionOverride = true
        var reopenedExternalURLs: [URL] = []
        reopenedWC.canvasHost.urlOpener = { url in
            reopenedExternalURLs.append(url)
            return true
        }

        try openProseLink(named: "EditHere", in: reopened, host: reopenedWC.canvasHost)
        let openedAfterReload = await waitForCondition { self.findOpenLeafDocument(at: hashGuideURL) != nil }
        XCTAssertTrue(openedAfterReload, "Reloaded guide\\#v2.md#intro link must still open guide#v2.md")
        let reloadedTargetDoc = try XCTUnwrap(findOpenLeafDocument(at: hashGuideURL))
        XCTAssertEqual(
            reloadedTargetDoc.session.selection,
            .collapsed(at: DocumentPosition(blockID: reloadedTargetDoc.session.outline.items[1].id, utf16Offset: 0))
        )
        XCTAssertTrue(reopenedExternalURLs.isEmpty)
    }

    func testQueriedLocalMarkdownFileURLAndEscapedHeadingAndMultilineDestinationsEndToEnd() async throws {
        let manager = NSDocumentController.shared
        let subDir = tempDirectory.appendingPathComponent("round2-link-nav", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let sourceURL = subDir.appendingPathComponent("index.md")
        let guideURL = subDir.appendingPathComponent("guide.md")
        let hashGuideURL = subDir.appendingPathComponent("guide#v2.md")
        let otherHashURL = subDir.appendingPathComponent("other#v2.md")
        let queriedTargetURL = subDir.appendingPathComponent("a.md")

        let csharpBody = "# Top\n\nFiller.\n\n## Intro\n\nMore.\n\n## C#\n\nDetails.\n"
        let otherBody = "# Other\n\n## Sec\n\nBody.\n"
        try csharpBody.write(to: guideURL, atomically: true, encoding: .utf8)
        try csharpBody.write(to: hashGuideURL, atomically: true, encoding: .utf8)
        try otherBody.write(to: otherHashURL, atomically: true, encoding: .utf8)
        try csharpBody.write(to: queriedTargetURL, atomically: true, encoding: .utf8)

        let queriedFileURLString = "\(queriedTargetURL.absoluteString)?q=1#intro"
        let indexMarkdown =
            "[SameEsc](#C\\#) [SamePct](#C%23) "
            + "[CrossEsc](guide.md#C\\#) [CrossPct](guide.md#C%23) "
            + "[BothEsc](guide\\#v2.md#C\\#) "
            + "[Before](\nguide\\#v2.md#intro) "
            + "[BothNL](\nguide\\#v2.md#intro\n) "
            + "[CloseNL](guide\\#v2.md#intro\n) "
            + "[Single](guide\\#v2.md#intro) "
            + "[AdjFirst](\nguide\\#v2.md#intro) [AdjSecond](other\\#v2.md#sec) "
            + "[QueriedMd](\(queriedFileURLString)) "
            + "[QueriedPDF](file:///tmp/doc.pdf?q=1#page=2) "
            + "[DirSlash](file:///tmp/assets/) "
            + "[HTTPSMd](https://example.com/a.md?q=1#intro) "
            + "EditTarget\n\n"
            + "# C#\n\nBody.\n"
        try indexMarkdown.write(to: sourceURL, atomically: true, encoding: .utf8)

        let managedURLs = [sourceURL, guideURL, hashGuideURL, otherHashURL, queriedTargetURL]
            .map(WorkspaceDirectoryScanner.canonicalURL)
        defer {
            for doc in manager.documents {
                if let url = doc.fileURL.map(WorkspaceDirectoryScanner.canonicalURL), managedURLs.contains(url) {
                    doc.updateChangeCount(.changeCleared)
                    doc.close()
                }
            }
        }

        let (openedIndex, _) = try await manager.openDocument(withContentsOf: sourceURL, display: true)
        let indexDoc = try XCTUnwrap(openedIndex as? LeafDocument)
        let indexWC = try XCTUnwrap(indexDoc.windowControllers.first as? LeafWindowController)
        let host = indexWC.canvasHost
        indexWC.reduceMotionOverride = true
        host.reduceMotionOverride = true

        var externalURLs: [URL] = []
        host.urlOpener = { url in
            externalURLs.append(url)
            return true
        }

        // 1. Same-document `#C\#` and `#C%23` both jump to `# C#` with zero external opens.
        let localCSharpID = indexDoc.session.outline.items[0].id
        XCTAssertEqual(indexDoc.session.outline.items[0].title, "C#")

        try openProseLink(named: "SameEsc", in: indexDoc, host: host)
        XCTAssertNil(host.lastLinkNavigationError)
        XCTAssertEqual(indexDoc.session.selection, .collapsed(at: DocumentPosition(blockID: localCSharpID, utf16Offset: 0)))

        try openProseLink(named: "SamePct", in: indexDoc, host: host)
        XCTAssertNil(host.lastLinkNavigationError)
        XCTAssertEqual(indexDoc.session.selection, .collapsed(at: DocumentPosition(blockID: localCSharpID, utf16Offset: 0)))

        // 2. Cross-document `guide.md#C\#`, `guide.md#C%23`, and `guide\#v2.md#C\#` all open target docs at `# C#`.
        for label in ["CrossEsc", "CrossPct"] {
            try openProseLink(named: label, in: indexDoc, host: host)
            let opened = await waitForCondition { self.findOpenLeafDocument(at: guideURL) != nil }
            XCTAssertTrue(opened, "\(label) should open guide.md")
            let targetDoc = try XCTUnwrap(findOpenLeafDocument(at: guideURL))
            XCTAssertEqual(targetDoc.session.outline.items[2].title, "C#")
            XCTAssertEqual(
                targetDoc.session.selection,
                .collapsed(at: DocumentPosition(blockID: targetDoc.session.outline.items[2].id, utf16Offset: 0))
            )
            targetDoc.close()
        }

        try openProseLink(named: "BothEsc", in: indexDoc, host: host)
        let openedBothEsc = await waitForCondition { self.findOpenLeafDocument(at: hashGuideURL) != nil }
        XCTAssertTrue(openedBothEsc, "guide\\#v2.md#C\\# should open guide#v2.md")
        let bothEscDoc = try XCTUnwrap(findOpenLeafDocument(at: hashGuideURL))
        XCTAssertEqual(
            bothEscDoc.session.selection,
            .collapsed(at: DocumentPosition(blockID: bothEscDoc.session.outline.items[2].id, utf16Offset: 0))
        )
        bothEscDoc.close()

        // 3. Multiline destinations (`Before`, `BothNL`, `CloseNL`, `Single`, `AdjFirst`, `AdjSecond`) open exact files & headings.
        for label in ["Before", "BothNL", "CloseNL", "Single", "AdjFirst"] {
            try openProseLink(named: label, in: indexDoc, host: host)
            let opened = await waitForCondition { self.findOpenLeafDocument(at: hashGuideURL) != nil }
            XCTAssertTrue(opened, "Multiline link \(label) should open guide#v2.md")
            let targetDoc = try XCTUnwrap(findOpenLeafDocument(at: hashGuideURL))
            XCTAssertEqual(
                WorkspaceDirectoryScanner.canonicalURL(try XCTUnwrap(targetDoc.fileURL)),
                WorkspaceDirectoryScanner.canonicalURL(hashGuideURL)
            )
            XCTAssertEqual(targetDoc.session.outline.items[1].title, "Intro")
            XCTAssertEqual(
                targetDoc.session.selection,
                .collapsed(at: DocumentPosition(blockID: targetDoc.session.outline.items[1].id, utf16Offset: 0))
            )
            targetDoc.close()
        }

        try openProseLink(named: "AdjSecond", in: indexDoc, host: host)
        let openedAdjSecond = await waitForCondition { self.findOpenLeafDocument(at: otherHashURL) != nil }
        XCTAssertTrue(openedAdjSecond, "Adjacent link after multiline link should open other#v2.md")
        let adjSecondDoc = try XCTUnwrap(findOpenLeafDocument(at: otherHashURL))
        XCTAssertEqual(
            adjSecondDoc.session.selection,
            .collapsed(at: DocumentPosition(blockID: adjSecondDoc.session.outline.items[1].id, utf16Offset: 0))
        )
        adjSecondDoc.close()

        // 4. Local Markdown `file:` URL with query string opens `a.md` at `Intro` inside Leaf with zero external opens.
        try openProseLink(named: "QueriedMd", in: indexDoc, host: host)
        let openedQueriedMd = await waitForCondition { self.findOpenLeafDocument(at: queriedTargetURL) != nil }
        XCTAssertTrue(openedQueriedMd, "Queried local Markdown file URL should open a.md inside Leaf")
        let queriedMdDoc = try XCTUnwrap(findOpenLeafDocument(at: queriedTargetURL))
        XCTAssertEqual(
            WorkspaceDirectoryScanner.canonicalURL(try XCTUnwrap(queriedMdDoc.fileURL)),
            WorkspaceDirectoryScanner.canonicalURL(queriedTargetURL)
        )
        XCTAssertEqual(
            queriedMdDoc.session.selection,
            .collapsed(at: DocumentPosition(blockID: queriedMdDoc.session.outline.items[1].id, utf16Offset: 0))
        )
        queriedMdDoc.close()
        XCTAssertTrue(externalURLs.isEmpty, "All local Markdown and heading links must invoke urlOpener zero times")

        // 5. Contrast links: PDF with query+fragment, directory trailing slash, and explicit HTTPS stay external verbatim.
        try openProseLink(named: "QueriedPDF", in: indexDoc, host: host)
        try openProseLink(named: "DirSlash", in: indexDoc, host: host)
        try openProseLink(named: "HTTPSMd", in: indexDoc, host: host)
        XCTAssertEqual(externalURLs.map(\.absoluteString), [
            "file:///tmp/doc.pdf?q=1#page=2",
            "file:///tmp/assets/",
            "https://example.com/a.md?q=1#intro"
        ])
        XCTAssertTrue(externalURLs[1].hasDirectoryPath)

        // 6. Handwritten popover target (`guide\#v2.md#C#`) -> save -> reload -> open still hits `guide#v2.md` at `# C#`.
        let flow = try XCTUnwrap(host.flowTextViews.first)
        let editRange = (flow.string as NSString).range(of: "EditTarget")
        XCTAssertNotEqual(editRange.location, NSNotFound)
        indexWC.window?.makeFirstResponder(flow)
        flow.setSelectedRange(editRange)
        flow.editLink(nil)
        let editCtx = try focusLinkPopoverDestinationField(in: host)
        editCtx.editor.string = ""
        editCtx.editor.insertText(##"guide\#v2.md#C#"##, replacementRange: NSRange(location: 0, length: 0))
        let saveReturn = try makeKeyDownEvent(window: editCtx.popoverWindow, characters: "\r", keyCode: 36)
        editCtx.editor.keyDown(with: saveReturn)
        XCTAssertNil(host.activeLinkPopover)

        let savedMarkdown = indexDoc.session.serializeMarkdown()
        XCTAssertTrue(savedMarkdown.contains(##"[EditTarget](guide\#v2.md#C#)"##))
        indexDoc.updateChangeCount(.changeCleared)
        indexDoc.close()

        try savedMarkdown.write(to: sourceURL, atomically: true, encoding: .utf8)
        let (reopenedRaw, _) = try await manager.openDocument(withContentsOf: sourceURL, display: true)
        let reopened = try XCTUnwrap(reopenedRaw as? LeafDocument)
        let reopenedWC = try XCTUnwrap(reopened.windowControllers.first as? LeafWindowController)
        reopenedWC.reduceMotionOverride = true
        reopenedWC.canvasHost.reduceMotionOverride = true
        var reopenedExternalURLs: [URL] = []
        reopenedWC.canvasHost.urlOpener = { url in
            reopenedExternalURLs.append(url)
            return true
        }

        try openProseLink(named: "EditTarget", in: reopened, host: reopenedWC.canvasHost)
        let openedReloadedEdit = await waitForCondition { self.findOpenLeafDocument(at: hashGuideURL) != nil }
        XCTAssertTrue(openedReloadedEdit)
        let reloadedEditDoc = try XCTUnwrap(findOpenLeafDocument(at: hashGuideURL))
        XCTAssertEqual(
            reloadedEditDoc.session.selection,
            .collapsed(at: DocumentPosition(blockID: reloadedEditDoc.session.outline.items[2].id, utf16Offset: 0))
        )
        reloadedEditDoc.close()

        // Previously multiline `[Before]` link in the edited/re-serialized paragraph also opens `guide#v2.md` at `Intro` after save/reload.
        try openProseLink(named: "Before", in: reopened, host: reopenedWC.canvasHost)
        let openedReloadedBefore = await waitForCondition { self.findOpenLeafDocument(at: hashGuideURL) != nil }
        XCTAssertTrue(openedReloadedBefore)
        let reloadedBeforeDoc = try XCTUnwrap(findOpenLeafDocument(at: hashGuideURL))
        XCTAssertEqual(
            reloadedBeforeDoc.session.selection,
            .collapsed(at: DocumentPosition(blockID: reloadedBeforeDoc.session.outline.items[1].id, utf16Offset: 0))
        )
        reloadedBeforeDoc.close()
        XCTAssertTrue(reopenedExternalURLs.isEmpty)
    }

    func testReferenceLinkDefinitionsAcrossCRLFAndContainersAndDirtyLinkDestRoundTripEndToEnd() async throws {
        let manager = NSDocumentController.shared
        let subDir = tempDirectory.appendingPathComponent("round3-link-nav", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let hashGuideURL = subDir.appendingPathComponent("guide#v2.md")
        try "# Guide\n\nFiller.\n\n## Intro\n\nDetails.\n".write(to: hashGuideURL, atomically: true, encoding: .utf8)

        let key = ##"guide\#v2.md#intro"##
        let refVariants: [(slug: String, markdown: String)] = [
            ("lf-top", "[go][a] Edit\n\n[a]: \(key)\n"),
            ("crlf-top", "[go][a] Edit\r\n\r\n[a]: \(key)\r\n"),
            ("lf-quote", "[go][a] Edit\n\n> [a]: \(key)\n"),
            ("lf-list", "[go][a] Edit\n\n- [a]: \(key)\n"),
            ("adjacent", "[a]: \(key)\n[go][a] Edit\n")
        ]

        var managedURLs: [URL] = [WorkspaceDirectoryScanner.canonicalURL(hashGuideURL)]
        defer {
            for doc in manager.documents {
                if let url = doc.fileURL.map(WorkspaceDirectoryScanner.canonicalURL), managedURLs.contains(url) {
                    doc.updateChangeCount(.changeCleared)
                    doc.close()
                }
            }
        }

        // Verify reference links on initial load and after a same-paragraph edit, save and reload.
        for variant in refVariants {
            let sourceURL = subDir.appendingPathComponent("base-\(variant.slug).md")
            managedURLs.append(WorkspaceDirectoryScanner.canonicalURL(sourceURL))
            try variant.markdown.write(to: sourceURL, atomically: true, encoding: .utf8)

            let (openedRaw, _) = try await manager.openDocument(withContentsOf: sourceURL, display: true)
            let doc = try XCTUnwrap(openedRaw as? LeafDocument)
            let wc = try XCTUnwrap(doc.windowControllers.first as? LeafWindowController)
            let host = wc.canvasHost
            wc.reduceMotionOverride = true
            host.reduceMotionOverride = true

            var externalURLs: [URL] = []
            host.urlOpener = { url in
                externalURLs.append(url)
                return true
            }

            // Initial load opens `guide#v2.md` at `## Intro` with zero external opens.
            try openProseLink(named: "go", in: doc, host: host)
            let openedInitial = await waitForCondition { self.findOpenLeafDocument(at: hashGuideURL) != nil }
            XCTAssertTrue(openedInitial, "\(variant.slug) initial load should open guide#v2.md")
            let initialTarget = try XCTUnwrap(findOpenLeafDocument(at: hashGuideURL))
            XCTAssertEqual(
                WorkspaceDirectoryScanner.canonicalURL(try XCTUnwrap(initialTarget.fileURL)),
                WorkspaceDirectoryScanner.canonicalURL(hashGuideURL)
            )
            XCTAssertEqual(initialTarget.session.outline.items[1].title, "Intro")
            XCTAssertEqual(
                initialTarget.session.selection,
                .collapsed(at: DocumentPosition(blockID: initialTarget.session.outline.items[1].id, utf16Offset: 0))
            )
            initialTarget.close()
            XCTAssertTrue(externalURLs.isEmpty, "\(variant.slug) initial load must not invoke external urlOpener")

            // Append `!` after `Edit` in the same paragraph without modifying the link, save to disk, and reload.
            let para = try XCTUnwrap(doc.session.blocks.first(where: { $0.plainText.contains("Edit") }))
            _ = doc.session.replaceText(
                in: .collapsed(at: DocumentPosition(blockID: para.id, utf16Offset: (para.plainText as NSString).length)),
                with: "!"
            )
            let saved = doc.session.serializeMarkdown()
            doc.updateChangeCount(.changeCleared)
            doc.close()

            try saved.write(to: sourceURL, atomically: true, encoding: .utf8)
            let (reopenedRaw, _) = try await manager.openDocument(withContentsOf: sourceURL, display: true)
            let reopened = try XCTUnwrap(reopenedRaw as? LeafDocument)
            let reopenedWC = try XCTUnwrap(reopened.windowControllers.first as? LeafWindowController)
            let reopenedHost = reopenedWC.canvasHost
            reopenedWC.reduceMotionOverride = true
            reopenedHost.reduceMotionOverride = true
            var reopenedExternalURLs: [URL] = []
            reopenedHost.urlOpener = { url in
                reopenedExternalURLs.append(url)
                return true
            }

            try openProseLink(named: "go", in: reopened, host: reopenedHost)
            let openedReloaded = await waitForCondition { self.findOpenLeafDocument(at: hashGuideURL) != nil }
            XCTAssertTrue(openedReloaded, "\(variant.slug) reloaded link should open guide#v2.md")
            let reloadedTarget = try XCTUnwrap(findOpenLeafDocument(at: hashGuideURL))
            XCTAssertEqual(
                reloadedTarget.session.selection,
                .collapsed(at: DocumentPosition(blockID: reloadedTarget.session.outline.items[1].id, utf16Offset: 0))
            )
            reloadedTarget.close()
            XCTAssertTrue(reopenedExternalURLs.isEmpty, "\(variant.slug) reloaded link must not invoke external urlOpener")

            reopened.updateChangeCount(.changeCleared)
            reopened.close()
        }

        // Verify escaped destinations survive same-paragraph edit + save + reload
        // and still navigate to the matching heading in the current document with zero external opens.
        let fragmentSamples: [(slug: String, linkLine: String, headingLine: String, expectedDestination: String, expectedTitle: String)] = [
            ("literal-entity", "[go](#A&amp;copy;) Edit", "## A&amp;copy;\n\n## A©", "#A&copy;", "A&copy;"),
            ("trailing-slash", ##"[go](#C\\) Edit"##, "## C\\\\", ##"#C\"##, ##"C\"##),
            ("unbalanced-paren", ##"[go](#Step\)) Edit"##, "## Step)", "#Step)", "Step)"),
            ("slash-and-paren", ##"[go](#C\\\)) Edit"##, "## C\\\\)", ##"#C\)"##, ##"C\)"##)
        ]

        for sample in fragmentSamples {
            let sourceURL = subDir.appendingPathComponent("frag-\(sample.slug).md")
            managedURLs.append(WorkspaceDirectoryScanner.canonicalURL(sourceURL))
            let original = "\(sample.linkLine)\n\nFiller.\n\n\(sample.headingLine)\n\nBody.\n"
            try original.write(to: sourceURL, atomically: true, encoding: .utf8)

            let (openedRaw, _) = try await manager.openDocument(withContentsOf: sourceURL, display: true)
            let doc = try XCTUnwrap(openedRaw as? LeafDocument)
            let para = try XCTUnwrap(doc.session.blocks.first)
            _ = doc.session.replaceText(
                in: .collapsed(at: DocumentPosition(blockID: para.id, utf16Offset: (para.plainText as NSString).length)),
                with: "!"
            )
            let saved = doc.session.serializeMarkdown()
            XCTAssertTrue(doc.session.undo(), "\(sample.slug) undo should succeed")
            XCTAssertEqual(doc.session.serializeMarkdown(), original, "\(sample.slug) undo should restore exact original")
            doc.updateChangeCount(.changeCleared)
            doc.close()

            try saved.write(to: sourceURL, atomically: true, encoding: .utf8)
            let (reopenedRaw, _) = try await manager.openDocument(withContentsOf: sourceURL, display: true)
            let reopened = try XCTUnwrap(reopenedRaw as? LeafDocument)
            let reopenedWC = try XCTUnwrap(reopened.windowControllers.first as? LeafWindowController)
            let reopenedHost = reopenedWC.canvasHost
            reopenedWC.reduceMotionOverride = true
            reopenedHost.reduceMotionOverride = true
            var externalURLs: [URL] = []
            reopenedHost.urlOpener = { url in
                externalURLs.append(url)
                return true
            }

            let reloadedPara = try XCTUnwrap(reopened.session.blocks.first)
            let reloadedLink = try XCTUnwrap(reopened.session.link(at: DocumentPosition(blockID: reloadedPara.id, utf16Offset: 1)))
            XCTAssertEqual(reloadedLink.text, "go", "\(sample.slug) reloaded link text")
            XCTAssertEqual(reloadedLink.destination, sample.expectedDestination, "\(sample.slug) reloaded destination")
            XCTAssertEqual(reloadedPara.plainText, "go Edit!", "\(sample.slug) reloaded prose")

            let headingItem = try XCTUnwrap(reopened.session.outline.items.first)
            XCTAssertEqual(headingItem.title, sample.expectedTitle, "\(sample.slug) heading title")
            try openProseLink(named: "go", in: reopened, host: reopenedHost)
            XCTAssertNil(reopenedHost.lastLinkNavigationError, "\(sample.slug) should resolve heading without error")
            XCTAssertEqual(
                reopened.session.selection,
                .collapsed(at: DocumentPosition(blockID: headingItem.id, utf16Offset: 0)),
                "\(sample.slug) should navigate to exact heading"
            )
            XCTAssertTrue(externalURLs.isEmpty, "\(sample.slug) must not invoke external urlOpener")

            reopened.updateChangeCount(.changeCleared)
            reopened.close()
        }
    }
}
