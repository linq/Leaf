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
    private struct InlineLinkContext {
        let source: String
        let lineIndex: UTF8LineIndex
        let referenceRawDestinations: [String: String]
        let inlineOffsets: [Int: ReferenceLinkDefinitionExtractor.InlineOffset]
    }

    private struct ParseContext {
        let source: String
        let lineIndex: UTF8LineIndex
        let inlineLinkContext: InlineLinkContext
        var cursor: String.UTF8View.Index
        var storedBlocks: [StoredBlock] = []

        init(source: String, references: ReferenceLinkDefinitionExtractor.Extraction) {
            var referenceRawDestinations: [String: String] = [:]
            for definition in references.definitions where referenceRawDestinations[definition.normalizedLabel] == nil {
                referenceRawDestinations[definition.normalizedLabel] = definition.rawDestination
            }
            let lineIndex = UTF8LineIndex(source: source)
            self.source = source
            self.lineIndex = lineIndex
            self.inlineLinkContext = InlineLinkContext(
                source: source,
                lineIndex: lineIndex,
                referenceRawDestinations: referenceRawDestinations,
                inlineOffsets: references.inlineOffsets
            )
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
        var references = ReferenceLinkDefinitionExtractor.Extraction()
        if bodySource.contains("]:") {
            var blockLines = ReferenceLinkDefinitionExtractor.BlockLines()
            collectBlockLineRanges(from: document, into: &blockLines)
            references = ReferenceLinkDefinitionExtractor.extract(from: bodySource, blockLines: blockLines)
        }
        var ctx = ParseContext(source: bodySource, references: references)

        for child in document.blockChildren {
            guard let range = child.range else { continue }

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
            // Keep leading definitions in the separator so editing prose cannot move
            // them behind later definitions of the same label.
            var start = rawRange.lowerBound
            if child is Paragraph || child is Heading,
               let offset = references.inlineOffsets[range.lowerBound.line],
               let visibleStart = ctx.lineIndex.lineStart(forLine: range.lowerBound.line + offset.lines) {
                start = visibleStart
            }
            let (separator, rawSlice) = ctx.sliceRange(lowerBound: start, upperBound: rawRange.upperBound)
            let block = convertBlock(
                child,
                rawSlice: rawSlice,
                blockEnd: ctx.cursor,
                linkContext: ctx.inlineLinkContext
            )
            ctx.storedBlocks.append(
                StoredBlock(
                    block: block,
                    rawMarkdown: rawSlice,
                    separatorBefore: separator
                )
            )
        }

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
                referenceLinkDefinitions: references.definitions,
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
            referenceLinkDefinitions: references.definitions,
            leadingBOM: extraction.leadingBOM,
            frontMatter: extraction.frontMatter,
            frontMatterPrefixUTF16Length: extraction.prefixUTF16Length
        )
    }

    private func collectBlockLineRanges(
        from markup: any Markup,
        into lines: inout ReferenceLinkDefinitionExtractor.BlockLines
    ) {
        for child in markup.children {
            guard let block = child as? any BlockMarkup else { continue }
            if block is BlockQuote || block is UnorderedList || block is OrderedList || block is ListItem {
                if let range = block.range {
                    lines.containers.insert(integersIn: range.lowerBound.line...range.upperBound.line)
                }
                collectBlockLineRanges(from: block, into: &lines)
            } else if let range = block.range {
                lines.occupied.insert(integersIn: range.lowerBound.line...range.upperBound.line)
                // Setext headings, like paragraphs, may have leading reference definitions.
                if (block is Paragraph || block is Heading), range.lowerBound.line < range.upperBound.line {
                    lines.paragraphEnds[range.lowerBound.line] = range.upperBound.line
                }
            }
        }
    }

    private func splitTrailingLineBreak(_ source: String) -> (body: String, trailingBreak: String) {
        if source.hasSuffix("\r\n") {
            return (String(source.dropLast()), "\r\n")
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
                let runs = extractInlineRuns(
                    from: paragraph.inlineChildren,
                    blockEnd: ctx.cursor,
                    linkContext: ctx.inlineLinkContext
                )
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
                runs = extractInlineRuns(
                    from: leadingParagraph.inlineChildren,
                    blockEnd: ctx.cursor,
                    linkContext: ctx.inlineLinkContext
                )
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

    private func convertBlock(
        _ markup: any BlockMarkup,
        rawSlice: String,
        blockEnd: String.UTF8View.Index,
        linkContext: InlineLinkContext
    ) -> Block {
        if let heading = markup as? Heading {
            let level = max(1, min(6, heading.level))
            let runs = extractInlineRuns(from: heading.inlineChildren, blockEnd: blockEnd, linkContext: linkContext)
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
            let runs = extractInlineRuns(from: inlineChildren, blockEnd: blockEnd, linkContext: linkContext)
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
                let cellEnd = tableCellEndUTF8(for: cell, fallback: blockEnd, in: linkContext)
                return TableCell(runs: extractInlineRuns(from: cell.inlineChildren, blockEnd: cellEnd, linkContext: linkContext))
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
                    let cellEnd = tableCellEndUTF8(for: cell, fallback: blockEnd, in: linkContext)
                    return TableCell(runs: extractInlineRuns(from: cell.inlineChildren, blockEnd: cellEnd, linkContext: linkContext))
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

    private func tableCellEndUTF8(
        for cell: Markdown.Table.Cell,
        fallback: String.UTF8View.Index,
        in linkContext: InlineLinkContext
    ) -> String.UTF8View.Index {
        cell.range.flatMap { linkContext.lineIndex.utf8Range(for: $0)?.upperBound } ?? fallback
    }

    private func stripSingleTrailingLineBreak(from text: String) -> String {
        if text.hasSuffix("\r\n") || text.hasSuffix("\n") {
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

    private struct LinkScanState {
        let blockEnd: String.UTF8View.Index
        /// Line breaks inside previous inline links' `(...)` or `[ref]` tails within the same block
        /// that `cmark-gfm`'s inline parser omitted when updating `subj->line`.
        var missedNewlines: Int = 0
        var lastLinkEnd: String.UTF8View.Index?
        var lastReportedUpperBound: SourceLocation?
    }

    private struct ParsedRawLink {
        let rawDestination: String?
        let endIndex: String.UTF8View.Index
        let missedNewlines: Int
    }

    private func extractInlineRuns(
        from children: some Sequence<any InlineMarkup>,
        blockEnd: String.UTF8View.Index,
        linkContext: InlineLinkContext
    ) -> [InlineRun] {
        var scanState = LinkScanState(blockEnd: blockEnd)
        return extractInlineRuns(
            from: children,
            inheritedStyle: [],
            inheritedLink: nil,
            linkContext: linkContext,
            scanState: &scanState
        )
    }

    private func extractInlineRuns(
        from children: some Sequence<any InlineMarkup>,
        inheritedStyle: InlineStyle = [],
        inheritedLink: String? = nil,
        linkContext: InlineLinkContext,
        scanState: inout LinkScanState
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
                for run in extractInlineRuns(from: emphasis.inlineChildren, inheritedStyle: currentStyle.union(.italic), inheritedLink: currentLink, linkContext: linkContext, scanState: &scanState) {
                    runs.appendMerged(run)
                }
            case let strong as Strong:
                for run in extractInlineRuns(from: strong.inlineChildren, inheritedStyle: currentStyle.union(.bold), inheritedLink: currentLink, linkContext: linkContext, scanState: &scanState) {
                    runs.appendMerged(run)
                }
            case let strikethrough as Strikethrough:
                for run in extractInlineRuns(from: strikethrough.inlineChildren, inheritedStyle: currentStyle.union(.strikethrough), inheritedLink: currentLink, linkContext: linkContext, scanState: &scanState) {
                    runs.appendMerged(run)
                }
            case let link as Link:
                let destination = resolveLinkDestination(link, in: linkContext, scanState: &scanState)
                for run in extractInlineRuns(from: link.inlineChildren, inheritedStyle: currentStyle, inheritedLink: destination, linkContext: linkContext, scanState: &scanState) {
                    runs.appendMerged(run)
                }
            case let image as Image:
                advanceScanState(forImage: image, in: linkContext, scanState: &scanState)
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

    private func resolveLinkDestination(
        _ link: Link,
        in context: InlineLinkContext,
        scanState: inout LinkScanState
    ) -> String? {
        guard let parsedDestination = link.destination else { return nil }
        guard let range = link.range,
              let startIndex = resolvedLinkStart(for: range, in: context, scanState: scanState),
              startIndex < scanState.blockEnd,
              let parsedRaw = parseRawLink(
                  startingAt: startIndex,
                  limit: scanState.blockEnd,
                  in: context.source,
                  referenceRawDestinations: context.referenceRawDestinations
              ) else {
            return parsedDestination
        }

        scanState.missedNewlines += parsedRaw.missedNewlines
        scanState.lastLinkEnd = parsedRaw.endIndex
        scanState.lastReportedUpperBound = range.upperBound

        guard let rawDestination = parsedRaw.rawDestination,
              Self.hasBackslashHashBeforeFragment(in: rawDestination),
              !Self.hasExplicitNonFileScheme(parsedDestination) else {
            return parsedDestination
        }
        return preserveEscapedHashes(inRawDestination: rawDestination, fallback: parsedDestination)
    }

    private func advanceScanState(
        forImage image: Image,
        in context: InlineLinkContext,
        scanState: inout LinkScanState
    ) {
        guard let range = image.range,
              let bangStart = resolvedInlineConstructStart(
                  for: range,
                  expectedByte: UInt8(ascii: "!"),
                  in: context,
                  scanState: scanState
              ) else {
            return
        }
        let bracketStart = context.source.utf8.index(after: bangStart)
        guard bracketStart < scanState.blockEnd,
              context.source.utf8[bracketStart] == UInt8(ascii: "["),
              let parsedRaw = parseRawLink(
                  startingAt: bracketStart,
                  limit: scanState.blockEnd,
                  in: context.source,
                  referenceRawDestinations: context.referenceRawDestinations
              ) else {
            return
        }
        scanState.missedNewlines += parsedRaw.missedNewlines
        scanState.lastLinkEnd = parsedRaw.endIndex
        scanState.lastReportedUpperBound = range.upperBound
    }

    private func resolvedLinkStart(
        for range: SourceRange,
        in context: InlineLinkContext,
        scanState: LinkScanState
    ) -> String.UTF8View.Index? {
        resolvedInlineConstructStart(
            for: range,
            expectedByte: UInt8(ascii: "["),
            in: context,
            scanState: scanState
        )
    }

    private func resolvedInlineConstructStart(
        for range: SourceRange,
        expectedByte: UInt8,
        in context: InlineLinkContext,
        scanState: LinkScanState
    ) -> String.UTF8View.Index? {
        if let lastEnd = scanState.lastLinkEnd,
           let lastUpper = scanState.lastReportedUpperBound,
           range.lowerBound.line == lastUpper.line {
            let delta = range.lowerBound.column - lastUpper.column
            if delta >= 0,
               let candidate = context.source.utf8.index(lastEnd, offsetBy: delta, limitedBy: scanState.blockEnd),
               candidate < scanState.blockEnd,
               context.source.utf8[candidate] == expectedByte {
                return candidate
            }
        }

        let offset = context.inlineOffsets[range.lowerBound.line]
        let adjustedLine = range.lowerBound.line + scanState.missedNewlines + (offset?.lines ?? 0)
        let adjustedColumn = range.lowerBound.column + (offset?.columns ?? 0)
        if let candidate = context.lineIndex.index(line: adjustedLine, column: adjustedColumn),
           candidate < scanState.blockEnd,
           context.source.utf8[candidate] == expectedByte {
            return candidate
        }

        if let unclamped = context.lineIndex.unclampedIndex(
            line: adjustedLine,
            column: adjustedColumn,
            limit: scanState.blockEnd
        ),
           unclamped < scanState.blockEnd,
           context.source.utf8[unclamped] == expectedByte {
            return unclamped
        }

        return nil
    }

    private func parseRawLink(
        startingAt startUTF8: String.UTF8View.Index,
        limit limitUTF8: String.UTF8View.Index,
        in source: String,
        referenceRawDestinations: [String: String]
    ) -> ParsedRawLink? {
        guard let sliceStart = startUTF8.samePosition(in: source),
              let sliceEnd = limitUTF8.samePosition(in: source),
              sliceStart < sliceEnd else {
            return nil
        }
        let rawLink = source[sliceStart..<sliceEnd]
        guard rawLink.first == "[" else { return nil }
        let labelStart = rawLink.index(after: rawLink.startIndex)
        var idx = labelStart
        var bracketDepth = 1
        var labelEnd: String.Index?

        while idx < rawLink.endIndex {
            let ch = rawLink[idx]
            if ch == "\\" {
                let next = rawLink.index(after: idx)
                if next < rawLink.endIndex {
                    idx = rawLink.index(after: next)
                    continue
                }
            } else if ch == "`" {
                var tickCount = 0
                var scan = idx
                while scan < rawLink.endIndex, rawLink[scan] == "`" {
                    tickCount += 1
                    scan = rawLink.index(after: scan)
                }
                var closeScan = scan
                var foundClose = false
                while closeScan < rawLink.endIndex {
                    if rawLink[closeScan] == "`" {
                        var closeCount = 0
                        var c = closeScan
                        while c < rawLink.endIndex, rawLink[c] == "`" {
                            closeCount += 1
                            c = rawLink.index(after: c)
                        }
                        if closeCount == tickCount {
                            idx = c
                            foundClose = true
                            break
                        }
                        closeScan = c
                    } else {
                        closeScan = rawLink.index(after: closeScan)
                    }
                }
                if foundClose {
                    continue
                }
                idx = scan
                continue
            } else if ch == "[" {
                bracketDepth += 1
            } else if ch == "]" {
                bracketDepth -= 1
                if bracketDepth == 0 {
                    labelEnd = idx
                    break
                }
            }
            idx = rawLink.index(after: idx)
        }

        guard let labelEnd else { return nil }
        let afterLabel = rawLink.index(after: labelEnd)
        let labelText = String(rawLink[labelStart..<labelEnd])

        if afterLabel < rawLink.endIndex, rawLink[afterLabel] == "(" {
            var destIdx = rawLink.index(after: afterLabel)
            var missedNewlines = 0
            skipLinkWhitespaceAndLineBreaks(in: rawLink, index: &destIdx, newlines: &missedNewlines)

            var rawDestination: String?
            if destIdx < rawLink.endIndex, rawLink[destIdx] == ")" {
                rawDestination = ""
            } else {
                let destStart = destIdx
                if ReferenceLinkDefinitionExtractor.parseDestination(
                    in: rawLink,
                    index: &destIdx,
                    stopAtLineBreak: true,
                    stopAtUnbalancedClosingParen: true
                ) {
                    let token = String(rawLink[destStart..<destIdx])
                    if token.hasPrefix("<"), token.hasSuffix(">"), token.count >= 2 {
                        rawDestination = String(token.dropFirst().dropLast())
                    } else {
                        rawDestination = token
                    }
                }
            }

            if let rawDestination {
                let beforeSpace = destIdx
                skipLinkWhitespaceAndLineBreaks(in: rawLink, index: &destIdx, newlines: &missedNewlines)
                if destIdx > beforeSpace,
                   destIdx < rawLink.endIndex,
                   (rawLink[destIdx] == "\"" || rawLink[destIdx] == "'" || rawLink[destIdx] == "(") {
                    if !skipInlineLinkTitle(in: rawLink, index: &destIdx, newlines: &missedNewlines) {
                        return fallbackShortcutReferenceLink(
                            labelText: labelText,
                            afterLabel: afterLabel,
                            in: source,
                            referenceRawDestinations: referenceRawDestinations
                        )
                    }
                    skipLinkWhitespaceAndLineBreaks(in: rawLink, index: &destIdx, newlines: &missedNewlines)
                }

                if destIdx < rawLink.endIndex, rawLink[destIdx] == ")" {
                    let afterClose = rawLink.index(after: destIdx)
                    let endUTF8 = afterClose.samePosition(in: source.utf8) ?? limitUTF8
                    return ParsedRawLink(
                        rawDestination: rawDestination,
                        endIndex: endUTF8,
                        missedNewlines: missedNewlines
                    )
                }
            }
        }

        if afterLabel < rawLink.endIndex, rawLink[afterLabel] == "[" {
            let refStart = rawLink.index(after: afterLabel)
            var refScan = refStart
            var missedNewlines = 0
            while refScan < rawLink.endIndex {
                let ch = rawLink[refScan]
                if ch == "\\" {
                    let next = rawLink.index(after: refScan)
                    if next < rawLink.endIndex {
                        refScan = rawLink.index(after: next)
                        continue
                    }
                } else if Self.isASCIILineBreak(ch) {
                    refScan = rawLink.index(after: refScan)
                    missedNewlines += 1
                    continue
                } else if ch == "]" {
                    let refText = String(rawLink[refStart..<refScan])
                    let normalized = ReferenceLinkDefinitionExtractor.normalizeLabel(
                        refText.isEmpty ? labelText : refText
                    )
                    let afterClose = rawLink.index(after: refScan)
                    let endUTF8 = afterClose.samePosition(in: source.utf8) ?? limitUTF8
                    return ParsedRawLink(
                        rawDestination: referenceRawDestinations[normalized],
                        endIndex: endUTF8,
                        missedNewlines: missedNewlines
                    )
                }
                refScan = rawLink.index(after: refScan)
            }
        }

        return fallbackShortcutReferenceLink(
            labelText: labelText,
            afterLabel: afterLabel,
            in: source,
            referenceRawDestinations: referenceRawDestinations
        )
    }

    private func fallbackShortcutReferenceLink(
        labelText: String,
        afterLabel: String.Index,
        in source: String,
        referenceRawDestinations: [String: String]
    ) -> ParsedRawLink? {
        let normalized = ReferenceLinkDefinitionExtractor.normalizeLabel(labelText)
        guard let endUTF8 = afterLabel.samePosition(in: source.utf8) else { return nil }
        return ParsedRawLink(
            rawDestination: referenceRawDestinations[normalized],
            endIndex: endUTF8,
            missedNewlines: 0
        )
    }

    private static func isASCIILineBreak(_ ch: Character) -> Bool {
        ch == "\n" || ch == "\r" || ch == "\r\n"
    }

    private func skipLinkWhitespaceAndLineBreaks(
        in slice: Substring,
        index: inout String.Index,
        newlines: inout Int
    ) {
        while index < slice.endIndex {
            let ch = slice[index]
            if ch == " " || ch == "\t" {
                index = slice.index(after: index)
            } else if Self.isASCIILineBreak(ch) {
                index = slice.index(after: index)
                newlines += 1
                // Skip optional blockquote continuation markers (`> `) on wrapped lines.
                while index < slice.endIndex {
                    var scan = index
                    var spaces = 0
                    while scan < slice.endIndex, slice[scan] == " ", spaces < 3 {
                        spaces += 1
                        scan = slice.index(after: scan)
                    }
                    if scan < slice.endIndex, slice[scan] == ">" {
                        scan = slice.index(after: scan)
                        if scan < slice.endIndex, slice[scan] == " " || slice[scan] == "\t" {
                            scan = slice.index(after: scan)
                        }
                        index = scan
                    } else {
                        break
                    }
                }
            } else {
                break
            }
        }
    }

    private func skipInlineLinkTitle(
        in slice: Substring,
        index: inout String.Index,
        newlines: inout Int
    ) -> Bool {
        guard index < slice.endIndex else { return false }
        let opener = slice[index]
        let closer: Character = opener == "(" ? ")" : opener
        index = slice.index(after: index)

        while index < slice.endIndex {
            let ch = slice[index]
            if ch == "\\" {
                let next = slice.index(after: index)
                if next < slice.endIndex {
                    if Self.isASCIILineBreak(slice[next]) {
                        index = next
                    } else {
                        index = slice.index(after: next)
                    }
                    continue
                }
            } else if Self.isASCIILineBreak(ch) {
                index = slice.index(after: index)
                newlines += 1
                continue
            } else if opener == "(", ch == "(" {
                return false
            } else if ch == closer {
                index = slice.index(after: index)
                return true
            }
            index = slice.index(after: index)
        }
        return false
    }

    /// Returns `true` when `raw` contains a backslash immediately preceding `#` at or before
    /// the first unescaped `#` fragment delimiter. Escaped hashes inside the fragment itself
    /// are left to standard CommonMark unescaping so literal `#` matches heading titles.
    private static func hasBackslashHashBeforeFragment(in raw: String) -> Bool {
        var i = raw.startIndex
        while i < raw.endIndex {
            let ch = raw[i]
            if ch == "\\" {
                var j = i
                while j < raw.endIndex, raw[j] == "\\" {
                    j = raw.index(after: j)
                }
                if j < raw.endIndex, raw[j] == "#" {
                    return true
                }
                i = j
            } else if ch == "#" {
                return false
            } else {
                i = raw.index(after: i)
            }
        }
        return false
    }

    /// Re-parses a raw destination containing backslash runs before `#` through `swift-markdown`
    /// after escaping those runs (`2k` backslashes for even `k`, `2k+1` for odd `k`) up to and
    /// including the first unescaped `#` fragment delimiter. Once inside the fragment, characters
    /// are passed through for standard CommonMark unescaping and HTML entity decoding.
    private func preserveEscapedHashes(inRawDestination raw: String, fallback: String) -> String {
        var rewritten = ""
        rewritten.reserveCapacity(raw.count + 8)
        var i = raw.startIndex

        while i < raw.endIndex {
            let ch = raw[i]
            if ch == "\\" {
                var j = i
                var slashCount = 0
                while j < raw.endIndex, raw[j] == "\\" {
                    slashCount += 1
                    j = raw.index(after: j)
                }
                if j < raw.endIndex, raw[j] == "#" {
                    let targetSlashes = slashCount % 2 == 1 ? (slashCount * 2 + 1) : (slashCount * 2)
                    rewritten.append(contentsOf: repeatElement("\\", count: targetSlashes))
                    rewritten.append("#")
                    i = raw.index(after: j)
                    if slashCount % 2 == 0 {
                        rewritten.append(Self.escapeAngleBracketsForReparsing(raw[i...]))
                        break
                    }
                } else if j < raw.endIndex, (raw[j] == "<" || raw[j] == ">") {
                    rewritten.append(contentsOf: repeatElement("\\", count: slashCount))
                    if slashCount % 2 == 0 {
                        rewritten.append("\\")
                    }
                    rewritten.append(raw[j])
                    i = raw.index(after: j)
                } else {
                    rewritten.append(contentsOf: repeatElement("\\", count: slashCount))
                    i = j
                }
            } else if ch == "#" {
                rewritten.append("#")
                i = raw.index(after: i)
                rewritten.append(Self.escapeAngleBracketsForReparsing(raw[i...]))
                break
            } else if ch == "<" || ch == ">" {
                rewritten.append("\\")
                rewritten.append(ch)
                i = raw.index(after: i)
            } else {
                rewritten.append(ch)
                i = raw.index(after: i)
            }
        }

        let plainEscaped = Self.escapeAngleBracketsForReparsing(raw[...])
        let rewrittenSafe = Self.escapeTrailingOddBackslash(rewritten)
        let doc = Markdown.Document(
            parsing: "[a](<\(plainEscaped)>) [b](<\(rewrittenSafe)>)",
            options: [.disableSmartOpts]
        )
        if let para = doc.child(at: 0) as? Paragraph {
            let links = Array(para.inlineChildren.compactMap { $0 as? Link })
            if links.count == 2,
               links[0].destination == fallback,
               let destination = links[1].destination {
                return destination
            }
        }
        return fallback
    }

    private static func escapeAngleBracketsForReparsing(_ raw: Substring) -> String {
        var out = ""
        out.reserveCapacity(raw.count + 4)
        var i = raw.startIndex
        while i < raw.endIndex {
            let ch = raw[i]
            if ch == "\\" {
                let next = raw.index(after: i)
                if next < raw.endIndex {
                    out.append(ch)
                    out.append(raw[next])
                    i = raw.index(after: next)
                } else {
                    out.append(ch)
                    i = next
                }
            } else if ch == "<" || ch == ">" {
                out.append("\\")
                out.append(ch)
                i = raw.index(after: i)
            } else {
                out.append(ch)
                i = raw.index(after: i)
            }
        }
        return escapeTrailingOddBackslash(out)
    }

    private static func escapeTrailingOddBackslash(_ text: String) -> String {
        var trailingSlashes = 0
        var idx = text.endIndex
        while idx > text.startIndex {
            let prev = text.index(before: idx)
            if text[prev] == "\\" {
                trailingSlashes += 1
                idx = prev
            } else {
                break
            }
        }
        return trailingSlashes % 2 == 1 ? text + "\\" : text
    }

    private static func hasExplicitNonFileScheme(_ input: String) -> Bool {
        guard let (scheme, _) = LinkDestinationSyntax.extractExplicitScheme(from: input) else {
            return false
        }
        return scheme != "file"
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
        guard let lower = index(line: range.lowerBound.line, column: range.lowerBound.column),
              let upper = index(line: range.upperBound.line, column: range.upperBound.column) else {
            return nil
        }
        return lower..<max(lower, upper)
    }

    func index(line: Int, column: Int) -> String.UTF8View.Index? {
        guard line >= 1, line <= lineStarts.count else { return nil }
        let lineStart = lineStarts[line - 1]
        let lineLimit: String.UTF8View.Index = line < lineStarts.count
            ? lineStarts[line]
            : source.utf8.endIndex
        let byteOffset = max(0, column - 1)
        let target = source.utf8.index(lineStart, offsetBy: byteOffset, limitedBy: lineLimit) ?? lineLimit
        return min(target, source.utf8.endIndex)
    }

    func unclampedIndex(line: Int, column: Int, limit: String.UTF8View.Index) -> String.UTF8View.Index? {
        guard line >= 1, line <= lineStarts.count else { return nil }
        let lineStart = lineStarts[line - 1]
        let byteOffset = max(0, column - 1)
        let clampedLimit = min(limit, source.utf8.endIndex)
        guard lineStart <= clampedLimit else { return nil }
        return source.utf8.index(lineStart, offsetBy: byteOffset, limitedBy: clampedLimit)
    }
}
