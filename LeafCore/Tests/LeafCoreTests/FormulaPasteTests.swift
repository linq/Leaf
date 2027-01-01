import Foundation
import Testing
@testable import LeafCore

@Suite("Formula Source Preservation & Deduplication")
struct FormulaPasteTests {

    // MARK: - Slice 1: HTML-Missing-Formula Local Recovery + Undo/Redo + Untouched Siblings

    @Test("HTML missing inline formula recovers TeX source while keeping bold formatting, single Undo/Redo, and untouched siblings")
    func htmlMissingFormulaRecoversSourcePreservingBoldAndSiblings() throws {
        // 1. Standalone fixture replay + save/reload verification
        let (fixture, result) = try ClipboardFixtureReplay.replayAndVerify(fixtureID: "formula-missing-in-html")
        #expect(result.blocks.count == 1)
        #expect(result.serializedMarkdown.contains("**公式**"))
        #expect(result.serializedMarkdown.contains("$E=mc^2$"))
        #expect(result.serializedMarkdown.components(separatedBy: "$E=mc^2$").count - 1 == 1)

        // 2. Paste into existing document with untouched siblings + single Undo/Redo + save/reload
        let untouchedTop = "#   Untouched Heading   ###"
        let untouchedBottom = ">   Untouched quote"
        let original = "\(untouchedTop)\n\nTarget\n\n\(untouchedBottom)\n"

        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: original)
        let targetBlockID = session.blocks[1].id
        session.setSelection(
            DocumentSelection(
                anchor: DocumentPosition(blockID: targetBlockID, utf16Offset: 0),
                focus: DocumentPosition(blockID: targetBlockID, utf16Offset: "Target".utf16.count)
            )
        )
        let selectionBeforePaste = session.captureSelectionSnapshot()

        #expect(session.paste(fixture.clipboardContent) == true)

        let expectedMiddle = SemanticBlock.paragraph(runs: [
            SemanticInlineRun(text: "公式", styles: ["bold"]),
            SemanticInlineRun(text: " $E=mc^2$")
        ])
        ClipboardFixtureReplay.assertMatches(
            expected: [expectedMiddle],
            actual: [SemanticBlock(from: session.blocks[1])],
            context: "formula-missing-in-html spliced into document"
        )

        // Untouched siblings stay byte-for-byte identical on save
        let savedAfterPaste = session.serializeMarkdown()
        #expect(savedAfterPaste.hasPrefix("\(untouchedTop)\n"))
        #expect(savedAfterPaste.hasSuffix("\(untouchedBottom)\n"))
        #expect(savedAfterPaste.contains("$E=mc^2$"))

        // Reload preserves formula and bold run as editable text (no Heavy Block)
        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: savedAfterPaste)
        #expect(reloaded.blocks[1].kind == .paragraph)
        ClipboardFixtureReplay.assertMatches(
            expected: [expectedMiddle],
            actual: [SemanticBlock(from: reloaded.blocks[1])],
            context: "formula-missing-in-html after save/reload"
        )

        // Single Undo restores original text and selection; Redo restores pasted formula
        #expect(session.undo() == true)
        #expect(session.serializeMarkdown() == original)
        #expect(session.captureSelectionSnapshot() == selectionBeforePaste)

        #expect(session.redo() == true)
        #expect(session.serializeMarkdown() == savedAfterPaste)
    }

    // MARK: - Slice 2: Trusted TeX Annotation, Delimiter Normalization & Intentional Duplicates

    @Test("Trusted TeX annotations and data attributes deduplicate layers, normalize delimiters without double-wrapping, and keep intentional duplicates")
    func trustedTeXAnnotationDeduplicatesNormalizesDelimitersAndPreservesIntentionalDuplicates() {
        // 1. Inline KaTeX with <annotation encoding="application/x-tex"> + duplicate visible .katex-html
        let inlineKaTeXHTML = """
        <p><strong>质能方程</strong>：<span class="katex"><span class="katex-mathml"><math xmlns="http://www.w3.org/1998/Math/MathML"><semantics><mrow><mi>E</mi><mo>=</mo><mi>m</mi><msup><mi>c</mi><mn>2</mn></msup></mrow><annotation encoding="application/x-tex">E = mc^2</annotation></semantics></math></span><span class="katex-html" aria-hidden="true"><span class="base">E=mc</span><span class="msupsub">2</span></span></span>。</p>
        """
        let inlineRes = ClipboardFixtureReplay.replay(ClipboardContent(plainText: "质能方程：E=mc2E=mc2。", html: inlineKaTeXHTML))
        let expectedInline: [SemanticBlock] = [
            .paragraph(runs: [
                SemanticInlineRun(text: "质能方程", styles: ["bold"]),
                SemanticInlineRun(text: "：$E = mc^2$。")
            ])
        ]
        ClipboardFixtureReplay.assertMatches(expected: expectedInline, actual: inlineRes.blocks, context: "inline KaTeX TeX annotation [paste]")
        ClipboardFixtureReplay.assertMatches(expected: expectedInline, actual: inlineRes.reloadedBlocks, context: "inline KaTeX TeX annotation [reload]")

        // 2. Display KaTeX with <annotation encoding="application/x-tex"> -> wrapped in $$...$$ as standalone paragraph
        let displayKaTeXHTML = """
        <p>求和公式：</p>
        <span class="katex-display"><span class="katex"><span class="katex-mathml"><math display="block"><semantics><mrow><mo>∑</mo><mi>i</mi></mrow><annotation encoding="application/x-tex">\\sum_{i=1}^{n} i = \\frac{n(n+1)}{2}</annotation></semantics></math></span><span class="katex-html" aria-hidden="true">∑i=n(n+1)/2</span></span></span>
        <p>结束。</p>
        """
        let displayRes = ClipboardFixtureReplay.replay(ClipboardContent(plainText: nil, html: displayKaTeXHTML))
        let expectedDisplay: [SemanticBlock] = [
            .paragraph("求和公式："),
            .paragraph("$$\\sum_{i=1}^{n} i = \\frac{n(n+1)}{2}$$"),
            .paragraph("结束。")
        ]
        ClipboardFixtureReplay.assertMatches(expected: expectedDisplay, actual: displayRes.blocks, context: "display KaTeX TeX annotation [paste]")
        ClipboardFixtureReplay.assertMatches(expected: expectedDisplay, actual: displayRes.reloadedBlocks, context: "display KaTeX TeX annotation [reload]")

        // 3. Existing delimiters in annotation or data-tex/data-latex are NOT doubled
        let existingDelimsHTML = """
        <p>行内 <span class="katex"><span class="katex-mathml"><math><semantics><mrow><mi>a</mi></mrow><annotation encoding="application/x-tex">$a^2 + b^2 = c^2$</annotation></semantics></math></span><span class="katex-html">a2+b2=c2</span></span> 与 <span class="math-inline" data-latex="\\(x + y\\)"><span>x+y</span></span></p>
        <div class="math-display" data-tex="$$E = mc^2$$"><span class="rendered">E = mc²</span></div>
        """
        let existingRes = ClipboardFixtureReplay.replay(ClipboardContent(plainText: nil, html: existingDelimsHTML))
        let expectedExisting: [SemanticBlock] = [
            .paragraph("行内 $a^2 + b^2 = c^2$ 与 \\(x + y\\)"),
            .paragraph("$$E = mc^2$$")
        ]
        ClipboardFixtureReplay.assertMatches(expected: expectedExisting, actual: existingRes.blocks, context: "existing TeX delimiters not doubled [paste]")
        ClipboardFixtureReplay.assertMatches(expected: expectedExisting, actual: existingRes.reloadedBlocks, context: "existing TeX delimiters not doubled [reload]")

        // 4. Author's intentionally repeated identical formulas are NEVER merged
        let repeatedHTML = """
        <p>先写 <span class="katex"><span class="katex-mathml"><math><semantics><mrow><mi>E</mi><mo>=</mo><mi>m</mi><msup><mi>c</mi><mn>2</mn></msup></mrow><annotation encoding="application/x-tex">E=mc^2</annotation></semantics></math></span><span class="katex-html">E=mc2</span></span>，再次强调 <span class="katex"><span class="katex-mathml"><math><semantics><mrow><mi>E</mi><mo>=</mo><mi>m</mi><msup><mi>c</mi><mn>2</mn></msup></mrow><annotation encoding="application/x-tex">E=mc^2</annotation></semantics></math></span><span class="katex-html">E=mc2</span></span>。</p>
        """
        let repeatedRes = ClipboardFixtureReplay.replay(ClipboardContent(plainText: nil, html: repeatedHTML))
        let expectedRepeated: [SemanticBlock] = [
            .paragraph("先写 $E=mc^2$，再次强调 $E=mc^2$。")
        ]
        ClipboardFixtureReplay.assertMatches(expected: expectedRepeated, actual: repeatedRes.blocks, context: "author intentionally repeated formulas preserved [paste]")
        ClipboardFixtureReplay.assertMatches(expected: expectedRepeated, actual: repeatedRes.reloadedBlocks, context: "author intentionally repeated formulas preserved [reload]")
    }

    // MARK: - Slice 3: MathML + Visible Layer Deduplication (Compound Interest, Sub/Sup, Unreliable Fallback)

    @Test("DeepSeek live compound interest MathML + KaTeX visible layer deduplicates to single readable expression with grouped exponent")
    func deepSeekLiveMathCompoundInterestDeduplicatesWithGroupedExponent() throws {
        let (_, result) = try ClipboardFixtureReplay.replayAndVerify(fixtureID: "deepseek-live-math-select")

        let formulaBlocks = result.blocks.filter { $0.plainTextPreview.contains("(1 + r)^n") && $0.plainTextPreview.contains("×") }
        try #require(formulaBlocks.count == 1)
        #expect(formulaBlocks[0] == .paragraph("A = P × (1 + r)^n"))
        // Ensure no duplicated flattened MathML+visible copy remains
        #expect(!result.serializedMarkdown.contains("A=P×(1+r)"))
        #expect(!result.serializedMarkdown.contains("(1 + r^n)"))
    }

    @Test("MathML without TeX annotation preserves subscript, superscript, and grouped compound bases while deduplicating visible layers")
    func mathMLSubscriptAndSuperscriptPreservedAcrossKaTeXAndMathJax() throws {
        let (_, result) = try ClipboardFixtureReplay.replayAndVerify(fixtureID: "formula-mathml-sub-sup")
        #expect(result.blocks.count == 2)
        // Verify both subscript and superscript survive save/reload without becoming italics
        #expect(result.reloadedBlocks[0] == .paragraph("数列第 x_i 项满足 a_(i + 1)^2 = x_i。"))
        #expect(result.reloadedBlocks[1] == .paragraph("A = P(1 + r/k)^(k * t)"))
    }

    @Test("Unreliable or missing MathML falls back to a single visible text copy without fabricating operators")
    func unreliableOrMissingMathMLKeepsSingleVisibleCopyWithoutFabricatingOperators() throws {
        let (_, result) = try ClipboardFixtureReplay.replayAndVerify(fixtureID: "formula-unreliable-fallback")
        #expect(result.blocks.count == 1)
        #expect(!result.serializedMarkdown.contains("parse error"))
        #expect(!result.serializedMarkdown.contains("a * b"))
        #expect(!result.serializedMarkdown.contains("a^b"))
    }

    // MARK: - Slice 4: Recovery Precision, Fallback Boundaries & Counterexample Guards

    @Test("Prices, escaped dollars, unclosed delimiters, inline code, code blocks, and unsafe HTML never trigger formula fallback")
    func counterexampleGuardsPreserveRichHTMLAndSanitization() throws {
        let (_, result) = try ClipboardFixtureReplay.replayAndVerify(fixtureID: "formula-guards-prices-and-code")
        #expect(result.blocks.count == 3)
        #expect(!result.serializedMarkdown.contains("alert("))
        #expect(!result.serializedMarkdown.contains("javascript:"))
        #expect(result.serializedMarkdown.contains("https://leaf.app/pricing"))
    }

    @Test("Unrelated plainText with formulas never overwrites rich HTML and complete HTML is never duplicated")
    func unrelatedPlainTextAndCompleteHTMLAreUntouched() {
        // 1. Unrelated plainText (even much longer and full of formulas) must NEVER overwrite rich HTML
        let unrelatedResult = ClipboardFixtureReplay.replay(
            ClipboardContent(
                plainText: "完全不同的长文本内容 $E=mc^2$ 以及第二个公式 $a^2 + b^2 = c^2$ 和 $$\\int_0^1 x dx$$",
                html: "<p><strong>保留这段富文本</strong>，含 <a href=\"https://leaf.app\">安全链接</a>。</p>"
            )
        )
        let expectedUnrelated: [SemanticBlock] = [
            .paragraph(runs: [
                SemanticInlineRun(text: "保留这段富文本", styles: ["bold"]),
                SemanticInlineRun(text: "，含 "),
                SemanticInlineRun(text: "安全链接", link: "https://leaf.app"),
                SemanticInlineRun(text: "。")
            ])
        ]
        ClipboardFixtureReplay.assertMatches(expected: expectedUnrelated, actual: unrelatedResult.blocks, context: "unrelated plainText must not overwrite HTML [paste]")
        ClipboardFixtureReplay.assertMatches(expected: expectedUnrelated, actual: unrelatedResult.reloadedBlocks, context: "unrelated plainText must not overwrite HTML [reload]")

        // 2. Complete HTML already containing the formula keeps link & bold without duplicating
        let completeResult = ClipboardFixtureReplay.replay(
            ClipboardContent(
                plainText: "**方程**：$E=mc^2$ 见 推导",
                html: "<p><strong>方程</strong>：$E=mc^2$ 见 <a href=\"https://leaf.app/proof\">推导</a></p>"
            )
        )
        let expectedComplete: [SemanticBlock] = [
            .paragraph(runs: [
                SemanticInlineRun(text: "方程", styles: ["bold"]),
                SemanticInlineRun(text: "：$E=mc^2$ 见 "),
                SemanticInlineRun(text: "推导", link: "https://leaf.app/proof")
            ])
        ]
        ClipboardFixtureReplay.assertMatches(expected: expectedComplete, actual: completeResult.blocks, context: "complete HTML not duplicated [paste]")
        ClipboardFixtureReplay.assertMatches(expected: expectedComplete, actual: completeResult.reloadedBlocks, context: "complete HTML not duplicated [reload]")

        // 3. Shell variables in prose (`$HOME/$USER`) never trigger formula fallback even when HTML drops nothing
        let shellVarResult = ClipboardFixtureReplay.replay(
            ClipboardContent(
                plainText: "**路径**为 $HOME/$USER 结束",
                html: "<p><strong>路径</strong>为 结束</p>"
            )
        )
        let expectedShellVar: [SemanticBlock] = [
            .paragraph(runs: [
                SemanticInlineRun(text: "路径", styles: ["bold"]),
                SemanticInlineRun(text: "为 结束")
            ])
        ]
        ClipboardFixtureReplay.assertMatches(expected: expectedShellVar, actual: shellVarResult.blocks, context: "shell variables never trigger formula recovery")
    }

    @Test("Surgical local repair preserves links, bold, repeated missing formulas, display formula blocks, and whole-paragraph fallback")
    func surgicalLocalRepairDisplayInsertionAndWholeParagraphFallback() {
        // 1. Mid-paragraph surgical splice preserving bold, link, and LaTeX underscores/asterisks
        let midResult = ClipboardFixtureReplay.replay(
            ClipboardContent(
                plainText: "由 **牛顿** 与 相对论 可知，$a_{i+1} = b_i * c_i$ 当条件成立时有效。",
                html: "<p>由 <strong>牛顿</strong> 与 <a href=\"https://leaf.app\">相对论</a> 可知， 当条件成立时有效。</p>"
            )
        )
        let expectedMid: [SemanticBlock] = [
            .paragraph(runs: [
                SemanticInlineRun(text: "由 "),
                SemanticInlineRun(text: "牛顿", styles: ["bold"]),
                SemanticInlineRun(text: " 与 "),
                SemanticInlineRun(text: "相对论", link: "https://leaf.app"),
                SemanticInlineRun(text: " 可知，$a_{i+1} = b_i * c_i$ 当条件成立时有效。")
            ])
        ]
        ClipboardFixtureReplay.assertMatches(expected: expectedMid, actual: midResult.blocks, context: "mid-paragraph surgical splice [paste]")
        ClipboardFixtureReplay.assertMatches(expected: expectedMid, actual: midResult.reloadedBlocks, context: "mid-paragraph surgical splice [reload]")

        // 2. Standalone display formula omitted between two rich HTML paragraphs
        let displayInsertResult = ClipboardFixtureReplay.replay(
            ClipboardContent(
                plainText: "**前提**如下：\n\n$$E = mc^2$$\n\n由此得证。",
                html: "<p><strong>前提</strong>如下：</p><p>由此得证。</p>"
            )
        )
        let expectedDisplayInsert: [SemanticBlock] = [
            .paragraph(runs: [
                SemanticInlineRun(text: "前提", styles: ["bold"]),
                SemanticInlineRun(text: "如下：")
            ]),
            .paragraph("$$E = mc^2$$"),
            .paragraph("由此得证。")
        ]
        ClipboardFixtureReplay.assertMatches(expected: expectedDisplayInsert, actual: displayInsertResult.blocks, context: "standalone display formula insertion [paste]")
        ClipboardFixtureReplay.assertMatches(expected: expectedDisplayInsert, actual: displayInsertResult.reloadedBlocks, context: "standalone display formula insertion [reload]")

        // 3. Author intentionally repeated missing formulas both recovered at exact positions
        let repeatedMissingResult = ClipboardFixtureReplay.replay(
            ClipboardContent(
                plainText: "**公式一**：$E=mc^2$ 与 **公式二**：$E=mc^2$ 相同。",
                html: "<p><strong>公式一</strong>： 与 <strong>公式二</strong>： 相同。</p>"
            )
        )
        let expectedRepeatedMissing: [SemanticBlock] = [
            .paragraph(runs: [
                SemanticInlineRun(text: "公式一", styles: ["bold"]),
                SemanticInlineRun(text: "：$E=mc^2$ 与 "),
                SemanticInlineRun(text: "公式二", styles: ["bold"]),
                SemanticInlineRun(text: "：$E=mc^2$ 相同。")
            ])
        ]
        ClipboardFixtureReplay.assertMatches(expected: expectedRepeatedMissing, actual: repeatedMissingResult.blocks, context: "repeated missing formulas both recovered [paste]")
        ClipboardFixtureReplay.assertMatches(expected: expectedRepeatedMissing, actual: repeatedMissingResult.reloadedBlocks, context: "repeated missing formulas both recovered [reload]")

        // 4. Whole-document fallback when HTML collapsed structure around a display formula (and unsafe links sanitized)
        let collapsedResult = ClipboardFixtureReplay.replay(
            ClipboardContent(
                plainText: "**前文**\n\n$$E = mc^2$$\n\n[安全](https://leaf.app) [危险](javascript:alert(1))",
                html: "<p><strong>前文</strong> 安全 危险</p>"
            )
        )
        let expectedCollapsed: [SemanticBlock] = [
            .paragraph(runs: [SemanticInlineRun(text: "前文", styles: ["bold"])]),
            .paragraph("$$E = mc^2$$"),
            .paragraph(runs: [
                SemanticInlineRun(text: "安全", link: "https://leaf.app"),
                SemanticInlineRun(text: " 危险")
            ])
        ]
        ClipboardFixtureReplay.assertMatches(expected: expectedCollapsed, actual: collapsedResult.blocks, context: "whole-document fallback with unsafe link sanitization [paste]")
        ClipboardFixtureReplay.assertMatches(expected: expectedCollapsed, actual: collapsedResult.reloadedBlocks, context: "whole-document fallback with unsafe link sanitization [reload]")
        #expect(!collapsedResult.serializedMarkdown.contains("javascript:"))

        // 5. HTML whitelist + dangerous URL filtering preserved during local surgical recovery
        let xssRecoveryResult = ClipboardFixtureReplay.replay(
            ClipboardContent(
                plainText: "**公式** 点我 $E=mc^2$",
                html: "<p><strong>公式</strong> <script>alert(1)</script><a href=\"javascript:evil()\">点我</a></p>"
            )
        )
        let expectedXSSRecovery: [SemanticBlock] = [
            .paragraph(runs: [
                SemanticInlineRun(text: "公式", styles: ["bold"]),
                SemanticInlineRun(text: " 点我 $E=mc^2$")
            ])
        ]
        ClipboardFixtureReplay.assertMatches(expected: expectedXSSRecovery, actual: xssRecoveryResult.blocks, context: "sanitization kept intact during formula recovery [paste]")
        ClipboardFixtureReplay.assertMatches(expected: expectedXSSRecovery, actual: xssRecoveryResult.reloadedBlocks, context: "sanitization kept intact during formula recovery [reload]")
        #expect(!xssRecoveryResult.serializedMarkdown.contains("javascript:"))
        #expect(!xssRecoveryResult.serializedMarkdown.contains("alert("))
    }

    // MARK: - Review Regressions: MediaWiki Hidden MathML, Present Display Formula, Single-Letter Recovery, Rich Guard & LaTeX Delimiters

    @Test("MediaWiki and MathJax math subtrees hidden via display:none retain TeX annotations while non-math display:none controls stay dropped")
    func mediaWikiAndMathJaxHiddenMathMLRetainsTeXAnnotations() {
        let mediaWikiHTML = """
        <p><strong>质能方程</strong> <span style="display: none">hidden-secret</span><span class="mwe-math-element"><span class="mwe-math-mathml-inline mwe-math-mathml-a11y" style="display: none;"><math xmlns="http://www.w3.org/1998/Math/MathML"><semantics><mrow><mi>E</mi><mo>=</mo><mi>m</mi><msup><mi>c</mi><mn>2</mn></msup></mrow><annotation encoding="application/x-tex">E = mc^2</annotation></semantics></math></span><img src="https://wikimedia.org/api/rest_v1/media/math/render/svg/abc" class="mwe-math-fallback-image-inline" aria-hidden="true" alt="E = mc^2"></span>。</p>
        <div class="mwe-math-element"><span class="mwe-math-mathml-display" style="display: none;"><math display="block"><semantics><mrow><mo>∫</mo><msup><mi>x</mi><mn>2</mn></msup></mrow><annotation encoding="application/x-tex">\\int_0^1 x^2 \\, dx = \\frac{1}{3}</annotation></semantics></math></span><img src="https://wikimedia.org/api/rest_v1/media/math/render/svg/def" class="mwe-math-fallback-image-display" aria-hidden="true" alt="integral"></div>
        <p>勾股定理：<mjx-container class="MathJax"><mjx-math aria-hidden="true">a2+b2=c2</mjx-math><mjx-assistive-mml style="display: none;"><math><semantics><mrow><msup><mi>a</mi><mn>2</mn></msup><mo>+</mo><msup><mi>b</mi><mn>2</mn></msup><mo>=</mo><msup><mi>c</mi><mn>2</mn></msup></mrow><annotation encoding="application/x-tex">a^2 + b^2 = c^2</annotation></semantics></math></mjx-assistive-mml></mjx-container>。</p>
        """

        let result = ClipboardFixtureReplay.replay(ClipboardContent(plainText: nil, html: mediaWikiHTML))
        let expected: [SemanticBlock] = [
            .paragraph(runs: [
                SemanticInlineRun(text: "质能方程", styles: ["bold"]),
                SemanticInlineRun(text: " $E = mc^2$。")
            ]),
            .paragraph("$$\\int_0^1 x^2 \\, dx = \\frac{1}{3}$$"),
            .paragraph("勾股定理：$a^2 + b^2 = c^2$。")
        ]
        ClipboardFixtureReplay.assertMatches(expected: expected, actual: result.blocks, context: "mediawiki-and-mathjax-hidden-mathml [paste]")
        ClipboardFixtureReplay.assertMatches(expected: expected, actual: result.reloadedBlocks, context: "mediawiki-and-mathjax-hidden-mathml [reload]")
        #expect(!result.serializedMarkdown.contains("hidden-secret"))
    }

    @Test("present display formula block in HTML does not break recovery of a later missing inline formula")
    func presentDisplayFormulaDoesNotBreakLaterMissingInlineFormula() {
        let html = """
        <p><strong>定义</strong>如下：</p>
        <span class="katex-display"><span class="katex"><span class="katex-mathml"><math display="block"><semantics><mrow><mi>a</mi><mo>+</mo><mi>b</mi><mo>=</mo><mi>c</mi></mrow><annotation encoding="application/x-tex">a + b = c</annotation></semantics></math></span><span class="katex-html" aria-hidden="true">a+b=c</span></span></span>
        <p><strong>结论</strong>见 <a href="https://leaf.app/theorem">定理</a>：</p>
        """
        let plainText = """
        **定义**如下：

        $$a + b = c$$

        **结论**见 定理：$E=mc^2$
        """

        let result = ClipboardFixtureReplay.replay(ClipboardContent(plainText: plainText, html: html))
        let expected: [SemanticBlock] = [
            .paragraph(runs: [
                SemanticInlineRun(text: "定义", styles: ["bold"]),
                SemanticInlineRun(text: "如下：")
            ]),
            .paragraph("$$a + b = c$$"),
            .paragraph(runs: [
                SemanticInlineRun(text: "结论", styles: ["bold"]),
                SemanticInlineRun(text: "见 "),
                SemanticInlineRun(text: "定理", link: "https://leaf.app/theorem"),
                SemanticInlineRun(text: "：$E=mc^2$")
            ])
        ]
        ClipboardFixtureReplay.assertMatches(expected: expected, actual: result.blocks, context: "present-display-formula-then-missing-inline [paste]")
        ClipboardFixtureReplay.assertMatches(expected: expected, actual: result.reloadedBlocks, context: "present-display-formula-then-missing-inline [reload]")
    }

    @Test("single-letter formulas like $n$ and $x$ are recovered even when those letters appear in prose words like count or next")
    func singleLetterFormulasRecoveredDespiteMatchingProseSubstrings() {
        // 1. `<p><strong>count</strong></p>` + `**count** $n$` recovers `$n$` while preserving bold "count"
        let countResult = ClipboardFixtureReplay.replay(
            ClipboardContent(
                plainText: "**count** $n$",
                html: "<p><strong>count</strong></p>"
            )
        )
        let expectedCount: [SemanticBlock] = [
            .paragraph(runs: [
                SemanticInlineRun(text: "count", styles: ["bold"]),
                SemanticInlineRun(text: " $n$")
            ])
        ]
        ClipboardFixtureReplay.assertMatches(expected: expectedCount, actual: countResult.blocks, context: "single-letter-n-with-count [paste]")
        ClipboardFixtureReplay.assertMatches(expected: expectedCount, actual: countResult.reloadedBlocks, context: "single-letter-n-with-count [reload]")

        // 2. `<p><strong>next</strong> step</p>` + `**next** step $x$` recovers `$x$`
        let nextResult = ClipboardFixtureReplay.replay(
            ClipboardContent(
                plainText: "**next** step $x$",
                html: "<p><strong>next</strong> step</p>"
            )
        )
        let expectedNext: [SemanticBlock] = [
            .paragraph(runs: [
                SemanticInlineRun(text: "next", styles: ["bold"]),
                SemanticInlineRun(text: " step $x$")
            ])
        ]
        ClipboardFixtureReplay.assertMatches(expected: expectedNext, actual: nextResult.blocks, context: "single-letter-x-with-next [paste]")

        // 3. Standalone missing `$$n$$` before `<p>next step</p>` is inserted instead of falsely matching 'n' inside "next"
        let displayNResult = ClipboardFixtureReplay.replay(
            ClipboardContent(
                plainText: "**count**\n\n$$n$$\n\nnext step",
                html: "<p><strong>count</strong></p><p>next step</p>"
            )
        )
        let expectedDisplayN: [SemanticBlock] = [
            .paragraph(runs: [SemanticInlineRun(text: "count", styles: ["bold"])]),
            .paragraph("$$n$$"),
            .paragraph("next step")
        ]
        ClipboardFixtureReplay.assertMatches(expected: expectedDisplayN, actual: displayNResult.blocks, context: "standalone-display-n-before-next-step [paste]")

        // 4. Negative control: when HTML already has `$n$` (or rendered standalone `n`), it is NOT duplicated
        let alreadyPresentResult = ClipboardFixtureReplay.replay(
            ClipboardContent(
                plainText: "**count** $n$",
                html: "<p><strong>count</strong> $n$</p>"
            )
        )
        ClipboardFixtureReplay.assertMatches(expected: expectedCount, actual: alreadyPresentResult.blocks, context: "single-letter-n-already-present-not-duplicated")

        let mathMLPresentResult = ClipboardFixtureReplay.replay(
            ClipboardContent(
                plainText: "**count** $n$",
                html: "<p><strong>count</strong> <math><mi>n</mi></math></p>"
            )
        )
        ClipboardFixtureReplay.assertMatches(
            expected: [
                .paragraph(runs: [
                    SemanticInlineRun(text: "count", styles: ["bold"]),
                    SemanticInlineRun(text: " n")
                ])
            ],
            actual: mathMLPresentResult.blocks,
            context: "single-letter-n-mathml-already-present-not-duplicated"
        )
    }

    @Test("whole-document fallback does not overwrite intact rich HTML tables, links, code blocks, headings, lists, or blockquotes")
    func wholeDocumentFallbackProtectsIntactRichHTMLStructures() {
        // 1. Multi-block HTML with intact link + table vs plainText that flattens table and injects display formula
        let tableAndLinkHTML = """
        <p><strong>概要</strong> 见 <a href="https://leaf.app/spec">文档</a></p>
        <table>
          <thead><tr><th>项</th><th>值</th></tr></thead>
          <tbody><tr><td>Alpha</td><td>1</td></tr></tbody>
        </table>
        """
        let flattenedTablePlain = """
        **概要**

        $$E = mc^2$$

        见 文档
        项 值
        Alpha 1
        """
        let tableResult = ClipboardFixtureReplay.replay(
            ClipboardContent(plainText: flattenedTablePlain, html: tableAndLinkHTML)
        )
        let expectedTableBlocks: [SemanticBlock] = [
            .paragraph(runs: [
                SemanticInlineRun(text: "概要", styles: ["bold"]),
                SemanticInlineRun(text: " 见 "),
                SemanticInlineRun(text: "文档", link: "https://leaf.app/spec")
            ]),
            .table(SemanticTableData(
                alignments: [.left, .left],
                headers: [[SemanticInlineRun(text: "项")], [SemanticInlineRun(text: "值")]],
                rows: [[[SemanticInlineRun(text: "Alpha")], [SemanticInlineRun(text: "1")]]]
            ))
        ]
        ClipboardFixtureReplay.assertMatches(
            expected: expectedTableBlocks,
            actual: tableResult.blocks,
            context: "rich-html-table-and-link-protected-from-whole-doc-fallback"
        )

        // 2. Multi-paragraph HTML with an intact link whose destination is absent from plainText
        let linkOnlyHTML = """
        <p><strong>前文</strong> 见 <a href="https://leaf.app/docs">手册</a></p>
        """
        let splitPlainWithoutLink = """
        **前文**

        $$E = mc^2$$

        见 手册
        """
        let linkResult = ClipboardFixtureReplay.replay(
            ClipboardContent(plainText: splitPlainWithoutLink, html: linkOnlyHTML)
        )
        let expectedLinkBlocks: [SemanticBlock] = [
            .paragraph(runs: [
                SemanticInlineRun(text: "前文", styles: ["bold"]),
                SemanticInlineRun(text: " 见 "),
                SemanticInlineRun(text: "手册", link: "https://leaf.app/docs")
            ])
        ]
        ClipboardFixtureReplay.assertMatches(
            expected: expectedLinkBlocks,
            actual: linkResult.blocks,
            context: "rich-html-link-protected-from-whole-doc-fallback"
        )
    }

    @Test("plain-text formula recovery recognizes paired \\(...\\) and \\[...\\] while respecting code, escape, empty, and unclosed guards")
    func latexParenAndBracketDelimitersRecoveredWithGuards() {
        // 1. Inline `\(...\)` recovery preserving bold HTML formatting
        let inlineLatexResult = ClipboardFixtureReplay.replay(
            ClipboardContent(
                plainText: "**质能方程**：\\(E = mc^2\\) 成立。",
                html: "<p><strong>质能方程</strong>： 成立。</p>"
            )
        )
        let expectedInline: [SemanticBlock] = [
            .paragraph(runs: [
                SemanticInlineRun(text: "质能方程", styles: ["bold"]),
                SemanticInlineRun(text: "：\\(E = mc^2\\) 成立。")
            ])
        ]
        ClipboardFixtureReplay.assertMatches(expected: expectedInline, actual: inlineLatexResult.blocks, context: "latex-inline-paren-recovery [paste]")
        ClipboardFixtureReplay.assertMatches(expected: expectedInline, actual: inlineLatexResult.reloadedBlocks, context: "latex-inline-paren-recovery [reload]")

        // 2. Display `\[...\]` recovery between rich HTML paragraphs
        let displayLatexResult = ClipboardFixtureReplay.replay(
            ClipboardContent(
                plainText: "**积分**如下：\n\n\\[\\int_0^1 x^2 \\, dx = \\frac{1}{3}\\]\n\n见 推导。",
                html: "<p><strong>积分</strong>如下：</p><p>见 <a href=\"https://leaf.app/calc\">推导</a>。</p>"
            )
        )
        let expectedDisplay: [SemanticBlock] = [
            .paragraph(runs: [
                SemanticInlineRun(text: "积分", styles: ["bold"]),
                SemanticInlineRun(text: "如下：")
            ]),
            .paragraph("\\[\\int_0^1 x^2 \\, dx = \\frac{1}{3}\\]"),
            .paragraph(runs: [
                SemanticInlineRun(text: "见 "),
                SemanticInlineRun(text: "推导", link: "https://leaf.app/calc"),
                SemanticInlineRun(text: "。")
            ])
        ]
        ClipboardFixtureReplay.assertMatches(expected: expectedDisplay, actual: displayLatexResult.blocks, context: "latex-display-bracket-recovery [paste]")
        ClipboardFixtureReplay.assertMatches(expected: expectedDisplay, actual: displayLatexResult.reloadedBlocks, context: "latex-display-bracket-recovery [reload]")

        // 3. Guards: inline code, fenced code, escaped `\\(`/`\\[`, empty `\(\)`/`\[ \]`, and unclosed `\(`/`\[` must NOT trigger recovery
        let guardedCases: [(name: String, plain: String, html: String, expected: [SemanticBlock])] = [
            (
                "inline-code-latex-guard",
                "**示例** `\\(x + y\\)`",
                "<p><strong>示例</strong></p>",
                [.paragraph(runs: [SemanticInlineRun(text: "示例", styles: ["bold"])])]
            ),
            (
                "fenced-code-latex-guard",
                "**代码**\n\n```tex\n\\[a + b\\]\n```",
                "<p><strong>代码</strong></p>",
                [.paragraph(runs: [SemanticInlineRun(text: "代码", styles: ["bold"])])]
            ),
            (
                "escaped-latex-guard",
                "**转义** \\\\(x + y\\\\) 与 \\\\[a + b\\\\]",
                "<p><strong>转义</strong> 与</p>",
                [.paragraph(runs: [SemanticInlineRun(text: "转义", styles: ["bold"]), SemanticInlineRun(text: " 与")])]
            ),
            (
                "empty-and-unclosed-latex-guard",
                "**边界** \\(\\) \\[   \\] \\(unclosed \\[also unclosed",
                "<p><strong>边界</strong></p>",
                [.paragraph(runs: [SemanticInlineRun(text: "边界", styles: ["bold"])])]
            )
        ]

        for guardCase in guardedCases {
            let res = ClipboardFixtureReplay.replay(
                ClipboardContent(plainText: guardCase.plain, html: guardCase.html)
            )
            ClipboardFixtureReplay.assertMatches(
                expected: guardCase.expected,
                actual: res.blocks,
                context: guardCase.name
            )
        }
    }
}
