import Foundation
import Testing
@testable import LeafCore

@Suite("Web & AI Mixed Code Container Smart Paste (Ticket 03)")
struct WebCodeContainerPasteTests {
    @Test("DeepSeek code pair (button vs select) preserves 44-line Python code, language, and comparison table with no orphan language paragraph")
    func deepSeekCodePairPreserves44LinePythonLanguageAndTable() throws {
        let buttonFixture = try ClipboardFixture.load(id: "deepseek-live-code-button")
        #expect(buttonFixture.plainText != nil)
        #expect(buttonFixture.html == nil, "Button copy fixture must keep missing HTML absent")

        let selectFixture = try ClipboardFixture.load(id: "deepseek-live-code-select")
        #expect(selectFixture.plainText != nil)
        #expect(selectFixture.html != nil)

        try ClipboardFixtureReplay.assertPairEquivalent(
            buttonFixtureID: "deepseek-live-code-button",
            selectFixtureID: "deepseek-live-code-select"
        )

        let selectResult = ClipboardFixtureReplay.replay(fixture: selectFixture)
        let codeBlocks = selectResult.blocks.compactMap { block -> (String, String)? in
            if case .codeBlock(let language, let code) = block {
                return (language, code)
            }
            return nil
        }
        #expect(codeBlocks.count == 1)
        #expect(codeBlocks[0].0 == "python")
        #expect(codeBlocks[0].1.split(separator: "\n", omittingEmptySubsequences: false).count == 44)
        #expect(!selectResult.blocks.contains { block in
            if case .paragraph(let runs) = block {
                let text = runs.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                return text.lowercased() == "python" || text.isEmpty
            }
            return false
        })
    }

    @Test("explicit language on code or pre overrides conflicting toolbar label, while toolbar-only or unlabeled containers resolve reliably")
    func explicitCodeLanguageOverridesConflictingToolbarLabel() {
        let html = """
        <meta charset="utf-8">
        <div class="md-code-block">
          <div class="md-code-block-banner"><span>javascript</span><span role="button">Copy</span></div>
          <pre><code class="language-python">def add(a, b):
            return a + b</code></pre>
        </div>
        <div class="code-container">
          <div class="code-header"><span>Python</span><button>复制代码</button></div>
          <pre data-language="rust"><code>fn main() {}</code></pre>
        </div>
        <div class="code-wrapper">
          <div class="toolbar"><span>TypeScript</span><span class="copy-btn">Copy</span></div>
          <pre><code class="lang-go">fmt.Println("ok")</code></pre>
        </div>
        <div class="code-block">
          <div class="toolbar"><span>Code</span><button>Copy</button></div>
          <pre><code>plain_snippet()</code></pre>
        </div>
        <div class="code-block">
          <div class="toolbar"><span>Plain Text</span><span role="button">复制</span></div>
          <pre><code>just text</code></pre>
        </div>
        <div class="code-block">
          <div class="toolbar"><span>Code</span><button>Copy</button></div>
          <pre><code class="language-plaintext">no lang here</code></pre>
        </div>
        <div class="code-block">
          <pre data-mode-id="text"><code>mode id text</code></pre>
        </div>
        """

        let result = ClipboardFixtureReplay.replay(
            ClipboardContent(plainText: "ignored fallback", html: html)
        )
        #expect(result.didPaste == true)

        let expected: [SemanticBlock] = [
            .codeBlock(language: "python", code: "def add(a, b):\n    return a + b"),
            .codeBlock(language: "rust", code: "fn main() {}"),
            .codeBlock(language: "go", code: "fmt.Println(\"ok\")"),
            .codeBlock(language: "", code: "plain_snippet()"),
            .codeBlock(language: "", code: "just text"),
            .codeBlock(language: "", code: "no lang here"),
            .codeBlock(language: "", code: "mode id text")
        ]

        ClipboardFixtureReplay.assertMatches(
            expected: expected,
            actual: result.blocks,
            context: "language-conflict-precedence [after paste]"
        )
        ClipboardFixtureReplay.assertMatches(
            expected: expected,
            actual: result.reloadedBlocks,
            context: "language-conflict-precedence [after save/reload]"
        )
    }

    @Test("standalone prose words ('Python', '复制', '运行'), identical words inside code, and unconfirmed siblings are never swallowed or inferred as language")
    func proseCounterexamplesPreserveTextAndNeverInferLanguage() throws {
        _ = try ClipboardFixtureReplay.replayAndVerify(fixtureID: "web-code-prose-counterexamples")

        // Also verify plain unclassed <div><div>Python</div><pre>...</pre></div> does not infer language
        // and containers with an external link <a href="https://python.org">Python</a> keep the link.
        let extraHTML = """
        <meta charset="utf-8">
        <div>
          <div>Python</div>
          <pre><code>print("Python")</code></pre>
        </div>
        <div class="code-block">
          <div class="header"><a href="https://python.org">Python</a></div>
          <pre><code>print("link")</code></pre>
        </div>
        """
        let result = ClipboardFixtureReplay.replay(ClipboardContent(plainText: nil, html: extraHTML))
        let expected: [SemanticBlock] = [
            .paragraph("Python"),
            .codeBlock(language: "", code: "print(\"Python\")"),
            .paragraph(runs: [SemanticInlineRun(text: "Python", link: "https://python.org")]),
            .codeBlock(language: "", code: "print(\"link\")")
        ]
        ClipboardFixtureReplay.assertMatches(
            expected: expected,
            actual: result.blocks,
            context: "unconfirmed-prose-and-link-counterexamples"
        )
    }

    @Test("multi-code-block mixed response preserves headings, paragraphs, lists, blockquotes, tables, and each code block's language and indentation in order")
    func multiCodeBlockMixedResponsePreservesOrderLanguageAndIndentation() throws {
        let (_, result) = try ClipboardFixtureReplay.replayAndVerify(fixtureID: "web-code-multi-block-mixed")

        let codeBlocks = result.blocks.compactMap { block -> (String, String)? in
            if case .codeBlock(let lang, let code) = block { return (lang, code) }
            return nil
        }
        #expect(codeBlocks.count == 4)
        #expect(codeBlocks.map(\.0) == ["python", "sql", "bash", ""])
        // Ensure full plainText was never dumped into any single code block
        #expect(codeBlocks.allSatisfy { !$0.1.contains("部署步骤") && !$0.1.contains("注意事项") })
    }

    @Test("HTML sanitization strips scripts, event handlers, display styles, dangerous URLs, and hidden controls while keeping safe content")
    func sanitizationStripsHiddenControlsAndUnsafeMarkup() {
        let html = """
        <meta charset="utf-8">
        <script>alert("xss")</script>
        <style>.code { color: red; }</style>
        <div hidden><p>Hidden attribute secret</p></div>
        <div style="display: none !important"><span>Display none secret</span></div>
        <span style="visibility: hidden">Visibility hidden secret</span>
        <span aria-hidden="true" role="button">Hidden Copy</span>
        <a href="#sec" aria-hidden="true" class="header-anchor">#</a>
        <p style="color: purple; background: yellow" onclick="steal()">
          Safe <a href="https://leaf.app/guide">Guide</a> and
          <a href="javascript:alert(1)">BadJS</a> and
          <a href="data:text/html,<script>evil()</script>">BadData</a>
        </p>
        <div class="md-code-block" onmouseover="evil()">
          <div class="md-code-block-banner">
            <span>python</span>
            <span hidden>secret-toolbar</span>
            <span style="display:none">hidden-action</span>
            <span aria-hidden="true" class="copy-icon">📋</span>
            <button onclick="copy()">Copy</button>
          </div>
          <pre><code>x = 42</code></pre>
        </div>
        """

        let result = ClipboardFixtureReplay.replay(ClipboardContent(plainText: nil, html: html))
        #expect(result.didPaste == true)

        let expected: [SemanticBlock] = [
            .paragraph(runs: [
                SemanticInlineRun(text: "Safe "),
                SemanticInlineRun(text: "Guide", link: "https://leaf.app/guide"),
                SemanticInlineRun(text: " and BadJS and BadData")
            ]),
            .codeBlock(language: "python", code: "x = 42")
        ]

        ClipboardFixtureReplay.assertMatches(
            expected: expected,
            actual: result.blocks,
            context: "hidden-controls-and-sanitization [after paste]"
        )
        ClipboardFixtureReplay.assertMatches(
            expected: expected,
            actual: result.reloadedBlocks,
            context: "hidden-controls-and-sanitization [after save/reload]"
        )
        #expect(!result.serializedMarkdown.contains("secret"))
        #expect(!result.serializedMarkdown.contains("Hidden Copy"))
        #expect(!result.serializedMarkdown.contains("javascript:"))
        #expect(!result.serializedMarkdown.contains("data:"))
        #expect(!result.serializedMarkdown.contains("alert"))
        #expect(!result.serializedMarkdown.contains("onclick"))
        #expect(!result.serializedMarkdown.contains("color: purple"))
    }

    @Test("sanitized empty HTML with no usable plain text is a complete no-op on non-collapsed selections in prose, table cells, and code/HTML blocks")
    func emptySanitizedHTMLIsNoOpOnNonCollapsedSelections() {
        let emptyAfterSanitizeHTML = """
        <script>alert(1)</script>
        <style>body{color:red}</style>
        <div hidden>hidden text</div>
        <span style="display: none">invisible</span>
        <span style="visibility: hidden">ghost</span>
        <button>Copy</button>
        <span aria-hidden="true" role="button">Run</span>
        """
        let content = ClipboardContent(plainText: nil, html: emptyAfterSanitizeHTML)

        // 1. Non-collapsed cross-block prose selection
        do {
            let original = "First paragraph\n\nSecond paragraph\n"
            let session = EditorSession(assetStore: InMemoryAssetStore())
            session.load(markdown: original)
            let sel = DocumentSelection(
                anchor: DocumentPosition(blockID: session.blocks[0].id, utf16Offset: 6),
                focus: DocumentPosition(blockID: session.blocks[1].id, utf16Offset: 6)
            )
            session.setSelection(sel)

            #expect(session.paste(content) == false)
            #expect(session.serializeMarkdown() == original)
            #expect(session.selection == sel)
            #expect(session.hasDirtyBlocks == false)
            #expect(session.canUndo == false)
            #expect(session.canRedo == false)
        }

        // 2. Non-collapsed table cell selection
        do {
            let original = "| ColA | ColB |\n| --- | --- |\n| Alpha | Beta |\n"
            let session = EditorSession(assetStore: InMemoryAssetStore())
            session.load(markdown: original)
            let tableID = session.blocks[0].id
            let cellSel = TableCellSelection(
                blockID: tableID,
                coordinate: TableCellCoordinate(row: 1, column: 0),
                utf16Range: 0..<5
            )
            session.setTableCellSelection(cellSel)

            #expect(session.paste(content) == false)
            #expect(session.serializeMarkdown() == original)
            #expect(session.activeTableCellSelection == cellSel)
            #expect(session.hasDirtyBlocks == false)
            #expect(session.canUndo == false)
        }

        // 3. Non-collapsed Code Block selection
        do {
            let original = "```python\nprint('keep')\n```\n"
            let session = EditorSession(assetStore: InMemoryAssetStore())
            session.load(markdown: original)
            let codeID = session.blocks[0].id
            let codeSel = DocumentSelection(
                anchor: DocumentPosition(blockID: codeID, utf16Offset: 0),
                focus: DocumentPosition(blockID: codeID, utf16Offset: 5)
            )
            session.setSelection(codeSel)

            #expect(session.paste(content) == false)
            #expect(session.serializeMarkdown() == original)
            #expect(session.selection == codeSel)
            #expect(session.hasDirtyBlocks == false)
            #expect(session.canUndo == false)
        }

        // 4. Non-collapsed HTML Block selection
        do {
            let original = "<div>keep me</div>\n"
            let session = EditorSession(assetStore: InMemoryAssetStore())
            session.load(markdown: original)
            let htmlID = session.blocks[0].id
            let htmlSel = DocumentSelection(
                anchor: DocumentPosition(blockID: htmlID, utf16Offset: 5),
                focus: DocumentPosition(blockID: htmlID, utf16Offset: 12)
            )
            session.setSelection(htmlSel)

            #expect(session.paste(content) == false)
            #expect(session.serializeMarkdown() == original)
            #expect(session.selection == htmlSel)
            #expect(session.hasDirtyBlocks == false)
            #expect(session.canUndo == false)
        }
    }

    @Test("pasting DeepSeek mixed code answer over a cross-block selection preserves untouched siblings byte-for-byte, round-trips on save/reload, and undoes/redoes in a single step")
    func deepSeekCodePasteSingleUndoRedoSaveReloadAndUntouchedSiblings() throws {
        let selectFixture = try ClipboardFixture.load(id: "deepseek-live-code-select")
        let expectedPasted = try #require(selectFixture.expected)

        let leadingRaw = "#   Untouched Header   ###"
        let trailingRaw = "*preserved* footer __verbatim__"
        let original = "\(leadingRaw)\n\nReplace start\n\nReplace end\n\n\(trailingRaw)\n"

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

        #expect(session.paste(selectFixture.clipboardContent) == true)

        let expectedCombined: [SemanticBlock] =
            [.heading(1, "Untouched Header")]
            + expectedPasted
            + [
                .paragraph(runs: [
                    SemanticInlineRun(text: "preserved", styles: ["italic"]),
                    SemanticInlineRun(text: " footer "),
                    SemanticInlineRun(text: "verbatim", styles: ["bold"])
                ])
            ]

        ClipboardFixtureReplay.assertMatches(
            expected: expectedCombined,
            actual: ClipboardFixtureReplay.snapshot(of: session.blocks),
            context: "deepseek-code-cross-block [after paste]"
        )

        let saved = session.serializeMarkdown()
        #expect(saved.hasPrefix("\(leadingRaw)\n\n"), "Leading untouched block raw Markdown must stay byte-for-byte identical")
        #expect(saved.hasSuffix("\n\n\(trailingRaw)\n"), "Trailing untouched block raw Markdown must stay byte-for-byte identical")

        // Save/reload round-trip
        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: saved)
        ClipboardFixtureReplay.assertMatches(
            expected: expectedCombined,
            actual: ClipboardFixtureReplay.snapshot(of: reloaded.blocks),
            context: "deepseek-code-cross-block [after save/reload]"
        )

        // Single Undo restores original Markdown, clean state, and exact original selection.
        #expect(session.undo() == true)
        #expect(session.serializeMarkdown() == original)
        #expect(session.hasDirtyBlocks == false)
        #expect(session.selection == crossSelection)
        #expect(session.captureSelectionSnapshot() == originalSnapshot)

        // Empty sanitized HTML paste while redo stack is populated must NOT clear redo or mutate undo history.
        #expect(session.canRedo == true)
        #expect(session.paste(ClipboardContent(plainText: nil, html: "<script>alert(1)</script><div hidden>x</div>")) == false)
        #expect(session.canRedo == true)
        #expect(session.serializeMarkdown() == original)

        // Single Redo restores the exact pasted structure and round-trips identically.
        #expect(session.redo() == true)
        ClipboardFixtureReplay.assertMatches(
            expected: expectedCombined,
            actual: ClipboardFixtureReplay.snapshot(of: session.blocks),
            context: "deepseek-code-cross-block [after redo]"
        )
        let reloadedAfterRedo = EditorSession(assetStore: InMemoryAssetStore())
        reloadedAfterRedo.load(markdown: session.serializeMarkdown())
        ClipboardFixtureReplay.assertMatches(
            expected: expectedCombined,
            actual: ClipboardFixtureReplay.snapshot(of: reloadedAfterRedo.blocks),
            context: "deepseek-code-cross-block [after redo save/reload]"
        )
    }
}
