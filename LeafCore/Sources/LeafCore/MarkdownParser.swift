import Foundation
import Markdown

internal enum UnorderedListMarker: String, Equatable, Hashable, Sendable {
    case hyphen = "-"
    case asterisk = "*"
    case plus = "+"
}

internal enum OrderedListDelimiter: String, Equatable, Hashable, Sendable {
    case period = "."
    case parenthesis = ")"
}

internal struct ListFormatting: Equatable, Hashable, Sendable {
    var unorderedMarker: UnorderedListMarker = .hyphen
    var orderedDelimiter: OrderedListDelimiter = .period
    var indentWidth: Int = 2
    /// Exact original leading space count parsed from disk for this item's original depth, if known.
    var originalLeadingSpaces: Int? = nil
    var originalDepth: Int? = nil

    func leadingSpacesForDepth(_ depth: Int) -> Int {
        guard depth > 0 else { return 0 }
        if let originalLeadingSpaces, let originalDepth, originalDepth == depth {
            return originalLeadingSpaces
        }
        return depth * max(2, indentWidth)
    }
}

internal struct StoredBlock: Equatable, Sendable {
    var block: Block
    /// Exact original Markdown slice for this block when clean.
    var rawMarkdown: String?
    /// Exact inter-block separator (or leading trivia for index 0) preceding this block in the original Document.
    var separatorBefore: String?
    /// Original list marker/delimiter/indent metadata so dirty list items preserve original style.
    var listFormatting: ListFormatting = ListFormatting()

    mutating func markDirty(runs: [InlineRun]) {
        block.runs = Self.normalizedRuns(runs, for: block.kind)
        block.isDirty = true
        rawMarkdown = nil
    }

    mutating func markDirty(kind: BlockKind, runs: [InlineRun]? = nil) {
        block.kind = kind
        if let runs {
            block.runs = Self.normalizedRuns(runs, for: kind)
        } else if !kind.supportsInlineFormatting {
            block.runs = Self.normalizedRuns(block.runs, for: kind)
        }
        block.isDirty = true
        rawMarkdown = nil
    }

    private static func normalizedRuns(_ runs: [InlineRun], for kind: BlockKind) -> [InlineRun] {
        if kind.isAtomicHeavyBlock {
            return [InlineRun(text: "")]
        }
        if !kind.supportsInlineFormatting {
            return [InlineRun(text: runs.map(\.text).joined())]
        }
        return runs.isEmpty ? [InlineRun(text: "")] : runs
    }
}

internal struct ParsedDocument: Equatable, Sendable {
    var blocks: [StoredBlock]
    var trailingTrivia: String
    var lineEnding: String
    var lineEndingProfile: LineEndingProfile = .lf
    var referenceLinkDefinitions: [ReferenceLinkDefinition] = []
    var leadingBOM: String = ""
    var frontMatter: FrontMatterStorage? = nil
    var frontMatterPrefixUTF16Length: Int = 0
}

/// Internal parser protocol encapsulating `swift-markdown` (ADR-0004).
internal protocol MarkdownParsing: Sendable {
    func parse(_ source: String) -> ParsedDocument
}

internal struct SwiftMarkdownParser: MarkdownParsing {
    private struct ParseContext {
        let source: String
        let lineIndex: UTF8LineIndex
        var cursor: String.UTF8View.Index
        var storedBlocks: [StoredBlock] = []

        init(source: String) {
            self.source = source
            self.lineIndex = UTF8LineIndex(source: source)
            self.cursor = source.utf8.startIndex
        }

        mutating func sliceRange(
            lowerBound: String.UTF8View.Index,
            upperBound: String.UTF8View.Index
        ) -> (separator: String, rawSlice: String) {
            let start = max(cursor, lowerBound)
            var end = max(start, min(upperBound, source.utf8.endIndex))
            end = trimmingSingleTrailingLineBreak(start: start, end: end)
            end = extendingToEndOfLine(from: end)

            let separator = String(source.utf8[cursor..<start]) ?? ""
            let rawSlice = String(source.utf8[start..<end]) ?? ""
            cursor = end
            return (separator, rawSlice)
        }

        mutating func sliceSingleLine(from lineStart: String.UTF8View.Index) -> (separator: String, rawSlice: String) {
            let start = max(cursor, lineStart)
            let end = extendingToEndOfLine(from: start)
            let separator = String(source.utf8[cursor..<start]) ?? ""
            let rawSlice = String(source.utf8[start..<end]) ?? ""
            cursor = end
            return (separator, rawSlice)
        }

        private func trimmingSingleTrailingLineBreak(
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

        private func extendingToEndOfLine(from index: String.UTF8View.Index) -> String.UTF8View.Index {
            var pos = index
            while pos < source.utf8.endIndex {
                let byte = source.utf8[pos]
                if byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") {
                    break
                }
                pos = source.utf8.index(after: pos)
            }
            return pos
        }
    }

    func parse(_ source: String) -> ParsedDocument {
        let extraction = FrontMatterParser.extract(from: source)
        let bodySource = extraction.bodySource
        let lineEndingProfile = LineEndingPreserver.analyze(bodySource)
        let lineEnding = FrontMatterParser.resolveDocumentLineEnding(
            bodyMarkdown: bodySource,
            bodyProfile: lineEndingProfile,
            frontMatter: extraction.frontMatter
        )

        guard !bodySource.isEmpty else {
            return ParsedDocument(
                blocks: [
                    StoredBlock(
                        block: Block(kind: .paragraph, runs: [InlineRun(text: "")], isDirty: false),
                        rawMarkdown: "",
                        separatorBefore: ""
                    )
                ],
                trailingTrivia: "",
                lineEnding: lineEnding,
                lineEndingProfile: lineEndingProfile,
                leadingBOM: extraction.leadingBOM,
                frontMatter: extraction.frontMatter,
                frontMatterPrefixUTF16Length: extraction.prefixUTF16Length
            )
        }

        let document = Markdown.Document(parsing: bodySource, options: [.disableSmartOpts])
        var ctx = ParseContext(source: bodySource)
        var occupiedLineRanges: [ClosedRange<Int>] = []

        for child in document.blockChildren {
            guard let range = child.range else { continue }
            occupiedLineRanges.append(range.lowerBound.line...range.upperBound.line)

            if let quote = child as? BlockQuote, isFlattenableBlockQuote(quote) {
                flattenBlockQuote(quote, depth: 1, context: &ctx)
                continue
            }

            if let unorderedList = child as? UnorderedList, isFlattenableList(unorderedList) {
                flattenList(unorderedList, isOrdered: false, startIndex: 1, depth: 0, context: &ctx)
                continue
            }

            if let orderedList = child as? OrderedList, isFlattenableList(orderedList) {
                flattenList(orderedList, isOrdered: true, startIndex: Int(orderedList.startIndex), depth: 0, context: &ctx)
                continue
            }

            guard let rawRange = ctx.lineIndex.utf8Range(for: range) else { continue }
            let (separator, rawSlice) = ctx.sliceRange(lowerBound: rawRange.lowerBound, upperBound: rawRange.upperBound)
            let block = convertBlock(child, rawSlice: rawSlice)
            ctx.storedBlocks.append(
                StoredBlock(
                    block: block,
                    rawMarkdown: rawSlice,
                    separatorBefore: separator
                )
            )
        }

        let referenceLinkDefinitions = ReferenceLinkDefinitionExtractor.extract(
            from: bodySource,
            occupiedLineRanges: occupiedLineRanges
        )

        if ctx.storedBlocks.isEmpty {
            // Whitespace-only or definitions-only Document: keep a single editable paragraph
            // while preserving original bytes until edited (and trailing newline convention after edits).
            let (bodySlice, trailingBreak) = splitTrailingLineBreak(bodySource)
            return ParsedDocument(
                blocks: [
                    StoredBlock(
                        block: Block(kind: .paragraph, runs: [InlineRun(text: "")], isDirty: false),
                        rawMarkdown: bodySlice,
                        separatorBefore: ""
                    )
                ],
                trailingTrivia: trailingBreak,
                lineEnding: lineEnding,
                lineEndingProfile: lineEndingProfile,
                referenceLinkDefinitions: referenceLinkDefinitions,
                leadingBOM: extraction.leadingBOM,
                frontMatter: extraction.frontMatter,
                frontMatterPrefixUTF16Length: extraction.prefixUTF16Length
            )
        }

        let trailingTrivia = String(bodySource.utf8[ctx.cursor..<bodySource.utf8.endIndex]) ?? ""
        return ParsedDocument(
            blocks: ctx.storedBlocks,
            trailingTrivia: trailingTrivia,
            lineEnding: lineEnding,
            lineEndingProfile: lineEndingProfile,
            referenceLinkDefinitions: referenceLinkDefinitions,
            leadingBOM: extraction.leadingBOM,
            frontMatter: extraction.frontMatter,
            frontMatterPrefixUTF16Length: extraction.prefixUTF16Length
        )
    }

    private func splitTrailingLineBreak(_ source: String) -> (body: String, trailingBreak: String) {
        if source.hasSuffix("\r\n") {
            return (String(source.dropLast(2)), "\r\n")
        }
        if source.hasSuffix("\n") {
            return (String(source.dropLast()), "\n")
        }
        return (source, "")
    }

    private func isFlattenableBlockQuote(_ quote: BlockQuote) -> Bool {
        for child in quote.blockChildren {
            if child is Paragraph {
                continue
            }
            if let nested = child as? BlockQuote {
                if !isFlattenableBlockQuote(nested) { return false }
                continue
            }
            return false
        }
        return true
    }

    private func flattenBlockQuote(
        _ quote: BlockQuote,
        depth: Int,
        context ctx: inout ParseContext
    ) {
        let children = Array(quote.blockChildren)
        if children.isEmpty {
            guard let range = quote.range,
                  let lineStart = ctx.lineIndex.lineStart(forLine: range.lowerBound.line),
                  let rawRange = ctx.lineIndex.utf8Range(for: range) else {
                return
            }
            let (separator, rawSlice) = ctx.sliceRange(lowerBound: lineStart, upperBound: rawRange.upperBound)
            ctx.storedBlocks.append(
                StoredBlock(
                    block: Block(kind: .blockquote(depth: depth), runs: [InlineRun(text: "")], isDirty: false),
                    rawMarkdown: rawSlice,
                    separatorBefore: separator
                )
            )
            return
        }

        for child in children {
            if let nested = child as? BlockQuote {
                flattenBlockQuote(nested, depth: depth + 1, context: &ctx)
            } else if let paragraph = child as? Paragraph,
                      let range = paragraph.range,
                      let lineStart = ctx.lineIndex.lineStart(forLine: range.lowerBound.line),
                      let rawRange = ctx.lineIndex.utf8Range(for: range) {
                let (separator, rawSlice) = ctx.sliceRange(lowerBound: lineStart, upperBound: rawRange.upperBound)
                let runs = extractInlineRuns(from: paragraph.inlineChildren)
                ctx.storedBlocks.append(
                    StoredBlock(
                        block: Block(kind: .blockquote(depth: depth), runs: runs, isDirty: false),
                        rawMarkdown: rawSlice,
                        separatorBefore: separator
                    )
                )
            }
        }
    }

    private func isFlattenableList(_ list: any ListItemContainer) -> Bool {
        for item in list.listItems {
            var sawParagraph = false
            var sawSublist = false
            for child in item.blockChildren {
                if child is Paragraph {
                    if sawParagraph || sawSublist { return false }
                    sawParagraph = true
                } else if let subUnordered = child as? UnorderedList {
                    sawSublist = true
                    if !isFlattenableList(subUnordered) { return false }
                } else if let subOrdered = child as? OrderedList {
                    sawSublist = true
                    if !isFlattenableList(subOrdered) { return false }
                } else {
                    return false
                }
            }
        }
        return true
    }

    private func flattenList(
        _ list: any ListItemContainer,
        isOrdered: Bool,
        startIndex: Int,
        depth: Int,
        context ctx: inout ParseContext
    ) {
        for (offset, item) in list.listItems.enumerated() {
            guard let itemRange = item.range,
                  let lineStart = ctx.lineIndex.lineStart(forLine: itemRange.lowerBound.line) else {
                continue
            }

            let children = Array(item.blockChildren)
            let leadingParagraph = children.first as? Paragraph

            let separator: String
            let rawSlice: String
            if let paraRange = leadingParagraph?.range,
               let paraUTF8 = ctx.lineIndex.utf8Range(for: paraRange) {
                (separator, rawSlice) = ctx.sliceRange(lowerBound: lineStart, upperBound: paraUTF8.upperBound)
            } else {
                (separator, rawSlice) = ctx.sliceSingleLine(from: lineStart)
            }

            let formatting = detectListFormatting(from: rawSlice, depth: depth, isOrdered: isOrdered)
            let itemKind: ListItemKind
            switch item.checkbox {
            case .checked:
                itemKind = .task(checked: true)
            case .unchecked:
                itemKind = .task(checked: false)
            case nil:
                itemKind = isOrdered ? .ordered(number: startIndex + offset) : .unordered
            }

            let runs: [InlineRun]
            if let leadingParagraph {
                runs = extractInlineRuns(from: leadingParagraph.inlineChildren)
            } else {
                runs = [InlineRun(text: "")]
            }

            ctx.storedBlocks.append(
                StoredBlock(
                    block: Block(
                        kind: .listItem(kind: itemKind, depth: depth),
                        runs: runs,
                        isDirty: false
                    ),
                    rawMarkdown: rawSlice,
                    separatorBefore: separator,
                    listFormatting: formatting
                )
            )

            for child in children {
                if let subUnordered = child as? UnorderedList {
                    flattenList(subUnordered, isOrdered: false, startIndex: 1, depth: depth + 1, context: &ctx)
                } else if let subOrdered = child as? OrderedList {
                    flattenList(subOrdered, isOrdered: true, startIndex: Int(subOrdered.startIndex), depth: depth + 1, context: &ctx)
                }
            }
        }
    }

    private func detectListFormatting(from rawSlice: String, depth: Int, isOrdered: Bool) -> ListFormatting {
        var formatting = ListFormatting()
        var leadingSpaces = 0
        var index = rawSlice.startIndex
        while index < rawSlice.endIndex {
            let ch = rawSlice[index]
            if ch == " " {
                leadingSpaces += 1
            } else if ch == "\t" {
                leadingSpaces += 2
            } else {
                break
            }
            index = rawSlice.index(after: index)
        }
        if depth > 0 {
            formatting.originalLeadingSpaces = leadingSpaces
            formatting.originalDepth = depth
            if leadingSpaces >= depth * 2 {
                formatting.indentWidth = leadingSpaces / depth
            }
        }

        if isOrdered {
            while index < rawSlice.endIndex, rawSlice[index].isASCII, rawSlice[index].isNumber {
                index = rawSlice.index(after: index)
            }
            formatting.orderedDelimiter = (index < rawSlice.endIndex && rawSlice[index] == ")") ? .parenthesis : .period
        } else if index < rawSlice.endIndex,
                  let marker = UnorderedListMarker(rawValue: String(rawSlice[index])) {
            formatting.unorderedMarker = marker
        }
        return formatting
    }

    private func convertBlock(_ markup: any BlockMarkup, rawSlice: String) -> Block {
        if let heading = markup as? Heading {
            let level = max(1, min(6, heading.level))
            let runs = extractInlineRuns(from: heading.inlineChildren)
            return Block(kind: .heading(level: level), runs: runs, isDirty: false)
        }
        if let paragraph = markup as? Paragraph {
            let inlineChildren = Array(paragraph.inlineChildren)
            if inlineChildren.count == 1, let image = inlineChildren[0] as? Markdown.Image {
                let imageData = ImageData(
                    source: image.source ?? "",
                    altText: image.plainText,
                    title: image.title,
                    scale: 1.0
                )
                return Block(kind: .image(imageData), runs: [InlineRun(text: "")], isDirty: false)
            }
            let runs = extractInlineRuns(from: inlineChildren)
            return Block(kind: .paragraph, runs: runs, isDirty: false)
        }
        if markup is ThematicBreak {
            return Block(kind: .thematicBreak, runs: [InlineRun(text: "")], isDirty: false)
        }
        if let codeBlock = markup as? CodeBlock {
            let language = codeBlock.language?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let code = stripSingleTrailingLineBreak(from: codeBlock.code)
            return Block(kind: .codeBlock(language: language), runs: [InlineRun(text: code)], isDirty: false)
        }
        if let table = markup as? Markdown.Table {
            let headers = Array(table.head.cells).map { cell in
                TableCell(runs: extractInlineRuns(from: cell.inlineChildren))
            }
            let alignments: [TableColumnAlignment] = table.columnAlignments.map { alignment in
                switch alignment {
                case .center:
                    return .center
                case .right:
                    return .right
                case .left, nil:
                    return .left
                }
            }
            let bodyRows = Array(table.body.rows).map { row in
                Array(row.cells).map { cell in
                    TableCell(runs: extractInlineRuns(from: cell.inlineChildren))
                }
            }
            let data = TableData(alignments: alignments, headers: headers, rows: bodyRows)
            return Block(kind: .table(data), runs: [InlineRun(text: "")], isDirty: false)
        }
        if markup is HTMLBlock {
            if HTMLBlockParser.isHTMLCommentOnly(rawSlice) {
                return Block(kind: .htmlComment, runs: [InlineRun(text: rawSlice)], isDirty: false)
            }
            return Block(kind: .htmlBlock, runs: [InlineRun(text: rawSlice)], isDirty: false)
        }
        return Block(kind: .rawMarkdown, runs: [InlineRun(text: rawSlice)], isDirty: false)
    }

    private func stripSingleTrailingLineBreak(from text: String) -> String {
        if text.hasSuffix("\r\n") {
            return String(text.dropLast(2))
        }
        if text.hasSuffix("\n") {
            return String(text.dropLast())
        }
        return text
    }

    private enum InlineHTMLFrame {
        case link(tagName: String, destination: String)
        case style(tagName: String, style: InlineStyle)

        var tagName: String {
            switch self {
            case .link(let tagName, _): return tagName
            case .style(let tagName, _): return tagName
            }
        }
    }

    private func extractInlineRuns(
        from children: some Sequence<any InlineMarkup>,
        inheritedStyle: InlineStyle = [],
        inheritedLink: String? = nil
    ) -> [InlineRun] {
        let items = Array(children)
        var runs: [InlineRun] = []
        var htmlFrames: [InlineHTMLFrame] = []

        func activeStyle() -> InlineStyle {
            var style = inheritedStyle
            for frame in htmlFrames {
                if case .style(_, let added) = frame {
                    style.formUnion(added)
                }
            }
            return style
        }

        func activeLink() -> String? {
            for frame in htmlFrames.reversed() {
                if case .link(_, let dest) = frame {
                    return dest
                }
            }
            return inheritedLink
        }

        for (index, child) in items.enumerated() {
            let currentStyle = activeStyle()
            let currentLink = activeLink()

            switch child {
            case let text as Text:
                runs.appendMerged(InlineRun(text: text.string, style: currentStyle, linkDestination: currentLink))
            case is SoftBreak, is LineBreak:
                runs.appendMerged(InlineRun(text: " ", style: currentStyle, linkDestination: currentLink))
            case let inlineCode as InlineCode:
                runs.appendMerged(InlineRun(text: inlineCode.code, style: currentStyle.union(.code), linkDestination: currentLink))
            case let emphasis as Emphasis:
                for run in extractInlineRuns(from: emphasis.inlineChildren, inheritedStyle: currentStyle.union(.italic), inheritedLink: currentLink) {
                    runs.appendMerged(run)
                }
            case let strong as Strong:
                for run in extractInlineRuns(from: strong.inlineChildren, inheritedStyle: currentStyle.union(.bold), inheritedLink: currentLink) {
                    runs.appendMerged(run)
                }
            case let strikethrough as Strikethrough:
                for run in extractInlineRuns(from: strikethrough.inlineChildren, inheritedStyle: currentStyle.union(.strikethrough), inheritedLink: currentLink) {
                    runs.appendMerged(run)
                }
            case let link as Link:
                for run in extractInlineRuns(from: link.inlineChildren, inheritedStyle: currentStyle, inheritedLink: link.destination) {
                    runs.appendMerged(run)
                }
            case let image as Image:
                runs.appendMerged(InlineRun(text: image.format(), style: currentStyle, linkDestination: currentLink))
            case let html as InlineHTML:
                let raw = html.rawHTML
                if HTMLBlockParser.isHTMLCommentOnly(raw) {
                    runs.appendMerged(InlineRun(text: raw, style: currentStyle.union(.htmlComment), linkDestination: currentLink))
                } else if let open = HTMLBlockParser.parseOpeningTag(raw) {
                    if open.name == "br" {
                        runs.appendMerged(InlineRun(text: " ", style: currentStyle, linkDestination: currentLink))
                    } else if open.name == "a",
                              !open.selfClosing,
                              let href = open.attributes["href"],
                              let safeHref = HTMLBlockParser.sanitizeURL(href),
                              hasMatchingCloseTag(named: "a", after: index, in: items) {
                        htmlFrames.append(.link(tagName: "a", destination: safeHref))
                    } else if !open.selfClosing,
                              let tagStyle = inlineStyle(forHTMLTag: open.name),
                              hasMatchingCloseTag(named: open.name, after: index, in: items) {
                        htmlFrames.append(.style(tagName: open.name, style: tagStyle))
                    } else {
                        runs.appendMerged(InlineRun(text: raw, style: currentStyle, linkDestination: currentLink))
                    }
                } else if let closeName = HTMLBlockParser.parseClosingTag(raw),
                          let frameIdx = htmlFrames.lastIndex(where: { $0.tagName == closeName }) {
                    htmlFrames.remove(at: frameIdx)
                } else {
                    runs.appendMerged(InlineRun(text: raw, style: currentStyle, linkDestination: currentLink))
                }
            default:
                let text = child.format()
                if !text.isEmpty {
                    runs.appendMerged(InlineRun(text: text, style: currentStyle, linkDestination: currentLink))
                }
            }
        }
        return runs.isEmpty ? [InlineRun(text: "")] : runs
    }

    private func inlineStyle(forHTMLTag tagName: String) -> InlineStyle? {
        switch tagName {
        case "b", "strong": return .bold
        case "i", "em": return .italic
        case "s", "del", "strike": return .strikethrough
        case "code", "kbd", "tt": return .code
        default: return nil
        }
    }

    private func hasMatchingCloseTag(
        named targetName: String,
        after startIndex: Int,
        in items: [any InlineMarkup]
    ) -> Bool {
        guard startIndex + 1 < items.count else { return false }
        var depth = 1
        for idx in (startIndex + 1)..<items.count {
            guard let html = items[idx] as? InlineHTML else { continue }
            if let open = HTMLBlockParser.parseOpeningTag(html.rawHTML),
               !open.selfClosing,
               open.name == targetName {
                depth += 1
            } else if let closeName = HTMLBlockParser.parseClosingTag(html.rawHTML),
                      closeName == targetName {
                depth -= 1
                if depth == 0 {
                    return true
                }
            }
        }
        return false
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

    func lineStart(forLine line: Int) -> String.UTF8View.Index? {
        guard line >= 1, line <= lineStarts.count else { return nil }
        return lineStarts[line - 1]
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
