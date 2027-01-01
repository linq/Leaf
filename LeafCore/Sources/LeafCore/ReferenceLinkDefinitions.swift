import Foundation

internal struct ReferenceLinkDefinition: Equatable, Sendable {
    /// Normalized CommonMark link label (trimmed, collapsed whitespace, lowercased).
    let normalizedLabel: String
    /// Standalone definition text without container markers or a final line break.
    let rawMarkdown: String
    /// Raw destination text from the definition (angle brackets stripped if wrapped in `<...>`).
    let rawDestination: String
}

/// Extracts CommonMark link definitions between visible blocks and at paragraph starts.
internal enum ReferenceLinkDefinitionExtractor {
    private struct SourceLine {
        let number: Int // 1-based
        let lineBreak: String
        let effectiveContent: String // container prefixes stripped when inside a container block
        let containerBytes: Int

        var indentation: Int {
            containerBytes + effectiveContent.utf8.prefix { $0 == 32 || $0 == 9 }.count
        }
    }

    /// Index the source ranges once instead of scanning every list item for each line.
    struct BlockLines {
        var occupied = IndexSet()
        var containers = IndexSet()
        var paragraphEnds: [Int: Int] = [:]
    }

    struct InlineOffset {
        let lines: Int
        let columns: Int
    }

    struct Extraction {
        var definitions: [ReferenceLinkDefinition] = []
        /// cmark numbers inline nodes from the paragraph start, before stripping definitions.
        var inlineOffsets: [Int: InlineOffset] = [:]
    }

    static func extract(
        from source: String,
        blockLines: BlockLines = BlockLines()
    ) -> Extraction {
        var result = Extraction()
        guard !source.isEmpty else { return result }
        let occupied = blockLines.occupied
        let lines = splitLines(source, containerLines: blockLines.containers)
        var activeFence: (char: Character, length: Int)? = nil
        var index = 0

        while index < lines.count {
            let line = lines[index]

            if occupied.contains(line.number) {
                activeFence = nil
                // A paragraph can start with consecutive definitions. Never search for
                // more definitions after the first line of actual prose.
                if let end = blockLines.paragraphEnds[line.number], end <= lines.count {
                    let start = index
                    let prefix = lines[index..<(end - 1)]
                    while index < prefix.endIndex,
                          let (definition, next) = parseDefinition(startingAt: index, in: prefix) {
                        result.definitions.append(definition)
                        index = next
                    }
                    let skipped = index - start
                    if skipped > 0 {
                        let initialIndent = line.indentation
                        for visible in lines[index..<end] {
                            result.inlineOffsets[visible.number - skipped] = InlineOffset(
                                lines: skipped, columns: visible.indentation - initialIndent
                            )
                        }
                    }
                    index = end
                    continue
                }
                index += 1
                continue
            }

            let content = line.effectiveContent

            if let fence = activeFence {
                if isClosingFence(content, char: fence.char, minLength: fence.length) {
                    activeFence = nil
                }
                index += 1
                continue
            }

            if let opened = openingFence(content) {
                activeFence = opened
                index += 1
                continue
            }

            if let (definition, nextIndex) = parseDefinition(
                startingAt: index,
                in: lines[...],
                occupied: occupied
            ) {
                result.definitions.append(definition)
                index = nextIndex
            } else {
                index += 1
            }
        }

        return result
    }

    private static func splitLines(
        _ source: String,
        containerLines: IndexSet
    ) -> [SourceLine] {
        var lines: [SourceLine] = []
        var lineNumber = 1
        var cursor = source.startIndex

        while cursor < source.endIndex {
            let lineStart = cursor
            while cursor < source.endIndex,
                  source[cursor] != "\n",
                  source[cursor] != "\r",
                  source[cursor] != "\r\n" {
                cursor = source.index(after: cursor)
            }
            let content = String(source[lineStart..<cursor])
            var lineBreak = ""
            if cursor < source.endIndex {
                let ch = source[cursor]
                if ch == "\r\n" {
                    lineBreak = "\r\n"
                } else if ch == "\r" {
                    lineBreak = "\r"
                } else {
                    lineBreak = "\n"
                }
                cursor = source.index(after: cursor)
            }
            let effective = containerLines.contains(lineNumber)
                ? stripContainerPrefix(content)
                : content
            lines.append(
                SourceLine(
                    number: lineNumber,
                    lineBreak: lineBreak,
                    effectiveContent: effective,
                    containerBytes: content.utf8.count - effective.utf8.count
                )
            )
            lineNumber += 1
        }
        return lines
    }

    /// Strips nested blockquote (`>`) and list item (`-`, `*`, `+`, `1.`, `1)`) markers and
    /// container indentation from a line inside a CommonMark container block.
    private static func stripContainerPrefix(_ line: String) -> String {
        var idx = line.startIndex
        while idx < line.endIndex {
            var scan = idx
            while scan < line.endIndex, line[scan] == " " || line[scan] == "\t" {
                scan = line.index(after: scan)
            }
            guard scan < line.endIndex else {
                return ""
            }
            let ch = line[scan]
            if ch == ">" {
                var after = line.index(after: scan)
                if after < line.endIndex, line[after] == " " || line[after] == "\t" {
                    after = line.index(after: after)
                }
                idx = after
                continue
            }
            if ch == "-" || ch == "*" || ch == "+" {
                let after = line.index(after: scan)
                if after == line.endIndex || line[after] == " " || line[after] == "\t" {
                    idx = after == line.endIndex ? after : line.index(after: after)
                    continue
                }
            }
            if ch.isASCII && ch.isNumber {
                var digitScan = scan
                var digits = 0
                while digitScan < line.endIndex,
                      line[digitScan].isASCII && line[digitScan].isNumber,
                      digits < 10 {
                    digits += 1
                    digitScan = line.index(after: digitScan)
                }
                if digits <= 9, digitScan < line.endIndex,
                   line[digitScan] == "." || line[digitScan] == ")" {
                    let after = line.index(after: digitScan)
                    if after == line.endIndex || line[after] == " " || line[after] == "\t" {
                        idx = after == line.endIndex ? after : line.index(after: after)
                        continue
                    }
                }
            }
            return String(line[scan...])
        }
        return ""
    }

    private static func openingFence(_ line: String) -> (char: Character, length: Int)? {
        var idx = line.startIndex
        var spaces = 0
        while idx < line.endIndex, line[idx] == " ", spaces < 4 {
            spaces += 1
            idx = line.index(after: idx)
        }
        guard spaces <= 3, idx < line.endIndex else { return nil }
        let ch = line[idx]
        guard ch == "`" || ch == "~" else { return nil }
        var count = 0
        while idx < line.endIndex, line[idx] == ch {
            count += 1
            idx = line.index(after: idx)
        }
        guard count >= 3 else { return nil }
        if ch == "`", line[idx...].contains("`") {
            return nil
        }
        return (ch, count)
    }

    private static func isClosingFence(_ line: String, char: Character, minLength: Int) -> Bool {
        var idx = line.startIndex
        var spaces = 0
        while idx < line.endIndex, line[idx] == " ", spaces < 4 {
            spaces += 1
            idx = line.index(after: idx)
        }
        guard spaces <= 3, idx < line.endIndex else { return false }
        var count = 0
        while idx < line.endIndex, line[idx] == char {
            count += 1
            idx = line.index(after: idx)
        }
        guard count >= minLength else { return false }
        while idx < line.endIndex {
            if line[idx] != " " && line[idx] != "\t" {
                return false
            }
            idx = line.index(after: idx)
        }
        return true
    }

    private static func parseDefinition(
        startingAt startIndex: Int,
        in lines: ArraySlice<SourceLine>,
        occupied: IndexSet = []
    ) -> (ReferenceLinkDefinition, Int)? {
        let firstLine = lines[startIndex].effectiveContent
        var idx = firstLine.startIndex
        var leadingSpaces = 0
        while idx < firstLine.endIndex, firstLine[idx] == " ", leadingSpaces < 4 {
            leadingSpaces += 1
            idx = firstLine.index(after: idx)
        }
        guard leadingSpaces <= 3, idx < firstLine.endIndex, firstLine[idx] == "[" else {
            return nil
        }

        // Parse label (may span multiple non-blank lines, up to 999 chars).
        var lineIdx = startIndex
        idx = firstLine.index(after: idx)
        var labelChars = ""
        var foundCloseBracket = false

        labelLoop: while lineIdx < lines.endIndex {
            if lineIdx > startIndex, occupied.contains(lines[lineIdx].number) {
                return nil
            }
            let current = lines[lineIdx].effectiveContent
            if lineIdx > startIndex, current.trimmingCharacters(in: .whitespaces).isEmpty {
                return nil
            }
            while idx < current.endIndex {
                let ch = current[idx]
                if ch == "\\" {
                    let next = current.index(after: idx)
                    if next < current.endIndex {
                        labelChars.append(ch)
                        labelChars.append(current[next])
                        idx = current.index(after: next)
                        if labelChars.count > 999 { return nil }
                        continue
                    }
                }
                if ch == "[" {
                    return nil
                }
                if ch == "]" {
                    idx = current.index(after: idx)
                    foundCloseBracket = true
                    break labelLoop
                }
                labelChars.append(ch)
                if labelChars.count > 999 { return nil }
                idx = current.index(after: idx)
            }
            labelChars.append(" ")
            lineIdx += 1
            if lineIdx < lines.endIndex {
                idx = lines[lineIdx].effectiveContent.startIndex
            }
        }

        guard foundCloseBracket else { return nil }
        let normalizedLabel = normalizeLabel(labelChars)
        guard !normalizedLabel.isEmpty else { return nil }

        let labelLine = lines[lineIdx].effectiveContent
        guard idx < labelLine.endIndex, labelLine[idx] == ":" else {
            return nil
        }
        idx = labelLine.index(after: idx)

        // Skip optional spaces/tabs, and at most one line break + spaces/tabs before destination.
        skipSpacesAndTabs(in: labelLine, index: &idx)
        if idx == labelLine.endIndex {
            let nextLineIdx = lineIdx + 1
            guard nextLineIdx < lines.endIndex,
                  !occupied.contains(lines[nextLineIdx].number),
                  !lines[nextLineIdx].effectiveContent.trimmingCharacters(in: .whitespaces).isEmpty else {
                return nil
            }
            lineIdx = nextLineIdx
            idx = lines[lineIdx].effectiveContent.startIndex
            skipSpacesAndTabs(in: lines[lineIdx].effectiveContent, index: &idx)
        }

        // Parse destination on lines[lineIdx].
        let destLine = lines[lineIdx].effectiveContent
        let destStart = idx
        guard parseDestination(in: destLine, index: &idx) else {
            return nil
        }
        let rawDestinationToken = String(destLine[destStart..<idx])
        let rawDestination: String
        if rawDestinationToken.hasPrefix("<"),
           rawDestinationToken.hasSuffix(">"),
           rawDestinationToken.count >= 2 {
            rawDestination = String(rawDestinationToken.dropFirst().dropLast())
        } else {
            rawDestination = rawDestinationToken
        }

        let destEndLineIdx = lineIdx
        let hadSpaceAfterDest = skipSpacesAndTabs(in: destLine, index: &idx)

        // Case 1: Nothing left on the destination line -> valid without title; optionally check next line for title.
        if idx == destLine.endIndex {
            let nextLineIdx = destEndLineIdx + 1
            if nextLineIdx < lines.endIndex,
               !occupied.contains(lines[nextLineIdx].number) {
                let nextLine = lines[nextLineIdx].effectiveContent
                var titleIdx = nextLine.startIndex
                skipSpacesAndTabs(in: nextLine, index: &titleIdx)
                if titleIdx < nextLine.endIndex,
                   isTitleOpener(nextLine[titleIdx]),
                   let titleEndLineIdx = parseTitle(
                       startingAtLine: nextLineIdx,
                       startIndex: titleIdx,
                       in: lines,
                       occupied: occupied
                   ) {
                    let raw = joinLines(lines, from: startIndex, through: titleEndLineIdx)
                    return (
                        ReferenceLinkDefinition(
                            normalizedLabel: normalizedLabel,
                            rawMarkdown: raw,
                            rawDestination: rawDestination
                        ),
                        titleEndLineIdx + 1
                    )
                }
            }
            let raw = joinLines(lines, from: startIndex, through: destEndLineIdx)
            return (
                ReferenceLinkDefinition(
                    normalizedLabel: normalizedLabel,
                    rawMarkdown: raw,
                    rawDestination: rawDestination
                ),
                destEndLineIdx + 1
            )
        }

        // Case 2: Remainder on destination line -> must have whitespace separator + valid title to end of line.
        guard hadSpaceAfterDest,
              isTitleOpener(destLine[idx]),
              let titleEndLineIdx = parseTitle(
                  startingAtLine: destEndLineIdx,
                  startIndex: idx,
                  in: lines,
                  occupied: occupied
              ) else {
            return nil
        }
        let raw = joinLines(lines, from: startIndex, through: titleEndLineIdx)
        return (
            ReferenceLinkDefinition(
                normalizedLabel: normalizedLabel,
                rawMarkdown: raw,
                rawDestination: rawDestination
            ),
            titleEndLineIdx + 1
        )
    }

    @discardableResult
    private static func skipSpacesAndTabs(in line: String, index: inout String.Index) -> Bool {
        let start = index
        while index < line.endIndex, line[index] == " " || line[index] == "\t" {
            index = line.index(after: index)
        }
        return index != start
    }

    internal static func parseDestination<S: StringProtocol>(
        in line: S,
        index: inout S.Index,
        stopAtLineBreak: Bool = false,
        stopAtUnbalancedClosingParen: Bool = false
    ) -> Bool {
        guard index < line.endIndex else { return false }
        if line[index] == "<" {
            index = line.index(after: index)
            while index < line.endIndex {
                let ch = line[index]
                if ch == "\\" {
                    let next = line.index(after: index)
                    if next < line.endIndex {
                        index = line.index(after: next)
                        continue
                    }
                    return false
                }
                if ch == "<" || ch == "\n" || ch == "\r" || ch == "\r\n" {
                    return false
                }
                if ch == ">" {
                    index = line.index(after: index)
                    return true
                }
                index = line.index(after: index)
            }
            return false
        }

        let start = index
        var parenDepth = 0
        while index < line.endIndex {
            let ch = line[index]
            if ch == " " || ch == "\t" || (stopAtLineBreak && (ch == "\n" || ch == "\r" || ch == "\r\n")) {
                break
            }
            if let ascii = ch.asciiValue, ascii < 0x20 || ascii == 0x7F {
                return false
            }
            if ch == "\\" {
                let next = line.index(after: index)
                if next < line.endIndex {
                    index = line.index(after: next)
                    continue
                }
            } else if ch == "(" {
                parenDepth += 1
            } else if ch == ")" {
                if parenDepth == 0 {
                    if stopAtUnbalancedClosingParen {
                        break
                    }
                    return false
                }
                parenDepth -= 1
            }
            index = line.index(after: index)
        }
        return index > start && parenDepth == 0
    }

    private static func isTitleOpener(_ ch: Character) -> Bool {
        ch == "\"" || ch == "'" || ch == "("
    }

    private static func parseTitle(
        startingAtLine startLineIdx: Int,
        startIndex: String.Index,
        in lines: ArraySlice<SourceLine>,
        occupied: IndexSet
    ) -> Int? {
        let firstTitleLine = lines[startLineIdx].effectiveContent
        let opener = firstTitleLine[startIndex]
        let closer: Character = opener == "(" ? ")" : opener

        var lineIdx = startLineIdx
        var idx = firstTitleLine.index(after: startIndex)

        while lineIdx < lines.endIndex {
            if lineIdx > startLineIdx, occupied.contains(lines[lineIdx].number) {
                return nil
            }
            let current = lines[lineIdx].effectiveContent
            if lineIdx > startLineIdx, current.trimmingCharacters(in: .whitespaces).isEmpty {
                return nil
            }
            while idx < current.endIndex {
                let ch = current[idx]
                if ch == "\\" {
                    let next = current.index(after: idx)
                    if next < current.endIndex {
                        idx = current.index(after: next)
                        continue
                    }
                }
                if opener == "(", ch == "(" {
                    return nil
                }
                if ch == closer {
                    idx = current.index(after: idx)
                    skipSpacesAndTabs(in: current, index: &idx)
                    return idx == current.endIndex ? lineIdx : nil
                }
                idx = current.index(after: idx)
            }
            lineIdx += 1
            if lineIdx < lines.endIndex {
                idx = lines[lineIdx].effectiveContent.startIndex
            }
        }
        return nil
    }

    private static func joinLines(
        _ lines: ArraySlice<SourceLine>,
        from start: Int,
        through end: Int
    ) -> String {
        var result = ""
        for i in start...end {
            result += lines[i].effectiveContent
            if i < end {
                result += lines[i].lineBreak
            }
        }
        return result
    }

    internal static func normalizeLabel(_ raw: String) -> String {
        let components = raw.split { ch in
            ch == " " || ch == "\t" || ch == "\n" || ch == "\r" || ch == "\r\n"
        }
        return components.joined(separator: " ").lowercased()
    }
}
