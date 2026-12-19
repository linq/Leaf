import Foundation
import Testing
@testable import LeafCore

@Suite("Typora Body Parity (Observations 01–15)")
struct TyporaBodyParityTests {
    @Test("item 10: parser preserves straight quotes, apostrophes, and triple hyphens verbatim without smart punctuation")
    func preservesStraightASCIIPunctuation() {
        let markdown = """
        # Title

        Use '---' to split slides, press "enter" to continue, and Let's keep straight punctuation.
        """ + "\n"

        let session = EditorSession()
        session.load(markdown: markdown)

        #expect(session.blocks.count == 2)
        let body = session.blocks[1].plainText
        #expect(body.contains("'---'"))
        #expect(body.contains("\"enter\""))
        #expect(body.contains("Let's"))
        #expect(!body.contains("\u{201C}"))
        #expect(!body.contains("\u{201D}"))
        #expect(!body.contains("\u{2018}"))
        #expect(!body.contains("\u{2019}"))
        #expect(!body.contains("\u{2014}"))
        #expect(session.serializeMarkdown() == markdown)
    }

    @Test("item 12: inline HTML anchor tags render as clickable links while preserving raw bytes when untouched")
    func inlineHTMLAnchorsRenderAsLinks() {
        let markdown = """
        - Thanks to <a href="https://github.com/raspu/Highlightr" target="_blank">raspu/Highlightr</a> and [MiaoYan](https://miaoyan.app)
        - Download from <a href="https://github.com/tw93/MiaoYan/releases">GitHub Releases</a>
        """ + "\n"

        let session = EditorSession()
        session.load(markdown: markdown)

        #expect(session.blocks.count == 2)
        #expect(session.blocks[0].plainText == "Thanks to raspu/Highlightr and MiaoYan")
        #expect(session.blocks[1].plainText == "Download from GitHub Releases")

        let highlightrRun = session.blocks[0].runs.first { $0.text == "raspu/Highlightr" }
        #expect(highlightrRun?.linkDestination == "https://github.com/raspu/Highlightr")

        let miaoYanRun = session.blocks[0].runs.first { $0.text == "MiaoYan" }
        #expect(miaoYanRun?.linkDestination == "https://miaoyan.app")

        let releasesRun = session.blocks[1].runs.first { $0.text == "GitHub Releases" }
        #expect(releasesRun?.linkDestination == "https://github.com/tw93/MiaoYan/releases")

        // Untouched document preserves original HTML attributes byte-for-byte on save.
        #expect(session.serializeMarkdown() == markdown)
    }

    @Test("item 13: standalone and list-inline HTML comments classify cleanly with .htmlComment style")
    func htmlCommentsClassifyStandaloneAndInline() {
        let markdown = """
        <!-- .slide: data-background="#ff0000" -->

        - First point <!-- .element: class="fragment" -->
        """ + "\n"

        let session = EditorSession()
        session.load(markdown: markdown)

        #expect(session.blocks.count == 2)
        #expect(session.blocks[0].kind == .htmlComment)
        #expect(session.blocks[0].plainText == "<!-- .slide: data-background=\"#ff0000\" -->")

        #expect(session.blocks[1].kind == .listItem(kind: .unordered, depth: 0))
        let commentRun = session.blocks[1].runs.first { $0.style.contains(.htmlComment) }
        #expect(commentRun?.text == "<!-- .element: class=\"fragment\" -->")
        #expect(session.serializeMarkdown() == markdown)
    }

    @Test("items 11 & 14: HTML headers and HTML fragment blocks parse as .htmlBlock and extract structured elements")
    func htmlHeadersAndFragmentBlocksParseStructuredElements() {
        let headerHTML = """
        <p align="center">
            <img src="https://example.com/bird.png" width="138" />
            <h2 align="center">MiaoYan</h2>
            <p align="center">Lightweight Markdown app to help you write great sentences.</p>
            <p align="center"><a href="./README_CN.md">简体中文</a> | <a href="./README.md">English</a></p>
        </p>
        """

        let fragmentsHTML = """
        <p class="fragment">Fade in</p>
        <p class="fragment fade-out">Fade out</p>
        <p class="fragment highlight-red">Highlight red</p>
        """

        let markdown = "\(headerHTML)\n\n\(fragmentsHTML)\n"
        let session = EditorSession()
        session.load(markdown: markdown)

        #expect(session.blocks.count == 2)
        #expect(session.blocks[0].kind == .htmlBlock)
        #expect(session.blocks[1].kind == .htmlBlock)
        #expect(session.serializeMarkdown() == markdown)

        let headerElements = HTMLBlockParser.parseElements(from: session.blocks[0].plainText)
        #expect(headerElements.count == 4)
        if case .image(let img) = headerElements[0] {
            #expect(img.source == "https://example.com/bird.png")
            #expect(img.width == 138)
            #expect(img.alignment == .center)
        } else {
            Issue.record("Expected centered image first in HTML header")
        }
        if case .heading(let level, let runs, let alignment) = headerElements[1] {
            #expect(level == 2)
            #expect(runs.map(\.text).joined() == "MiaoYan")
            #expect(alignment == .center)
        } else {
            Issue.record("Expected centered H2 second in HTML header")
        }
        if case .paragraph(let runs, let alignment) = headerElements[3] {
            #expect(alignment == .center)
            #expect(runs.contains { $0.text == "简体中文" && $0.linkDestination == "./README_CN.md" })
            #expect(runs.contains { $0.text == "English" && $0.linkDestination == "./README.md" })
        } else {
            Issue.record("Expected centered language-switch links paragraph")
        }

        let fragmentElements = HTMLBlockParser.parseElements(from: session.blocks[1].plainText)
        #expect(fragmentElements.count == 3)
        if case .paragraph(let runs, _) = fragmentElements[0] {
            #expect(runs.map(\.text).joined() == "Fade in")
        } else {
            Issue.record("Expected Fade in paragraph")
        }
    }

    @Test("item 11: HTML image sizing supports percentage width, unquoted width before />, CSS style width/max-width, and zoom")
    func htmlImageSizingSupportsAllCommonAttributes() {
        let html = """
        <p align="center"><img src="https://example.com/a.png" width="20%" /></p>
        <p align="center"><img src="https://example.com/b.png" width=138/></p>
        <p align="center"><img src="https://example.com/c.png" style="width: 160px !important; max-width: 140px;" /></p>
        <p align="center"><img src="https://example.com/d.png" style="zoom: 25%;" /></p>
        """
        let elements = HTMLBlockParser.parseElements(from: html)
        #expect(elements.count == 4)

        if case .image(let a) = elements[0] {
            #expect(a.widthSpec == .percentage(0.20))
            #expect(a.widthSpec?.resolvedPoints(relativeTo: 800) == 160)
        } else {
            Issue.record("Expected percentage image")
        }

        if case .image(let b) = elements[1] {
            #expect(b.widthSpec == .points(138))
            #expect(b.width == 138)
        } else {
            Issue.record("Expected unquoted self-closing image")
        }

        if case .image(let c) = elements[2] {
            #expect(c.widthSpec == .points(160))
            #expect(c.maxWidthSpec == .points(140))
        } else {
            Issue.record("Expected CSS styled image")
        }

        if case .image(let d) = elements[3] {
            #expect(d.zoom == 0.25)
        } else {
            Issue.record("Expected zoomed image")
        }
    }

    @Test("item 15: JavaScript highlighter classifies keywords, declared identifiers, parameters, and strings")
    func javascriptHighlighterClassifiesDefinitionsAndStrings() {
        let js = """
        function greet(name) {
          const message = "Hello, " + name;
          return message;
        }
        """
        let spans = SyntaxHighlighter.highlight(code: js, language: .javascript)
        let ns = js as NSString

        func kind(of token: String) -> SyntaxTokenKind? {
            let range = ns.range(of: token)
            guard range.location != NSNotFound else { return nil }
            let target = range.location..<(range.location + range.length)
            return spans.first { $0.utf16Range == target }?.kind
        }

        #expect(kind(of: "function") == .keyword)
        #expect(kind(of: "greet") == .type)
        #expect(kind(of: "name") == .type)
        #expect(kind(of: "const") == .keyword)
        #expect(kind(of: "message") == .type)
        #expect(kind(of: "\"Hello, \"") == .string)
        #expect(kind(of: "return") == .keyword)
    }

    @Test("HTML block images default to center alignment while respecting explicit alignment and keeping text left-aligned")
    func htmlBlockImagesDefaultCentered() {
        let html = """
        <p><img src="https://example.com/default.png" width="200" /></p>
        <p align="left"><img src="https://example.com/left.png" width="200" /></p>
        <div style="text-align: right"><img src="https://example.com/right.png" width="200" /></div>
        <p>Plain HTML paragraph stays left-aligned.</p>
        """
        let elements = HTMLBlockParser.parseElements(from: html)
        #expect(elements.count == 4)

        if case .image(let img0) = elements[0] {
            #expect(img0.alignment == .center)
        } else {
            Issue.record("Expected default-aligned image at index 0")
        }

        if case .image(let img1) = elements[1] {
            #expect(img1.alignment == .left)
        } else {
            Issue.record("Expected explicitly left-aligned image at index 1")
        }

        if case .image(let img2) = elements[2] {
            #expect(img2.alignment == .right)
        } else {
            Issue.record("Expected explicitly right-aligned image at index 2")
        }

        if case .paragraph(_, let alignment) = elements[3] {
            #expect(alignment == .left)
        } else {
            Issue.record("Expected left-aligned paragraph at index 3")
        }
    }
}
