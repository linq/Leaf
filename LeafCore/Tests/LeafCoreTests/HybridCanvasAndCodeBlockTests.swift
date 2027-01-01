import Foundation
import Testing
@testable import LeafCore

@Suite("Hybrid Canvas Split/Merge, Thematic Break, and Fenced Code Block")
struct HybridCanvasAndCodeBlockTests {
    @Test("long paragraphs split at block boundaries and typing keeps segment identity stable")
    func longParagraphSegments() throws {
        let session = EditorSession()
        let paragraph = String(repeating: "文😀", count: 220)
        let original = (1...12).map { "Paragraph \($0). \(paragraph)" }.joined(separator: "\n\n") + "\n"
        session.load(markdown: original)

        func segments() -> [FlowSegment] {
            session.canvasProjection.items.compactMap {
                guard case .flowSegment(let segment) = $0 else { return nil }
                return segment
            }
        }
        let before = segments()
        #expect(before.count > 1)
        #expect(before.flatMap(\.blocks) == session.blocks)
        #expect(session.serializeMarkdown() == original)

        let first = try #require(session.blocks.first)
        let start = DocumentPosition(blockID: first.id, utf16Offset: 0)
        let insertion = String(repeating: "x", count: 2_600)
        let caret = session.replaceText(in: .collapsed(at: start), with: insertion)
        #expect(segments().map(\.id) == before.map(\.id))
        #expect(segments().map { $0.blocks.map(\.id) } == before.map { $0.blocks.map(\.id) })
        #expect(session.serializeMarkdown() == insertion + original)

        _ = session.insertParagraphBreak(at: caret)
        #expect(segments().flatMap(\.blocks) == session.blocks)
        #expect(segments().first?.blocks.count == 1)
        #expect(session.undo())
        #expect(session.undo())
        #expect(segments() == before)
        #expect(session.serializeMarkdown() == original)
    }

    @Test("loading Markdown with thematic breaks and fenced code blocks projects interleaved Flow Segments and Heavy Blocks while preserving untouched bytes")
    func loadProjectsInterleavedFlowSegmentsAndHeavyBlocks() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = """
        # Title

        Intro paragraph.

        ***

        Middle paragraph.

        ```swift
        let answer = 42
        ```

        Outro paragraph.
        """ + "\n"

        session.load(markdown: original)

        #expect(session.hasDirtyBlocks == false)
        #expect(session.blocks.count == 6)
        #expect(session.blocks[2].kind == .thematicBreak)
        #expect(session.blocks[2].isDirty == false)
        #expect(session.blocks[4].kind == .codeBlock(language: "swift"))
        #expect(session.blocks[4].plainText == "let answer = 42")
        #expect(session.blocks[4].isDirty == false)

        let items = session.canvasProjection.items
        #expect(items.count == 5)

        if case .flowSegment(let seg0) = items[0] {
            #expect(seg0.blocks.map(\.plainText) == ["Title", "Intro paragraph."])
        } else {
            Issue.record("Expected FlowSegment at index 0")
        }

        if case .heavyBlock(let hrBlock) = items[1] {
            #expect(hrBlock.kind == .thematicBreak)
        } else {
            Issue.record("Expected thematic break Heavy Block at index 1")
        }

        if case .flowSegment(let seg1) = items[2] {
            #expect(seg1.blocks.map(\.plainText) == ["Middle paragraph."])
        } else {
            Issue.record("Expected FlowSegment at index 2")
        }

        if case .heavyBlock(let codeBlock) = items[3] {
            #expect(codeBlock.kind == .codeBlock(language: "swift"))
            #expect(codeBlock.plainText == "let answer = 42")
        } else {
            Issue.record("Expected code block Heavy Block at index 3")
        }

        if case .flowSegment(let seg2) = items[4] {
            #expect(seg2.blocks.map(\.plainText) == ["Outro paragraph."])
        } else {
            Issue.record("Expected FlowSegment at index 4")
        }

        // Untouched document (including `***` divider) serializes byte-for-byte identically.
        #expect(session.serializeMarkdown() == original)
    }

    @Test("typing --- and Enter splits a Flow Segment into upper Flow, thematic break Heavy Block, and lower Flow, and deleting it merges back")
    func thematicBreakSplitAndMergePreservesUntouchedSiblings() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = "#   Top  ###\n\nMiddle line\n\nBottom *kept*\n"
        session.load(markdown: original)

        #expect(session.canvasProjection.items.count == 1)
        let originalSegmentID = session.canvasProjection.items[0].id
        let middleID = session.blocks[1].id

        // Replace middle paragraph text with `---` and press Enter
        let afterType = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: middleID, utf16Offset: 0),
                focus: DocumentPosition(blockID: middleID, utf16Offset: 11)
            ),
            with: "---"
        )
        let hrCaret = session.insertParagraphBreak(at: afterType)

        let splitItems = session.canvasProjection.items
        #expect(splitItems.count == 3)

        // Upper Flow Segment keeps original segment ID for smooth view reuse
        if case .flowSegment(let topSeg) = splitItems[0] {
            #expect(topSeg.id == originalSegmentID)
            #expect(topSeg.blocks.map(\.plainText) == ["Top"])
        } else {
            Issue.record("Expected upper FlowSegment")
        }

        // Middle item is the new thematic break Heavy Block, and focus landed directly on it
        guard case .heavyBlock(let hrBlock) = splitItems[1] else {
            Issue.record("Expected thematic break Heavy Block")
            return
        }
        #expect(hrBlock.kind == .thematicBreak)
        #expect(hrBlock.isDirty == true)
        #expect(hrCaret == DocumentPosition(blockID: hrBlock.id, utf16Offset: 0))
        #expect(session.selection == .collapsed(at: hrCaret))

        // Lower Flow Segment gets a distinct new segment ID
        if case .flowSegment(let bottomSeg) = splitItems[2] {
            #expect(bottomSeg.id != originalSegmentID)
            #expect(bottomSeg.blocks.map(\.plainText) == ["Bottom kept"])
        } else {
            Issue.record("Expected lower FlowSegment")
        }

        // Untouched top and bottom blocks preserve exact original Markdown bytes
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[2].isDirty == false)
        #expect(session.serializeMarkdown() == "#   Top  ###\n\n---\n\nBottom *kept*\n")

        // Deleting the thematic break merges upper and lower Flow Segments back into one
        let afterDelete = session.deleteHeavyBlock(at: hrBlock.id)
        #expect(session.canvasProjection.items.count == 1)
        if case .flowSegment(let mergedSeg) = session.canvasProjection.items[0] {
            #expect(mergedSeg.id == originalSegmentID)
            #expect(mergedSeg.blocks.map(\.plainText) == ["Top", "Bottom kept"])
        } else {
            Issue.record("Expected merged single FlowSegment")
        }
        #expect(afterDelete == DocumentPosition(blockID: session.blocks[0].id, utf16Offset: 3))
        #expect(session.serializeMarkdown() == "#   Top  ###\n\nBottom *kept*\n")
    }

    @Test("typing fenced code block trigger splits Flow Segment, supports code editing, language switching, Cmd+Enter exit, and empty backspace merge")
    func fencedCodeBlockLifecycleAndDirtySerialization() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = "Before **kept**\n\nplaceholder\n\nAfter *kept*\n"
        session.load(markdown: original)

        let originalSegmentID = session.canvasProjection.items[0].id
        let midID = session.blocks[1].id

        // IME composing must suppress ```swift trigger
        session.setComposing(true)
        let imePos = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: midID, utf16Offset: 0),
                focus: DocumentPosition(blockID: midID, utf16Offset: 11)
            ),
            with: "```swift"
        )
        let duringIME = session.insertParagraphBreak(at: imePos)
        #expect(session.canvasProjection.items.count == 1)
        #expect(session.blocks[1].kind == .paragraph)
        // Undo the extra empty paragraph created during composing by reloading clean state
        _ = duringIME

        session.load(markdown: original)
        let cleanSegID = session.canvasProjection.items[0].id
        let targetID = session.blocks[1].id
        let fenceEnd = session.replaceText(
            in: DocumentSelection(
                anchor: DocumentPosition(blockID: targetID, utf16Offset: 0),
                focus: DocumentPosition(blockID: targetID, utf16Offset: 11)
            ),
            with: "```swift"
        )
        let codeCaret = session.insertParagraphBreak(at: fenceEnd)

        #expect(session.canvasProjection.items.count == 3)
        guard case .heavyBlock(let codeBlock) = session.canvasProjection.items[1] else {
            Issue.record("Expected code block Heavy Block")
            return
        }
        #expect(codeBlock.kind == .codeBlock(language: "swift"))
        #expect(codeBlock.plainText == "")
        #expect(codeCaret == DocumentPosition(blockID: codeBlock.id, utf16Offset: 0))
        #expect(session.selection == .collapsed(at: codeCaret))

        // Editing code block preserves literal Markdown characters and newlines without triggering input rules
        session.updateCodeBlock(at: codeBlock.id, code: "# not a heading\nlet s = \"```\"\n")
        session.setCodeBlockLanguage("markdown", at: codeBlock.id)
        #expect(session.blocks[1].kind == .codeBlock(language: "markdown"))
        #expect(session.blocks[1].plainText == "# not a heading\nlet s = \"```\"\n")

        // Code containing ``` must serialize with a 4-backtick fence while untouched siblings remain verbatim
        let serialized = session.serializeMarkdown()
        #expect(serialized.hasPrefix("Before **kept**\n\n````markdown\n# not a heading\nlet s = \"```\"\n\n````\n\nAfter *kept*\n"))
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[2].isDirty == false)

        // Non-empty code block backspace at offset 0 must NOT delete the block
        let stayPos = session.deleteBackward(at: DocumentPosition(blockID: codeBlock.id, utf16Offset: 0))
        #expect(stayPos == DocumentPosition(blockID: codeBlock.id, utf16Offset: 0))
        #expect(session.canvasProjection.items.count == 3)

        // Cmd+Enter (exitHeavyBlockBelow) inserts a fresh paragraph directly below the code block
        let exitCaret = session.exitHeavyBlockBelow(at: codeBlock.id)
        #expect(session.blocks.count == 4)
        #expect(session.blocks[2].kind == .paragraph)
        #expect(session.blocks[2].plainText == "")
        #expect(exitCaret == DocumentPosition(blockID: session.blocks[2].id, utf16Offset: 0))
        #expect(session.selection == .collapsed(at: exitCaret))

        // Clearing code block and pressing backspace at offset 0 deletes it and merges adjacent Flow Segments
        session.updateCodeBlock(at: codeBlock.id, code: "")
        let mergedCaret = session.deleteBackward(at: DocumentPosition(blockID: codeBlock.id, utf16Offset: 0))
        #expect(session.canvasProjection.items.count == 1)
        if case .flowSegment(let mergedSeg) = session.canvasProjection.items[0] {
            #expect(mergedSeg.id == cleanSegID)
            #expect(mergedSeg.blocks.count == 3)
        } else {
            Issue.record("Expected single merged FlowSegment after deleting empty code block")
        }
        #expect(mergedCaret == DocumentPosition(blockID: session.blocks[0].id, utf16Offset: ("Before kept" as NSString).length))
        _ = originalSegmentID
    }

    @Test("deleting the only Heavy Block in a document leaves a clean editable empty paragraph and backspace after HR removes it safely")
    func deletingOnlyHeavyBlockAndBackspaceAfterHeavyBlock() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "```py\n```")
        #expect(session.canvasProjection.items.count == 1)
        let onlyCodeID = session.blocks[0].id

        let caret = session.deleteBackward(at: DocumentPosition(blockID: onlyCodeID, utf16Offset: 0))
        #expect(session.blocks.count == 1)
        #expect(session.blocks[0].kind == .paragraph)
        #expect(session.blocks[0].plainText == "")
        #expect(caret == DocumentPosition(blockID: session.blocks[0].id, utf16Offset: 0))
        #expect(session.canvasProjection.items.count == 1)

        // Backspace at offset 0 of paragraph right after thematic break deletes HR and merges segments
        session.load(markdown: "Top\n\n---\n\nBottom\n")
        #expect(session.canvasProjection.items.count == 3)
        let bottomID = session.blocks[2].id
        let afterHRBackspace = session.deleteBackward(at: DocumentPosition(blockID: bottomID, utf16Offset: 0))
        #expect(session.canvasProjection.items.count == 1)
        #expect(session.blocks.map(\.plainText) == ["Top", "Bottom"])
        #expect(afterHRBackspace == DocumentPosition(blockID: bottomID, utf16Offset: 0))

        // Backspace at offset 0 of paragraph right after code block moves focus to end of code block without corrupting code
        session.load(markdown: "```swift\nlet a = 1\n```\n\nBelow\n")
        let codeID = session.blocks[0].id
        let belowID = session.blocks[1].id
        let focusCodeEnd = session.deleteBackward(at: DocumentPosition(blockID: belowID, utf16Offset: 0))
        #expect(session.blocks.count == 2)
        #expect(session.blocks[0].plainText == "let a = 1")
        #expect(session.blocks[1].plainText == "Below")
        #expect(focusCodeEnd == DocumentPosition(blockID: codeID, utf16Offset: 9))
    }

    @Test("pure Swift lexical highlighter produces valid UTF-16 highlight spans across all supported languages")
    func syntaxHighlighterCoversAllSupportedLanguagesWithValidUTF16Spans() {
        let session = EditorSession(assetStore: InMemoryAssetStore())

        let samples: [(lang: String, code: String, expectedTokens: [(String, SyntaxTokenKind)])] = [
            ("swift", "@MainActor func greet() -> String { // 中文🌿\n    let n = 42\n    return \"hi\"\n}", [
                ("@MainActor", .attribute), ("func", .keyword), ("String", .type), ("// 中文🌿", .comment), ("42", .number), ("\"hi\"", .string)
            ]),
            ("python", "@dataclass\ndef run(x: int):\n    # note\n    return 'ok' if x > 3.14 else None", [
                ("@dataclass", .attribute), ("def", .keyword), ("# note", .comment), ("'ok'", .string), ("3.14", .number), ("None", .keyword)
            ]),
            ("js", "const fn = (a) => `val ${a}`; // js\nreturn 0xff;", [
                ("const", .keyword), ("`val ${a}`", .string), ("// js", .comment), ("return", .keyword), ("0xff", .number)
            ]),
            ("ts", "interface User { readonly id: number; }\nexport type Name = string;", [
                ("interface", .keyword), ("User", .type), ("readonly", .keyword), ("export", .keyword), ("type", .keyword)
            ]),
            ("rust", "#[derive(Debug)]\npub fn add(a: usize) -> Result<i32, String> { /* c */ Ok(1) }", [
                ("#[derive(Debug)]", .attribute), ("pub", .keyword), ("fn", .keyword), ("usize", .type), ("/* c */", .comment), ("1", .number)
            ]),
            ("go", "package main\nfunc main() { var x int = 7; _ = \"go\" }", [
                ("package", .keyword), ("func", .keyword), ("var", .keyword), ("int", .type), ("7", .number), ("\"go\"", .string)
            ]),
            ("c", "#include <stdio.h>\nint main(void) { /* ok */ return 0; }", [
                ("#include", .attribute), ("int", .type), ("/* ok */", .comment), ("return", .keyword), ("0", .number)
            ]),
            ("c++", "namespace leaf { constexpr auto k = 10; class Box {}; }", [
                ("namespace", .keyword), ("constexpr", .keyword), ("10", .number), ("class", .keyword), ("Box", .type)
            ]),
            ("json", "{\"name\": \"Leaf\", \"count\": 3, \"ok\": true}", [
                ("\"name\"", .property), ("\"Leaf\"", .string), ("\"count\"", .property), ("3", .number), ("true", .keyword)
            ]),
            ("yaml", "# cfg\nname: leaf\nretries: 5\nenabled: true", [
                ("# cfg", .comment), ("name", .property), ("5", .number), ("true", .keyword)
            ]),
            ("bash", "#!/bin/zsh\nif [ -f \"$FILE\" ]; then echo 1; fi", [
                ("#!/bin/zsh", .comment), ("if", .keyword), ("\"$FILE\"", .string), ("then", .keyword), ("fi", .keyword)
            ]),
            ("sql", "-- query\nSELECT id, name FROM docs WHERE count >= 10;", [
                ("-- query", .comment), ("SELECT", .keyword), ("FROM", .keyword), ("WHERE", .keyword), ("10", .number)
            ]),
            ("html", "<!-- hi --><div class=\"card\">Hello</div>", [
                ("<!-- hi -->", .comment), ("div", .keyword), ("class", .attribute), ("\"card\"", .string)
            ]),
            ("css", "/* style */\n.card { color: #ff00aa; margin: 12px; }", [
                ("/* style */", .comment), ("color", .property), ("#ff00aa", .number), ("margin", .property), ("12", .number)
            ]),
            ("markdown", "# Heading\n\nUse **bold** and `code` with [link](https://leaf.app)", [
                ("# Heading", .keyword), ("**bold**", .attribute), ("`code`", .string)
            ]),
            ("mermaid", "%%{init: {'theme': 'forest'}}%%\n%% comment\nflowchart TD\n    A[\"开始\"] --> B\n    subgraph 渲染\n        B --> C\n    end", [
                ("%%{init: {'theme': 'forest'}}%%", .attribute),
                ("%% comment", .comment),
                ("flowchart", .keyword),
                ("TD", .keyword),
                ("\"开始\"", .string),
                ("subgraph", .keyword),
                ("end", .keyword)
            ])
        ]

        for sample in samples {
            let fence = "```\(sample.lang)\n\(sample.code)\n```"
            session.load(markdown: fence)
            guard let blockID = session.blocks.first?.id else {
                Issue.record("Expected parsed code block for \(sample.lang)")
                continue
            }
            let spans = session.syntaxHighlightSpans(forBlockID: blockID)
            let nsCode = sample.code as NSString
            let totalUTF16 = nsCode.length

            // Verify every span is in-bounds and non-overlapping
            var previousEnd = 0
            for span in spans {
                #expect(span.utf16Range.lowerBound >= previousEnd)
                #expect(span.utf16Range.upperBound <= totalUTF16)
                #expect(span.utf16Range.lowerBound < span.utf16Range.upperBound)
                previousEnd = span.utf16Range.upperBound
            }

            // Verify expected observable tokens are classified accurately
            for (expectedText, expectedKind) in sample.expectedTokens {
                let matched = spans.contains { span in
                    span.kind == expectedKind &&
                    nsCode.substring(with: NSRange(location: span.utf16Range.lowerBound, length: span.utf16Range.count)) == expectedText
                }
                #expect(matched, "Expected \(sample.lang) token '\(expectedText)' as \(expectedKind)")
            }
        }
    }

    @Test("Mermaid fenced code block identification is case-insensitive, supports language switching, and preserves untouched Markdown")
    func mermaidCodeBlockDetectionAndRoundTrip() {
        #expect(SyntaxLanguage.resolve("mermaid") == .mermaid)
        #expect(SyntaxLanguage.resolve("MERMAID") == .mermaid)
        #expect(SyntaxLanguage.resolve("Mermaid title=demo") == .mermaid)
        #expect(SyntaxLanguage.isMermaidIdentifier("mermaid"))
        #expect(SyntaxLanguage.isMermaidIdentifier("Mermaid"))
        #expect(!SyntaxLanguage.isMermaidIdentifier("mmd"))
        #expect(!SyntaxLanguage.isMermaidIdentifier("swift"))

        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = "Intro\n\n```Mermaid\nflowchart TD\n    A --> B\n```\n\nTail *kept*\n"
        session.load(markdown: original)

        #expect(session.blocks.count == 3)
        #expect(session.blocks[1].isMermaidCodeBlock)
        #expect(session.blocks[1].kind == .codeBlock(language: "Mermaid"))
        #expect(session.serializeMarkdown() == original)

        // Switching language away from Mermaid and back keeps dirty serialization clean while siblings remain untouched
        let blockID = session.blocks[1].id
        session.setCodeBlockLanguage("swift", at: blockID)
        #expect(!session.blocks[1].isMermaidCodeBlock)
        #expect(session.blocks[2].isDirty == false)

        session.setCodeBlockLanguage("mermaid", at: blockID)
        #expect(session.blocks[1].isMermaidCodeBlock)
        #expect(session.serializeMarkdown().contains("```mermaid\nflowchart TD\n    A --> B\n```"))
        #expect(session.serializeMarkdown().hasSuffix("\n\nTail *kept*\n"))
    }

    @Test("shortening a code block or HTML block via updateCodeBlock/updateHTMLBlock clamps selection offsets into bounds")
    func updateCodeAndHTMLBlockClampsSelectionOffsets() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "```swift\nlet longVariableName = \"hello world\"\n```\n\n<div>long html content here</div>\n")

        let codeBlock = session.blocks[0]
        let codeLen = (codeBlock.plainText as NSString).length
        session.setSelection(
            DocumentSelection(
                anchor: DocumentPosition(blockID: codeBlock.id, utf16Offset: codeLen),
                focus: DocumentPosition(blockID: codeBlock.id, utf16Offset: codeLen)
            )
        )
        session.updateCodeBlock(at: codeBlock.id, code: "x")
        #expect(session.selection?.anchor == DocumentPosition(blockID: codeBlock.id, utf16Offset: 1))
        #expect(session.selection?.focus == DocumentPosition(blockID: codeBlock.id, utf16Offset: 1))

        let htmlBlock = session.blocks[1]
        let htmlLen = (htmlBlock.plainText as NSString).length
        session.setSelection(
            DocumentSelection(
                anchor: DocumentPosition(blockID: htmlBlock.id, utf16Offset: htmlLen),
                focus: DocumentPosition(blockID: htmlBlock.id, utf16Offset: htmlLen)
            )
        )
        session.updateHTMLBlock(at: htmlBlock.id, html: "<p>a</p>")
        let newHTMLLen = ("<p>a</p>" as NSString).length
        #expect(session.selection?.anchor == DocumentPosition(blockID: htmlBlock.id, utf16Offset: newHTMLLen))
        #expect(session.selection?.focus == DocumentPosition(blockID: htmlBlock.id, utf16Offset: newHTMLLen))
    }
}
