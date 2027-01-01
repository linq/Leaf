import Foundation
import Testing
@testable import LeafCore

@Suite("Quick Look Preview Renderer")
struct QuickLookPreviewRendererTests {
    @Test("renders GFM elements, syntax-highlighted code blocks, Front Matter summary, and adaptive Light/Midnight CSS")
    func rendersGFMSyntaxHighlightingFrontMatterAndAdaptiveThemeCSS() {
        let markdown = """
        ---
        title: Quick Look Spec
        tags:
          - swift
          - macos
        draft: false
        date: 2027-01-01
        rating: 4.5
        ---

        # Heading One

        A paragraph with **bold**, *italic*, ~~strike~~, `inline()`, and a [link](https://example.com).

        > Outer quote
        >> Nested quote

        - [x] Done task
        - [ ] Open task

        | Feature | Status |
        | :--- | ---: |
        | Tables | Ready |

        ```swift
        // Sample
        let count: Int = 42
        ```

        ---
        """

        let result = QuickLookPreviewRenderer.render(markdown: markdown)

        #expect(!result.wasTruncated)
        #expect(!result.didTimeoutLoadingImages)
        #expect(result.inlinedImageCount == 0)
        #expect(result.degradedImageCount == 0)

        let html = result.html
        // Self-contained HTML document with strict CSP & adaptive Light/Midnight CSS.
        #expect(html.contains("<!DOCTYPE html>"))
        #expect(html.contains("Content-Security-Policy"))
        #expect(html.contains("prefers-color-scheme: dark"))
        #expect(html.contains("#24273a")) // Catppuccin Macchiato Midnight canvas
        #expect(html.contains("#333333")) // Leaf Light primary text

        // Front Matter compact summary rendered separately, not as <hr> or body heading.
        #expect(html.contains("leaf-front-matter"))
        #expect(html.contains("Quick Look Spec"))
        #expect(html.contains("swift"))
        #expect(html.contains("macos"))
        #expect(html.contains("2027-01-01"))
        #expect(html.contains("4.5"))

        // GFM blocks & inline formatting.
        #expect(html.contains("<h1>Heading One</h1>"))
        #expect(html.contains("<strong>bold</strong>"))
        #expect(html.contains("<em>italic</em>"))
        #expect(html.contains("<del>strike</del>"))
        #expect(html.contains("<code>inline()</code>"))
        #expect(html.contains("<a href=\"https://example.com\">link</a>"))
        #expect(html.contains("<blockquote>"))
        #expect(html.contains("type=\"checkbox\" checked disabled"))
        #expect(html.contains("type=\"checkbox\" disabled"))
        #expect(html.contains("<table>"))
        #expect(html.contains("text-align: right;"))
        #expect(html.contains("<td>Ready</td>") || html.contains("<td style=\"text-align: right;\">Ready</td>"))
        #expect(html.contains("<hr>"))

        // Syntax highlighting spans inside fenced code block.
        #expect(html.contains("language-swift"))
        #expect(html.contains("<span class=\"tok-comment\">// Sample</span>"))
        #expect(html.contains("<span class=\"tok-keyword\">let</span>"))
        #expect(html.contains("<span class=\"tok-type\">Int</span>"))
        #expect(html.contains("<span class=\"tok-number\">42</span>"))
    }

    @Test("strips script tags, inline event handlers, and remote resources while preserving code examples")
    func sanitizesRawHTMLAndBlocksRemoteResources() {
        let markdown = """
        <div onclick="alert('div')">
          <script>window.pwned = true;</script>
          <p onload="evil()">Safe HTML paragraph</p>
          <img src="https://evil.example/tracker.png" onerror="steal()" alt="Remote HTML Pic">
        </div>

        Inline <script type="text/javascript">alert(1)</script> text with <span onmouseover="bad()">kept</span> and <a href="javascript:alert(2)">bad link</a>.

        ![Remote Banner](https://cdn.example.com/banner.png)

        Code examples stay escaped: `<script>keepInline()</script>`

        ```html
        <script>keepBlock()</script>
        ```
        """

        let result = QuickLookPreviewRenderer.render(markdown: markdown)
        let html = result.html

        #expect(!html.contains("<script"))
        #expect(!html.contains("window.pwned"))
        #expect(!html.contains("alert(1)"))
        #expect(!html.contains("onclick="))
        #expect(!html.contains("onload="))
        #expect(!html.contains("onerror="))
        #expect(!html.contains("onmouseover="))
        #expect(!html.contains("javascript:"))
        #expect(!html.contains("https://evil.example/tracker.png"))
        #expect(!html.contains("https://cdn.example.com/banner.png"))

        // Safe HTML content and degraded remote image labels remain visible.
        #expect(html.contains("Safe HTML paragraph"))
        #expect(html.contains("Remote HTML Pic"))
        #expect(html.contains("Remote Banner"))
        #expect(html.contains("kept"))
        #expect(html.contains("bad link"))
        #expect(result.degradedImageCount == 2)

        // Code spans and fenced code blocks keep literal script text safely HTML-escaped.
        #expect(html.contains("<code>&lt;script&gt;keepInline()&lt;/script&gt;</code>"))
        #expect(html.contains("keepBlock()"))
    }

    @Test("truncates oversized Markdown files and strings at a newline boundary with ellipsis marker")
    func truncatesOversizedFilesAtNewlineBoundary() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LeafQuickLookTruncate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("large.md")
        let lines = (1...200).map { "第 \($0) 行：中文段落内容测试换行截断逻辑。" }
        let fullText = lines.joined(separator: "\n") + "\nFINAL_TAIL_MARKER\n"
        try fullText.write(to: fileURL, atomically: true, encoding: .utf8)

        let options = QuickLookPreviewOptions(maxInputBytes: 512)
        let result = try QuickLookPreviewRenderer.render(fileURL: fileURL, options: options)

        #expect(result.wasTruncated)
        #expect(result.html.contains("第 1 行"))
        #expect(!result.html.contains("FINAL_TAIL_MARKER"))
        #expect(!result.html.contains("\u{FFFD}")) // No broken UTF-8 multibyte character
        #expect(result.html.contains("leaf-truncated"))
        #expect(result.html.contains("…"))

        // Verify read-only: no extra files were created in tempDir.
        let contents = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        #expect(contents == ["large.md"])

        // Direct string API also enforces maxInputBytes.
        let stringResult = QuickLookPreviewRenderer.render(markdown: fullText, options: options)
        #expect(stringResult.wasTruncated)
        #expect(!stringResult.html.contains("FINAL_TAIL_MARKER"))
        #expect(stringResult.html.contains("…"))
    }

    @Test("inlines local relative images as Data URLs and degrades over-budget, missing, and out-of-bounds images")
    func inlinesLocalImagesWithBudgetAndContainmentGuards() throws {
        let outerDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LeafQuickLookImages-\(UUID().uuidString)", isDirectory: true)
        let docDir = outerDir.appendingPathComponent("docs", isDirectory: true)
        let assetsDir = docDir.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outerDir) }

        let smallPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02, 0x03, 0x04])
        let secondJPG = Data(repeating: 0xAB, count: 40)
        let oversizedPNG = Data(repeating: 0xCD, count: 200)
        let outsidePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x99, 0x99])

        try smallPNG.write(to: assetsDir.appendingPathComponent("shot 1.png"))
        try secondJPG.write(to: assetsDir.appendingPathComponent("diagram.jpg"))
        try oversizedPNG.write(to: assetsDir.appendingPathComponent("huge.png"))
        let outsideURL = outerDir.appendingPathComponent("secret.png")
        try outsidePNG.write(to: outsideURL)
        // Symlink inside assets/ pointing outside docDir must also be rejected.
        let symlinkURL = assetsDir.appendingPathComponent("escape.png")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: outsideURL)

        let docURL = docDir.appendingPathComponent("note.md")
        let markdown = """
        # Images

        ![First Shot](./assets/shot%201.png "Shot Title")

        <p align="center"><img src="assets/diagram.jpg" alt="HTML Diagram"></p>

        ![Too Big](assets/huge.png)

        ![](assets/missing-file.png)

        ![Parent Escape](../secret.png)

        ![Symlink Escape](assets/escape.png)
        """
        try markdown.write(to: docURL, atomically: true, encoding: .utf8)

        // Budget allows smallPNG (12 B) + secondJPG (40 B) = 52 B, but not oversizedPNG (200 B).
        let options = QuickLookPreviewOptions(maxTotalImageBytes: 100)
        let result = try QuickLookPreviewRenderer.render(fileURL: docURL, options: options)

        #expect(!result.wasTruncated)
        #expect(!result.didTimeoutLoadingImages)
        #expect(result.inlinedImageCount == 2)
        #expect(result.inlinedImageBytes == smallPNG.count + secondJPG.count)
        #expect(result.degradedImageCount == 4)

        let html = result.html
        #expect(html.contains("data:image/png;base64,\(smallPNG.base64EncodedString())"))
        #expect(html.contains("data:image/jpeg;base64,\(secondJPG.base64EncodedString())"))
        #expect(!html.contains(oversizedPNG.base64EncodedString()))
        #expect(!html.contains(outsidePNG.base64EncodedString()))

        // Degraded images display alt text, or filename when alt text is empty.
        #expect(html.contains("Too Big"))
        #expect(html.contains("missing-file.png"))
        #expect(html.contains("Parent Escape"))
        #expect(html.contains("Symlink Escape"))
    }

    @Test("degrades promptly to no-image HTML preview when image loading exceeds timeout")
    func degradesToNoImageHTMLWhenImageLoadingTimesOut() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LeafQuickLookTimeout-\(UUID().uuidString)", isDirectory: true)
        let assetsDir = tempDir.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let imgData = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        try imgData.write(to: assetsDir.appendingPathComponent("slow.png"))
        let docURL = tempDir.appendingPathComponent("slow.md")
        try "# Slow Doc\n\n![Slow Asset](assets/slow.png)\n".write(to: docURL, atomically: true, encoding: .utf8)

        let options = QuickLookPreviewOptions(imageLoadTimeout: 0.05)
        let start = Date()
        let result = try QuickLookPreviewRenderer.render(
            fileURL: docURL,
            options: options,
            imageLoader: { _, _ in
                Thread.sleep(forTimeInterval: 0.5)
                return imgData
            }
        )
        let elapsed = Date().timeIntervalSince(start)

        #expect(result.didTimeoutLoadingImages)
        #expect(result.inlinedImageCount == 0)
        #expect(result.inlinedImageBytes == 0)
        #expect(result.degradedImageCount == 1)
        #expect(elapsed < 0.35)
        #expect(result.html.contains("<h1>Slow Doc</h1>"))
        #expect(!result.html.contains("data:image/"))
        #expect(result.html.contains("Slow Asset"))
    }

    @Test("review regressions: renders inline/nested images, strips cross-run scripts, and renders complex nested lists/blockquotes")
    func handlesInlineImagesCrossRunScriptsAndNestedMarkdownBlocks() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LeafQuickLookRegressions-\(UUID().uuidString)", isDirectory: true)
        let assetsDir = tempDir.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let iconPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0xAA, 0xBB])
        try iconPNG.write(to: assetsDir.appendingPathComponent("icon.png"))

        let docURL = tempDir.appendingPathComponent("nested.md")
        let markdown = """
        Inline image ![Tiny Icon](assets/icon.png) and linked [![Badge](assets/icon.png)](https://example.com).

        | Col | Icon |
        | --- | --- |
        | Row | ![Table Icon](assets/icon.png) |

        Cross-run script: <script>var x = a*b*c; const y = `evil_token`;</script> visible tail.

        - Multi-block list item:

          ```swift
          let nested = 7
          ```

        > ## Quoted Heading
        >
        > - Quoted list item
        """
        try markdown.write(to: docURL, atomically: true, encoding: .utf8)

        let result = try QuickLookPreviewRenderer.render(fileURL: docURL)
        let html = result.html
        let encodedIcon = "data:image/png;base64,\(iconPNG.base64EncodedString())"

        // All three inline/linked/table images inlined as Data URLs without leaving literal Markdown syntax.
        #expect(result.inlinedImageCount == 3)
        #expect(result.inlinedImageBytes == iconPNG.count)
        #expect(result.degradedImageCount == 0)
        #expect(html.contains(encodedIcon))
        #expect(!html.contains("![Tiny Icon]"))
        #expect(!html.contains("![Badge]"))
        #expect(!html.contains("![Table Icon]"))

        // Cross-run <script> body completely stripped while preserving trailing prose.
        #expect(!html.contains("<script"))
        #expect(!html.contains("evil_token"))
        #expect(!html.contains("var x"))
        #expect(html.contains("visible tail."))

        // Complex nested Markdown blocks rendered structurally instead of raw escaped Markdown.
        #expect(html.contains("<ul><li><p>Multi-block list item:</p>"))
        #expect(html.contains("<span class=\"tok-keyword\">let</span>"))
        #expect(html.contains("<blockquote><h2>Quoted Heading</h2>"))
        #expect(html.contains("<li><p>Quoted list item</p></li>"))
    }
}
