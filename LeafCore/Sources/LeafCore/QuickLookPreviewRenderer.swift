import Foundation
import Markdown
import os

/// Configuration budgets and timeout thresholds for read-only Quick Look HTML preview generation.
public struct QuickLookPreviewOptions: Equatable, Sendable {
    public static let defaultMaxInputBytes: Int = 1_048_576          // 1 MiB
    public static let defaultMaxTotalImageBytes: Int = 33_554_432    // 32 MiB
    public static let defaultImageLoadTimeout: TimeInterval = 0.25   // 250 ms

    public var maxInputBytes: Int
    public var maxTotalImageBytes: Int
    public var imageLoadTimeout: TimeInterval

    public init(
        maxInputBytes: Int = defaultMaxInputBytes,
        maxTotalImageBytes: Int = defaultMaxTotalImageBytes,
        imageLoadTimeout: TimeInterval = defaultImageLoadTimeout
    ) {
        self.maxInputBytes = max(1, maxInputBytes)
        self.maxTotalImageBytes = max(0, maxTotalImageBytes)
        self.imageLoadTimeout = max(0, imageLoadTimeout)
    }
}

/// Output produced by `QuickLookPreviewRenderer`, including degradation telemetry.
public struct QuickLookPreviewResult: Equatable, Sendable {
    public var html: String
    public var wasTruncated: Bool
    public var didTimeoutLoadingImages: Bool
    public var inlinedImageCount: Int
    public var inlinedImageBytes: Int
    public var degradedImageCount: Int

    public init(
        html: String,
        wasTruncated: Bool,
        didTimeoutLoadingImages: Bool,
        inlinedImageCount: Int,
        inlinedImageBytes: Int,
        degradedImageCount: Int
    ) {
        self.html = html
        self.wasTruncated = wasTruncated
        self.didTimeoutLoadingImages = didTimeoutLoadingImages
        self.inlinedImageCount = inlinedImageCount
        self.inlinedImageBytes = inlinedImageBytes
        self.degradedImageCount = degradedImageCount
    }
}

/// Pure-Swift, read-only Quick Look HTML preview renderer reusing Leaf's Markdown parser,
/// Front Matter extractor, syntax highlighter, and Light/Midnight palette tokens.
public enum QuickLookPreviewRenderer {
    public typealias ImageLoader = @Sendable (URL, Int) -> Data?

    private static let htmlHelper = ClipboardHTMLSerializer()
    private static let rawDropInlineTags: Set<String> = [
        "script", "style", "iframe", "object", "embed", "noscript", "template", "svg", "textarea"
    ]

    private struct LoadedImage: Sendable {
        let dataURL: String
        let byteCount: Int
    }

    private struct ImageLoadBatchResult: Sendable {
        let images: [String: LoadedImage]
        let didTimeout: Bool
    }

    private struct ImageLoadCandidate: Sendable {
        let normalizedPath: String
        let mimeType: String
    }

    private struct ImageLoadState {
        var cancelled: Bool = false
        var images: [String: LoadedImage] = [:]
    }

    private struct RenderContext {
        let inlinedImages: [String: LoadedImage]
        var countedBytePaths: Set<String> = []
        var inlinedImageCount: Int = 0
        var inlinedImageBytes: Int = 0
        var degradedImageCount: Int = 0
    }

    /// Renders a local Markdown file on disk into a self-contained single-page HTML preview.
    /// Reads at most `options.maxInputBytes + 1` bytes from disk without writing any files.
    public static func render(
        fileURL: URL,
        options: QuickLookPreviewOptions = .init(),
        imageLoader: ImageLoader? = nil
    ) throws -> QuickLookPreviewResult {
        let (markdown, wasTruncated) = try readBoundedMarkdown(from: fileURL, maxInputBytes: options.maxInputBytes)
        return renderInternal(
            markdown: markdown,
            wasTruncated: wasTruncated,
            baseDirectoryURL: fileURL.deletingLastPathComponent(),
            options: options,
            imageLoader: imageLoader
        )
    }

    /// Renders raw Markdown text into a self-contained single-page HTML preview.
    public static func render(
        markdown: String,
        baseDirectoryURL: URL? = nil,
        options: QuickLookPreviewOptions = .init(),
        imageLoader: ImageLoader? = nil
    ) -> QuickLookPreviewResult {
        let (boundedMarkdown, wasTruncated) = truncateMarkdownIfNeeded(markdown, maxInputBytes: options.maxInputBytes)
        return renderInternal(
            markdown: boundedMarkdown,
            wasTruncated: wasTruncated,
            baseDirectoryURL: baseDirectoryURL,
            options: options,
            imageLoader: imageLoader
        )
    }

    // MARK: - Bounded Reading & Newline Truncation

    private static func readBoundedMarkdown(
        from fileURL: URL,
        maxInputBytes: Int
    ) throws -> (markdown: String, wasTruncated: Bool) {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        let limit = max(1, maxInputBytes)
        let chunk = try handle.read(upToCount: limit + 1) ?? Data()
        if chunk.count <= limit {
            let text = String(data: chunk, encoding: .utf8) ?? String(decoding: chunk, as: UTF8.self)
            return (text, false)
        }
        let truncatedText = decodeTruncatedUTF8AtNewline(Data(chunk.prefix(limit)))
        return (truncatedText, true)
    }

    private static func truncateMarkdownIfNeeded(
        _ markdown: String,
        maxInputBytes: Int
    ) -> (markdown: String, wasTruncated: Bool) {
        let limit = max(1, maxInputBytes)
        guard markdown.utf8.count > limit else {
            return (markdown, false)
        }
        let rawBytes = Data(markdown.utf8.prefix(limit))
        return (decodeTruncatedUTF8AtNewline(rawBytes), true)
    }

    private static func decodeTruncatedUTF8AtNewline(_ prefixData: Data) -> String {
        let safeUTF8Data = trimmingIncompleteTrailingUTF8Sequence(prefixData)
        let decoded = String(data: safeUTF8Data, encoding: .utf8) ?? String(decoding: safeUTF8Data, as: UTF8.self)

        // Snap back to the last newline boundary when it leaves non-empty content.
        if let lastNewline = decoded.lastIndex(of: "\n") {
            let beforeNewline = decoded[..<lastNewline]
            if !beforeNewline.isEmpty {
                if beforeNewline.hasSuffix("\r") {
                    return String(beforeNewline.dropLast())
                }
                return String(beforeNewline)
            }
        }
        return decoded
    }

    private static func trimmingIncompleteTrailingUTF8Sequence(_ data: Data) -> Data {
        guard !data.isEmpty else { return data }
        var end = data.count
        var continuationCount = 0

        // Walk back over trailing UTF-8 continuation bytes (10xxxxxx).
        while end > 0 && continuationCount < 4 && (data[end - 1] & 0b1100_0000) == 0b1000_0000 {
            end -= 1
            continuationCount += 1
        }
        guard end > 0 else { return Data() }

        let lead = data[end - 1]
        let expectedLength: Int
        if (lead & 0b1000_0000) == 0 {
            expectedLength = 1
        } else if (lead & 0b1110_0000) == 0b1100_0000 {
            expectedLength = 2
        } else if (lead & 0b1111_0000) == 0b1110_0000 {
            expectedLength = 3
        } else if (lead & 0b1111_1000) == 0b1111_0000 {
            expectedLength = 4
        } else {
            // Invalid lead byte at boundary: drop it along with any following continuation bytes.
            return data.prefix(end - 1)
        }

        let actualLength = 1 + continuationCount
        if actualLength < expectedLength {
            return data.prefix(end - 1)
        }
        return data
    }

    // MARK: - Core Rendering Pipeline

    private static func renderInternal(
        markdown: String,
        wasTruncated: Bool,
        baseDirectoryURL: URL?,
        options: QuickLookPreviewOptions,
        imageLoader: ImageLoader?
    ) -> QuickLookPreviewResult {
        let parser: any MarkdownParsing = SwiftMarkdownParser()
        let parsed = parser.parse(markdown)

        let batchResult = loadLocalImages(
            from: markdown,
            baseDirectoryURL: baseDirectoryURL,
            options: options,
            imageLoader: imageLoader ?? defaultImageLoader
        )

        var context = RenderContext(inlinedImages: batchResult.images)

        var bodyParts: [String] = []
        if let frontMatter = parsed.frontMatter, !frontMatter.entries.isEmpty {
            bodyParts.append(renderFrontMatter(frontMatter.documentSnapshot))
        }

        let blocks = parsed.blocks.map(\.block)
        let blocksHTML = renderBlocks(blocks, context: &context)
        if !blocksHTML.isEmpty {
            bodyParts.append(blocksHTML)
        }

        if wasTruncated {
            bodyParts.append("<div class=\"leaf-truncated\">… Preview truncated to \(formatByteLimit(options.maxInputBytes))</div>")
        }

        let documentHTML = wrapHTMLDocument(bodyHTML: bodyParts.joined(separator: "\n"))
        return QuickLookPreviewResult(
            html: documentHTML,
            wasTruncated: wasTruncated,
            didTimeoutLoadingImages: batchResult.didTimeout,
            inlinedImageCount: context.inlinedImageCount,
            inlinedImageBytes: context.inlinedImageBytes,
            degradedImageCount: context.degradedImageCount
        )
    }

    // MARK: - Local Image Loading, Budget, Containment & Timeout Degradation

    private static func loadLocalImages(
        from markdown: String,
        baseDirectoryURL: URL?,
        options: QuickLookPreviewOptions,
        imageLoader: @escaping ImageLoader
    ) -> ImageLoadBatchResult {
        guard let baseDirectoryURL, options.maxTotalImageBytes > 0 else {
            return ImageLoadBatchResult(images: [:], didTimeout: false)
        }

        let extractedPaths = MarkdownImageReferenceExtractor.extractLocalRelativePaths(from: markdown)
        let candidates: [ImageLoadCandidate] = extractedPaths.compactMap { normalizedPath in
            guard normalizedPath != "..", !normalizedPath.hasPrefix("../") else {
                return nil
            }
            guard let mimeType = imageMIMEType(forPath: normalizedPath) else {
                return nil
            }
            return ImageLoadCandidate(normalizedPath: normalizedPath, mimeType: mimeType)
        }

        guard !candidates.isEmpty else {
            return ImageLoadBatchResult(images: [:], didTimeout: false)
        }

        if options.imageLoadTimeout <= 0 {
            return ImageLoadBatchResult(images: [:], didTimeout: true)
        }

        let state = OSAllocatedUnfairLock(initialState: ImageLoadState())
        let semaphore = DispatchSemaphore(value: 0)
        let maxTotalBytes = options.maxTotalImageBytes

        DispatchQueue.global(qos: .userInitiated).async {
            defer { semaphore.signal() }

            let canonicalBase = baseDirectoryURL.standardizedFileURL.resolvingSymlinksInPath()
            let basePrefix = canonicalBase.path.hasSuffix("/") ? canonicalBase.path : canonicalBase.path + "/"
            var totalBytes = 0

            for candidate in candidates {
                let isCancelled = state.withLock { $0.cancelled }
                if isCancelled {
                    return
                }

                let remainingBudget = maxTotalBytes - totalBytes
                if remainingBudget <= 0 {
                    continue
                }

                let rawCandidateURL = baseDirectoryURL.appendingPathComponent(candidate.normalizedPath)
                let canonicalCandidate = rawCandidateURL.standardizedFileURL.resolvingSymlinksInPath()
                guard canonicalCandidate.path.hasPrefix(basePrefix) else {
                    continue
                }

                guard let data = imageLoader(canonicalCandidate, remainingBudget),
                      !data.isEmpty,
                      data.count <= remainingBudget else {
                    continue
                }

                let cancelledAfterLoad = state.withLock { $0.cancelled }
                if cancelledAfterLoad {
                    return
                }

                let dataURL = "data:\(candidate.mimeType);base64,\(data.base64EncodedString())"
                let loaded = LoadedImage(dataURL: dataURL, byteCount: data.count)
                totalBytes += data.count
                state.withLock { current in
                    if !current.cancelled {
                        current.images[candidate.normalizedPath] = loaded
                    }
                }
            }
        }

        let waitResult = semaphore.wait(timeout: .now() + options.imageLoadTimeout)
        if waitResult == .timedOut {
            state.withLock { $0.cancelled = true }
            return ImageLoadBatchResult(images: [:], didTimeout: true)
        }

        let loadedImages = state.withLock { $0.images }
        return ImageLoadBatchResult(images: loadedImages, didTimeout: false)
    }

    private static let defaultImageLoader: ImageLoader = { url, maxBytes in
        guard maxBytes > 0 else { return nil }
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true else {
            return nil
        }
        if let fileSize = values.fileSize, fileSize <= 0 || fileSize > maxBytes {
            return nil
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxBytes + 1),
              !data.isEmpty,
              data.count <= maxBytes else {
            return nil
        }
        return data
    }

    private static func imageMIMEType(forPath path: String) -> String? {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "bmp": return "image/bmp"
        case "tif", "tiff": return "image/tiff"
        case "heic": return "image/heic"
        case "heif": return "image/heif"
        case "avif": return "image/avif"
        case "ico": return "image/x-icon"
        case "svg": return "image/svg+xml"
        default: return nil
        }
    }

    // MARK: - Front Matter Rendering

    private static func renderFrontMatter(_ frontMatter: FrontMatterDocument) -> String {
        var rows = ""
        for prop in frontMatter.properties {
            let escapedKey = htmlHelper.escapeHTMLText(prop.key)
            let valueHTML = renderFrontMatterValue(prop.value)
            rows += "<div class=\"leaf-fm-row\"><span class=\"leaf-fm-key\">\(escapedKey)</span><span class=\"leaf-fm-value\">\(valueHTML)</span></div>"
        }
        return "<section class=\"leaf-front-matter\" aria-label=\"Front Matter\">\(rows)</section>"
    }

    private static func renderFrontMatterValue(_ value: FrontMatterValue) -> String {
        switch value {
        case .text(let text):
            return htmlHelper.escapeHTMLText(text)
        case .list(let items):
            if items.isEmpty {
                return "<span class=\"leaf-fm-empty\">[]</span>"
            }
            return items
                .map { "<span class=\"leaf-fm-tag\">\(htmlHelper.escapeHTMLText($0))</span>" }
                .joined(separator: " ")
        case .number(let number):
            return htmlHelper.escapeHTMLText(FrontMatterValue.formatNumber(number))
        case .checkbox(let checked):
            return checked
                ? "<input type=\"checkbox\" checked disabled> <span>true</span>"
                : "<input type=\"checkbox\" disabled> <span>false</span>"
        case .date(let date), .dateTime(let date):
            return htmlHelper.escapeHTMLText(date)
        case .rawYAML(let raw):
            return "<code class=\"leaf-fm-raw\">\(htmlHelper.escapeHTMLText(raw))</code>"
        }
    }

    // MARK: - Block Rendering

    private static func renderBlocks(_ blocks: [Block], context: inout RenderContext) -> String {
        var parts: [String] = []
        var index = 0

        while index < blocks.count {
            let block = blocks[index]
            switch block.kind {
            case .paragraph:
                let content = renderInlineRuns(block.runs, context: &context)
                if !content.isEmpty {
                    parts.append("<p>\(content)</p>")
                }
                index += 1

            case .heading(let level):
                let clamped = max(1, min(6, level))
                parts.append("<h\(clamped)>\(renderInlineRuns(block.runs, context: &context))</h\(clamped)>")
                index += 1

            case .blockquote:
                var quoteBlocks: [(depth: Int, runs: [InlineRun])] = []
                while index < blocks.count, case .blockquote(let depth) = blocks[index].kind {
                    quoteBlocks.append((max(1, depth), blocks[index].runs))
                    index += 1
                }
                parts.append(renderBlockquotes(quoteBlocks, context: &context))

            case .listItem:
                var listBlocks: [(kind: ListItemKind, depth: Int, runs: [InlineRun])] = []
                while index < blocks.count, case .listItem(let itemKind, let depth) = blocks[index].kind {
                    listBlocks.append((itemKind, max(0, depth), blocks[index].runs))
                    index += 1
                }
                parts.append(renderListItems(listBlocks, context: &context))

            case .thematicBreak:
                parts.append("<hr>")
                index += 1

            case .codeBlock(let language):
                parts.append(renderCodeBlock(code: block.plainText, language: language))
                index += 1

            case .table(let table):
                parts.append(renderTable(table, context: &context))
                index += 1

            case .image(let image):
                parts.append(
                    renderBlockImage(
                        source: image.source,
                        altText: image.altText,
                        title: image.title,
                        alignment: .center,
                        linkDestination: nil,
                        context: &context
                    )
                )
                index += 1

            case .htmlComment:
                index += 1

            case .htmlBlock:
                let rendered = renderHTMLBlock(block.plainText, context: &context)
                if !rendered.isEmpty {
                    parts.append(rendered)
                }
                index += 1

            case .rawMarkdown:
                let rendered = renderNestedMarkdownBlock(block.plainText, context: &context)
                if !rendered.isEmpty {
                    parts.append(rendered)
                }
                index += 1
            }
        }

        return parts.joined(separator: "\n")
    }

    private static func renderHTMLBlock(_ rawHTML: String, context: inout RenderContext) -> String {
        let elements = HTMLBlockParser.parseElements(from: rawHTML)
        guard !elements.isEmpty else { return "" }

        var parts: [String] = []
        var index = 0
        while index < elements.count {
            switch elements[index] {
            case .heading(let level, let runs, let alignment):
                let clamped = max(1, min(6, level))
                let alignAttr = alignmentAttribute(alignment)
                parts.append("<h\(clamped)\(alignAttr)>\(renderInlineRuns(runs, context: &context))</h\(clamped)>")
                index += 1

            case .paragraph(let runs, let alignment):
                let content = renderInlineRuns(runs, context: &context)
                if !content.isEmpty {
                    parts.append("<p\(alignmentAttribute(alignment))>\(content)</p>")
                }
                index += 1

            case .listItem:
                var listItems: [(kind: ListItemKind, depth: Int, runs: [InlineRun])] = []
                while index < elements.count, case .listItem(let kind, let depth, let runs) = elements[index] {
                    listItems.append((kind, depth, runs))
                    index += 1
                }
                parts.append(renderListItems(listItems, context: &context))

            case .image(let image):
                parts.append(
                    renderBlockImage(
                        source: image.source,
                        altText: image.altText,
                        title: nil,
                        alignment: image.alignment,
                        linkDestination: image.linkDestination,
                        context: &context
                    )
                )
                index += 1

            case .thematicBreak:
                parts.append("<hr>")
                index += 1

            case .comment:
                index += 1
            }
        }
        return parts.joined(separator: "\n")
    }

    private static func alignmentAttribute(_ alignment: HTMLTextAlignment) -> String {
        switch alignment {
        case .left: return ""
        case .center: return " style=\"text-align: center;\""
        case .right: return " style=\"text-align: right;\""
        }
    }

    private enum ResolvedImage {
        case inlined(dataURL: String)
        case fallback(label: String)
    }

    private static func resolveImage(
        source: String,
        altText: String,
        context: inout RenderContext
    ) -> ResolvedImage {
        if let normalized = MarkdownImageReferenceExtractor.normalizeLocalRelativePath(source),
           let loaded = context.inlinedImages[normalized] {
            context.inlinedImageCount += 1
            if context.countedBytePaths.insert(normalized).inserted {
                context.inlinedImageBytes += loaded.byteCount
            }
            return .inlined(dataURL: loaded.dataURL)
        }
        context.degradedImageCount += 1
        return .fallback(label: imageFallbackLabel(altText: altText, source: source))
    }

    private static func renderBlockImage(
        source: String,
        altText: String,
        title: String?,
        alignment: HTMLTextAlignment,
        linkDestination: String?,
        context: inout RenderContext
    ) -> String {
        switch resolveImage(source: source, altText: altText, context: &context) {
        case .inlined(let dataURL):
            let escapedAlt = htmlHelper.escapeHTMLAttribute(altText)
            var imgTag = "<img src=\"\(dataURL)\" alt=\"\(escapedAlt)\""
            if let title, !title.isEmpty {
                imgTag += " title=\"\(htmlHelper.escapeHTMLAttribute(title))\""
            }
            imgTag += ">"
            if let linkDestination, let safeHref = HTMLBlockParser.sanitizeURL(linkDestination) {
                imgTag = "<a href=\"\(htmlHelper.escapeHTMLAttribute(safeHref))\">\(imgTag)</a>"
            }
            return "<figure class=\"leaf-image\"\(alignmentAttribute(alignment))>\(imgTag)</figure>"

        case .fallback(let label):
            return "<figure class=\"leaf-image-fallback\"\(alignmentAttribute(alignment))>\(htmlHelper.escapeHTMLText(label))</figure>"
        }
    }

    private static func renderInlineImage(
        source: String,
        altText: String,
        title: String? = nil,
        context: inout RenderContext
    ) -> String {
        switch resolveImage(source: source, altText: altText, context: &context) {
        case .inlined(let dataURL):
            let escapedAlt = htmlHelper.escapeHTMLAttribute(altText)
            var imgTag = "<img class=\"leaf-inline-image\" src=\"\(dataURL)\" alt=\"\(escapedAlt)\""
            if let title, !title.isEmpty {
                imgTag += " title=\"\(htmlHelper.escapeHTMLAttribute(title))\""
            }
            imgTag += ">"
            return imgTag

        case .fallback(let label):
            return "<span class=\"leaf-image-fallback\">\(htmlHelper.escapeHTMLText(label))</span>"
        }
    }

    private static func imageFallbackLabel(altText: String, source: String) -> String {
        let trimmedAlt = altText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedAlt.isEmpty {
            return trimmedAlt
        }
        if let normalized = MarkdownImageReferenceExtractor.normalizeLocalRelativePath(source) {
            return (normalized as NSString).lastPathComponent
        }
        let trimmedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmedSource), !url.lastPathComponent.isEmpty, url.lastPathComponent != "/" {
            return url.lastPathComponent
        }
        return trimmedSource.isEmpty ? "Image" : trimmedSource
    }

    // MARK: - Inline Rendering & Sanitization

    private static func renderInlineRuns(_ runs: [InlineRun], context: inout RenderContext) -> String {
        var output = ""
        var index = 0
        var activeRawDropTag: String? = nil

        while index < runs.count {
            let run = runs[index]
            if run.style.contains(.htmlComment) {
                index += 1
                continue
            }
            if let destination = run.linkDestination {
                var groupHTML = ""
                var cursor = index
                while cursor < runs.count, runs[cursor].linkDestination == destination {
                    if !runs[cursor].style.contains(.htmlComment) {
                        groupHTML += renderStyledRun(
                            runs[cursor],
                            activeRawDropTag: &activeRawDropTag,
                            context: &context
                        )
                    }
                    cursor += 1
                }
                if !groupHTML.isEmpty {
                    if let safeHref = HTMLBlockParser.sanitizeURL(destination) {
                        let escapedHref = htmlHelper.escapeHTMLAttribute(safeHref)
                        output += "<a href=\"\(escapedHref)\">\(groupHTML)</a>"
                    } else {
                        output += groupHTML
                    }
                }
                index = cursor
            } else {
                output += renderStyledRun(run, activeRawDropTag: &activeRawDropTag, context: &context)
                index += 1
            }
        }
        return output
    }

    private static func renderStyledRun(
        _ run: InlineRun,
        activeRawDropTag: inout String?,
        context: inout RenderContext
    ) -> String {
        guard !run.text.isEmpty else { return "" }
        var piece: String
        if let openDropTag = activeRawDropTag {
            // Continue dropping across runs until the matching closing raw HTML tag is found.
            let chars = Array(run.text)
            if let resumeIndex = findEndAfterClosingTag(named: openDropTag, in: chars, from: 0) {
                activeRawDropTag = nil
                let remainder = String(chars[resumeIndex...])
                guard !remainder.isEmpty else { return "" }
                if run.style.contains(.code) {
                    piece = "<code>\(htmlHelper.escapeHTMLText(remainder))</code>"
                } else {
                    piece = sanitizeInlineHTMLAndImages(remainder, activeRawDropTag: &activeRawDropTag, context: &context)
                }
            } else {
                return ""
            }
        } else if run.style.contains(.code) {
            piece = "<code>\(htmlHelper.escapeHTMLText(run.text))</code>"
        } else {
            piece = sanitizeInlineHTMLAndImages(run.text, activeRawDropTag: &activeRawDropTag, context: &context)
        }
        guard !piece.isEmpty else { return "" }
        if run.style.contains(.bold) {
            piece = "<strong>\(piece)</strong>"
        }
        if run.style.contains(.italic) {
            piece = "<em>\(piece)</em>"
        }
        if run.style.contains(.strikethrough) {
            piece = "<del>\(piece)</del>"
        }
        return piece
    }

    /// Strips raw HTML tags (`<script>...</script>`, event-bearing tags, unsafe `<a>`, comments)
    /// from non-code inline text, resolves inline Markdown images (`![alt](src)`) and inline `<img>`
    /// through the safe image pipeline, and preserves prose `<` comparisons.
    private static func sanitizeInlineHTMLAndImages(
        _ text: String,
        activeRawDropTag: inout String?,
        context: inout RenderContext
    ) -> String {
        guard text.contains("<") || text.contains("![") else {
            return htmlHelper.escapeHTMLText(text)
        }

        let chars = Array(text)
        let count = chars.count
        var i = 0
        var output = ""
        output.reserveCapacity(text.count)

        while i < count {
            if chars[i] == "!" && i + 1 < count && chars[i + 1] == "[" {
                if let parsedImage = parseInlineMarkdownImage(in: chars, from: i) {
                    output += renderInlineImage(
                        source: parsedImage.source,
                        altText: parsedImage.altText,
                        title: parsedImage.title,
                        context: &context
                    )
                    i = parsedImage.nextIndex
                    continue
                }
            }

            if chars[i] != "<" {
                output += escapeSingleHTMLChar(chars[i])
                i += 1
                continue
            }

            // HTML comment: <!-- ... -->
            if i + 3 < count && chars[i + 1] == "!" && chars[i + 2] == "-" && chars[i + 3] == "-" {
                var cursor = i + 4
                var closed = false
                while cursor + 2 < count {
                    if chars[cursor] == "-" && chars[cursor + 1] == "-" && chars[cursor + 2] == ">" {
                        i = cursor + 3
                        closed = true
                        break
                    }
                    cursor += 1
                }
                if !closed {
                    i = count
                }
                continue
            }

            // Closing tag: </tagName ...>
            if i + 1 < count && chars[i + 1] == "/" && i + 2 < count && isASCIIAlpha(chars[i + 2]) {
                if let tagEnd = findHTMLTagClose(in: chars, from: i + 2) {
                    i = tagEnd + 1
                    continue
                }
            }

            // Opening tag: <tagName ...>
            if i + 1 < count && isASCIIAlpha(chars[i + 1]) {
                if let tagEnd = findHTMLTagClose(in: chars, from: i + 1) {
                    var nameEnd = i + 1
                    while nameEnd <= tagEnd && isHTMLTagNameChar(chars[nameEnd]) {
                        nameEnd += 1
                    }
                    let tagName = String(chars[(i + 1)..<nameEnd]).lowercased()
                    let isSelfClosing = tagEnd > i + 1 && chars[tagEnd - 1] == "/"
                    if rawDropInlineTags.contains(tagName) {
                        i = tagEnd + 1
                        if !isSelfClosing {
                            if let resumeIndex = findEndAfterClosingTag(named: tagName, in: chars, from: i) {
                                i = resumeIndex
                            } else {
                                activeRawDropTag = tagName
                                i = count
                            }
                        }
                        continue
                    }

                    let rawTag = String(chars[i...tagEnd])
                    if let parsed = HTMLBlockParser.parseOpeningTag(rawTag) {
                        i = tagEnd + 1
                        if parsed.name == "br" {
                            output += "<br>"
                            continue
                        }
                        if parsed.name == "img" {
                            let src = parsed.attributes["src"] ?? ""
                            let alt = parsed.attributes["alt"] ?? ""
                            output += renderInlineImage(source: src, altText: alt, context: &context)
                            continue
                        }
                        // Strip all other raw inline HTML tags (including any `on*` event attributes),
                        // while preserving the text between opening and closing tags.
                        continue
                    }
                }
            }

            output += "&lt;"
            i += 1
        }

        return output
    }

    private struct ParsedInlineMarkdownImage {
        let altText: String
        let source: String
        let title: String?
        let nextIndex: Int
    }

    private static func parseInlineMarkdownImage(
        in chars: [Character],
        from start: Int
    ) -> ParsedInlineMarkdownImage? {
        let count = chars.count
        guard start + 3 < count, chars[start] == "!", chars[start + 1] == "[" else {
            return nil
        }

        // Scan alt text up to matching `]` (handling escaped `\]`).
        var i = start + 2
        var bracketDepth = 1
        var altChars: [Character] = []
        while i < count && bracketDepth > 0 {
            let ch = chars[i]
            if ch == "\\" && i + 1 < count {
                altChars.append(chars[i + 1])
                i += 2
                continue
            }
            if ch == "[" {
                bracketDepth += 1
                altChars.append(ch)
            } else if ch == "]" {
                bracketDepth -= 1
                if bracketDepth > 0 {
                    altChars.append(ch)
                }
            } else {
                altChars.append(ch)
            }
            i += 1
        }
        guard bracketDepth == 0, i < count, chars[i] == "(" else {
            return nil
        }
        i += 1
        while i < count && chars[i].isWhitespace {
            i += 1
        }
        guard i < count else { return nil }

        // Parse destination (`<...>` or bare destination up to whitespace or `)`).
        var sourceChars: [Character] = []
        if chars[i] == "<" {
            i += 1
            while i < count && chars[i] != ">" && chars[i] != "\n" {
                sourceChars.append(chars[i])
                i += 1
            }
            guard i < count, chars[i] == ">" else { return nil }
            i += 1
        } else {
            var parenDepth = 0
            while i < count {
                let ch = chars[i]
                if ch == "\\" && i + 1 < count {
                    sourceChars.append(chars[i + 1])
                    i += 2
                    continue
                }
                if ch.isWhitespace {
                    break
                }
                if ch == "(" {
                    parenDepth += 1
                    sourceChars.append(ch)
                } else if ch == ")" {
                    if parenDepth == 0 { break }
                    parenDepth -= 1
                    sourceChars.append(ch)
                } else {
                    sourceChars.append(ch)
                }
                i += 1
            }
        }

        while i < count && chars[i].isWhitespace {
            i += 1
        }

        // Parse optional title ("..." or '...').
        var title: String? = nil
        if i < count && (chars[i] == "\"" || chars[i] == "'") {
            let quote = chars[i]
            i += 1
            var titleChars: [Character] = []
            while i < count && chars[i] != quote {
                if chars[i] == "\\" && i + 1 < count {
                    titleChars.append(chars[i + 1])
                    i += 2
                    continue
                }
                titleChars.append(chars[i])
                i += 1
            }
            guard i < count, chars[i] == quote else { return nil }
            i += 1
            title = String(titleChars)
            while i < count && chars[i].isWhitespace {
                i += 1
            }
        }

        guard i < count, chars[i] == ")" else {
            return nil
        }

        return ParsedInlineMarkdownImage(
            altText: String(altChars),
            source: String(sourceChars),
            title: title,
            nextIndex: i + 1
        )
    }

    private static func findHTMLTagClose(in chars: [Character], from start: Int) -> Int? {
        var i = start
        var quote: Character?
        while i < chars.count {
            let ch = chars[i]
            if let activeQuote = quote {
                if ch == activeQuote {
                    quote = nil
                }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == ">" {
                return i
            }
            i += 1
        }
        return nil
    }

    private static func findEndAfterClosingTag(named tagName: String, in chars: [Character], from start: Int) -> Int? {
        let target = Array(tagName)
        let count = chars.count
        var i = start
        while i < count {
            if chars[i] == "<" && i + 2 + target.count <= count && chars[i + 1] == "/" {
                var matched = true
                for offset in 0..<target.count {
                    if String(chars[i + 2 + offset]).lowercased() != String(target[offset]) {
                        matched = false
                        break
                    }
                }
                if matched {
                    var cursor = i + 2 + target.count
                    while cursor < count && chars[cursor].isWhitespace {
                        cursor += 1
                    }
                    if cursor < count && chars[cursor] == ">" {
                        return cursor + 1
                    }
                }
            }
            i += 1
        }
        return nil
    }

    // MARK: - Nested Complex Markdown Block Fallback (via swift-markdown)

    private static func renderNestedMarkdownBlock(_ rawMarkdown: String, context: inout RenderContext) -> String {
        let doc = Markdown.Document(parsing: rawMarkdown, options: [.disableSmartOpts])
        return Array(doc.blockChildren)
            .map { renderMarkdownMarkupBlock($0, context: &context) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private static func renderMarkdownMarkupBlock(_ markup: any BlockMarkup, context: inout RenderContext) -> String {
        if let heading = markup as? Heading {
            let level = max(1, min(6, heading.level))
            return "<h\(level)>\(renderMarkdownInlines(heading.inlineChildren, context: &context))</h\(level)>"
        }
        if let paragraph = markup as? Paragraph {
            let inlines = Array(paragraph.inlineChildren)
            if inlines.count == 1, let img = inlines[0] as? Markdown.Image {
                return renderBlockImage(
                    source: img.source ?? "",
                    altText: img.plainText,
                    title: img.title,
                    alignment: .center,
                    linkDestination: nil,
                    context: &context
                )
            }
            let content = renderMarkdownInlines(inlines, context: &context)
            return content.isEmpty ? "" : "<p>\(content)</p>"
        }
        if let quote = markup as? BlockQuote {
            let inner = Array(quote.blockChildren)
                .map { renderMarkdownMarkupBlock($0, context: &context) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            return "<blockquote>\(inner)</blockquote>"
        }
        if let list = markup as? UnorderedList {
            let items = Array(list.listItems)
            let isTaskList = items.contains { $0.checkbox != nil }
            let itemsHTML = items.map { renderMarkdownListItem($0, context: &context) }.joined()
            return isTaskList ? "<ul class=\"leaf-task-list\">\(itemsHTML)</ul>" : "<ul>\(itemsHTML)</ul>"
        }
        if let list = markup as? OrderedList {
            let startAttr = list.startIndex > 1 ? " start=\"\(list.startIndex)\"" : ""
            let items = Array(list.listItems)
            let itemsHTML = items.map { renderMarkdownListItem($0, context: &context) }.joined()
            return "<ol\(startAttr)>\(itemsHTML)</ol>"
        }
        if let codeBlock = markup as? CodeBlock {
            let lang = codeBlock.language?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var code = codeBlock.code
            if code.hasSuffix("\r\n") { code.removeLast(2) }
            else if code.hasSuffix("\n") { code.removeLast() }
            return renderCodeBlock(code: code, language: lang)
        }
        if markup is ThematicBreak {
            return "<hr>"
        }
        if let htmlBlock = markup as? HTMLBlock {
            if HTMLBlockParser.isHTMLCommentOnly(htmlBlock.rawHTML) {
                return ""
            }
            return renderHTMLBlock(htmlBlock.rawHTML, context: &context)
        }
        if let table = markup as? Markdown.Table {
            let alignments: [TableColumnAlignment] = table.columnAlignments.map {
                switch $0 {
                case .center: return .center
                case .right: return .right
                case .left, nil: return .left
                }
            }
            var html = "<table><thead><tr>"
            for (col, cell) in Array(table.head.cells).enumerated() {
                let align = col < alignments.count ? alignments[col] : .left
                html += "<th style=\"text-align: \(align.rawValue);\">\(renderMarkdownInlines(cell.inlineChildren, context: &context))</th>"
            }
            html += "</tr></thead><tbody>"
            for row in table.body.rows {
                html += "<tr>"
                for (col, cell) in Array(row.cells).enumerated() {
                    let align = col < alignments.count ? alignments[col] : .left
                    html += "<td style=\"text-align: \(align.rawValue);\">\(renderMarkdownInlines(cell.inlineChildren, context: &context))</td>"
                }
                html += "</tr>"
            }
            html += "</tbody></table>"
            return html
        }
        return "<p>\(htmlHelper.escapeHTMLText(markup.format()))</p>"
    }

    private static func renderMarkdownListItem(_ item: ListItem, context: inout RenderContext) -> String {
        let inner = Array(item.blockChildren)
            .map { renderMarkdownMarkupBlock($0, context: &context) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        switch item.checkbox {
        case .checked:
            return "<li class=\"leaf-task-item\"><input type=\"checkbox\" checked disabled> \(inner)</li>"
        case .unchecked:
            return "<li class=\"leaf-task-item\"><input type=\"checkbox\" disabled> \(inner)</li>"
        case nil:
            return "<li>\(inner)</li>"
        }
    }

    private static func renderMarkdownInlines(
        _ children: some Sequence<any InlineMarkup>,
        context: inout RenderContext
    ) -> String {
        var activeRawDropTag: String? = nil
        return renderMarkdownInlines(children, activeRawDropTag: &activeRawDropTag, context: &context)
    }

    private static func renderMarkdownInlines(
        _ children: some Sequence<any InlineMarkup>,
        activeRawDropTag: inout String?,
        context: inout RenderContext
    ) -> String {
        var output = ""
        for child in children {
            if let openDropTag = activeRawDropTag {
                let rawText: String
                if let html = child as? InlineHTML {
                    rawText = html.rawHTML
                } else {
                    rawText = child.format()
                }
                let chars = Array(rawText)
                if let resume = findEndAfterClosingTag(named: openDropTag, in: chars, from: 0) {
                    activeRawDropTag = nil
                    let remainder = String(chars[resume...])
                    if !remainder.isEmpty {
                        output += sanitizeInlineHTMLAndImages(remainder, activeRawDropTag: &activeRawDropTag, context: &context)
                    }
                }
                continue
            }

            switch child {
            case let text as Text:
                output += htmlHelper.escapeHTMLText(text.string)
            case is SoftBreak:
                output += " "
            case is LineBreak:
                output += "<br>"
            case let code as InlineCode:
                output += "<code>\(htmlHelper.escapeHTMLText(code.code))</code>"
            case let strong as Strong:
                output += "<strong>\(renderMarkdownInlines(strong.inlineChildren, activeRawDropTag: &activeRawDropTag, context: &context))</strong>"
            case let emphasis as Emphasis:
                output += "<em>\(renderMarkdownInlines(emphasis.inlineChildren, activeRawDropTag: &activeRawDropTag, context: &context))</em>"
            case let strike as Strikethrough:
                output += "<del>\(renderMarkdownInlines(strike.inlineChildren, activeRawDropTag: &activeRawDropTag, context: &context))</del>"
            case let link as Link:
                let inner = renderMarkdownInlines(link.inlineChildren, activeRawDropTag: &activeRawDropTag, context: &context)
                if let dest = link.destination, let safeHref = HTMLBlockParser.sanitizeURL(dest) {
                    output += "<a href=\"\(htmlHelper.escapeHTMLAttribute(safeHref))\">\(inner)</a>"
                } else {
                    output += inner
                }
            case let image as Markdown.Image:
                output += renderInlineImage(
                    source: image.source ?? "",
                    altText: image.plainText,
                    title: image.title,
                    context: &context
                )
            case let html as InlineHTML:
                output += sanitizeInlineHTMLAndImages(html.rawHTML, activeRawDropTag: &activeRawDropTag, context: &context)
            default:
                output += htmlHelper.escapeHTMLText(child.format())
            }
        }
        return output
    }

    private static func isASCIIAlpha(_ ch: Character) -> Bool {
        ch.isASCII && ch.isLetter
    }

    private static func isHTMLTagNameChar(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == ":")
    }

    private static func escapeSingleHTMLChar(_ ch: Character) -> String {
        switch ch {
        case "&": return "&amp;"
        case "<": return "&lt;"
        case ">": return "&gt;"
        default: return String(ch)
        }
    }

    private static func renderBlockquotes(
        _ items: [(depth: Int, runs: [InlineRun])],
        context: inout RenderContext
    ) -> String {
        var output = ""
        var currentDepth = 0
        for item in items {
            while currentDepth < item.depth {
                output += "<blockquote>"
                currentDepth += 1
            }
            while currentDepth > item.depth {
                output += "</blockquote>"
                currentDepth -= 1
            }
            output += "<p>\(renderInlineRuns(item.runs, context: &context))</p>"
        }
        while currentDepth > 0 {
            output += "</blockquote>"
            currentDepth -= 1
        }
        return output
    }

    private static func renderListItems(
        _ items: [(kind: ListItemKind, depth: Int, runs: [InlineRun])],
        context: inout RenderContext
    ) -> String {
        enum ContainerTag: Equatable {
            case ul
            case ol
        }

        struct OpenList {
            let tag: ContainerTag
            var hasOpenItem: Bool
        }

        func containerTag(for kind: ListItemKind) -> ContainerTag {
            if case .ordered = kind { return .ol }
            return .ul
        }

        func openingTag(for kind: ListItemKind) -> String {
            switch kind {
            case .ordered(let number):
                return number > 1 ? "<ol start=\"\(number)\">" : "<ol>"
            case .task:
                return "<ul class=\"leaf-task-list\">"
            case .unordered:
                return "<ul>"
            }
        }

        func closingTag(for tag: ContainerTag) -> String {
            tag == .ol ? "</ol>" : "</ul>"
        }

        var output = ""
        var stack: [OpenList] = []
        let baseDepth = items.map(\.depth).min() ?? 0

        for item in items {
            let normalizedDepth = max(0, item.depth - baseDepth)
            let desiredTag = containerTag(for: item.kind)

            while stack.count > normalizedDepth + 1 {
                let closed = stack.removeLast()
                if closed.hasOpenItem { output += "</li>" }
                output += closingTag(for: closed.tag)
            }

            if stack.count == normalizedDepth + 1, let top = stack.last, top.tag != desiredTag {
                let closed = stack.removeLast()
                if closed.hasOpenItem { output += "</li>" }
                output += closingTag(for: closed.tag)
            }

            while stack.count < normalizedDepth + 1 {
                if !stack.isEmpty && !stack[stack.count - 1].hasOpenItem {
                    output += "<li>"
                    stack[stack.count - 1].hasOpenItem = true
                }
                let isTargetLevel = stack.count == normalizedDepth
                output += isTargetLevel ? openingTag(for: item.kind) : "<ul>"
                stack.append(OpenList(tag: isTargetLevel ? desiredTag : .ul, hasOpenItem: false))
            }

            if let lastIdx = stack.indices.last, stack[lastIdx].hasOpenItem {
                output += "</li>"
                stack[lastIdx].hasOpenItem = false
            }

            if case .task(let checked) = item.kind {
                output += "<li class=\"leaf-task-item\">"
                output += checked
                    ? "<input type=\"checkbox\" checked disabled> "
                    : "<input type=\"checkbox\" disabled> "
            } else {
                output += "<li>"
            }
            output += renderInlineRuns(item.runs, context: &context)
            stack[stack.count - 1].hasOpenItem = true
        }

        while !stack.isEmpty {
            let closed = stack.removeLast()
            if closed.hasOpenItem { output += "</li>" }
            output += closingTag(for: closed.tag)
        }

        return output
    }

    private static func renderTable(_ table: TableData, context: inout RenderContext) -> String {
        func alignmentStyle(_ alignment: TableColumnAlignment) -> String {
            " style=\"text-align: \(alignment.rawValue);\""
        }

        var html = "<table><thead><tr>"
        for (col, cell) in table.headers.enumerated() {
            let alignment = col < table.alignments.count ? table.alignments[col] : .left
            html += "<th\(alignmentStyle(alignment))>\(renderInlineRuns(cell.runs, context: &context))</th>"
        }
        html += "</tr></thead>"

        if !table.rows.isEmpty {
            html += "<tbody>"
            for row in table.rows {
                html += "<tr>"
                for (col, cell) in row.enumerated() {
                    let alignment = col < table.alignments.count ? table.alignments[col] : .left
                    html += "<td\(alignmentStyle(alignment))>\(renderInlineRuns(cell.runs, context: &context))</td>"
                }
                html += "</tr>"
            }
            html += "</tbody>"
        }
        html += "</table>"
        return html
    }

    private static func renderCodeBlock(code: String, language: String) -> String {
        let trimmedLang = language.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLang = SyntaxLanguage.resolve(trimmedLang)
        let spans = SyntaxHighlighter.highlight(code: code, language: resolvedLang)
        let highlightedHTML = applySyntaxHighlighting(code: code, spans: spans)

        if trimmedLang.isEmpty {
            return "<pre class=\"leaf-code\"><code>\(highlightedHTML)</code></pre>"
        }
        let escapedLang = htmlHelper.escapeHTMLAttribute(trimmedLang)
        return "<pre class=\"leaf-code\"><code class=\"language-\(escapedLang)\">\(highlightedHTML)</code></pre>"
    }

    private static func applySyntaxHighlighting(code: String, spans: [SyntaxHighlightSpan]) -> String {
        guard !spans.isEmpty else {
            return htmlHelper.escapeHTMLText(code)
        }
        let nsCode = code as NSString
        let totalLength = nsCode.length
        let sorted = spans.sorted { lhs, rhs in
            if lhs.utf16Range.lowerBound != rhs.utf16Range.lowerBound {
                return lhs.utf16Range.lowerBound < rhs.utf16Range.lowerBound
            }
            return lhs.utf16Range.upperBound < rhs.utf16Range.upperBound
        }

        var output = ""
        output.reserveCapacity(code.count + spans.count * 28)
        var cursor = 0

        for span in sorted {
            let start = max(cursor, min(span.utf16Range.lowerBound, totalLength))
            let end = max(start, min(span.utf16Range.upperBound, totalLength))
            guard end > start else { continue }
            if start > cursor {
                let plain = nsCode.substring(with: NSRange(location: cursor, length: start - cursor))
                output += htmlHelper.escapeHTMLText(plain)
            }
            let tokenText = nsCode.substring(with: NSRange(location: start, length: end - start))
            output += "<span class=\"\(cssClass(for: span.kind))\">\(htmlHelper.escapeHTMLText(tokenText))</span>"
            cursor = end
        }

        if cursor < totalLength {
            let tail = nsCode.substring(with: NSRange(location: cursor, length: totalLength - cursor))
            output += htmlHelper.escapeHTMLText(tail)
        }
        return output
    }

    private static func cssClass(for kind: SyntaxTokenKind) -> String {
        switch kind {
        case .keyword: return "tok-keyword"
        case .type: return "tok-type"
        case .string: return "tok-string"
        case .number: return "tok-number"
        case .comment: return "tok-comment"
        case .attribute: return "tok-attribute"
        case .property: return "tok-property"
        }
    }

    private static func formatByteLimit(_ bytes: Int) -> String {
        if bytes >= 1_048_576 && bytes % 1_048_576 == 0 {
            return "\(bytes / 1_048_576) MiB"
        }
        if bytes >= 1_024 && bytes % 1_024 == 0 {
            return "\(bytes / 1_024) KiB"
        }
        return "\(bytes) bytes"
    }

    // MARK: - Self-Contained HTML Shell & Theme CSS

    private static func wrapHTMLDocument(bodyHTML: String) -> String {
        """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline';">
        <style>
        \(previewCSS)
        </style>
        </head>
        <body>
        <article class="leaf-doc">
        \(bodyHTML)
        </article>
        </body>
        </html>
        """
    }

    private static let previewCSS: String = """
    :root {
      color-scheme: light dark;
      --bg: #ffffff;
      --surface: #f8f8f8;
      --text: #333333;
      --text-secondary: #777777;
      --text-tertiary: #949494;
      --link: #4183c4;
      --border: #dfe2e5;
      --heading-rule: #eeeeee;
      --hr: #e7e7e7;
      --code-bg: #f8f8f8;
      --code-border: #e7eaed;
      --inline-code-bg: #f3f4f4;
      --inline-code-border: #e7eaed;
      --table-stripe: #f8f8f8;
      --quote-bar: #dfe2e5;
      --tok-keyword: #770088;
      --tok-type: #0055aa;
      --tok-string: #aa1111;
      --tok-number: #116644;
      --tok-comment: #aa5500;
      --tok-attribute: #0000cc;
      --tok-property: #0055aa;
    }
    @media (prefers-color-scheme: dark) {
      :root {
        --bg: #24273a;
        --surface: #1e2030;
        --text: #cad3f5;
        --text-secondary: #a5adcb;
        --text-tertiary: #939ab7;
        --link: #8aadf4;
        --border: #494d64;
        --heading-rule: #363a4f;
        --hr: #494d64;
        --code-bg: #1e2030;
        --code-border: #363a4f;
        --inline-code-bg: rgba(202, 211, 245, 0.11);
        --inline-code-border: rgba(147, 154, 183, 0.22);
        --table-stripe: #1e2030;
        --quote-bar: rgba(183, 189, 248, 0.72);
        --tok-keyword: #c6a0f6;
        --tok-type: #eed49f;
        --tok-string: #a6da95;
        --tok-number: #f5a97f;
        --tok-comment: #939ab7;
        --tok-attribute: #8bd5ca;
        --tok-property: #8aadf4;
      }
    }
    * { box-sizing: border-box; }
    html, body {
      margin: 0;
      padding: 0;
      background: var(--bg);
      color: var(--text);
      font-family: -apple-system, BlinkMacSystemFont, "Helvetica Neue", "PingFang SC", sans-serif;
      font-size: 15px;
      line-height: 1.65;
      -webkit-font-smoothing: antialiased;
    }
    .leaf-doc {
      max-width: 780px;
      margin: 0 auto;
      padding: 28px 32px 44px;
      word-wrap: break-word;
    }
    .leaf-front-matter {
      margin: 0 0 22px;
      padding: 12px 14px;
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: 8px;
      font-size: 13px;
      line-height: 1.5;
    }
    .leaf-fm-row {
      display: flex;
      gap: 12px;
      padding: 3px 0;
      align-items: baseline;
    }
    .leaf-fm-key {
      min-width: 96px;
      color: var(--text-secondary);
      font-weight: 500;
      flex-shrink: 0;
    }
    .leaf-fm-value {
      color: var(--text);
      min-width: 0;
    }
    .leaf-fm-tag {
      display: inline-block;
      padding: 1px 7px;
      margin: 1px 2px 1px 0;
      border-radius: 999px;
      background: var(--inline-code-bg);
      border: 1px solid var(--inline-code-border);
      font-size: 12px;
    }
    .leaf-fm-raw {
      white-space: pre-wrap;
      font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
      font-size: 12px;
      color: var(--text-secondary);
    }
    .leaf-fm-empty { color: var(--text-tertiary); }
    h1, h2, h3, h4, h5, h6 {
      margin: 1.35em 0 0.55em;
      font-weight: 650;
      line-height: 1.28;
      color: var(--text);
    }
    .leaf-doc > h1:first-child, .leaf-doc > h2:first-child { margin-top: 0; }
    h1 { font-size: 1.9em; padding-bottom: 0.25em; border-bottom: 1px solid var(--heading-rule); }
    h2 { font-size: 1.45em; padding-bottom: 0.2em; border-bottom: 1px solid var(--heading-rule); }
    h3 { font-size: 1.2em; }
    h4 { font-size: 1.05em; }
    h5, h6 { font-size: 0.95em; color: var(--text-secondary); }
    p { margin: 0.7em 0; }
    a { color: var(--link); text-decoration: none; }
    a:hover { text-decoration: underline; }
    blockquote {
      margin: 0.85em 0;
      padding: 0.1em 0 0.1em 14px;
      border-left: 3px solid var(--quote-bar);
      color: var(--text-secondary);
    }
    ul, ol { margin: 0.65em 0; padding-left: 1.6em; }
    li { margin: 0.25em 0; }
    ul.leaf-task-list { list-style: none; padding-left: 0.2em; }
    li.leaf-task-item input[type="checkbox"] { margin-right: 6px; vertical-align: middle; }
    code {
      font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
      font-size: 0.88em;
      padding: 0.12em 0.36em;
      border-radius: 4px;
      background: var(--inline-code-bg);
      border: 1px solid var(--inline-code-border);
    }
    pre.leaf-code {
      margin: 1em 0;
      padding: 12px 14px;
      overflow-x: auto;
      background: var(--code-bg);
      border: 1px solid var(--code-border);
      border-radius: 8px;
      line-height: 1.5;
    }
    pre.leaf-code code {
      padding: 0;
      border: none;
      background: transparent;
      font-size: 13px;
    }
    table {
      width: 100%;
      border-collapse: collapse;
      margin: 1em 0;
      font-size: 14px;
    }
    th, td {
      padding: 7px 11px;
      border: 1px solid var(--border);
    }
    thead th {
      background: var(--table-stripe);
      font-weight: 600;
    }
    tbody tr:nth-child(even) { background: var(--table-stripe); }
    hr {
      border: none;
      border-top: 1px solid var(--hr);
      margin: 1.5em 0;
    }
    figure.leaf-image {
      margin: 1em 0;
      text-align: center;
    }
    figure.leaf-image img {
      max-width: 100%;
      height: auto;
      border-radius: 6px;
    }
    img.leaf-inline-image {
      max-width: 100%;
      height: auto;
      vertical-align: middle;
    }
    .leaf-image-fallback {
      display: inline-block;
      margin: 0.5em 0;
      padding: 6px 10px;
      border-radius: 6px;
      background: var(--surface);
      border: 1px dashed var(--border);
      color: var(--text-secondary);
      font-size: 13px;
    }
    .leaf-truncated {
      margin-top: 20px;
      padding: 10px 14px;
      border-radius: 8px;
      background: var(--surface);
      border: 1px solid var(--border);
      color: var(--text-secondary);
      font-size: 13px;
      text-align: center;
    }
    .tok-keyword { color: var(--tok-keyword); }
    .tok-type { color: var(--tok-type); }
    .tok-string { color: var(--tok-string); }
    .tok-number { color: var(--tok-number); }
    .tok-comment { color: var(--tok-comment); }
    .tok-attribute { color: var(--tok-attribute); }
    .tok-property { color: var(--tok-property); }
    """
}
