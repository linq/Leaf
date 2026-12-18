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

        // Link renders in linkColor with underline
        let linkOffset = ("粗体 斜体 删除 code " as NSString).length
        let linkColor = attributed.attribute(.foregroundColor, at: linkOffset, effectiveRange: nil) as? NSColor
        let linkUnderline = attributed.attribute(.underlineStyle, at: linkOffset, effectiveRange: nil) as? Int
        XCTAssertEqual(linkColor, .linkColor)
        XCTAssertEqual(linkUnderline, NSUnderlineStyle.single.rawValue)

        // Subsequent text after link resets to plain styling
        let plainOffset = ("粗体 斜体 删除 code Leaf " as NSString).length
        let plainColor = attributed.attribute(.foregroundColor, at: plainOffset, effectiveRange: nil) as? NSColor
        XCTAssertEqual(plainColor, .labelColor)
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

        // Line numbers toggle works
        XCTAssertTrue(codeView.showLineNumbers)
        codeView.setShowLineNumbers(false)
        XCTAssertFalse(codeView.showLineNumbers)
        codeView.setShowLineNumbers(true)
        XCTAssertTrue(codeView.showLineNumbers)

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
        XCTAssertEqual(keywordColor, CodeBlockView.color(for: .keyword))
        XCTAssertEqual(numberColor, CodeBlockView.color(for: .number))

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
        XCTAssertEqual(attrA.attribute(.foregroundColor, at: linkOffset, effectiveRange: nil) as? NSColor, .linkColor)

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
}
