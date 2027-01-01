import Foundation

internal struct ReferenceLinkDefinition: Equatable, Sendable {
    /// Normalized CommonMark link label (trimmed, collapsed whitespace, lowercased).
    let normalizedLabel: String
    /// Exact original raw Markdown text of the definition (without trailing line break).
    let rawMarkdown: String
}

/// Extracts CommonMark link reference definitions (`[label]: destination "title"`) outside code blocks
/// and outside occupied visible block line ranges.
internal enum ReferenceLinkDefinitionExtractor {
    private struct SourceLine {
        let number: Int // 1-based
        let content: String // without trailing line break
        let lineBreak: String // "\r\n", "\n", or ""
    }

    static func extract(
        from source: String,
        occupiedLineRanges: [ClosedRange<Int>] = []
    ) -> [ReferenceLinkDefinition] {
        guard !source.isEmpty else { return [] }
        let lines = splitLines(source)
        var results: [ReferenceLinkDefinition] = []
        var activeFence: (char: Character, length: Int)? = nil
        var index = 0

        while index < lines.count {
            let line = lines[index]
            let content = line.content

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

            if isLineOccupied(line.number, in: occupiedLineRanges) {
                index += 1
                continue
            }

            if let (definition, nextIndex) = parseDefinition(
                startingAt: index,
                in: lines,
                occupiedLineRanges: occupiedLineRanges
            ) {
                results.append(definition)
                index = nextIndex
            } else {
                index += 1
            }
        }

        return results
    }

    private static func splitLines(_ source: String) -> [SourceLine] {
        var lines: [SourceLine] = []
        var lineNumber = 1
        var cursor = source.startIndex

        while cursor < source.endIndex {
            let lineStart = cursor
            while cursor < source.endIndex, source[cursor] != "\n", source[cursor] != "\r" {
                cursor = source.index(after: cursor)
            }
            let content = String(source[lineStart..<cursor])
            var lineBreak = ""
            if cursor < source.endIndex {
                if source[cursor] == "\r" {
                    let next = source.index(after: cursor)
                    if next < source.endIndex, source[next] == "\n" {
                        lineBreak = "\r\n"
                        cursor = source.index(after: next)
                    } else {
                        lineBreak = "\r"
                        cursor = next
                    }
                } else {
                    lineBreak = "\n"
                    cursor = source.index(after: cursor)
                }
            }
            lines.append(SourceLine(number: lineNumber, content: content, lineBreak: lineBreak))
            lineNumber += 1
        }
        return lines
    }

    private static func isLineOccupied(_ lineNumber: Int, in ranges: [ClosedRange<Int>]) -> Bool {
        ranges.contains { $0.contains(lineNumber) }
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
        in lines: [SourceLine],
        occupiedLineRanges: [ClosedRange<Int>]
    ) -> (ReferenceLinkDefinition, Int)? {
        let firstLine = lines[startIndex].content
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

        labelLoop: while lineIdx < lines.count {
            if lineIdx > startIndex, isLineOccupied(lines[lineIdx].number, in: occupiedLineRanges) {
                return nil
            }
            let current = lines[lineIdx].content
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
            if lineIdx < lines.count {
                idx = lines[lineIdx].content.startIndex
            }
        }

        guard foundCloseBracket else { return nil }
        let normalizedLabel = normalizeLabel(labelChars)
        guard !normalizedLabel.isEmpty else { return nil }

        let labelLine = lines[lineIdx].content
        guard idx < labelLine.endIndex, labelLine[idx] == ":" else {
            return nil
        }
        idx = labelLine.index(after: idx)

        // Skip optional spaces/tabs, and at most one line break + spaces/tabs before destination.
        skipSpacesAndTabs(in: labelLine, index: &idx)
        if idx == labelLine.endIndex {
            let nextLineIdx = lineIdx + 1
            guard nextLineIdx < lines.count,
                  !isLineOccupied(lines[nextLineIdx].number, in: occupiedLineRanges),
                  !lines[nextLineIdx].content.trimmingCharacters(in: .whitespaces).isEmpty else {
                return nil
            }
            lineIdx = nextLineIdx
            idx = lines[lineIdx].content.startIndex
            skipSpacesAndTabs(in: lines[lineIdx].content, index: &idx)
        }

        // Parse destination on lines[lineIdx].
        let destLine = lines[lineIdx].content
        guard parseDestination(in: destLine, index: &idx) else {
            return nil
        }

        let destEndLineIdx = lineIdx
        let hadSpaceAfterDest = skipSpacesAndTabs(in: destLine, index: &idx)

        // Case 1: Nothing left on the destination line -> valid without title; optionally check next line for title.
        if idx == destLine.endIndex {
            let nextLineIdx = destEndLineIdx + 1
            if nextLineIdx < lines.count,
               !isLineOccupied(lines[nextLineIdx].number, in: occupiedLineRanges) {
                let nextLine = lines[nextLineIdx].content
                var titleIdx = nextLine.startIndex
                skipSpacesAndTabs(in: nextLine, index: &titleIdx)
                if titleIdx < nextLine.endIndex,
                   isTitleOpener(nextLine[titleIdx]),
                   let titleEndLineIdx = parseTitle(
                       startingAtLine: nextLineIdx,
                       startIndex: titleIdx,
                       in: lines,
                       occupiedLineRanges: occupiedLineRanges
                   ) {
                    let raw = joinLines(lines, from: startIndex, through: titleEndLineIdx)
                    return (ReferenceLinkDefinition(normalizedLabel: normalizedLabel, rawMarkdown: raw), titleEndLineIdx + 1)
                }
            }
            let raw = joinLines(lines, from: startIndex, through: destEndLineIdx)
            return (ReferenceLinkDefinition(normalizedLabel: normalizedLabel, rawMarkdown: raw), destEndLineIdx + 1)
        }

        // Case 2: Remainder on destination line -> must have whitespace separator + valid title to end of line.
        guard hadSpaceAfterDest,
              isTitleOpener(destLine[idx]),
              let titleEndLineIdx = parseTitle(
                  startingAtLine: destEndLineIdx,
                  startIndex: idx,
                  in: lines,
                  occupiedLineRanges: occupiedLineRanges
              ) else {
            return nil
        }
        let raw = joinLines(lines, from: startIndex, through: titleEndLineIdx)
        return (ReferenceLinkDefinition(normalizedLabel: normalizedLabel, rawMarkdown: raw), titleEndLineIdx + 1)
    }

    @discardableResult
    private static func skipSpacesAndTabs(in line: String, index: inout String.Index) -> Bool {
        let start = index
        while index < line.endIndex, line[index] == " " || line[index] == "\t" {
            index = line.index(after: index)
        }
        return index != start
    }

    private static func parseDestination(in line: String, index: inout String.Index) -> Bool {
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
                if ch == "<" {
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
            if ch == " " || ch == "\t" {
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
        in lines: [SourceLine],
        occupiedLineRanges: [ClosedRange<Int>]
    ) -> Int? {
        let opener = lines[startLineIdx].content[startIndex]
        let closer: Character = opener == "(" ? ")" : opener

        var lineIdx = startLineIdx
        var idx = lines[startLineIdx].content.index(after: startIndex)

        while lineIdx < lines.count {
            if lineIdx > startLineIdx, isLineOccupied(lines[lineIdx].number, in: occupiedLineRanges) {
                return nil
            }
            let current = lines[lineIdx].content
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
            if lineIdx < lines.count {
                idx = lines[lineIdx].content.startIndex
            }
        }
        return nil
    }

    private static func joinLines(_ lines: [SourceLine], from start: Int, through end: Int) -> String {
        var result = ""
        for i in start...end {
            result += lines[i].content
            if i < end {
                result += lines[i].lineBreak
            }
        }
        return result
    }

    private static func normalizeLabel(_ raw: String) -> String {
        let components = raw.split { ch in
            ch == " " || ch == "\t" || ch == "\n" || ch == "\r"
        }
        return components.joined(separator: " ").lowercased()
    }
}
