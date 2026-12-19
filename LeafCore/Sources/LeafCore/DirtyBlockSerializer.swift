import Foundation

/// Serializes a Document using the Dirty-Block preservation strategy (ADR-0002):
/// untouched top-level Blocks emit their exact original Markdown slices,
/// while Dirty Blocks are regenerated into canonical Markdown.
internal struct DirtyBlockSerializer: Sendable {
    func serialize(
        blocks: [StoredBlock],
        trailingTrivia: String,
        lineEnding: String
    ) -> String {
        guard !blocks.isEmpty else { return trailingTrivia }

        var output = ""
        for (index, stored) in blocks.enumerated() {
            if index == 0 {
                output += stored.separatorBefore ?? ""
            } else {
                output += stored.separatorBefore ?? canonicalSeparator(
                    between: blocks[index - 1].block.kind,
                    and: stored.block.kind,
                    lineEnding: lineEnding
                )
            }

            if !stored.block.isDirty, let raw = stored.rawMarkdown {
                output += raw
            } else {
                output += serializeDirtyBlock(at: index, in: blocks, lineEnding: lineEnding)
            }
        }
        output += trailingTrivia
        return output
    }

    func serializeCanonical(blocks: [StoredBlock], lineEnding: String = "\n") -> String {
        guard !blocks.isEmpty else { return "" }
        var output = ""
        for (index, stored) in blocks.enumerated() {
            if index > 0 {
                output += canonicalSeparator(
                    between: blocks[index - 1].block.kind,
                    and: stored.block.kind,
                    lineEnding: lineEnding
                )
            }
            output += serializeDirtyBlock(at: index, in: blocks, lineEnding: lineEnding)
        }
        return output
    }

    func canonicalSeparator(
        between previous: BlockKind,
        and current: BlockKind,
        lineEnding: String
    ) -> String {
        switch (previous, current) {
        case (.listItem, .listItem):
            return lineEnding
        case (.blockquote(let prevDepth), .blockquote(let currDepth)):
            let shared = max(1, min(prevDepth, currDepth))
            let prefix = Array(repeating: ">", count: shared).joined(separator: " ")
            return lineEnding + prefix + lineEnding
        default:
            return lineEnding + lineEnding
        }
    }

    func serializeDirtyBlock(at index: Int, in blocks: [StoredBlock], lineEnding: String = "\n") -> String {
        let stored = blocks[index]
        let block = stored.block
        switch block.kind {
        case .paragraph:
            return serializeRuns(block.runs)
        case .heading(let level):
            let clamped = max(1, min(6, level))
            let prefix = String(repeating: "#", count: clamped)
            let content = serializeRuns(block.runs)
            return content.isEmpty ? prefix : "\(prefix) \(content)"
        case .blockquote(let depth):
            let clamped = max(1, depth)
            let prefix = Array(repeating: ">", count: clamped).joined(separator: " ")
            let content = serializeRuns(block.runs)
            return content.isEmpty ? prefix : "\(prefix) \(content)"
        case .listItem(let kind, let depth):
            let indentSpaces = requiredIndentSpaces(forListItemAt: index, depth: max(0, depth), in: blocks)
            let indent = String(repeating: " ", count: indentSpaces)
            let content = serializeRuns(block.runs)
            let markerPrefix: String
            switch kind {
            case .unordered:
                markerPrefix = stored.listFormatting.unorderedMarker.rawValue
            case .ordered(let number):
                markerPrefix = "\(max(0, number))\(stored.listFormatting.orderedDelimiter.rawValue)"
            case .task(let checked):
                let mark = checked ? "x" : " "
                // Always include trailing space after `[ ]`/`[x]` so cmark-gfm parses empty tasks as tasks.
                let prefix = "\(indent)\(stored.listFormatting.unorderedMarker.rawValue) [\(mark)] "
                return "\(prefix)\(content)"
            }
            return content.isEmpty ? "\(indent)\(markerPrefix)" : "\(indent)\(markerPrefix) \(content)"
        case .thematicBreak:
            return "---"
        case .codeBlock(let language):
            return serializeCodeBlock(
                code: block.plainText,
                language: language,
                lineEnding: lineEnding
            )
        case .table(let table):
            return serializeTable(table, lineEnding: lineEnding)
        case .image(let image):
            return serializeImage(image)
        case .htmlComment, .htmlBlock, .rawMarkdown:
            return block.plainText
        }
    }

    private func serializeImage(_ image: ImageData) -> String {
        let escapedAlt = escapeImageAltText(image.altText)
        let formattedSource = formatMarkdownDestination(image.source)
        if let title = image.title, !title.isEmpty {
            let escapedTitle = title
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "![\(escapedAlt)](\(formattedSource) \"\(escapedTitle)\")"
        }
        return "![\(escapedAlt)](\(formattedSource))"
    }

    private func escapeImageAltText(_ alt: String) -> String {
        var result = ""
        result.reserveCapacity(alt.count)
        var backslashRun = 0
        for ch in alt {
            if ch == "\\" {
                backslashRun += 1
                result.append(ch)
            } else if ch == "[" || ch == "]" {
                if backslashRun % 2 == 0 {
                    result.append("\\")
                }
                result.append(ch)
                backslashRun = 0
            } else if ch == "\n" || ch == "\r" {
                backslashRun = 0
                result.append(" ")
            } else {
                backslashRun = 0
                result.append(ch)
            }
        }
        // Escape an odd trailing backslash so it does not escape the closing `]` of `![alt](...)`.
        if backslashRun % 2 == 1 {
            result.append("\\")
        }
        return result
    }

    private func formatMarkdownDestination(_ destination: String) -> String {
        let needsAngleBrackets = destination.contains(where: \.isWhitespace)
            || destination.contains("(")
            || destination.contains(")")
        if needsAngleBrackets {
            let sanitized = destination
                .replacingOccurrences(of: "<", with: "%3C")
                .replacingOccurrences(of: ">", with: "%3E")
            return "<\(sanitized)>"
        }
        return destination
    }

    private func serializeTable(_ table: TableData, lineEnding: String) -> String {
        func formatRow(_ cells: [TableCell]) -> String {
            let formattedCells = cells.map { cell -> String in
                let raw = EditorSession.flattenLineBreaks(in: serializeRuns(cell.runs))
                return escapeTablePipes(in: raw)
            }
            return "| " + formattedCells.joined(separator: " | ") + " |"
        }

        let separatorCells = table.alignments.map { alignment -> String in
            switch alignment {
            case .left:
                return "---"
            case .center:
                return ":---:"
            case .right:
                return "---:"
            }
        }
        let separatorLine = "| " + separatorCells.joined(separator: " | ") + " |"

        var lines: [String] = [formatRow(table.headers), separatorLine]
        for row in table.rows {
            lines.append(formatRow(row))
        }
        return lines.joined(separator: lineEnding)
    }

    private func escapeTablePipes(in text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var backslashRun = 0
        for ch in text {
            if ch == "\\" {
                backslashRun += 1
                result.append(ch)
            } else if ch == "|" {
                if backslashRun % 2 == 0 {
                    result.append("\\")
                }
                result.append(ch)
                backslashRun = 0
            } else {
                backslashRun = 0
                result.append(ch)
            }
        }
        return result
    }

    private func serializeCodeBlock(code: String, language: String, lineEnding: String) -> String {
        let trimmedLanguage = language.trimmingCharacters(in: .whitespacesAndNewlines)
        var longestBacktickRun = 0
        var currentRun = 0
        for ch in code {
            if ch == "`" {
                currentRun += 1
                longestBacktickRun = max(longestBacktickRun, currentRun)
            } else {
                currentRun = 0
            }
        }
        let fenceLength = max(3, longestBacktickRun + 1)
        let fence = String(repeating: "`", count: fenceLength)
        let opening = trimmedLanguage.isEmpty ? fence : "\(fence)\(trimmedLanguage)"
        guard !code.isEmpty else {
            return "\(opening)\(lineEnding)\(fence)"
        }
        let normalizedCode: String
        if lineEnding == "\n" {
            normalizedCode = code.replacingOccurrences(of: "\r\n", with: "\n")
        } else {
            normalizedCode = code
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\n", with: lineEnding)
        }
        return "\(opening)\(lineEnding)\(normalizedCode)\(lineEnding)\(fence)"
    }

    /// Computes valid CommonMark nesting indentation for a list item at `index`.
    /// Under ordered parents (`1. ` = 3 cols, `10. ` = 4 cols), ensures enough leading spaces
    /// so CommonMark reloads the child at the exact same nesting depth.
    private func requiredIndentSpaces(
        forListItemAt index: Int,
        depth: Int,
        in blocks: [StoredBlock]
    ) -> Int {
        guard depth > 0 else { return 0 }

        var requiredFromParent = 0
        var cursor = index - 1
        while cursor >= 0 {
            guard case .listItem(let parentKind, let parentDepth) = blocks[cursor].block.kind else {
                break
            }
            if parentDepth == depth - 1 {
                let parentIndent: Int
                if !blocks[cursor].block.isDirty, let raw = blocks[cursor].rawMarkdown {
                    parentIndent = leadingSpaceCount(in: raw)
                } else {
                    parentIndent = requiredIndentSpaces(forListItemAt: cursor, depth: parentDepth, in: blocks)
                }
                let parentMarkerColumnWidth: Int
                switch parentKind {
                case .unordered, .task:
                    parentMarkerColumnWidth = 2
                case .ordered(let number):
                    parentMarkerColumnWidth = String(max(0, number)).count + 2
                }
                requiredFromParent = parentIndent + parentMarkerColumnWidth
                break
            }
            if parentDepth < depth - 1 {
                break
            }
            cursor -= 1
        }

        let preferredFromFile = blocks[index].listFormatting.leadingSpacesForDepth(depth)
        return max(requiredFromParent, preferredFromFile)
    }

    private func leadingSpaceCount(in raw: String) -> Int {
        var count = 0
        for ch in raw {
            if ch == " " {
                count += 1
            } else if ch == "\t" {
                count += 2
            } else {
                break
            }
        }
        return count
    }

    func serializeRuns(_ runs: [InlineRun]) -> String {
        var result = ""
        var index = 0
        while index < runs.count {
            let run = runs[index]
            if let destination = run.linkDestination {
                var groupContent = ""
                var cursor = index
                while cursor < runs.count, runs[cursor].linkDestination == destination {
                    groupContent += serializeStyledRun(runs[cursor])
                    cursor += 1
                }
                if !groupContent.isEmpty {
                    let formattedDest = destination.contains(where: \.isWhitespace) ? "<\(destination)>" : destination
                    result += "[\(groupContent)](\(formattedDest))"
                }
                index = cursor
            } else {
                result += serializeStyledRun(run)
                index += 1
            }
        }
        return result
    }

    private func serializeStyledRun(_ run: InlineRun) -> String {
        guard !run.text.isEmpty else { return "" }
        var piece = run.text
        if run.style.contains(.code) {
            piece = serializeInlineCode(piece)
        }
        if run.style.contains(.bold) {
            piece = "**\(piece)**"
        }
        if run.style.contains(.italic) {
            piece = "*\(piece)*"
        }
        if run.style.contains(.strikethrough) {
            piece = "~~\(piece)~~"
        }
        return piece
    }

    private func serializeInlineCode(_ code: String) -> String {
        var longestBacktickRun = 0
        var currentRun = 0
        for ch in code {
            if ch == "`" {
                currentRun += 1
                longestBacktickRun = max(longestBacktickRun, currentRun)
            } else {
                currentRun = 0
            }
        }
        let fence = String(repeating: "`", count: longestBacktickRun + 1)
        let needsPadding = code.hasPrefix("`")
            || code.hasSuffix("`")
            || (code.hasPrefix(" ") && code.hasSuffix(" ") && code.contains(where: { $0 != " " }))
        if needsPadding {
            return "\(fence) \(code) \(fence)"
        }
        return "\(fence)\(code)\(fence)"
    }
}
