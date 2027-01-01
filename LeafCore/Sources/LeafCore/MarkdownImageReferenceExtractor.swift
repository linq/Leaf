import Foundation
import Markdown

/// Extracts and normalizes local relative image paths referenced by a Markdown Document or EditorSession.
public enum MarkdownImageReferenceExtractor {
    private struct ImageWalker: MarkupWalker {
        var rawSources: [String] = []

        mutating func visitImage(_ image: Markdown.Image) {
            if let source = image.source, !source.isEmpty {
                rawSources.append(source)
            }
            descendInto(image)
        }

        mutating func visitHTMLBlock(_ html: Markdown.HTMLBlock) {
            rawSources.append(contentsOf: HTMLBlockParser.extractImageSources(from: html.rawHTML))
        }

        mutating func visitInlineHTML(_ inlineHTML: Markdown.InlineHTML) {
            rawSources.append(contentsOf: HTMLBlockParser.extractImageSources(from: inlineHTML.rawHTML))
        }
    }

    /// Extracts deduplicated, normalized local relative image paths from raw Markdown text,
    /// preserving first-seen order. Covers standard inline images, reference-style images,
    /// and HTML `<img>` tags while ignoring code blocks, inline code, HTML comments, and non-local URLs.
    public static func extractLocalRelativePaths(from markdown: String) -> [String] {
        guard !markdown.isEmpty else { return [] }
        let bodySource = FrontMatterParser.extract(from: markdown).bodySource
        guard !bodySource.isEmpty else { return [] }

        let document = Markdown.Document(parsing: bodySource, options: [.disableSmartOpts])
        var walker = ImageWalker()
        walker.visit(document)

        var seen: Set<String> = []
        var result: [String] = []
        for rawSource in walker.rawSources {
            guard let normalized = normalizeLocalRelativePath(rawSource) else { continue }
            if seen.insert(normalized).inserted {
                result.append(normalized)
            }
        }
        return result
    }

    /// Extracts deduplicated, normalized local relative image paths from the live in-memory state
    /// of an `EditorSession` (covering both Rendered Mode and Source Mode unsaved edits).
    public static func extractLocalRelativePaths(from session: EditorSession) -> [String] {
        extractLocalRelativePaths(from: session.sourceText)
    }

    /// Normalizes a raw Markdown or HTML image destination into a clean POSIX relative path.
    /// Returns `nil` for empty paths, root-relative/absolute paths, protocol-relative URLs,
    /// directory paths, and URI schemes such as `http://`, `https://`, `data:`, `file:`, `mailto:`, etc.
    public static func normalizeLocalRelativePath(_ rawPath: String) -> String? {
        var candidate = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return nil }

        // Strip optional surrounding angle brackets (`<assets/my shot.png>`).
        if candidate.hasPrefix("<"), candidate.hasSuffix(">"), candidate.count >= 2 {
            candidate = String(candidate.dropFirst().dropLast())
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !candidate.isEmpty else { return nil }
        }

        // Reject protocol-relative (`//cdn.example.com/...`) and absolute/root-relative (`/static/...`) paths.
        if candidate.hasPrefix("/") {
            return nil
        }

        // Reject URI schemes such as `http:`, `https:`, `data:`, `ftp:`, `mailto:`, `file:`, `javascript:`.
        if hasURIScheme(candidate) {
            return nil
        }

        // Strip `#fragment` and `?query` before percent-decoding so `%23` / `%3F` in filenames survive decoding.
        if let hashIndex = candidate.firstIndex(of: "#") {
            candidate = String(candidate[..<hashIndex])
        }
        if let queryIndex = candidate.firstIndex(of: "?") {
            candidate = String(candidate[..<queryIndex])
        }
        candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return nil }

        // Percent-decode URL-encoded path segments (e.g. `%20` -> space, UTF-8 CJK filenames).
        let decoded = candidate.removingPercentEncoding ?? candidate
        guard !decoded.isEmpty, !decoded.hasPrefix("/"), !decoded.hasSuffix("/"), !hasURIScheme(decoded) else {
            return nil
        }

        // Normalize POSIX relative path segments: collapse `.` and `//`, resolve interior `..`
        // while preserving leading `..` segments for sibling/parent Workspace references.
        let rawSegments = decoded.split(separator: "/", omittingEmptySubsequences: true)
        var stack: [String] = []
        for segmentSub in rawSegments {
            let segment = String(segmentSub)
            if segment == "." {
                continue
            } else if segment == ".." {
                if let last = stack.last, last != ".." {
                    stack.removeLast()
                } else {
                    stack.append("..")
                }
            } else {
                stack.append(segment)
            }
        }

        guard !stack.isEmpty else { return nil }
        if stack.allSatisfy({ $0 == ".." }) {
            return nil
        }
        return stack.joined(separator: "/")
    }

    private static func hasURIScheme(_ string: String) -> Bool {
        let compactScalars = string.unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0)
        }
        let compact = String(String.UnicodeScalarView(compactScalars))
        guard let colonIndex = compact.firstIndex(of: ":") else {
            return false
        }
        let prefix = compact[..<colonIndex]
        guard let first = prefix.first, first.isASCII && first.isLetter else {
            return false
        }
        return prefix.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "+" || ch == "-" || ch == ".")
        }
    }
}
