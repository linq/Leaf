import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Leaf
import LeafCore

@MainActor
final class SmartPasteIntegrationTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SmartPasteIntegrationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        WorkspaceCoordinator.shared.reset()
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        try super.tearDownWithError()
    }

    // MARK: - Reusable Smart Paste Test Harness Helpers

    struct MountedCanvas {
        let document: LeafDocument
        let windowController: LeafWindowController
        let window: NSWindow
        let host: EditorCanvasHost
        let pasteboard: NSPasteboard

        @MainActor
        func tearDown() {
            document.close()
            pasteboard.releaseGlobally()
        }
    }

    func mountDocument(
        markdown: String,
        filename: String = "smart-paste.md"
    ) throws -> MountedCanvas {
        let fileURL = tempDirectory.appendingPathComponent(filename)
        try markdown.write(to: fileURL, atomically: true, encoding: .utf8)

        let document = try LeafDocument(contentsOf: fileURL, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()

        guard let wc = document.windowControllers.first as? LeafWindowController,
              let window = wc.window else {
            document.close()
            throw NSError(
                domain: "SmartPasteIntegrationTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Expected LeafWindowController with window"]
            )
        }

        let host = wc.canvasHost
        host.reduceMotionOverride = true
        window.setContentSize(NSSize(width: 820, height: 760))
        host.frame = NSRect(x: 0, y: 0, width: 820, height: 760)
        host.layoutSubtreeIfNeeded()

        let pasteboard = NSPasteboard.withUniqueName()
        host.clipboardPasteboard = pasteboard

        return MountedCanvas(
            document: document,
            windowController: wc,
            window: window,
            host: host,
            pasteboard: pasteboard
        )
    }

    func populatePasteboard(
        _ pasteboard: NSPasteboard,
        plainText: String? = nil,
        html: String? = nil,
        pngData: Data? = nil
    ) {
        pasteboard.clearContents()
        var types: [NSPasteboard.PasteboardType] = []
        if pngData != nil { types.append(.png) }
        if plainText != nil { types.append(.string) }
        if html != nil { types.append(.html) }
        pasteboard.declareTypes(types, owner: nil)
        if let pngData {
            pasteboard.setData(pngData, forType: .png)
        }
        if let plainText {
            pasteboard.setString(plainText, forType: .string)
        }
        if let html {
            pasteboard.setString(html, forType: .html)
        }
    }

    func makeCommandShiftVEvent(in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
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
            )
        )
    }

    func makeTestPNGData(width: Int, height: Int, color: (CGFloat, CGFloat, CGFloat)) throws -> Data {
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
            throw NSError(domain: "SmartPasteIntegrationTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to create CGContext"])
        }
        ctx.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let cgImage = ctx.makeImage() else {
            throw NSError(domain: "SmartPasteIntegrationTests", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to make CGImage"])
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "SmartPasteIntegrationTests", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to create CGImageDestination"])
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "SmartPasteIntegrationTests", code: 5, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG"])
        }
        return data as Data
    }

    // MARK: - Ticket 01: Baseline Dual-Format Paste, Focus, Undo, Image Routing & IME Gating

    func testDualFormatSmartPasteAndCommandShiftVWithNativeFocusAndUndo() throws {
        let original = "#   Intro   ###\n\nBody\n"
        let mounted = try mountDocument(markdown: original, filename: "dual-format.md")
        defer { mounted.tearDown() }

        let host = mounted.host
        let window = mounted.window
        let document = mounted.document
        let pb = mounted.pasteboard

        // Focus FlowTextView at the end of "Body"
        let flowView = try XCTUnwrap(host.flowTextViews.first)
        XCTAssertTrue(window.makeFirstResponder(flowView))
        flowView.setSelectedRange(NSRange(location: (flowView.string as NSString).length, length: 0))

        // 1. Dual-format semantic HTML + plainText via Cmd+V (multi-level list + table)
        populatePasteboard(
            pb,
            plainText: "议程清单\n核心事项\n子项\n角色\t职责\n主持人\t控时",
            html: """
            <meta charset="utf-8">
            <h2>议程清单</h2>
            <ul>
              <li><p><strong>核心事项</strong></p>
                <ul><li><p>子项</p></li></ul>
              </li>
            </ul>
            <table>
              <thead><tr><th>角色</th><th>职责</th></tr></thead>
              <tbody><tr><td>主持人</td><td>控时</td></tr></tbody>
            </table>
            <p>尾注：<a href="https://leaf.app">文档</a></p>
            """
        )

        flowView.paste(nil)

        XCTAssertEqual(host.tableBlockViews.count, 1)
        XCTAssertTrue(document.session.blocks.contains { $0.kind == .heading(level: 2) && $0.plainText == "议程清单" })
        XCTAssertTrue(document.session.blocks.contains {
            $0.kind == .listItem(kind: .unordered, depth: 0) && $0.runs == [InlineRun(text: "核心事项", style: .bold)]
        })
        XCTAssertTrue(document.session.blocks.contains {
            $0.kind == .listItem(kind: .unordered, depth: 1) && $0.plainText == "子项"
        })
        XCTAssertEqual(document.session.blocks.last?.runs, [
            InlineRun(text: "尾注："),
            InlineRun(text: "文档", linkDestination: "https://leaf.app")
        ])
        XCTAssertTrue(window.firstResponder === host.flowTextViews.last, "Native focus must land on the trailing FlowTextView after smart paste")
        XCTAssertTrue(document.isDocumentEdited)

        // Single Undo restores exact original Markdown (including untouched raw heading), clean state, and native focus
        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(document.session.serializeMarkdown(), original)
        XCTAssertEqual(host.tableBlockViews.count, 0)
        XCTAssertFalse(document.isDocumentEdited)
        XCTAssertTrue(window.firstResponder is FlowTextView)

        // 2. Release Notes Menlo/color HTML control via Cmd+V routes to Markdown heading + bold list
        let flowAfterUndo = try XCTUnwrap(host.flowTextViews.first)
        XCTAssertTrue(window.makeFirstResponder(flowAfterUndo))
        flowAfterUndo.setSelectedRange(NSRange(location: (flowAfterUndo.string as NSString).length, length: 0))

        populatePasteboard(
            pb,
            plainText: "# Release Notes\n\n- **Fast**",
            html: """
            <div style="color:#d4d4d4;background:#1e1e1e;font-family:Menlo">
              <div><span style="color:#569cd6"># Release Notes</span></div>
              <div><span style="color:#d4d4d4">- </span><span style="color:#ce9178">**Fast**</span></div>
            </div>
            """
        )
        flowAfterUndo.paste(nil)

        XCTAssertTrue(document.session.blocks.contains { $0.kind == .heading(level: 1) && $0.plainText == "Release Notes" })
        XCTAssertTrue(document.session.blocks.contains {
            $0.kind == .listItem(kind: .unordered, depth: 0) && $0.runs == [InlineRun(text: "Fast", style: .bold)]
        })
        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(document.session.serializeMarkdown(), original)
        XCTAssertFalse(document.isDocumentEdited)

        // 3. Explicit Cmd+Shift+V bypasses Markdown and HTML parsing, inserts literal plain text, keeps focus, and undoes in one step
        let flowForPlain = try XCTUnwrap(host.flowTextViews.first)
        XCTAssertTrue(window.makeFirstResponder(flowForPlain))
        flowForPlain.setSelectedRange(NSRange(location: (flowForPlain.string as NSString).length, length: 0))

        populatePasteboard(
            pb,
            plainText: " **literal**\n# Not A Heading",
            html: "<h1>Ignored HTML Heading</h1><p><strong>Ignored Bold</strong></p>"
        )
        let cmdShiftV = try makeCommandShiftVEvent(in: window)
        XCTAssertTrue(host.performKeyEquivalent(with: cmdShiftV))

        XCTAssertEqual(document.session.blocks.count, 3)
        XCTAssertEqual(document.session.blocks[1].kind, .paragraph)
        XCTAssertEqual(document.session.blocks[1].runs, [InlineRun(text: "Body **literal**")])
        XCTAssertEqual(document.session.blocks[2].kind, .paragraph)
        XCTAssertEqual(document.session.blocks[2].runs, [InlineRun(text: "# Not A Heading")])
        XCTAssertTrue(window.firstResponder is FlowTextView)
        XCTAssertTrue(document.isDocumentEdited)

        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(document.session.serializeMarkdown(), original)
        XCTAssertFalse(document.isDocumentEdited)
    }

    func testImagePreviewAlongsideHTMLTextPreservesRichRoutingWhilePureImagePastesImageBlock() throws {
        let original = "Start\n"
        let mounted = try mountDocument(markdown: original, filename: "image-routing.md")
        defer { mounted.tearDown() }

        let host = mounted.host
        let window = mounted.window
        let document = mounted.document
        let pb = mounted.pasteboard

        let previewPNG = try makeTestPNGData(width: 48, height: 48, color: (0.15, 0.45, 0.75))

        // 1. Image preview alongside HTML + plainText maintains rich HTML routing (no Image Heavy Block)
        let flowView = try XCTUnwrap(host.flowTextViews.first)
        XCTAssertTrue(window.makeFirstResponder(flowView))
        flowView.setSelectedRange(NSRange(location: (flowView.string as NSString).length, length: 0))

        populatePasteboard(
            pb,
            plainText: "Summary\n\nlet v = 1",
            html: "<meta charset=\"utf-8\"><h2>Summary</h2><pre><code class=\"language-swift\">let v = 1</code></pre>",
            pngData: previewPNG
        )
        flowView.paste(nil)

        XCTAssertEqual(host.imageBlockViews.count, 0, "Preview PNG bundled with HTML/text must not hijack rich paste")
        XCTAssertEqual(host.codeBlockViews.count, 1)
        XCTAssertEqual(host.codeBlockViews[0].language, "swift")
        XCTAssertEqual(host.codeBlockViews[0].codeTextView.string, "let v = 1")

        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(host.codeBlockViews.count, 0)
        XCTAssertEqual(document.session.serializeMarkdown(), original)

        // 2. Pure PNG image paste (no HTML, no plainText) continues routing to Image Heavy Block
        let flowForImage = try XCTUnwrap(host.flowTextViews.first)
        XCTAssertTrue(window.makeFirstResponder(flowForImage))
        flowForImage.setSelectedRange(NSRange(location: (flowForImage.string as NSString).length, length: 0))

        populatePasteboard(pb, plainText: nil, html: nil, pngData: previewPNG)
        flowForImage.paste(nil)

        XCTAssertEqual(host.imageBlockViews.count, 1, "Pure PNG clipboard data must continue pasting as an Image Heavy Block")
        XCTAssertTrue(document.isDocumentEdited)

        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(host.imageBlockViews.count, 0)
        XCTAssertEqual(document.session.serializeMarkdown(), original)
        XCTAssertFalse(document.isDocumentEdited)
    }

    func testIMECompositionBlocksSmartPasteAndPlainTextPasteWithoutMutatingDocumentOrSelection() throws {
        let original = "# Title\n\nAlpha Beta\n"
        let mounted = try mountDocument(markdown: original, filename: "ime-paste-guard.md")
        defer { mounted.tearDown() }

        let host = mounted.host
        let window = mounted.window
        let document = mounted.document
        let wc = mounted.windowController
        let pb = mounted.pasteboard

        let flowView = try XCTUnwrap(host.flowTextViews.first)
        XCTAssertTrue(window.makeFirstResponder(flowView))
        let alphaRange = (flowView.string as NSString).range(of: "Alpha")
        flowView.setSelectedRange(NSRange(location: alphaRange.location + alphaRange.length, length: 0))

        populatePasteboard(
            pb,
            plainText: "SHOULD NOT PASTE",
            html: "<p><strong>SHOULD NOT PASTE</strong></p>"
        )

        // Start IME composition
        flowView.setMarkedText(
            "ni",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(flowView.hasMarkedText())
        XCTAssertTrue(document.session.isComposing)

        let selectionDuringIME = document.session.selection
        let markdownDuringIME = document.session.serializeMarkdown()

        // Menu validation disables both Paste and Paste as Plain Text while composing
        let pasteItem = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        let pastePlainItem = NSMenuItem(title: "Paste as Plain Text", action: #selector(NSTextView.pasteAsPlainText(_:)), keyEquivalent: "V")
        XCTAssertFalse(wc.validateMenuItem(pasteItem))
        XCTAssertFalse(wc.validateMenuItem(pastePlainItem))

        // Attempt Cmd+V and Cmd+Shift+V during IME composition -> document and selection remain completely untouched
        flowView.paste(nil)
        host.paste(nil)
        flowView.pasteAsPlainText(nil)
        let cmdShiftV = try makeCommandShiftVEvent(in: window)
        _ = host.performKeyEquivalent(with: cmdShiftV)

        XCTAssertEqual(document.session.serializeMarkdown(), markdownDuringIME)
        XCTAssertEqual(document.session.selection, selectionDuringIME)
        XCTAssertTrue(flowView.hasMarkedText())
        XCTAssertFalse(document.isDocumentEdited)
        XCTAssertFalse(document.session.canUndo)

        // End IME composition cleanly and verify paste works normally afterward
        flowView.setMarkedText(
            "",
            selectedRange: NSRange(location: 0, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertFalse(flowView.hasMarkedText())
        XCTAssertFalse(document.session.isComposing)

        XCTAssertTrue(wc.validateMenuItem(pasteItem))
        flowView.paste(nil)
        XCTAssertTrue(document.session.serializeMarkdown().contains("**SHOULD NOT PASTE**"))
        XCTAssertTrue(document.isDocumentEdited)
    }

    // MARK: - Ticket 02: Code Editor Multi-Line Paste (VS Code Python, Cmd+V vs Cmd+Shift+V, Code Block & Table Cell Targets)

    private var vscodePythonPlainText: String {
        """
        import json
        from pathlib import Path


        def load(path: str) -> dict:
            \"\"\"读取配置，缺省返回空字典。\"\"\"
            p = Path(path)
            if not p.exists():
                return {}
            return json.loads(p.read_text(encoding="utf-8"))


        class Brewer:
            def __init__(self, dose: float, ratio: float = 15.0):
                self.dose = dose
                self.ratio = ratio

            def water(self) -> float:
                return self.dose * self.ratio  # 总注水量
        """ + "\n"
    }

    private var vscodePythonHTML: String {
        #"<meta charset='utf-8'><div style="color: #cccccc;background-color: #1f1f1f;font-family: Menlo, Monaco, 'Courier New', monospace;font-weight: normal;font-size: 12px;line-height: 18px;white-space: pre;"><div><span style="color: #c586c0;">import</span><span style="color: #cccccc;"> json</span></div><div><span style="color: #c586c0;">from</span><span style="color: #cccccc;"> pathlib </span><span style="color: #c586c0;">import</span><span style="color: #cccccc;"> Path</span></div><br><br><div><span style="color: #569cd6;">def</span><span style="color: #cccccc;"> </span><span style="color: #dcdcaa;">load</span><span style="color: #cccccc;">(</span><span style="color: #9cdcfe;">path</span><span style="color: #cccccc;">: </span><span style="color: #4ec9b0;">str</span><span style="color: #cccccc;">) -&gt; </span><span style="color: #4ec9b0;">dict</span><span style="color: #cccccc;">:</span></div><div><span style="color: #cccccc;">    </span><span style="color: #ce9178;">"""读取配置，缺省返回空字典。"""</span></div><div><span style="color: #cccccc;">    p </span><span style="color: #d4d4d4;">=</span><span style="color: #cccccc;"> Path(path)</span></div><div><span style="color: #cccccc;">    </span><span style="color: #c586c0;">if</span><span style="color: #cccccc;"> </span><span style="color: #569cd6;">not</span><span style="color: #cccccc;"> p.exists():</span></div><div><span style="color: #cccccc;">        </span><span style="color: #c586c0;">return</span><span style="color: #cccccc;"> {}</span></div><div><span style="color: #cccccc;">    </span><span style="color: #c586c0;">return</span><span style="color: #cccccc;"> json.loads(p.read_text(</span><span style="color: #9cdcfe;">encoding</span><span style="color: #d4d4d4;">=</span><span style="color: #ce9178;">"utf-8"</span><span style="color: #cccccc;">))</span></div><br><br><div><span style="color: #569cd6;">class</span><span style="color: #cccccc;"> </span><span style="color: #4ec9b0;">Brewer</span><span style="color: #cccccc;">:</span></div><div><span style="color: #cccccc;">    </span><span style="color: #569cd6;">def</span><span style="color: #cccccc;"> </span><span style="color: #dcdcaa;">__init__</span><span style="color: #cccccc;">(</span><span style="color: #9cdcfe;">self</span><span style="color: #cccccc;">, </span><span style="color: #9cdcfe;">dose</span><span style="color: #cccccc;">: </span><span style="color: #4ec9b0;">float</span><span style="color: #cccccc;">, </span><span style="color: #9cdcfe;">ratio</span><span style="color: #cccccc;">: </span><span style="color: #4ec9b0;">float</span><span style="color: #cccccc;"> </span><span style="color: #d4d4d4;">=</span><span style="color: #cccccc;"> </span><span style="color: #b5cea8;">15.0</span><span style="color: #cccccc;">):</span></div><div><span style="color: #cccccc;">        </span><span style="color: #569cd6;">self</span><span style="color: #cccccc;">.dose </span><span style="color: #d4d4d4;">=</span><span style="color: #cccccc;"> dose</span></div><div><span style="color: #cccccc;">        </span><span style="color: #569cd6;">self</span><span style="color: #cccccc;">.ratio </span><span style="color: #d4d4d4;">=</span><span style="color: #cccccc;"> ratio</span></div><br><div><span style="color: #cccccc;">    </span><span style="color: #569cd6;">def</span><span style="color: #cccccc;"> </span><span style="color: #dcdcaa;">water</span><span style="color: #cccccc;">(</span><span style="color: #9cdcfe;">self</span><span style="color: #cccccc;">) -&gt; </span><span style="color: #4ec9b0;">float</span><span style="color: #cccccc;">:</span></div><div><span style="color: #cccccc;">        </span><span style="color: #c586c0;">return</span><span style="color: #cccccc;"> </span><span style="color: #569cd6;">self</span><span style="color: #cccccc;">.dose </span><span style="color: #d4d4d4;">*</span><span style="color: #cccccc;"> </span><span style="color: #569cd6;">self</span><span style="color: #cccccc;">.ratio  </span><span style="color: #6a9955;"># 总注水量</span></div><br></div>"#
    }

    func testVSCodePythonDualFormatPasteVsCommandShiftVPlainTextWithFocusAndUndo() throws {
        let original = "#   Notes   ###\n\nIntro\n"
        let mounted = try mountDocument(markdown: original, filename: "vscode-python-paste.md")
        defer { mounted.tearDown() }

        let host = mounted.host
        let window = mounted.window
        let document = mounted.document
        let pb = mounted.pasteboard

        let expected19Lines = String(vscodePythonPlainText.dropLast())

        // 1. Normal Cmd+V in prose creates a single unlabelled CodeBlockView with all 19 lines and moves editing focus into it
        let flowView = try XCTUnwrap(host.flowTextViews.first)
        XCTAssertTrue(window.makeFirstResponder(flowView))
        flowView.setSelectedRange(NSRange(location: (flowView.string as NSString).length, length: 0))

        populatePasteboard(pb, plainText: vscodePythonPlainText, html: vscodePythonHTML)
        flowView.paste(nil)

        XCTAssertEqual(host.codeBlockViews.count, 1)
        let codeView = host.codeBlockViews[0]
        XCTAssertEqual(codeView.language, "")
        XCTAssertEqual(codeView.codeTextView.string, expected19Lines)
        XCTAssertEqual(
            codeView.codeTextView.string.split(separator: "\n", omittingEmptySubsequences: false).count,
            19
        )
        XCTAssertTrue(
            window.firstResponder === codeView.codeTextView,
            "Native editing focus must land inside the newly pasted CodeBlockView"
        )
        XCTAssertTrue(document.isDocumentEdited)

        // Single Undo restores untouched raw heading, removes the CodeBlockView, and returns focus to FlowTextView
        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(host.codeBlockViews.count, 0)
        XCTAssertEqual(document.session.serializeMarkdown(), original)
        XCTAssertFalse(document.isDocumentEdited)
        XCTAssertTrue(window.firstResponder is FlowTextView)

        // 2. Cmd+Shift+V on the exact same VS Code pasteboard bypasses code-block detection and inserts literal plain paragraphs
        let flowAfterUndo = try XCTUnwrap(host.flowTextViews.first)
        XCTAssertTrue(window.makeFirstResponder(flowAfterUndo))
        flowAfterUndo.setSelectedRange(NSRange(location: (flowAfterUndo.string as NSString).length, length: 0))

        let cmdShiftV = try makeCommandShiftVEvent(in: window)
        XCTAssertTrue(host.performKeyEquivalent(with: cmdShiftV))

        XCTAssertEqual(host.codeBlockViews.count, 0, "Cmd+Shift+V must bypass code-editor block detection")
        XCTAssertTrue(document.session.blocks.contains {
            $0.kind == .paragraph && $0.runs == [InlineRun(text: "    def __init__(self, dose: float, ratio: float = 15.0):")]
        })
        XCTAssertTrue(window.firstResponder is FlowTextView)

        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(document.session.serializeMarkdown(), original)
        XCTAssertFalse(document.isDocumentEdited)
    }

    func testVSCodePasteInsideExistingCodeBlockAndTableCellPreservesScopeNeighborsAndFocus() throws {
        let original = """
        ```python
        # existing
        ```

        | Key | Value |
        | --- | --- |
        | keepA | old |
        | keepB | keepC |
        """ + "\n"
        let mounted = try mountDocument(markdown: original, filename: "vscode-targets.md")
        defer { mounted.tearDown() }

        let host = mounted.host
        let window = mounted.window
        let document = mounted.document
        let pb = mounted.pasteboard

        populatePasteboard(pb, plainText: vscodePythonPlainText, html: vscodePythonHTML)

        // 1. Pasting inside an existing CodeBlockView inserts raw text only without nesting a new CodeBlockView
        XCTAssertEqual(host.codeBlockViews.count, 1)
        let codeView = host.codeBlockViews[0]
        XCTAssertTrue(window.makeFirstResponder(codeView.codeTextView))
        codeView.codeTextView.setSelectedRange(
            NSRange(location: (codeView.codeTextView.string as NSString).length, length: 0)
        )
        codeView.codeTextView.paste(nil)

        XCTAssertEqual(host.codeBlockViews.count, 1, "Pasting inside an existing code block must not create a nested code block")
        XCTAssertEqual(host.codeBlockViews[0].language, "python")
        XCTAssertTrue(host.codeBlockViews[0].codeTextView.string.hasPrefix("# existingimport json\nfrom pathlib import Path"))
        XCTAssertTrue(host.codeBlockViews[0].codeTextView.string.contains("def __init__(self, dose: float, ratio: float = 15.0):"))
        XCTAssertTrue(
            window.firstResponder === host.codeBlockViews[0].codeTextView,
            "Editing focus must stay inside the existing CodeEditorTextView"
        )

        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(host.codeBlockViews[0].codeTextView.string, "# existing")

        // 2. Pasting inside a TableCellTextView flattens into that single cell, leaves neighbors untouched, and keeps cell focus
        XCTAssertEqual(host.tableBlockViews.count, 1)
        let targetCoord = TableCellCoordinate(row: 1, column: 1)
        let tableView = host.tableBlockViews[0]
        let targetCell = try XCTUnwrap(tableView.cellView(at: targetCoord))
        XCTAssertTrue(window.makeFirstResponder(targetCell))
        targetCell.setSelectedRange(NSRange(location: 0, length: (targetCell.string as NSString).length))
        targetCell.paste(nil)

        XCTAssertEqual(host.codeBlockViews.count, 1, "Pasting into a table cell must not insert a new CodeBlockView")
        XCTAssertEqual(host.tableBlockViews.count, 1)
        let updatedTable = host.tableBlockViews[0]
        let updatedCell = try XCTUnwrap(updatedTable.cellView(at: targetCoord))
        XCTAssertFalse(updatedCell.string.contains("\n"), "Table cell paste must flatten line breaks")
        XCTAssertTrue(updatedCell.string.contains("import json"))
        XCTAssertTrue(updatedCell.string.contains("__init__"))
        XCTAssertEqual(updatedTable.cellView(at: TableCellCoordinate(row: 0, column: 0))?.string, "Key")
        XCTAssertEqual(updatedTable.cellView(at: TableCellCoordinate(row: 0, column: 1))?.string, "Value")
        XCTAssertEqual(updatedTable.cellView(at: TableCellCoordinate(row: 1, column: 0))?.string, "keepA")
        XCTAssertEqual(updatedTable.cellView(at: TableCellCoordinate(row: 2, column: 0))?.string, "keepB")
        XCTAssertEqual(updatedTable.cellView(at: TableCellCoordinate(row: 2, column: 1))?.string, "keepC")
        XCTAssertTrue(
            window.firstResponder === updatedCell,
            "Editing focus must remain on the active TableCellTextView"
        )

        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(document.session.serializeMarkdown(), original)
        XCTAssertFalse(document.isDocumentEdited)
    }

    // MARK: - Ticket 03: Mixed AI Code Container Paste (Visible Language, Table, Focus & Cmd+Shift+V)

    func testMixedAICodeAnswerPastePreservesVisibleLanguageTableFocusAndCommandShiftVPlainText() throws {
        let original = "#   Notes   ###\n\nStart\n"
        let mounted = try mountDocument(markdown: original, filename: "mixed-ai-code-paste.md")
        defer { mounted.tearDown() }

        let host = mounted.host
        let window = mounted.window
        let document = mounted.document
        let pb = mounted.pasteboard

        let flowView = try XCTUnwrap(host.flowTextViews.first)
        XCTAssertTrue(window.makeFirstResponder(flowView))
        flowView.setSelectedRange(NSRange(location: (flowView.string as NSString).length, length: 0))

        let mixedPlainText = """
        实现代码
        python
        复制
        运行
        import csv

        def mean(xs):
            return sum(xs) / len(xs)
        对比表
        方案\t说明
        csv\t标准库自带
        建议：先用 csv。
        """

        let mixedHTML = """
        <meta charset="utf-8">
        <h2>实现代码</h2>
        <div class="md-code-block md-code-block-light" style="background: rgb(249, 250, 251); border-radius: 12px;">
          <div class="md-code-block-banner-wrap" style="position: sticky;">
            <div class="md-code-block-banner" style="display: flex; justify-content: space-between;">
              <span style="font-family: Menlo, monospace; font-size: 12px;">python</span>
              <span role="button">复制</span>
              <span role="button">运行</span>
            </div>
          </div>
          <pre><span>import csv</span>
        <span></span>
        <span>def mean(xs):</span>
        <span>    return sum(xs) / len(xs)</span></pre>
        </div>
        <h2>对比表</h2>
        <table>
          <thead><tr><th>方案</th><th>说明</th></tr></thead>
          <tbody><tr><td><code>csv</code></td><td>标准库自带</td></tr></tbody>
        </table>
        <p>建议：先用 <code>csv</code>。</p>
        """

        populatePasteboard(pb, plainText: mixedPlainText, html: mixedHTML)

        // 1. Cmd+V smart paste collapses the code container, shows visible Python language, renders following table, and focuses trailing FlowTextView
        flowView.paste(nil)

        XCTAssertEqual(host.codeBlockViews.count, 1)
        let codeView = try XCTUnwrap(host.codeBlockViews.first)
        XCTAssertEqual(codeView.language, "python")
        XCTAssertEqual(codeView.languagePopup.titleOfSelectedItem, "Python")
        XCTAssertEqual(codeView.codeTextView.string, "import csv\n\ndef mean(xs):\n    return sum(xs) / len(xs)")

        XCTAssertEqual(host.tableBlockViews.count, 1)
        XCTAssertFalse(
            document.session.blocks.contains { block in
                guard block.kind == .paragraph else { return false }
                let trimmed = block.plainText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return trimmed == "python" || trimmed == "复制" || trimmed == "运行"
            },
            "Code toolbar language label and Copy/Run controls must not leak as prose paragraphs"
        )
        XCTAssertEqual(document.session.blocks.last?.runs, [
            InlineRun(text: "建议：先用 "),
            InlineRun(text: "csv", style: .code),
            InlineRun(text: "。")
        ])
        XCTAssertTrue(
            window.firstResponder === host.flowTextViews.last,
            "Native edit focus must land on the trailing FlowTextView after mixed AI answer paste"
        )
        XCTAssertTrue(document.isDocumentEdited)

        // Single Undo restores exact original Markdown (including untouched raw heading) and removes code & table views
        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(document.session.serializeMarkdown(), original)
        XCTAssertEqual(host.codeBlockViews.count, 0)
        XCTAssertEqual(host.tableBlockViews.count, 0)
        XCTAssertFalse(document.isDocumentEdited)

        // 2. Cmd+Shift+V bypasses HTML and code container recognition, inserting literal plain text only
        let flowAfterUndo = try XCTUnwrap(host.flowTextViews.first)
        XCTAssertTrue(window.makeFirstResponder(flowAfterUndo))
        flowAfterUndo.setSelectedRange(NSRange(location: (flowAfterUndo.string as NSString).length, length: 0))

        let cmdShiftV = try makeCommandShiftVEvent(in: window)
        XCTAssertTrue(host.performKeyEquivalent(with: cmdShiftV))

        XCTAssertEqual(host.codeBlockViews.count, 0, "Cmd+Shift+V must not create CodeBlockView")
        XCTAssertEqual(host.tableBlockViews.count, 0, "Cmd+Shift+V must not create TableBlockView")
        XCTAssertTrue(document.session.blocks.contains { $0.kind == .paragraph && $0.plainText == "python" })
        XCTAssertTrue(document.session.blocks.contains { $0.kind == .paragraph && $0.plainText == "复制" })
        XCTAssertTrue(document.session.blocks.contains { $0.kind == .paragraph && $0.plainText == "def mean(xs):" })
        XCTAssertTrue(window.firstResponder is FlowTextView)

        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(document.session.serializeMarkdown(), original)
        XCTAssertFalse(document.isDocumentEdited)
    }

    // MARK: - Ticket 04: Formula Recovery (Cmd+V), Literal Plain Text (Cmd+Shift+V), and Code Block Guard

    func testFormulaRecoveryCommandVCommandShiftVAndCodeBlockLiteralPaste() throws {
        let original = "Intro\n\n```python\nx = 1\n```\n"
        let mounted = try mountDocument(markdown: original, filename: "formula-smart-paste.md")
        defer { mounted.tearDown() }

        let host = mounted.host
        let window = mounted.window
        let document = mounted.document
        let pb = mounted.pasteboard

        let formulaHTML = "<p><strong>公式</strong></p>"
        let formulaPlain = "**公式** $E=mc^2$"

        // 1. Normal Cmd+V in prose recovers missing `$E=mc^2$` while keeping "公式" bold
        let flowView = try XCTUnwrap(host.flowTextViews.first)
        XCTAssertTrue(window.makeFirstResponder(flowView))
        flowView.setSelectedRange(NSRange(location: 0, length: (flowView.string as NSString).length))

        populatePasteboard(pb, plainText: formulaPlain, html: formulaHTML)
        flowView.paste(nil)

        XCTAssertEqual(document.session.blocks[0].kind, .paragraph)
        XCTAssertEqual(
            document.session.blocks[0].runs,
            [
                InlineRun(text: "公式", style: .bold),
                InlineRun(text: " $E=mc^2$")
            ]
        )
        XCTAssertEqual(host.codeBlockViews.count, 1, "Formula must remain editable text, not a new Heavy Block")
        XCTAssertTrue(document.isDocumentEdited)

        // Single Undo restores original document cleanly
        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(document.session.serializeMarkdown(), original)
        XCTAssertFalse(document.isDocumentEdited)

        // 2. Cmd+Shift+V bypasses HTML and Markdown parsing and inserts literal plain text
        let flowForPlain = try XCTUnwrap(host.flowTextViews.first)
        XCTAssertTrue(window.makeFirstResponder(flowForPlain))
        flowForPlain.setSelectedRange(NSRange(location: 0, length: (flowForPlain.string as NSString).length))

        populatePasteboard(pb, plainText: formulaPlain, html: formulaHTML)
        let cmdShiftV = try makeCommandShiftVEvent(in: window)
        XCTAssertTrue(host.performKeyEquivalent(with: cmdShiftV))

        XCTAssertEqual(document.session.blocks[0].kind, .paragraph)
        XCTAssertEqual(document.session.blocks[0].runs, [InlineRun(text: formulaPlain)])
        XCTAssertTrue(document.isDocumentEdited)

        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(document.session.serializeMarkdown(), original)
        XCTAssertFalse(document.isDocumentEdited)

        // 3. Pasting inside a Code Block inserts literal text without transforming formulas
        let codeBlockView = try XCTUnwrap(host.codeBlockViews.first)
        let codeTextView = codeBlockView.codeTextView
        XCTAssertTrue(window.makeFirstResponder(codeTextView))
        codeTextView.setSelectedRange(NSRange(location: (codeTextView.string as NSString).length, length: 0))

        let katexHTML = """
        <p><span class="katex"><span class="katex-mathml"><math><semantics><mrow><mi>E</mi><mo>=</mo><mi>m</mi><msup><mi>c</mi><mn>2</mn></msup></mrow><annotation encoding="application/x-tex">E = mc^2</annotation></semantics></math></span><span class="katex-html">E=mc2</span></span></p>
        """
        populatePasteboard(pb, plainText: "\nexpr = \"**公式** $E=mc^2$\"", html: katexHTML)
        codeTextView.paste(nil)

        XCTAssertEqual(host.codeBlockViews.count, 1)
        XCTAssertEqual(host.codeBlockViews[0].codeTextView.string, "x = 1\nexpr = \"**公式** $E=mc^2$\"")
        XCTAssertTrue(document.isDocumentEdited)

        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(document.session.serializeMarkdown(), original)
        XCTAssertFalse(document.isDocumentEdited)
    }
}
