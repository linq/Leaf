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
            "Welcome\nInitial body. Edited\nSecond paragraph.\n- item *kept*"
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
}
