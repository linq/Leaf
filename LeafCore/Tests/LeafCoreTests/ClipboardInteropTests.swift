import Foundation
import Testing
@testable import LeafCore

@Suite("Clipboard Interop (Markdown, Sanitized HTML, Plain Text)")
struct ClipboardInteropTests {
    @Test("copySelection exports canonical Markdown and semantic HTML for single-block, cross-block, Heavy Block, and table cell selections")
    func copySelectionExportsDualFormatMarkdownAndHTML() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let markdown = """
        #   Heading *One*  ###

        Intro with **bold**, *italic*, ~~strike~~, `code`, and [Leaf](https://leaf.app).

        > Outer quote
        > > Nested quote

        * First item
          - Nested child
        - [x] Done task
        - [ ] Open task

        ---

        | Name | Score |
        | --- | ---: |
        | **Alice** | `100` |

        ```swift
        let x = 1 < 2 && true
        ```

        ![Diagram](assets/diagram.png "Arch")
        """ + "\n"
        session.load(markdown: markdown)

        // 1. Collapsed caret inside text block produces nil (nothing to copy)
        #expect(session.copySelection() == nil)

        // 2. Partial inline selection inside a paragraph exports inline Markdown & inline HTML without block wrappers
        let introID = session.blocks[1].id
        let introText = session.blocks[1].plainText as NSString
        let boldRange = introText.range(of: "bold")
        let linkRange = introText.range(of: "Leaf")
        session.setSelection(
            DocumentSelection(
                anchor: DocumentPosition(blockID: introID, utf16Offset: boldRange.location),
                focus: DocumentPosition(blockID: introID, utf16Offset: NSMaxRange(linkRange))
            )
        )
        let partialPayload = session.copySelection()
        #expect(partialPayload?.markdown == "**bold**, *italic*, ~~strike~~, `code`, and [Leaf](https://leaf.app)")
        #expect(partialPayload?.html == "<strong>bold</strong>, <em>italic</em>, <del>strike</del>, <code>code</code>, and <a href=\"https://leaf.app\">Leaf</a>")

        // 3. Full single heading selection exports heading Markdown and <h1> HTML
        let headingID = session.blocks[0].id
        session.setSelection(
            DocumentSelection(
                anchor: DocumentPosition(blockID: headingID, utf16Offset: 0),
                focus: DocumentPosition(blockID: headingID, utf16Offset: (session.blocks[0].plainText as NSString).length)
            )
        )
        let headingPayload = session.copySelection()
        #expect(headingPayload?.markdown == "# Heading *One*")
        #expect(headingPayload?.html == "<h1>Heading <em>One</em></h1>")

        // 4. Select All exports canonical Markdown & semantic HTML spanning all Flow Segments and Heavy Blocks
        _ = session.selectAll()
        let fullPayload = session.copySelection()
        #expect(fullPayload != nil)
        if let fullPayload {
            // Canonical Markdown (clean ATX heading without trailing ###, canonical GFM table, fenced code, image)
            #expect(fullPayload.markdown.contains("# Heading *One*"))
            #expect(!fullPayload.markdown.contains("###"))
            #expect(fullPayload.markdown.contains("Intro with **bold**, *italic*, ~~strike~~, `code`, and [Leaf](https://leaf.app)."))
            #expect(fullPayload.markdown.contains("> Outer quote"))
            #expect(fullPayload.markdown.contains("> > Nested quote"))
            #expect(fullPayload.markdown.contains("- [x] Done task"))
            #expect(fullPayload.markdown.contains("- [ ] Open task"))
            #expect(fullPayload.markdown.contains("---"))
            #expect(fullPayload.markdown.contains("| Name | Score |"))
            #expect(fullPayload.markdown.contains("| --- | ---: |"))
            #expect(fullPayload.markdown.contains("| **Alice** | `100` |"))
            #expect(fullPayload.markdown.contains("```swift\nlet x = 1 < 2 && true\n```"))
            #expect(fullPayload.markdown.contains("![Diagram](assets/diagram.png \"Arch\")"))

            // Semantic HTML with proper escaping & structure
            #expect(fullPayload.html.contains("<h1>Heading <em>One</em></h1>"))
            #expect(fullPayload.html.contains("<blockquote><p>Outer quote</p><blockquote><p>Nested quote</p></blockquote></blockquote>"))
            #expect(fullPayload.html.contains("<ul><li>First item<ul><li>Nested child</li></ul></li>"))
            #expect(fullPayload.html.contains("<li><input type=\"checkbox\" checked disabled> Done task</li>"))
            #expect(fullPayload.html.contains("<li><input type=\"checkbox\" disabled> Open task</li>"))
            #expect(fullPayload.html.contains("<hr>"))
            #expect(fullPayload.html.contains("<table><thead><tr><th style=\"text-align: left;\">Name</th><th style=\"text-align: right;\">Score</th></tr></thead><tbody><tr><td style=\"text-align: left;\"><strong>Alice</strong></td><td style=\"text-align: right;\"><code>100</code></td></tr></tbody></table>"))
            #expect(fullPayload.html.contains("<pre><code class=\"language-swift\">let x = 1 &lt; 2 &amp;&amp; true</code></pre>"))
            #expect(fullPayload.html.contains("<img src=\"assets/diagram.png\" alt=\"Diagram\" title=\"Arch\">"))
        }

        // 5. Partial table cell selection exports inline Markdown & inline HTML for that cell range
        let tableID = session.blocks.first(where: {
            if case .table = $0.kind { return true }
            return false
        })!.id
        session.setTableCellSelection(
            TableCellSelection(
                blockID: tableID,
                coordinate: TableCellCoordinate(row: 1, column: 0),
                utf16Range: 0..<5
            )
        )
        let cellPayload = session.copySelection()
        #expect(cellPayload?.markdown == "**Alice**")
        #expect(cellPayload?.html == "<strong>Alice</strong>")

        // Collapsed table cell selection copies nothing
        session.setTableCellSelection(
            TableCellSelection(
                blockID: tableID,
                coordinate: TableCellCoordinate(row: 1, column: 0),
                utf16Range: 2..<2
            )
        )
        #expect(session.copySelection() == nil)
    }

    @Test("cutSelection exports dual formats, removes selected content cleanly, preserves untouched siblings, and undoes in one step")
    func cutSelectionExportsDeletesAndUndoesAtomically() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = """
        #   Kept Header  ###

        Hello **world**

        | A | B |
        | --- | --- |
        | 1 | 2 |

        Goodbye *moon*

        * untouched *tail*
        """ + "\n"
        session.load(markdown: original)
        #expect(session.canvasProjection.items.count == 3) // Flow, Table, Flow

        let helloID = session.blocks[1].id
        let goodbyeID = session.blocks[3].id
        let crossSelection = DocumentSelection(
            anchor: DocumentPosition(blockID: helloID, utf16Offset: 6), // "Hello |world"
            focus: DocumentPosition(blockID: goodbyeID, utf16Offset: 8) // "Goodbye |moon"
        )
        session.setSelection(crossSelection)

        let cutPayload = session.cutSelection()
        #expect(cutPayload?.markdown == "**world**\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n\nGoodbye ")
        #expect(cutPayload?.html.contains("<p><strong>world</strong></p>") == true)
        #expect(cutPayload?.html.contains("<table>") == true)
        #expect(cutPayload?.html.contains("<p>Goodbye </p>") == true)

        // Merged into single Flow Segment, untouched header & tail remain clean
        #expect(session.canvasProjection.items.count == 1)
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[2].isDirty == false)
        #expect(session.serializeMarkdown() == "#   Kept Header  ###\n\nHello *moon*\n\n* untouched *tail*\n")

        // Single Undo restores exact original Markdown, Flow Segments, and cross-block selection
        #expect(session.undo() == true)
        #expect(session.serializeMarkdown() == original)
        #expect(session.hasDirtyBlocks == false)
        #expect(session.canvasProjection.items.count == 3)
        #expect(session.selection == crossSelection)

        // Single Redo re-applies the cut
        #expect(session.redo() == true)
        #expect(session.serializeMarkdown() == "#   Kept Header  ###\n\nHello *moon*\n\n* untouched *tail*\n")
    }

    @Test("smart Markdown paste renders Blocks and Inline Runs, splits Flow Segments, preserves untouched siblings, and undoes in one step")
    func smartMarkdownPasteRendersBlocksSplitsSegmentsAndUndoes() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = """
        #   Kept Header  ###

        Prefix  suffix

        * untouched *tail*
        """ + "\n"
        session.load(markdown: original)
        #expect(session.canvasProjection.items.count == 1)

        // 1. Inline Markdown paste mid-paragraph splices styled runs without splitting block
        let middleID = session.blocks[1].id
        session.setSelection(.collapsed(at: DocumentPosition(blockID: middleID, utf16Offset: 7))) // "Prefix | suffix"
        let didPasteInline = session.paste(ClipboardContent(plainText: "**bold** and [Leaf](https://leaf.app)"))
        #expect(didPasteInline == true)
        #expect(session.blocks.count == 3)
        #expect(session.blocks[1].runs == [
            InlineRun(text: "Prefix "),
            InlineRun(text: "bold", style: .bold),
            InlineRun(text: " and "),
            InlineRun(text: "Leaf", linkDestination: "https://leaf.app"),
            InlineRun(text: " suffix")
        ])
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[2].isDirty == false)

        // Undo inline paste in 1 step
        #expect(session.undo() == true)
        #expect(session.serializeMarkdown() == original)
        #expect(session.hasDirtyBlocks == false)

        // 2. Multi-block Markdown paste (Heading + Task List + Table + Code Block) splits Flow Segments
        let endOfMiddle = (session.blocks[1].plainText as NSString).length
        session.setSelection(.collapsed(at: DocumentPosition(blockID: middleID, utf16Offset: endOfMiddle)))
        let pastedMD = """
        ## Inserted Section

        - [x] Ship clipboard

        | Col 1 | Col 2 |
        | --- | :---: |
        | A | **B** |

        ```swift
        let ok = true
        ```
        """
        #expect(session.paste(ClipboardContent(plainText: pastedMD)) == true)

        // Flow(Kept Header, Prefix  suffix, Inserted Section, Task) + Heavy(Table) + Heavy(Code) + Flow(untouched tail)
        #expect(session.canvasProjection.items.count == 4)
        #expect(session.blocks.first?.isDirty == false)
        #expect(session.blocks.last?.isDirty == false)
        #expect(session.blocks[2].kind == .heading(level: 2))
        #expect(session.blocks[2].plainText == "Inserted Section")
        #expect(session.blocks[3].kind == .listItem(kind: .task(checked: true), depth: 0))
        if case .table(let table) = session.blocks[4].kind {
            #expect(table.alignments == [.left, .center])
            #expect(table.rows[0][1].runs == [InlineRun(text: "B", style: .bold)])
        } else {
            Issue.record("Expected pasted GFM Table block")
        }
        #expect(session.blocks[5].kind == .codeBlock(language: "swift"))
        #expect(session.blocks[5].plainText == "let ok = true")

        // Untouched siblings kept byte-for-byte in serialized output
        let serialized = session.serializeMarkdown()
        #expect(serialized.hasPrefix("#   Kept Header  ###\n\n"))
        #expect(serialized.hasSuffix("\n\n* untouched *tail*\n"))

        // Single Undo collapses back to 1 Flow Segment and exact original Markdown
        #expect(session.undo() == true)
        #expect(session.serializeMarkdown() == original)
        #expect(session.canvasProjection.items.count == 1)
        #expect(session.hasDirtyBlocks == false)

        // Single Redo restores all pasted blocks and 4 canvas items
        #expect(session.redo() == true)
        #expect(session.canvasProjection.items.count == 4)

        // 3. Pasting inside a Code Block inserts raw Markdown literally without splitting blocks
        let codeBlockID = session.blocks[5].id
        session.setSelection(.collapsed(at: DocumentPosition(blockID: codeBlockID, utf16Offset: 13)))
        #expect(session.paste(ClipboardContent(plainText: "\n# comment\n**raw**")) == true)
        #expect(session.blocks[5].plainText == "let ok = true\n# comment\n**raw**")
        #expect(session.canvasProjection.items.count == 4)

        // 4. Pasting Markdown inside a Table cell parses inline styles and flattens line breaks
        let tableID = session.blocks[4].id
        session.setTableCellSelection(
            TableCellSelection(blockID: tableID, coordinate: TableCellCoordinate(row: 1, column: 0), utf16Range: 0..<1)
        )
        #expect(session.paste(ClipboardContent(plainText: "**Bold**\n`code`")) == true)
        if case .table(let updatedTable) = session.blocks[4].kind {
            #expect(updatedTable.rows[0][0].runs == [
                InlineRun(text: "Bold", style: .bold),
                InlineRun(text: " "),
                InlineRun(text: "code", style: .code)
            ])
        } else {
            Issue.record("Expected updated table block")
        }
    }

    @Test("plain text paste (Cmd+Shift+V) inserts literal text without parsing Markdown or HTML and supports single-step Undo")
    func plainTextPasteSkipsMarkdownAndHTMLParsing() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = "#   Kept Header  ###\n\nBody\n\n* untouched *tail*\n"
        session.load(markdown: original)

        let bodyID = session.blocks[1].id
        session.setSelection(.collapsed(at: DocumentPosition(blockID: bodyID, utf16Offset: 4)))

        // Even when rich HTML and Markdown markers are both present, asPlainText forces literal insertion
        let content = ClipboardContent(
            plainText: " **not bold**\n# not a heading\n- not a list",
            html: "<h1>Ignored HTML</h1><p><strong>Bold</strong></p>"
        )
        #expect(session.paste(content, asPlainText: true) == true)

        #expect(session.blocks.count == 5)
        #expect(session.blocks[1].kind == .paragraph)
        #expect(session.blocks[1].runs == [InlineRun(text: "Body **not bold**")])
        #expect(session.blocks[2].kind == .paragraph)
        #expect(session.blocks[2].runs == [InlineRun(text: "# not a heading")])
        #expect(session.blocks[3].kind == .paragraph)
        #expect(session.blocks[3].runs == [InlineRun(text: "- not a list")])
        // Untouched siblings stay clean
        #expect(session.blocks[0].isDirty == false)
        #expect(session.blocks[4].isDirty == false)

        // Single Undo restores exact original document
        #expect(session.undo() == true)
        #expect(session.serializeMarkdown() == original)
        #expect(session.hasDirtyBlocks == false)

        // Plain text paste inside a table cell does NOT trigger inline Input Rules
        session.load(markdown: "| H1 | H2 |\n| --- | --- |\n| old | val |\n")
        let tableID = session.blocks[0].id
        session.setTableCellSelection(
            TableCellSelection(blockID: tableID, coordinate: TableCellCoordinate(row: 1, column: 0), utf16Range: 0..<3)
        )
        #expect(session.pastePlainText("**literal**\nline2") == true)
        if case .table(let table) = session.blocks[0].kind {
            #expect(table.rows[0][0].runs == [InlineRun(text: "**literal** line2")])
        } else {
            Issue.record("Expected table block")
        }
        #expect(session.undo() == true)
        if case .table(let table) = session.blocks[0].kind {
            #expect(table.rows[0][0].plainText == "old")
        }
    }

    @Test("web HTML paste sanitizes to v1 CommonMark + GFM whitelist, strips scripts/styles/unsafe URLs, and undoes in one step")
    func webHTMLPasteSanitizesToWhitelistAndUndoes() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        let original = "#   Kept Header  ###\n\n\n* untouched *tail*\n"
        session.load(markdown: original)
        // Put caret at end of Kept Header so pasted blocks insert between Kept Header and untouched tail
        let headerID = session.blocks[0].id
        session.setSelection(.collapsed(at: DocumentPosition(blockID: headerID, utf16Offset: (session.blocks[0].plainText as NSString).length)))

        let webHTML = """
        <!DOCTYPE html>
        <html>
        <head><meta charset="utf-8"><title>Ignored Title</title><style>.x { color: red; }</style></head>
        <body>
        <!--StartFragment-->
        <script>alert('xss')</script>
        <svg><path d="M0 0"/><text>ignored svg</text></svg>
        <b id="docs-guid" style="font-weight:normal;">
          <h2 class="title" style="color: blue; font-family: Comic Sans;">Web &amp; Guide &#x1F343;</h2>
          <p style="margin: 20px; background: yellow;">
            Hello <strong onclick="evil()">bold</strong>,
            <span style="font-style: italic; color: purple;">italic</span>,
            <del>gone</del>,
            <code>let&nbsp;a &lt; b</code>,
            <a href="https://leaf.app/docs" target="_blank" style="color: green;">Docs</a>,
            <a href="javascript:alert(1)">UnsafeLink</a>
          </p>
          <blockquote><p>Quoted text</p><blockquote><p>Deep quote</p></blockquote></blockquote>
          <ol start="3">
            <li>Third item<ul><li>Sub bullet</li></ul></li>
            <li>Fourth item</li>
          </ol>
          <ul>
            <li><input type="checkbox" checked> Done</li>
            <li><input type="checkbox"> Todo</li>
          </ul>
          <hr class="divider">
          <pre><code class="language-python">def hi():
            return 1 &lt; 2</code></pre>
          <table border="1">
            <thead><tr><th align="left">Lang</th><th style="text-align: center;">Rating</th><th align="right">Rank</th></tr></thead>
            <tbody><tr><td><b>Swift</b></td><td><em>Great</em></td><td><code>#1</code></td></tr></tbody>
          </table>
          <p><img src="https://cdn.example.com/pic.png" alt="Hero" title="Banner"></p>
          <p><img src="javascript:alert(2)" alt="BadImg"></p>
          <iframe src="https://evil.example.com"></iframe>
        </b>
        <!--EndFragment-->
        </body>
        </html>
        """

        let strippedBrowserPlain = "Web & Guide 🍃\nHello bold, italic, gone, let a < b, Docs, UnsafeLink"
        #expect(session.paste(ClipboardContent(plainText: strippedBrowserPlain, html: webHTML)) == true)

        let blocks = session.blocks
        // Untouched first and last blocks remain clean
        #expect(blocks.first?.isDirty == false)
        #expect(blocks.last?.isDirty == false)

        // Verify sanitized blocks (index 1 ..< count-1)
        let pasted = Array(blocks[1..<(blocks.count - 1)])
        #expect(pasted.contains { $0.kind == .heading(level: 2) && $0.plainText == "Web & Guide 🍃" })

        // Verify paragraph inline runs: bold, italic, strike, code, safe link kept; unsafe javascript: link stripped to plain text; scripts/styles/svg/iframe absent
        if let para = pasted.first(where: { $0.kind == .paragraph && $0.plainText.contains("Hello") }) {
            #expect(para.runs.contains(InlineRun(text: "bold", style: .bold)))
            #expect(para.runs.contains(InlineRun(text: "italic", style: .italic)))
            #expect(para.runs.contains(InlineRun(text: "gone", style: .strikethrough)))
            #expect(para.runs.contains(InlineRun(text: "let a < b", style: .code)))
            #expect(para.runs.contains(InlineRun(text: "Docs", linkDestination: "https://leaf.app/docs")))
            // Unsafe javascript: href is stripped while preserving readable text
            #expect(para.runs.allSatisfy { $0.linkDestination != "javascript:alert(1)" })
            #expect(para.plainText.contains("UnsafeLink"))
        } else {
            Issue.record("Expected sanitized paragraph")
        }

        // No leaked script/style/title/svg content anywhere
        let fullSerialized = session.serializeMarkdown()
        #expect(!fullSerialized.contains("alert"))
        #expect(!fullSerialized.contains("Ignored Title"))
        #expect(!fullSerialized.contains("ignored svg"))
        #expect(!fullSerialized.contains("color: red"))
        #expect(!fullSerialized.contains("javascript:"))

        // Blockquotes (nested)
        #expect(pasted.contains { $0.kind == .blockquote(depth: 1) && $0.plainText == "Quoted text" })
        #expect(pasted.contains { $0.kind == .blockquote(depth: 2) && $0.plainText == "Deep quote" })

        // Ordered list starting at 3 + nested unordered child + task items
        #expect(pasted.contains { $0.kind == .listItem(kind: .ordered(number: 3), depth: 0) && $0.plainText == "Third item" })
        #expect(pasted.contains { $0.kind == .listItem(kind: .unordered, depth: 1) && $0.plainText == "Sub bullet" })
        #expect(pasted.contains { $0.kind == .listItem(kind: .ordered(number: 4), depth: 0) && $0.plainText == "Fourth item" })
        #expect(pasted.contains { $0.kind == .listItem(kind: .task(checked: true), depth: 0) && $0.plainText == "Done" })
        #expect(pasted.contains { $0.kind == .listItem(kind: .task(checked: false), depth: 0) && $0.plainText == "Todo" })

        // Thematic break, fenced code block with language, GFM table with alignments, safe image only
        #expect(pasted.contains { $0.kind == .thematicBreak })
        #expect(pasted.contains { $0.kind == .codeBlock(language: "python") && $0.plainText == "def hi():\n    return 1 < 2" })
        if let tableBlock = pasted.first(where: { if case .table = $0.kind { return true }; return false }),
           case .table(let table) = tableBlock.kind {
            #expect(table.alignments == [.left, .center, .right])
            #expect(table.headers.map(\.plainText) == ["Lang", "Rating", "Rank"])
            #expect(table.rows.count == 1)
            #expect(table.rows[0][0].runs == [InlineRun(text: "Swift", style: .bold)])
            #expect(table.rows[0][1].runs == [InlineRun(text: "Great", style: .italic)])
            #expect(table.rows[0][2].runs == [InlineRun(text: "#1", style: .code)])
        } else {
            Issue.record("Expected sanitized GFM table")
        }
        let images = pasted.compactMap { block -> ImageData? in
            if case .image(let img) = block.kind { return img }
            return nil
        }
        #expect(images == [ImageData(source: "https://cdn.example.com/pic.png", altText: "Hero", title: "Banner")])

        // Single Undo removes the entire web HTML paste and restores original Markdown byte-for-byte
        #expect(session.undo() == true)
        #expect(session.serializeMarkdown() == original)
        #expect(session.hasDirtyBlocks == false)
    }

    @Test("paste routes non-semantic code-editor HTML to Markdown parser, supports Leaf-to-Leaf roundtrip, and handles HTML inside table/code blocks")
    func pasteRoutingCodeEditorHTMLRoundtripAndTargets() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "")

        // 1. VS Code style syntax-colored HTML (no semantic tags) + Markdown plainText -> parses plainText as Markdown
        let vscodeHTML = """
        <div style="color:#d4d4d4;background:#1e1e1e;font-family:Menlo">
          <div><span style="color:#569cd6"># Release Notes</span></div>
          <div><span style="color:#d4d4d4">- </span><span style="color:#ce9178">**Fast**</span></div>
        </div>
        """
        let vscodePlain = "# Release Notes\n\n- **Fast**"
        #expect(session.paste(ClipboardContent(plainText: vscodePlain, html: vscodeHTML)) == true)
        #expect(session.blocks.count == 2)
        #expect(session.blocks[0].kind == .heading(level: 1))
        #expect(session.blocks[0].plainText == "Release Notes")
        #expect(session.blocks[1].kind == .listItem(kind: .unordered, depth: 0))
        #expect(session.blocks[1].runs == [InlineRun(text: "Fast", style: .bold)])

        // 2. Leaf-to-Leaf copy -> paste roundtrip preserves full structure
        let source = EditorSession(assetStore: InMemoryAssetStore())
        source.load(markdown: "# Title\n\n- [x] Task\n\n| A | B |\n| --- | ---: |\n| 1 | `2` |\n")
        _ = source.selectAll()
        let copied = source.copySelection()
        #expect(copied != nil)

        let dest = EditorSession(assetStore: InMemoryAssetStore())
        dest.load(markdown: "")
        #expect(dest.paste(ClipboardContent(plainText: copied?.markdown, html: copied?.html)) == true)
        #expect(dest.blocks.count == 3)
        #expect(dest.blocks[0].kind == .heading(level: 1))
        #expect(dest.blocks[1].kind == .listItem(kind: .task(checked: true), depth: 0))
        if case .table(let table) = dest.blocks[2].kind {
            #expect(table.alignments == [.left, .right])
            #expect(table.rows[0][1].runs == [InlineRun(text: "2", style: .code)])
        } else {
            Issue.record("Expected round-tripped table")
        }

        // 3. HTML pasted into a Table cell strips script/CSS and keeps whitelisted inline runs
        let tableID = dest.blocks[2].id
        dest.setTableCellSelection(
            TableCellSelection(blockID: tableID, coordinate: TableCellCoordinate(row: 1, column: 0), utf16Range: 0..<1)
        )
        let cellHTML = "<p style=\"color:red\"><script>bad()</script><strong>Hi</strong> <a href=\"https://leaf.app\">Leaf</a></p>"
        #expect(dest.paste(ClipboardContent(plainText: "Hi Leaf", html: cellHTML)) == true)
        if case .table(let updated) = dest.blocks[2].kind {
            #expect(updated.rows[0][0].runs == [
                InlineRun(text: "Hi", style: .bold),
                InlineRun(text: " "),
                InlineRun(text: "Leaf", linkDestination: "https://leaf.app")
            ])
        }

        // 4. HTML-only paste inside a Code Block extracts plain text without raw tags
        dest.load(markdown: "```swift\n\n```\n")
        let codeID = dest.blocks[0].id
        dest.setSelection(.collapsed(at: DocumentPosition(blockID: codeID, utf16Offset: 0)))
        #expect(dest.paste(ClipboardContent(plainText: nil, html: "<pre><code>let x = 1 &lt; 2</code></pre>")) == true)
        #expect(dest.blocks[0].plainText == "let x = 1 < 2")
    }

    @Test("review regression cases: full heading replacement leaves no orphan, offset-0 paste preserves block kind, ragged HTML tables keep all columns, and nested svg/template never leak")
    func clipboardEdgeCaseRegressions() {
        let session = EditorSession(assetStore: InMemoryAssetStore())

        // 1. Selecting an entire `# Old` heading and pasting `## New` replaces it in place with no orphaned empty `# `
        session.load(markdown: "# Old\n\nBody\n")
        let oldHeadingID = session.blocks[0].id
        session.setSelection(
            DocumentSelection(
                anchor: DocumentPosition(blockID: oldHeadingID, utf16Offset: 0),
                focus: DocumentPosition(blockID: oldHeadingID, utf16Offset: 3)
            )
        )
        #expect(session.paste(ClipboardContent(plainText: "## New")) == true)
        #expect(session.blocks.count == 2)
        #expect(session.blocks[0].kind == .heading(level: 2))
        #expect(session.blocks[0].plainText == "New")
        #expect(session.blocks[1].kind == .paragraph)
        #expect(session.blocks[1].plainText == "Body")

        // 2. Pasting multi-block content ending in a paragraph at offset 0 of a heading keeps the heading intact
        session.load(markdown: "# Kept Title\n")
        let titleID = session.blocks[0].id
        session.setSelection(.collapsed(at: DocumentPosition(blockID: titleID, utf16Offset: 0)))
        #expect(session.paste(ClipboardContent(plainText: "Intro one\n\nIntro two")) == true)
        #expect(session.blocks.count == 3)
        #expect(session.blocks[0].kind == .paragraph)
        #expect(session.blocks[0].plainText == "Intro one")
        #expect(session.blocks[1].kind == .paragraph)
        #expect(session.blocks[1].plainText == "Intro two")
        #expect(session.blocks[2].kind == .heading(level: 1))
        #expect(session.blocks[2].plainText == "Kept Title")

        // 3. Ragged HTML table (fewer <th> in header than <td> in body) preserves all trailing body columns
        session.load(markdown: "")
        let raggedTableHTML = """
        <table>
          <thead><tr><th>Span</th></tr></thead>
          <tbody><tr><td>A</td><td>B</td><td>C</td></tr></tbody>
        </table>
        """
        #expect(session.paste(ClipboardContent(plainText: nil, html: raggedTableHTML)) == true)
        if case .table(let table) = session.blocks[0].kind {
            #expect(table.columnCount == 3)
            #expect(table.headers.map(\.plainText) == ["Span", "", ""])
            #expect(table.rows[0].map(\.plainText) == ["A", "B", "C"])
        } else {
            Issue.record("Expected padded 3-column GFM table")
        }

        // 4. Nested <svg> and <template> drop all descendants without leaking trailing siblings
        session.load(markdown: "")
        let nestedUnsafeHTML = """
        <p>Safe start</p>
        <svg><svg><path d="M0 0"/></svg><text>leaked svg</text></svg>
        <template><template><p>inner</p></template><p>leaked template</p></template>
        <p>Safe end</p>
        """
        #expect(session.paste(ClipboardContent(plainText: nil, html: nestedUnsafeHTML)) == true)
        let md = session.serializeMarkdown()
        #expect(md == "Safe start\n\nSafe end")
        #expect(!md.contains("leaked"))
    }

    @Test("pasting or merging styled text into literal htmlComment or htmlBlock strips inline formatting")
    func literalBlocksNeverCarryInlineStylesAfterPasteOrMerge() {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: "<!-- note -->\n\n**bold** [link](https://leaf.app)\n\n<div>raw</div>\n")
        #expect(session.blocks.count == 3)
        #expect(session.blocks[0].kind == .htmlComment)
        #expect(session.blocks[2].kind == .htmlBlock)

        // 1. Smart-pasting styled Markdown into an htmlBlock keeps plain unstyled runs.
        let htmlBlockID = session.blocks[2].id
        session.setSelection(.collapsed(at: DocumentPosition(blockID: htmlBlockID, utf16Offset: 5)))
        #expect(session.paste(ClipboardContent(plainText: "**styled**")) == true)
        #expect(session.blocks[2].kind == .htmlBlock)
        #expect(session.blocks[2].runs.allSatisfy { $0.style.isEmpty && $0.linkDestination == nil })

        // 2. Smart-pasting styled Markdown into an htmlComment keeps plain unstyled runs.
        let commentID = session.blocks[0].id
        session.setSelection(.collapsed(at: DocumentPosition(blockID: commentID, utf16Offset: 5)))
        #expect(session.paste(ClipboardContent(plainText: "**bold**")) == true)
        #expect(session.blocks[0].runs.allSatisfy { $0.style.isEmpty && $0.linkDestination == nil })

        // 3. Backspacing a styled paragraph into a preceding htmlComment keeps plain unstyled runs.
        let paraID = session.blocks[1].id
        _ = session.deleteBackward(at: DocumentPosition(blockID: paraID, utf16Offset: 0))
        #expect(session.blocks[0].kind == .htmlComment)
        #expect(session.blocks[0].runs.allSatisfy { $0.style.isEmpty && $0.linkDestination == nil })
    }
}
