import Foundation
import Testing
@testable import LeafCore

@Suite("Code Editor Multi-Line Paste (VS Code & Editor HTML Snippets)")
struct CodeEditorPasteTests {
    @Test("VS Code 19-line Python dual-format sample pastes as a single unlabelled codeBlock with exact indentation, blank lines, and literal tokens")
    func vscodePythonDualFormatSample() throws {
        let (fixture, result) = try ClipboardFixtureReplay.replayAndVerify(fixtureID: "vscode-python-select")
        #expect(fixture.plainText != nil)
        #expect(fixture.html != nil)

        #expect(result.blocks.count == 1)
        if case .codeBlock(let language, let code) = result.blocks[0] {
            #expect(language.isEmpty, "Must not guess programming language without a reliable declaration")
            let lines = code.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            #expect(lines.count == 19)
            #expect(lines[0] == "import json")
            #expect(lines[1] == "from pathlib import Path")
            #expect(lines[2] == "")
            #expect(lines[3] == "")
            #expect(lines[5] == #"    """读取配置，缺省返回空字典。""""#)
            #expect(lines[13] == "    def __init__(self, dose: float, ratio: float = 15.0):")
            #expect(lines[18] == "        return self.dose * self.ratio  # 总注水量")
        } else {
            Issue.record("Expected a single codeBlock Heavy Block")
        }
    }

    @Test("HTML-only VS Code snippet and editor line variants recover line boundaries, consecutive blank lines, entities, and strip scripts/styles")
    func htmlOnlyCodeEditorRecoveryAndSanitization() throws {
        // 1. Offline HTML-only VS Code 19-line fixture (no input.txt) matches the dual-format sample identically.
        let htmlOnlyFixture = try ClipboardFixture.load(id: "vscode-python-html-only")
        #expect(htmlOnlyFixture.plainText == nil, "HTML-only fixture must keep plainText absent")
        #expect(htmlOnlyFixture.html != nil)
        _ = try ClipboardFixtureReplay.replayAndVerify(fixtureID: "vscode-python-html-only")

        // 2. Editor variants: `<div><br></div>`, empty `<div></div>`, HTML entities, `&nbsp;`, and embedded script/style stripped.
        let variantHTML = """
        <meta charset="utf-8">
        <style>.tok { color: red; }</style>
        <div style="font-family: 'JetBrains Mono', monospace; white-space: pre-wrap;">
          <script>alert('xss')</script>
          <div><span># Check &lt;bounds&gt; &amp; &quot;quotes&quot; &#39;ok&#39;</span></div>
          <div><br></div>
          <div></div>
          <div><span>&nbsp;&nbsp;&nbsp;&nbsp;values = [a * b, _tmp_, `raw`]</span></div>
        </div>
        """
        let result = ClipboardFixtureReplay.replay(ClipboardContent(plainText: nil, html: variantHTML))
        #expect(result.didPaste == true)
        let expected: [SemanticBlock] = [
            .codeBlock(
                language: "",
                code: "# Check <bounds> & \"quotes\" 'ok'\n\n\n    values = [a * b, _tmp_, `raw`]"
            )
        ]
        ClipboardFixtureReplay.assertMatches(expected: expected, actual: result.blocks, context: "html-only-variant [after paste]")
        ClipboardFixtureReplay.assertMatches(expected: expected, actual: result.reloadedBlocks, context: "html-only-variant [after save/reload]")
        #expect(!result.serializedMarkdown.contains("alert"))
        #expect(!result.serializedMarkdown.contains(".tok"))
    }

    @Test("dual-format code prefers consistent plainText to preserve tabs, CRLF normalization, and literal Markdown symbols")
    func dualFormatPrefersPlainTextForTabsLineEndingsAndMarkdownSymbols() {
        // Editor expanded tabs to spaces in HTML while plainText preserves real `\t` and `\r\n` line endings.
        let plainText = "# Build target *all*\r\nbuild:\r\n\t@echo `date` [ok] __init__\r\n\r\n\tcc -O2 main.c\r\n"
        let html = """
        <div style="color:#d4d4d4;font-family:Menlo,monospace;white-space:pre;"><div><span style="color:#6a9955;font-style:italic"># Build target *all*</span></div><div><span style="font-weight:bold">build:</span></div><div><span>    @echo `date` [ok] __init__</span></div><br><div><span>    cc -O2 main.c</span></div><br></div>
        """

        let result = ClipboardFixtureReplay.replay(ClipboardContent(plainText: plainText, html: html))
        #expect(result.didPaste == true)

        let expectedCode = "# Build target *all*\nbuild:\n\t@echo `date` [ok] __init__\n\n\tcc -O2 main.c"
        let expected: [SemanticBlock] = [.codeBlock(language: "", code: expectedCode)]
        ClipboardFixtureReplay.assertMatches(expected: expected, actual: result.blocks, context: "tabs-and-crlf [after paste]")
        ClipboardFixtureReplay.assertMatches(expected: expected, actual: result.reloadedBlocks, context: "tabs-and-crlf [after save/reload]")
        #expect(!result.serializedMarkdown.contains("\r"))
    }

    @Test("explicit preformatted <pre> preserves code semantics and declared language while rejecting language guessing")
    func explicitPreformattedCodePreservedWithLanguageAndConsistentPlainText() {
        // 1. Standalone <pre><code> with declared language and tab-indented consistent plainText.
        let preHTML = "<pre><code class=\"language-go\">func main() {\n    fmt.Println(1)\n}</code></pre>"
        let prePlain = "func main() {\n\tfmt.Println(1)\n}\n"
        let goResult = ClipboardFixtureReplay.replay(ClipboardContent(plainText: prePlain, html: preHTML))
        ClipboardFixtureReplay.assertMatches(
            expected: [.codeBlock(language: "go", code: "func main() {\n\tfmt.Println(1)\n}")],
            actual: goResult.blocks,
            context: "standalone-pre-go [after paste]"
        )

        // 2. Standalone <pre> without language keeps language empty (no guessing).
        let unlabelledPre = "<pre><code>def f(x):\n    return x * 2</code></pre>"
        let unlabelledResult = ClipboardFixtureReplay.replay(ClipboardContent(plainText: nil, html: unlabelledPre))
        ClipboardFixtureReplay.assertMatches(
            expected: [.codeBlock(language: "", code: "def f(x):\n    return x * 2")],
            actual: unlabelledResult.blocks,
            context: "standalone-pre-unlabelled [after paste]"
        )

        // 3. Explicit <pre><code class="language-markdown"> stays a codeBlock (explicit preformatted semantic).
        let mdPreHTML = "<pre><code class=\"language-markdown\"># Heading\n\n- **Bold**</code></pre>"
        let mdPreResult = ClipboardFixtureReplay.replay(ClipboardContent(plainText: "# Heading\n\n- **Bold**", html: mdPreHTML))
        ClipboardFixtureReplay.assertMatches(
            expected: [.codeBlock(language: "markdown", code: "# Heading\n\n- **Bold**")],
            actual: mdPreResult.blocks,
            context: "standalone-pre-markdown [after paste]"
        )
    }

    @Test("standalone <pre> with inner toolbar strips chrome and extracts language, and non-specific language markers become empty")
    func standalonePreWithInnerToolbarAndNonSpecificLanguages() {
        // 1. ChatGPT-style standalone <pre> with inner toolbar (dual-format where plainText includes toolbar text)
        let chatGPTPreHTML = """
        <pre><div><div><span>python</span><button>Copy</button></div><div><code>def greet(name):
            return f"hi {name}"</code></div></div></pre>
        """
        let chatGPTPlainWithToolbar = "python\nCopy\ndef greet(name):\n    return f\"hi {name}\"\n"
        let chatGPTResult = ClipboardFixtureReplay.replay(
            ClipboardContent(plainText: chatGPTPlainWithToolbar, html: chatGPTPreHTML)
        )
        let expectedPython: [SemanticBlock] = [
            .codeBlock(language: "python", code: "def greet(name):\n    return f\"hi {name}\"")
        ]
        ClipboardFixtureReplay.assertMatches(
            expected: expectedPython,
            actual: chatGPTResult.blocks,
            context: "standalone-pre-chatgpt-toolbar [after paste]"
        )
        ClipboardFixtureReplay.assertMatches(
            expected: expectedPython,
            actual: chatGPTResult.reloadedBlocks,
            context: "standalone-pre-chatgpt-toolbar [after reload]"
        )

        // 2. Direct child toolbar div + <code> sibling inside standalone <pre> (HTML-only)
        let directToolbarPreHTML = """
        <pre><div><span>rust</span><button>Copy code</button></div><code>fn main() {
            println!("ok");
        }</code></pre>
        """
        let directToolbarResult = ClipboardFixtureReplay.replay(
            ClipboardContent(plainText: nil, html: directToolbarPreHTML)
        )
        ClipboardFixtureReplay.assertMatches(
            expected: [.codeBlock(language: "rust", code: "fn main() {\n    println!(\"ok\");\n}")],
            actual: directToolbarResult.blocks,
            context: "standalone-pre-direct-toolbar [after paste]"
        )

        // 3. Non-specific languages (`plaintext`, `none`, `text`, `plain`, `nohighlight`) filter to empty language
        //    on both standalone <pre> and code-editor line wrappers.
        let plaintextPreHTML = "<pre><code class=\"language-plaintext\">line 1\n    line 2</code></pre>"
        let plaintextPreResult = ClipboardFixtureReplay.replay(
            ClipboardContent(plainText: "line 1\n\tline 2\n", html: plaintextPreHTML)
        )
        ClipboardFixtureReplay.assertMatches(
            expected: [.codeBlock(language: "", code: "line 1\n\tline 2")],
            actual: plaintextPreResult.blocks,
            context: "standalone-pre-plaintext-filtered-preserves-tabs"
        )

        let nonePreHTML = "<div data-lang=\"none\"><pre><code>raw output</code></pre></div>"
        let nonePreResult = ClipboardFixtureReplay.replay(
            ClipboardContent(plainText: "raw output", html: nonePreHTML)
        )
        ClipboardFixtureReplay.assertMatches(
            expected: [.codeBlock(language: "", code: "raw output")],
            actual: nonePreResult.blocks,
            context: "standalone-pre-none-filtered"
        )

        let editorNoHighlightHTML = """
        <div data-mode-id="nohighlight" style="font-family: Menlo, monospace; white-space: pre;">
          <div><span>alpha = 1</span></div>
          <div><span>beta = 2</span></div>
        </div>
        """
        let editorNoHighlightResult = ClipboardFixtureReplay.replay(
            ClipboardContent(plainText: "alpha = 1\nbeta = 2\n", html: editorNoHighlightHTML)
        )
        ClipboardFixtureReplay.assertMatches(
            expected: [.codeBlock(language: "", code: "alpha = 1\nbeta = 2")],
            actual: editorNoHighlightResult.blocks,
            context: "code-editor-wrapper-nohighlight-filtered"
        )
    }

    @Test("counterexamples: color-only, monospace-only, explicit Markdown, heading+list Markdown, inconsistent scope, and single-line editor copy do not become code blocks")
    func counterexamplesAndMarkdownVsCodeGuards() throws {
        // 1. Existing Release Notes Menlo/color control sample continues routing to Markdown.
        _ = try ClipboardFixtureReplay.replayAndVerify(fixtureID: "release-notes-menlo-control")

        // 2. Explicit Markdown-marked editor wrapper (`data-language="markdown"`) routes to Markdown.
        _ = try ClipboardFixtureReplay.replayAndVerify(fixtureID: "code-editor-markdown-explicit")

        // 3. Color-only wrapper (no monospace, no white-space:pre) does NOT become a codeBlock.
        let colorOnlyHTML = """
        <div style="color:#cccccc;background:#1f1f1f">
          <div><span style="color:#569cd6">import json</span></div>
          <div><span style="color:#569cd6">from pathlib import Path</span></div>
        </div>
        """
        let colorOnlyResult = ClipboardFixtureReplay.replay(
            ClipboardContent(plainText: "import json\nfrom pathlib import Path", html: colorOnlyHTML)
        )
        #expect(colorOnlyResult.blocks.allSatisfy {
            if case .codeBlock = $0 { return false }
            return true
        }, "Color alone must not trigger a codeBlock")

        // 4. Monospace-only wrapper (without white-space:pre) does NOT become a codeBlock.
        let monoOnlyHTML = """
        <div style="font-family: Menlo, monospace; color: #333;">
          <div><span>import json</span></div>
          <div><span>from pathlib import Path</span></div>
        </div>
        """
        let monoOnlyResult = ClipboardFixtureReplay.replay(
            ClipboardContent(plainText: "import json\nfrom pathlib import Path", html: monoOnlyHTML)
        )
        #expect(monoOnlyResult.blocks.allSatisfy {
            if case .codeBlock = $0 { return false }
            return true
        }, "Monospace without explicit whitespace preservation must not trigger a codeBlock")

        // 5. Unlabelled monospace + white-space:pre wrapper containing clear Markdown heading + list (including inline `->`) routes to Markdown.
        let markdownInVSCodeHTML = """
        <meta charset='utf-8'><div style="color:#cccccc;font-family:Menlo,monospace;white-space:pre;"><div><span># Migration Guide</span></div><br><div><span>- **Fast**</span></div><div><span>- Renamed `old -> new`</span></div></div>
        """
        let markdownInVSCodePlain = "# Migration Guide\n\n- **Fast**\n- Renamed `old -> new`\n"
        let mdInVSCodeResult = ClipboardFixtureReplay.replay(
            ClipboardContent(plainText: markdownInVSCodePlain, html: markdownInVSCodeHTML)
        )
        ClipboardFixtureReplay.assertMatches(
            expected: [
                .heading(1, "Migration Guide"),
                .listItem(listKind: .unordered, depth: 0, runs: [SemanticInlineRun(text: "Fast", styles: ["bold"])]),
                .listItem(listKind: .unordered, depth: 0, runs: [
                    SemanticInlineRun(text: "Renamed "),
                    SemanticInlineRun(text: "old -> new", styles: ["code"])
                ])
            ],
            actual: mdInVSCodeResult.blocks,
            context: "markdown-heading-and-list-in-vscode-wrapper"
        )

        // 6. Single-line `#` comments in Python code do NOT count as Markdown signals.
        let commentCodeHTML = """
        <div style="font-family: Menlo, monospace; white-space: pre;"><div><span># Compute brew ratio</span></div><div><span>print(dose * ratio)</span></div><div><span># Done</span></div></div>
        """
        let commentCodePlain = "# Compute brew ratio\nprint(dose * ratio)\n# Done\n"
        let commentCodeResult = ClipboardFixtureReplay.replay(
            ClipboardContent(plainText: commentCodePlain, html: commentCodeHTML)
        )
        ClipboardFixtureReplay.assertMatches(
            expected: [.codeBlock(language: "", code: "# Compute brew ratio\nprint(dose * ratio)\n# Done")],
            actual: commentCodeResult.blocks,
            context: "single-line-hash-comment-stays-code"
        )

        // 7. Inconsistent dual-format scope does NOT trigger standalone codeBlock.
        let inconsistentHTML = """
        <div style="font-family: Menlo, monospace; white-space: pre;"><div><span>a = 1</span></div><div><span>b = 2</span></div></div>
        """
        let inconsistentPlain = "# Extra Heading\n\na = 1\nb = 2"
        let inconsistentResult = ClipboardFixtureReplay.replay(
            ClipboardContent(plainText: inconsistentPlain, html: inconsistentHTML)
        )
        #expect(inconsistentResult.blocks.first == .heading(1, "Extra Heading"))

        // 8. Single-line editor copy stays inline when pasted inside a paragraph (does not split into a Heavy Block).
        let singleLineHTML = """
        <div style="font-family: Menlo, monospace; white-space: pre;"><div><span>self.dose</span></div></div>
        """
        let inlineResult = ClipboardFixtureReplay.replay(
            ClipboardContent(plainText: "self.dose", html: singleLineHTML),
            initialMarkdown: "Use  here.\n",
            configureSelection: { session in
                session.setSelection(.collapsed(at: DocumentPosition(blockID: session.blocks[0].id, utf16Offset: 4)))
            }
        )
        ClipboardFixtureReplay.assertMatches(
            expected: [.paragraph("Use self.dose here.")],
            actual: inlineResult.blocks,
            context: "single-line-editor-copy-inline"
        )
    }

    @Test("code containing Markdown backtick fences round-trips safely on save/reload and preserves untouched siblings")
    func codeContainingMarkdownFencesRoundTripsSafely() throws {
        let (fixture, result) = try ClipboardFixtureReplay.replayAndVerify(fixtureID: "code-editor-markdown-fences")
        #expect(result.serializedMarkdown.contains("`````"), "Must choose a fence longer than the 4-backtick run inside code")

        // Also test pasting between untouched Markdown siblings and reloading.
        let leadingRaw = "#   Untouched Top   ###"
        let trailingRaw = "*untouched* footer __verbatim__"
        let original = "\(leadingRaw)\n\nPlaceholder\n\n\(trailingRaw)\n"
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: original)
        let midID = session.blocks[1].id
        session.setSelection(
            DocumentSelection(
                anchor: DocumentPosition(blockID: midID, utf16Offset: 0),
                focus: DocumentPosition(blockID: midID, utf16Offset: ("Placeholder" as NSString).length)
            )
        )
        #expect(session.paste(fixture.clipboardContent) == true)

        let saved = session.serializeMarkdown()
        #expect(saved.hasPrefix("\(leadingRaw)\n\n"))
        #expect(saved.hasSuffix("\n\n\(trailingRaw)\n"))

        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: saved)
        ClipboardFixtureReplay.assertMatches(
            expected: ClipboardFixtureReplay.snapshot(of: session.blocks),
            actual: ClipboardFixtureReplay.snapshot(of: reloaded.blocks),
            context: "fences-in-code-siblings [after reload]"
        )
    }

    @Test("pasting inside existing codeBlock or htmlBlock inserts raw normalized text only, including HTML-only editor snippets")
    func pasteInsideExistingCodeBlockAndHTMLBlockInsertsRawTextOnly() throws {
        let vscodeDual = try ClipboardFixture.load(id: "vscode-python-select")
        let vscodeHTMLOnly = try ClipboardFixture.load(id: "vscode-python-html-only")
        let expected19Lines: String
        if case .codeBlock(_, let code) = try #require(vscodeDual.expected?.first) {
            expected19Lines = code
        } else {
            Issue.record("Expected codeBlock in vscode-python-select fixture")
            return
        }

        // 1. Dual-format with CRLF inside existing `.codeBlock(language: "python")` inserts normalized raw text without nesting.
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let originalCodeDoc = "```python\n# start\n```\n"
        session.load(markdown: originalCodeDoc)
        let codeBlockID = session.blocks[0].id
        session.setSelection(.collapsed(at: DocumentPosition(blockID: codeBlockID, utf16Offset: ("# start" as NSString).length)))

        let crlfContent = ClipboardContent(
            plainText: "\r\nx = 1\r\ny = 2",
            html: vscodeDual.html
        )
        #expect(session.paste(crlfContent) == true)
        #expect(session.blocks.count == 1)
        #expect(session.blocks[0].kind == .codeBlock(language: "python"))
        #expect(session.blocks[0].plainText == "# start\nx = 1\ny = 2")
        #expect(!session.blocks[0].plainText.contains("\r"))
        #expect(session.undo() == true)
        #expect(session.serializeMarkdown() == originalCodeDoc)

        // 2. HTML-only VS Code 19-line snippet pasted inside an existing empty `.codeBlock` recovers exact 19 lines.
        session.load(markdown: "```python\n\n```\n")
        let emptyCodeID = session.blocks[0].id
        session.setSelection(.collapsed(at: DocumentPosition(blockID: emptyCodeID, utf16Offset: 0)))
        #expect(session.paste(vscodeHTMLOnly.clipboardContent) == true)
        #expect(session.blocks.count == 1)
        #expect(session.blocks[0].kind == .codeBlock(language: "python"))
        #expect(session.blocks[0].plainText == expected19Lines)

        // 3. Pasting inside `.htmlBlock` inserts raw normalized text without creating a new block or inline styles.
        let htmlDoc = "<div>\n</div>\n"
        session.load(markdown: htmlDoc)
        #expect(session.blocks.count == 1)
        #expect(session.blocks[0].kind == .htmlBlock)
        let htmlID = session.blocks[0].id
        session.setSelection(.collapsed(at: DocumentPosition(blockID: htmlID, utf16Offset: ("<div>\n" as NSString).length)))
        #expect(session.paste(ClipboardContent(plainText: "  <span>a</span>\r\n", html: vscodeDual.html)) == true)
        #expect(session.blocks.count == 1)
        #expect(session.blocks[0].kind == .htmlBlock)
        #expect(session.blocks[0].plainText == "<div>\n  <span>a</span>\n</div>")
        #expect(session.blocks[0].runs.allSatisfy { $0.style.isEmpty && $0.linkDestination == nil })
    }

    @Test("pasting code snippet into a Table Cell flattens into that cell only while leaving neighboring cells intact")
    func pasteIntoTableCellFlattensSingleCellOnly() throws {
        let fixture = try ClipboardFixture.load(id: "vscode-python-select")
        let original = """
        | Key | Value |
        | --- | --- |
        | keepA | old |
        | keepB | keepC |
        """ + "\n"

        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: original)
        let tableID = session.blocks[0].id
        session.setTableCellSelection(
            TableCellSelection(blockID: tableID, coordinate: TableCellCoordinate(row: 1, column: 1), utf16Range: 0..<3)
        )

        #expect(session.paste(fixture.clipboardContent) == true)
        #expect(session.blocks.count == 1)
        if case .table(let table) = session.blocks[0].kind {
            #expect(table.headers.map(\.plainText) == ["Key", "Value"])
            #expect(table.rows[0][0].plainText == "keepA")
            #expect(table.rows[1][0].plainText == "keepB")
            #expect(table.rows[1][1].plainText == "keepC")
            let pastedCell = table.rows[0][1].plainText
            #expect(!pastedCell.contains("\n"), "Table cell content must stay single-line flattened")
            #expect(pastedCell.contains("import json"))
            #expect(pastedCell.contains("__init__"))
        } else {
            Issue.record("Expected table block to remain intact")
        }

        #expect(session.undo() == true)
        #expect(session.serializeMarkdown() == original)
    }

    @Test("Source Mode rejects Rendered smart paste and Cmd+Shift+V (asPlainText) bypasses code-block detection")
    func sourceModeAndExplicitPlainTextPasteBehavior() throws {
        let fixture = try ClipboardFixture.load(id: "vscode-python-select")

        // 1. Source Mode keeps native editor paste (session.paste returns false without mutating).
        let sourceSession = EditorSession(assetStore: InMemoryAssetStore())
        sourceSession.load(markdown: "Initial\n")
        sourceSession.setMode(.source)
        #expect(sourceSession.paste(fixture.clipboardContent) == false)
        #expect(sourceSession.paste(fixture.clipboardContent, asPlainText: true) == false)
        #expect(sourceSession.serializeMarkdown() == "Initial\n")

        // 2. Explicit plain text paste (`asPlainText: true`) in Rendered Mode inserts literal paragraphs, not a codeBlock.
        let plainResult = ClipboardFixtureReplay.replay(fixture: fixture, asPlainText: true)
        #expect(plainResult.didPaste == true)
        #expect(plainResult.blocks.allSatisfy {
            if case .codeBlock = $0 { return false }
            return true
        }, "asPlainText: true must bypass code-block detection")
        #expect(plainResult.blocks.first == .paragraph("import json"))
        #expect(plainResult.blocks.contains(.paragraph("    def __init__(self, dose: float, ratio: float = 15.0):")))
    }

    @Test("cross-block replacement with VS Code Python sample sets caret inside codeBlock, preserves untouched Markdown, and undoes/redoes atomically")
    func crossBlockReplacementWithVSCodeSampleAndUndoRedo() throws {
        let fixture = try ClipboardFixture.load(id: "vscode-python-select")
        let expectedCodeBlock = try #require(fixture.expected?.first)
        guard case .codeBlock(_, let expectedCode) = expectedCodeBlock else {
            Issue.record("Expected codeBlock expectation")
            return
        }

        let leadingRaw = "#   Keep Header   ###"
        let trailingRaw = "*untouched* trailing __literal__"
        let original = "\(leadingRaw)\n\n## Replace Heading\n\nOld paragraph\n\n\(trailingRaw)\n"

        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: original)
        #expect(session.blocks.count == 4)

        let startBlock = session.blocks[1]
        let endBlock = session.blocks[2]
        let crossSelection = DocumentSelection(
            anchor: DocumentPosition(blockID: startBlock.id, utf16Offset: 0),
            focus: DocumentPosition(blockID: endBlock.id, utf16Offset: (endBlock.plainText as NSString).length)
        )
        session.setSelection(crossSelection)
        let originalSnapshot = session.captureSelectionSnapshot()

        #expect(session.paste(fixture.clipboardContent) == true)

        let expectedCombined: [SemanticBlock] = [
            .heading(1, "Keep Header"),
            expectedCodeBlock,
            .paragraph(runs: [
                SemanticInlineRun(text: "untouched", styles: ["italic"]),
                SemanticInlineRun(text: " trailing "),
                SemanticInlineRun(text: "literal", styles: ["bold"])
            ])
        ]

        ClipboardFixtureReplay.assertMatches(
            expected: expectedCombined,
            actual: ClipboardFixtureReplay.snapshot(of: session.blocks),
            context: "vscode-cross-block [after paste]"
        )

        // Caret lands at the end of the inserted codeBlock.
        let insertedCodeBlockID = session.blocks[1].id
        #expect(
            session.selection == .collapsed(
                at: DocumentPosition(blockID: insertedCodeBlockID, utf16Offset: (expectedCode as NSString).length)
            )
        )

        // Untouched siblings preserve original raw Markdown byte-for-byte on save, and reload matches semantically.
        let saved = session.serializeMarkdown()
        #expect(saved.hasPrefix("\(leadingRaw)\n\n"))
        #expect(saved.hasSuffix("\n\n\(trailingRaw)\n"))

        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: saved)
        ClipboardFixtureReplay.assertMatches(
            expected: expectedCombined,
            actual: ClipboardFixtureReplay.snapshot(of: reloaded.blocks),
            context: "vscode-cross-block [after save/reload]"
        )

        // Single Undo restores exact original Markdown, clean state, and original cross-block selection.
        #expect(session.undo() == true)
        #expect(session.serializeMarkdown() == original)
        #expect(session.hasDirtyBlocks == false)
        #expect(session.selection == crossSelection)
        #expect(session.captureSelectionSnapshot() == originalSnapshot)

        // Single Redo restores the exact codeBlock and survives save/reload.
        #expect(session.redo() == true)
        ClipboardFixtureReplay.assertMatches(
            expected: expectedCombined,
            actual: ClipboardFixtureReplay.snapshot(of: session.blocks),
            context: "vscode-cross-block [after redo]"
        )
        let reloadedAfterRedo = EditorSession(assetStore: InMemoryAssetStore())
        reloadedAfterRedo.load(markdown: session.serializeMarkdown())
        ClipboardFixtureReplay.assertMatches(
            expected: expectedCombined,
            actual: ClipboardFixtureReplay.snapshot(of: reloadedAfterRedo.blocks),
            context: "vscode-cross-block [after redo save/reload]"
        )
    }
}
