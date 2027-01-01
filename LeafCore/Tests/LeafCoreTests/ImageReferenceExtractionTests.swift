import Foundation
import Testing
@testable import LeafCore

@Suite("Markdown Local Image Reference Extraction")
struct ImageReferenceExtractionTests {
    @Test("extracts inline, reference-style, and HTML img local relative paths while normalizing and excluding remote or code-block paths")
    func extractsAndNormalizesLocalImageReferencesFromMarkdown() {
        let markdown = """
        ---
        title: "Asset Audit"
        ---

        # Overview

        Standard: ![Diagram](assets/diagram.png "Title") and ![Dot](./assets/dot.png)
        Angle brackets: ![Spaced](<assets/my shot.png>)
        Percent-encoded: ![Encoded](assets/my%20encoded.png) and ![CJK](assets/%E6%88%AA%E5%9B%BE.png)
        Query & fragment: ![Versioned](./assets/hero.png?v=2#dark) and ![HashEncoded](assets/pic%231.png)
        Parent relative & dot segments: ![Shared](../shared/./assets/sub/../logo.svg)
        Duplicate normalized: ![Dup](./assets/diagram.png)

        Reference full: ![Arch][arch-ref]
        Reference collapsed: ![collapsed-ref][]
        Reference shortcut: ![shortcut-ref]

        <p align="center">
          <img src="./assets/html-block.png" width="400" />
          <IMG SRC='assets/single%20quote.jpg' alt="sq">
          <img src=assets/unquoted.webp>
          <img src="assets/a&amp;b.png">
        </p>

        Inline HTML: text <img src="assets/inline-icon.png" alt="icon"> end.
        <!-- <img src="assets/commented-out.png"> -->

        Non-local excluded:
        ![HTTP](http://example.com/a.png)
        ![HTTPS](HTTPS://example.com/b.png)
        ![Data](data:image/png;base64,iVBORw0KGgo=)
        ![ProtoRel](//cdn.example.com/c.png)
        ![RootAbs](/static/logo.png)
        <img src="https://example.com/remote.png">
        <img src="data:image/svg+xml;utf8,<svg/>">
        <img src="/abs/banner.png">

        Code ignored: `![inline-code](assets/ignored-inline.png)` and `<img src="assets/ignored-inline-html.png">`

        ```markdown
        ![fenced](assets/ignored-fenced.png)
        <img src="assets/ignored-fenced-html.png">
        ```

        [ARCH-REF]: ./assets/architecture.png "Arch"
        [collapsed-ref]: assets/collapsed%20pic.png
        [shortcut-ref]: <assets/shortcut pic.png>
        [unused-ref]: assets/never-referenced.png
        """

        let extracted = MarkdownImageReferenceExtractor.extractLocalRelativePaths(from: markdown)

        #expect(extracted == [
            "assets/diagram.png",
            "assets/dot.png",
            "assets/my shot.png",
            "assets/my encoded.png",
            "assets/截图.png",
            "assets/hero.png",
            "assets/pic#1.png",
            "../shared/assets/logo.svg",
            "assets/architecture.png",
            "assets/collapsed pic.png",
            "assets/shortcut pic.png",
            "assets/html-block.png",
            "assets/single quote.jpg",
            "assets/unquoted.webp",
            "assets/a&b.png",
            "assets/inline-icon.png",
        ])
    }

    @Test("extracts images inside links, lists, blockquotes, and tables while ignoring script tags and malformed paths")
    func extractsNestedContextsAndEdgeCaseNormalization() {
        let markdown = """
        [![Badge](./assets/badge.png)](https://example.com)

        > Quoted ![QuoteImg](assets/quote.png)

        - List item ![ListImg](assets/list%20item.png)

        | Col | Visual |
        | --- | --- |
        | A | ![CellImg](./assets/table-cell.png) |
        | B | <img src="assets/table-html.png"> |

        <script>const html = '<img src="assets/inside-script.png">';</script>

        Colon after slash: ![ColonPath](assets/2026:01/shot.png)
        Directory trailing slash: ![Dir](assets/folder/)
        Only parent refs: ![Up](../..)
        Empty and fragment-only: ![Empty]() ![Frag](#section) ![Query](?raw=1)
        Other schemes: ![File](file:///Users/me/pic.png) ![FTP](ftp://host/pic.png) ![JS](javascript:alert(1))
        """

        let extracted = MarkdownImageReferenceExtractor.extractLocalRelativePaths(from: markdown)
        #expect(extracted == [
            "assets/badge.png",
            "assets/quote.png",
            "assets/list item.png",
            "assets/table-cell.png",
            "assets/table-html.png",
            "assets/2026:01/shot.png",
        ])

        #expect(MarkdownImageReferenceExtractor.normalizeLocalRelativePath("  ././assets//sub/../pic.png?w=100#top  ") == "assets/pic.png")
        #expect(MarkdownImageReferenceExtractor.normalizeLocalRelativePath("   ") == nil)
        #expect(MarkdownImageReferenceExtractor.normalizeLocalRelativePath("blob:https://example.com/123") == nil)
        #expect(MarkdownImageReferenceExtractor.normalizeLocalRelativePath("mailto:a@b.com") == nil)
    }

    @Test("EditorSession reports live unsaved local image references across Rendered Mode and Source Mode")
    func editorSessionLiveImageReferencesAcrossModes() throws {
        let store = InMemoryAssetStore()
        let docURL = URL(fileURLWithPath: "/tmp/notes/article.md")
        let session = EditorSession(assetStore: store, documentURL: docURL)
        session.load(
            markdown: """
            # Draft

            ![Initial](./assets/initial.png)

            <p><img src="assets/html-keep.png" width="320" /></p>

            ![Ref][ref-img]

            [ref-img]: assets/referenced.png
            """ + "\n",
            documentURL: docURL
        )

        #expect(session.localImageRelativePaths() == [
            "assets/initial.png",
            "assets/html-keep.png",
            "assets/referenced.png",
        ])

        // Paste a new image without saving (inserted after initial selection at block 0):
        // must immediately appear in live references.
        let pastedID = try session.insertPastedImage(
            data: Data([0x89, 0x50, 0x4E, 0x47]),
            suggestedFilename: "unsaved-shot.png",
            altText: "Unsaved"
        )
        #expect(session.localImageRelativePaths() == [
            "assets/unsaved-shot.png",
            "assets/initial.png",
            "assets/html-keep.png",
            "assets/referenced.png",
        ])

        // Update the pasted image source to a percent-encoded path with `./` prefix.
        #expect(session.updateImage(at: pastedID, source: "./assets/renamed%20shot.png") == true)
        #expect(session.localImageRelativePaths() == [
            "assets/renamed shot.png",
            "assets/initial.png",
            "assets/html-keep.png",
            "assets/referenced.png",
        ])

        // Switch to Source Mode and edit raw Markdown without saving.
        session.setMode(.source)
        let updatedSource = session.sourceText + "\n![SourceOnly](./assets/source-only.webp)\n"
        #expect(session.updateSourceText(updatedSource) == true)
        #expect(session.localImageRelativePaths() == [
            "assets/renamed shot.png",
            "assets/initial.png",
            "assets/html-keep.png",
            "assets/referenced.png",
            "assets/source-only.webp",
        ])
    }
}
