import Foundation
import Markdown

internal struct StoredBlock: Equatable, Sendable {
    var block: Block
    /// Exact original Markdown slice for this top-level block when clean.
    var rawMarkdown: String?
    /// Exact inter-block separator (or leading trivia for index 0) preceding this block in the original Document.
    var separatorBefore: String?

    mutating func markDirty(runs: [InlineRun]) {
        block.runs = runs.isEmpty ? [InlineRun(text: "")] : runs
        block.isDirty = true
        rawMarkdown = nil
    }
}

internal struct ParsedDocument: Equatable, Sendable {
    var blocks: [StoredBlock]
    var trailingTrivia: String
    var lineEnding: String
}

/// Internal parser protocol encapsulating `swift-markdown` (ADR-0004).
internal protocol MarkdownParsing: Sendable {
    func parse(_ source: String) -> ParsedDocument
}

internal struct SwiftMarkdownParser: MarkdownParsing {
    func parse(_ source: String) -> ParsedDocument {
        let lineEnding = source.contains("\r\n") ? "\r\n" : "\n"
        guard !source.isEmpty else {
            return ParsedDocument(
                blocks: [
                    StoredBlock(
                        block: Block(kind: .paragraph, runs: [InlineRun(text: "")], isDirty: false),
                        rawMarkdown: "",
                        separatorBefore: ""
                    )
                ],
                trailingTrivia: "",
                lineEnding: lineEnding
            )
        }

        let document = Markdown.Document(parsing: source)
        let lineIndex = UTF8LineIndex(source: source)
        var storedBlocks: [StoredBlock] = []
        var cursor = source.utf8.startIndex

        for child in document.blockChildren {
            guard let range = child.range else { continue }
            guard let rawRange = lineIndex.utf8Range(for: range) else { continue }

            let start = max(cursor, rawRange.lowerBound)
            var end = max(start, min(rawRange.upperBound, source.utf8.endIndex))
            end = trimmingSingleTrailingLineBreak(in: source, start: start, end: end)
            end = extendingToEndOfLine(in: source, from: end)

            let separator = String(source.utf8[cursor..<start]) ?? ""
            let rawSlice = String(source.utf8[start..<end]) ?? ""
            cursor = end

            let block = convertBlock(child, rawSlice: rawSlice)
            storedBlocks.append(
                StoredBlock(
                    block: block,
                    rawMarkdown: rawSlice,
                    separatorBefore: separator
                )
            )
        }

        if storedBlocks.isEmpty {
            // Whitespace-only Document: keep a single editable paragraph while preserving original bytes until edited.
            return ParsedDocument(
                blocks: [
                    StoredBlock(
                        block: Block(kind: .paragraph, runs: [InlineRun(text: "")], isDirty: false),
                        rawMarkdown: source,
                        separatorBefore: ""
                    )
                ],
                trailingTrivia: "",
                lineEnding: lineEnding
            )
        }

        let trailingTrivia = String(source.utf8[cursor..<source.utf8.endIndex]) ?? ""
        return ParsedDocument(
            blocks: storedBlocks,
            trailingTrivia: trailingTrivia,
            lineEnding: lineEnding
        )
    }

    private func trimmingSingleTrailingLineBreak(
        in source: String,
        start: String.UTF8View.Index,
        end: String.UTF8View.Index
    ) -> String.UTF8View.Index {
        guard end > start else { return end }
        let prev = source.utf8.index(before: end)
        if source.utf8[prev] == UInt8(ascii: "\n") {
            if prev > start {
                let beforePrev = source.utf8.index(before: prev)
                if source.utf8[beforePrev] == UInt8(ascii: "\r") {
                    return beforePrev
                }
            }
            return prev
        }
        return end
    }

    private func extendingToEndOfLine(
        in source: String,
        from index: String.UTF8View.Index
    ) -> String.UTF8View.Index {
        var cursor = index
        while cursor < source.utf8.endIndex {
            let byte = source.utf8[cursor]
            if byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") {
                break
            }
            cursor = source.utf8.index(after: cursor)
        }
        return cursor
    }

    private func convertBlock(_ markup: any BlockMarkup, rawSlice: String) -> Block {
        if let heading = markup as? Heading {
            let level = max(1, min(6, heading.level))
            let runs = extractInlineRuns(from: heading.inlineChildren)
            return Block(kind: .heading(level: level), runs: runs, isDirty: false)
        }
        if let paragraph = markup as? Paragraph {
            let runs = extractInlineRuns(from: paragraph.inlineChildren)
            return Block(kind: .paragraph, runs: runs, isDirty: false)
        }
        return Block(kind: .rawMarkdown, runs: [InlineRun(text: rawSlice)], isDirty: false)
    }

    private func extractInlineRuns(
        from children: some Sequence<any InlineMarkup>,
        inheritedStyle: InlineStyle = [],
        inheritedLink: String? = nil
    ) -> [InlineRun] {
        var runs: [InlineRun] = []
        for child in children {
            switch child {
            case let text as Text:
                runs.appendMerged(InlineRun(text: text.string, style: inheritedStyle, linkDestination: inheritedLink))
            case is SoftBreak, is LineBreak:
                runs.appendMerged(InlineRun(text: "\n", style: inheritedStyle, linkDestination: inheritedLink))
            case let inlineCode as InlineCode:
                runs.appendMerged(InlineRun(text: inlineCode.code, style: inheritedStyle.union(.code), linkDestination: inheritedLink))
            case let emphasis as Emphasis:
                for run in extractInlineRuns(from: emphasis.inlineChildren, inheritedStyle: inheritedStyle.union(.italic), inheritedLink: inheritedLink) {
                    runs.appendMerged(run)
                }
            case let strong as Strong:
                for run in extractInlineRuns(from: strong.inlineChildren, inheritedStyle: inheritedStyle.union(.bold), inheritedLink: inheritedLink) {
                    runs.appendMerged(run)
                }
            case let strikethrough as Strikethrough:
                for run in extractInlineRuns(from: strikethrough.inlineChildren, inheritedStyle: inheritedStyle.union(.strikethrough), inheritedLink: inheritedLink) {
                    runs.appendMerged(run)
                }
            case let link as Link:
                for run in extractInlineRuns(from: link.inlineChildren, inheritedStyle: inheritedStyle, inheritedLink: link.destination) {
                    runs.appendMerged(run)
                }
            case let image as Image:
                runs.appendMerged(InlineRun(text: image.format(), style: inheritedStyle, linkDestination: inheritedLink))
            case let html as InlineHTML:
                runs.appendMerged(InlineRun(text: html.rawHTML, style: inheritedStyle, linkDestination: inheritedLink))
            default:
                let text = child.format()
                if !text.isEmpty {
                    runs.appendMerged(InlineRun(text: text, style: inheritedStyle, linkDestination: inheritedLink))
                }
            }
        }
        return runs.isEmpty ? [InlineRun(text: "")] : runs
    }
}

/// Maps 1-based `(line, utf8Column)` locations from `swift-markdown` to `String.UTF8View.Index`.
private struct UTF8LineIndex {
    private let source: String
    private let lineStarts: [String.UTF8View.Index]

    init(source: String) {
        self.source = source
        var starts: [String.UTF8View.Index] = [source.utf8.startIndex]
        var index = source.utf8.startIndex
        while index < source.utf8.endIndex {
            let byte = source.utf8[index]
            let next = source.utf8.index(after: index)
            if byte == UInt8(ascii: "\n") {
                starts.append(next)
            }
            index = next
        }
        self.lineStarts = starts
    }

    func utf8Range(for range: SourceRange) -> Range<String.UTF8View.Index>? {
        guard let lower = index(for: range.lowerBound),
              let upper = index(for: range.upperBound) else {
            return nil
        }
        return lower..<max(lower, upper)
    }

    private func index(for location: SourceLocation) -> String.UTF8View.Index? {
        guard location.line >= 1, location.line <= lineStarts.count else { return nil }
        let lineStart = lineStarts[location.line - 1]
        let lineLimit: String.UTF8View.Index = location.line < lineStarts.count
            ? lineStarts[location.line]
            : source.utf8.endIndex
        let byteOffset = max(0, location.column - 1)
        let target = source.utf8.index(lineStart, offsetBy: byteOffset, limitedBy: lineLimit) ?? lineLimit
        return min(target, source.utf8.endIndex)
    }
}
