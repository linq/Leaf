import Foundation

internal struct BlockInputRuleMatch: Equatable, Sendable {
    let prefixUTF16Length: Int
    let newKind: BlockKind
    let listFormatting: ListFormatting?
}

internal enum BlockInputRuleMatcher {
    static func match(
        text: String,
        currentKind: BlockKind,
        currentFormatting: ListFormatting
    ) -> BlockInputRuleMatch? {
        switch currentKind {
        case .paragraph:
            return matchFromParagraph(text: text, currentFormatting: currentFormatting)
        case .blockquote(let depth):
            if text.hasPrefix("> ") {
                return BlockInputRuleMatch(
                    prefixUTF16Length: 2,
                    newKind: .blockquote(depth: depth + 1),
                    listFormatting: nil
                )
            }
            return nil
        case .listItem(let kind, let depth):
            guard case .unordered = kind,
                  let checked = matchTaskCheckboxPrefix(in: text[...]) else {
                return nil
            }
            return BlockInputRuleMatch(
                prefixUTF16Length: 4,
                newKind: .listItem(kind: .task(checked: checked), depth: depth),
                listFormatting: currentFormatting
            )
        case .heading, .thematicBreak, .codeBlock, .table, .image, .htmlComment, .htmlBlock, .rawMarkdown:
            return nil
        }
    }

    private static func matchFromParagraph(
        text: String,
        currentFormatting: ListFormatting
    ) -> BlockInputRuleMatch? {
        // Heading: 1..6 '#' followed by a space
        if text.hasPrefix("#") {
            var count = 0
            var idx = text.startIndex
            while idx < text.endIndex && text[idx] == "#" {
                count += 1
                idx = text.index(after: idx)
            }
            if (1...6).contains(count), idx < text.endIndex, text[idx] == " " {
                return BlockInputRuleMatch(
                    prefixUTF16Length: count + 1,
                    newKind: .heading(level: count),
                    listFormatting: nil
                )
            }
            return nil
        }

        // Blockquote: "> "
        if text.hasPrefix("> ") {
            return BlockInputRuleMatch(
                prefixUTF16Length: 2,
                newKind: .blockquote(depth: 1),
                listFormatting: nil
            )
        }

        // Unordered or Task list: "-", "*", or "+"
        if let first = text.first,
           let marker = UnorderedListMarker(rawValue: String(first)) {
            var formatting = currentFormatting
            formatting.unorderedMarker = marker

            let afterMarker = text.index(after: text.startIndex)
            let rest = text[afterMarker...]
            if rest.hasPrefix(" ") {
                let afterSpace = rest.index(after: rest.startIndex)
                if let checked = matchTaskCheckboxPrefix(in: rest[afterSpace...]) {
                    return BlockInputRuleMatch(
                        prefixUTF16Length: 6,
                        newKind: .listItem(kind: .task(checked: checked), depth: 0),
                        listFormatting: formatting
                    )
                }
                return BlockInputRuleMatch(
                    prefixUTF16Length: 2,
                    newKind: .listItem(kind: .unordered, depth: 0),
                    listFormatting: formatting
                )
            }
            return nil
        }

        // Ordered list: 1..9 ASCII digits followed by ". "
        var digitCount = 0
        var idx = text.startIndex
        while idx < text.endIndex, text[idx].isASCII, text[idx].isNumber, digitCount < 9 {
            digitCount += 1
            idx = text.index(after: idx)
        }
        if digitCount > 0, idx < text.endIndex, text[idx] == "." {
            let afterDot = text.index(after: idx)
            if afterDot < text.endIndex, text[afterDot] == " " {
                let numberString = String(text[text.startIndex..<idx])
                if let number = Int(numberString) {
                    var formatting = currentFormatting
                    formatting.orderedDelimiter = .period
                    return BlockInputRuleMatch(
                        prefixUTF16Length: digitCount + 2,
                        newKind: .listItem(kind: .ordered(number: number), depth: 0),
                        listFormatting: formatting
                    )
                }
            }
        }

        return nil
    }

    private static func matchTaskCheckboxPrefix(in slice: Substring) -> Bool? {
        if slice.hasPrefix("[ ] ") {
            return false
        }
        if slice.hasPrefix("[x] ") || slice.hasPrefix("[X] ") {
            return true
        }
        return nil
    }

    static func matchOnEnter(runs: [InlineRun], currentKind: BlockKind) -> BlockKind? {
        guard currentKind == .paragraph else { return nil }
        let text = runs.map(\.text).joined()

        // Strip up to 3 leading spaces per CommonMark leaf block rules.
        var leadingSpaces = 0
        var idx = text.startIndex
        while idx < text.endIndex && text[idx] == " " && leadingSpaces < 3 {
            leadingSpaces += 1
            idx = text.index(after: idx)
        }
        let content = text[idx...]
        guard !content.isEmpty else { return nil }

        // Fenced code block: 3+ backticks (no backticks in info string) or 3+ tildes.
        if let first = content.first, first == "`" || first == "~" {
            var fenceCount = 0
            var cursor = content.startIndex
            while cursor < content.endIndex && content[cursor] == first {
                fenceCount += 1
                cursor = content.index(after: cursor)
            }
            if fenceCount >= 3 {
                let infoRaw = content[cursor...]
                if first == "`" && infoRaw.contains("`") {
                    return nil
                }
                let language = infoRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                return .codeBlock(language: language)
            }
        }

        // Thematic break: 3+ identical `-`, `*`, or `_` (allowing intervening spaces/tabs).
        let compact = content.filter { $0 != " " && $0 != "\t" }
        if compact.count >= 3, let marker = compact.first,
           marker == "-" || marker == "*" || marker == "_",
           compact.allSatisfy({ $0 == marker }) {
            return .thematicBreak
        }

        // GFM Table header row: `| Col 1 | Col 2 |` (or `| Col 1 | Col 2`)
        if content.first == "|", let table = matchTableHeader(runs: runs, plainText: text) {
            return .table(table)
        }

        // Standalone image syntax: `![alt](source)` or `![alt](source "title")`
        if content.hasPrefix("!["), let imageData = matchStandaloneImage(in: content) {
            return .image(imageData)
        }

        return nil
    }

    private static func matchStandaloneImage(in content: Substring) -> ImageData? {
        let trimmed = content.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("!["), trimmed.hasSuffix(")") else { return nil }

        // Find the unescaped closing `]` for alt text.
        var idx = trimmed.index(trimmed.startIndex, offsetBy: 2)
        var alt = ""
        var foundCloseBracket = false
        while idx < trimmed.endIndex {
            let ch = trimmed[idx]
            if ch == "\\" {
                let next = trimmed.index(after: idx)
                if next < trimmed.endIndex {
                    alt.append(trimmed[next])
                    idx = trimmed.index(after: next)
                    continue
                }
                alt.append(ch)
                idx = next
                continue
            }
            if ch == "]" {
                foundCloseBracket = true
                idx = trimmed.index(after: idx)
                break
            }
            alt.append(ch)
            idx = trimmed.index(after: idx)
        }
        guard foundCloseBracket, idx < trimmed.endIndex, trimmed[idx] == "(" else { return nil }

        let innerStart = trimmed.index(after: idx)
        let innerEnd = trimmed.index(before: trimmed.endIndex)
        let inner = trimmed[innerStart..<innerEnd].trimmingCharacters(in: .whitespaces)
        guard !inner.isEmpty else {
            return ImageData(source: "", altText: alt, title: nil, scale: 1.0)
        }

        let source: String
        let remainder: Substring
        if inner.hasPrefix("<") {
            guard let closeAngle = inner.firstIndex(of: ">") else { return nil }
            source = String(inner[inner.index(after: inner.startIndex)..<closeAngle])
            remainder = inner[inner.index(after: closeAngle)...].trimmingCharacters(in: .whitespaces)[...]
        } else {
            var destEnd = inner.startIndex
            var parenDepth = 0
            while destEnd < inner.endIndex {
                let ch = inner[destEnd]
                if ch.isWhitespace && parenDepth == 0 {
                    break
                }
                if ch == "(" {
                    parenDepth += 1
                } else if ch == ")" {
                    guard parenDepth > 0 else { return nil }
                    parenDepth -= 1
                }
                destEnd = inner.index(after: destEnd)
            }
            guard parenDepth == 0 else { return nil }
            source = String(inner[inner.startIndex..<destEnd])
            remainder = inner[destEnd...].trimmingCharacters(in: .whitespaces)[...]
        }

        let title: String?
        if remainder.isEmpty {
            title = nil
        } else if (remainder.hasPrefix("\"") && remainder.hasSuffix("\"") && remainder.count >= 2)
            || (remainder.hasPrefix("'") && remainder.hasSuffix("'") && remainder.count >= 2) {
            let rawTitle = String(remainder.dropFirst().dropLast())
            title = rawTitle
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\\\", with: "\\")
        } else {
            return nil
        }

        return ImageData(source: source, altText: alt, title: title, scale: 1.0)
    }

    private static func matchTableHeader(runs: [InlineRun], plainText: String) -> TableData? {
        let ns = plainText as NSString
        let totalLen = ns.length
        guard totalLen >= 3 else { return nil }

        let pipeCode = UInt16(UInt8(ascii: "|"))
        let backslashCode = UInt16(UInt8(ascii: "\\"))

        func isSpace(_ unit: UInt16) -> Bool {
            unit == 0x20 || unit == 0x09 || unit == 0x3000
        }

        func isInsideCodeRun(at utf16Offset: Int) -> Bool {
            var cursor = 0
            for run in runs {
                let len = (run.text as NSString).length
                if utf16Offset >= cursor && utf16Offset < cursor + len {
                    return run.style.contains(.code)
                }
                cursor += len
            }
            return false
        }

        func isEscaped(at utf16Offset: Int) -> Bool {
            var backslashes = 0
            var pos = utf16Offset - 1
            while pos >= 0 && ns.character(at: pos) == backslashCode {
                backslashes += 1
                pos -= 1
            }
            return backslashes % 2 == 1
        }

        var firstNonSpace = 0
        while firstNonSpace < totalLen && isSpace(ns.character(at: firstNonSpace)) {
            firstNonSpace += 1
        }
        var lastNonSpace = totalLen - 1
        while lastNonSpace >= firstNonSpace && isSpace(ns.character(at: lastNonSpace)) {
            lastNonSpace -= 1
        }
        guard firstNonSpace <= 3,
              firstNonSpace < lastNonSpace,
              ns.character(at: firstNonSpace) == pipeCode,
              !isInsideCodeRun(at: firstNonSpace) else {
            return nil
        }

        var pipePositions: [Int] = []
        for pos in firstNonSpace...lastNonSpace {
            if ns.character(at: pos) == pipeCode && !isEscaped(at: pos) && !isInsideCodeRun(at: pos) {
                pipePositions.append(pos)
            }
        }
        guard pipePositions.count >= 2 else { return nil }

        let hasTrailingPipe = pipePositions.last == lastNonSpace
        var cellRanges: [Range<Int>] = []
        for idx in 0..<(pipePositions.count - 1) {
            cellRanges.append((pipePositions[idx] + 1)..<pipePositions[idx + 1])
        }
        if !hasTrailingPipe {
            cellRanges.append((pipePositions[pipePositions.count - 1] + 1)..<(lastNonSpace + 1))
        }

        guard cellRanges.count >= 2 else { return nil }

        var headerCells: [TableCell] = []
        var hasAnyNonEmptyCell = false
        var allLookLikeSeparator = true

        for range in cellRanges {
            var start = range.lowerBound
            var end = range.upperBound
            while start < end && isSpace(ns.character(at: start)) {
                start += 1
            }
            while end > start && isSpace(ns.character(at: end - 1)) {
                end -= 1
            }
            let slicedRuns = start < end ? runs.sliced(utf16Start: start, utf16End: end) : [InlineRun(text: "")]
            let cell = TableCell(runs: slicedRuns)
            let cellText = cell.plainText
            if !cellText.isEmpty {
                hasAnyNonEmptyCell = true
                let isSep = cellText.allSatisfy { $0 == "-" || $0 == ":" } && cellText.contains("-")
                if !isSep {
                    allLookLikeSeparator = false
                }
            } else {
                allLookLikeSeparator = false
            }
            headerCells.append(cell)
        }

        if !hasTrailingPipe && !hasAnyNonEmptyCell {
            return nil
        }
        if hasAnyNonEmptyCell && allLookLikeSeparator {
            return nil
        }

        let colCount = headerCells.count
        return TableData(
            alignments: Array(repeating: .left, count: colCount),
            headers: headerCells,
            rows: [Array(repeating: TableCell(), count: colCount)]
        )
    }
}
