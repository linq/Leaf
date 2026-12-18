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
}
