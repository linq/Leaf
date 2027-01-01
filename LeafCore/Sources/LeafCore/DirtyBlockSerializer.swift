import Foundation

/// Serializes a Document using the Dirty-Block preservation strategy (ADR-0002):
/// untouched top-level Blocks emit their exact original Markdown slices,
/// while Dirty Blocks are regenerated into canonical Markdown.
internal struct DirtyBlockSerializer: Sendable {
    func serialize(
        blocks: [StoredBlock],
        trailingTrivia: String,
        lineEnding: String,
        lineEndingProfile: LineEndingProfile = .lf,
        referenceLinkDefinitions: [ReferenceLinkDefinition] = [],
        parser: (any MarkdownParsing)? = nil
    ) -> String {
        serializeWithFallback(
            blocks: blocks,
            trailingTrivia: trailingTrivia,
            lineEnding: lineEnding,
            lineEndingProfile: lineEndingProfile,
            referenceLinkDefinitions: referenceLinkDefinitions,
            parser: parser
        ).markdown
    }

    internal enum SerializationStage: Equatable, Sendable {
        case incremental
        case adjacentSeparatorsNormalized
        case canonical
    }

    internal enum EscapingMode: Equatable, Sendable {
        case none
        case targeted
        case conservative
    }

    internal struct SerializationResult: Equatable, Sendable {
        let markdown: String
        let stage: SerializationStage
        let escapingMode: EscapingMode
    }

    func serializeWithFallback(
        blocks: [StoredBlock],
        trailingTrivia: String,
        lineEnding: String,
        lineEndingProfile: LineEndingProfile = .lf,
        referenceLinkDefinitions: [ReferenceLinkDefinition] = [],
        parser: (any MarkdownParsing)? = nil
    ) -> SerializationResult {
        func finalize(
            _ markdown: String,
            stage: SerializationStage,
            escapingMode: EscapingMode
        ) -> SerializationResult {
            let restored = LineEndingPreserver.restore(in: markdown, profile: lineEndingProfile)
            return SerializationResult(markdown: restored, stage: stage, escapingMode: escapingMode)
        }

        func buildIncremental(
            normalizeDirtyAdjacentSeparators: Bool,
            escapingMode: EscapingMode
        ) -> String {
            let raw = serializeIncremental(
                blocks: blocks,
                trailingTrivia: trailingTrivia,
                lineEnding: lineEnding,
                normalizeDirtyAdjacentSeparators: normalizeDirtyAdjacentSeparators,
                escapingMode: escapingMode
            )
            return preservingReferenceLinkDefinitions(
                in: raw,
                definitions: referenceLinkDefinitions,
                lineEnding: lineEnding,
                parser: parser
            )
        }

        let candidate0 = buildIncremental(normalizeDirtyAdjacentSeparators: false, escapingMode: .none)
        guard let parser, !blocks.isEmpty else {
            return finalize(candidate0, stage: .incremental, escapingMode: .none)
        }

        let expectedBlocks = blocks.map(\.block)
        var tried: Set<String> = []

        func probe(
            _ candidate: String,
            stage: SerializationStage,
            escapingMode: EscapingMode
        ) -> SerializationResult? {
            guard tried.insert(candidate).inserted else { return nil }
            guard roundTripsSemantically(candidate, expected: expectedBlocks, parser: parser) else {
                return nil
            }
            return finalize(candidate, stage: stage, escapingMode: escapingMode)
        }

        // Stage 0: incremental dirty-block serialization.
        if let matched = probe(candidate0, stage: .incremental, escapingMode: .none) {
            return matched
        }
        for escapingMode in [EscapingMode.targeted, .conservative] {
            let candidate = buildIncremental(normalizeDirtyAdjacentSeparators: false, escapingMode: escapingMode)
            if let matched = probe(candidate, stage: .incremental, escapingMode: escapingMode) {
                return matched
            }
        }

        // Stage 1: rewrite only separators adjacent to dirty blocks, keeping untouched slices verbatim.
        let stage1Base = buildIncremental(normalizeDirtyAdjacentSeparators: true, escapingMode: .none)
        if let matched = probe(stage1Base, stage: .adjacentSeparatorsNormalized, escapingMode: .none) {
            return matched
        }
        let stage1Targeted = buildIncremental(normalizeDirtyAdjacentSeparators: true, escapingMode: .targeted)
        if let matched = probe(stage1Targeted, stage: .adjacentSeparatorsNormalized, escapingMode: .targeted) {
            return matched
        }
        let stage1Conservative = buildIncremental(normalizeDirtyAdjacentSeparators: true, escapingMode: .conservative)
        if let matched = probe(stage1Conservative, stage: .adjacentSeparatorsNormalized, escapingMode: .conservative) {
            return matched
        }

        // Stage 2: full canonical serialization (only adopted if it itself round-trips cleanly).
        let canonicalTrailing = canonicalTrailingNewline(from: trailingTrivia, lineEnding: lineEnding)
        for escapingMode in [EscapingMode.none, .targeted, .conservative] {
            let rawCanonical = serializeCanonical(
                blocks: blocks,
                lineEnding: lineEnding,
                escapingMode: escapingMode
            ) + canonicalTrailing
            let candidate = preservingReferenceLinkDefinitions(
                in: rawCanonical,
                definitions: referenceLinkDefinitions,
                lineEnding: lineEnding,
                parser: parser
            )
            if let matched = probe(candidate, stage: .canonical, escapingMode: escapingMode) {
                return matched
            }
        }

        // Even canonical output cannot round-trip this edge construct (e.g. an empty middle paragraph);
        // keep stage-1 preservation (with targeted escaping to protect dirty blocks) so untouched blocks stay intact.
        return finalize(stage1Targeted, stage: .adjacentSeparatorsNormalized, escapingMode: .targeted)
    }

    private func preservingReferenceLinkDefinitions(
        in candidate: String,
        definitions: [ReferenceLinkDefinition],
        lineEnding: String,
        parser: (any MarkdownParsing)?
    ) -> String {
        guard !definitions.isEmpty else { return candidate }

        let existing: [ReferenceLinkDefinition]
        if let parser {
            existing = parser.parse(candidate).referenceLinkDefinitions
        } else {
            existing = ReferenceLinkDefinitionExtractor.extract(from: candidate)
        }
        var presentLabels = Set(existing.map(\.normalizedLabel))
        var missing: [ReferenceLinkDefinition] = []
        for def in definitions {
            if !presentLabels.contains(def.normalizedLabel) {
                missing.append(def)
                presentLabels.insert(def.normalizedLabel)
            }
        }
        guard !missing.isEmpty else { return candidate }

        let hadTrailingNewline = candidate.hasSuffix("\r\n") || candidate.hasSuffix("\n")
        var trimmed = candidate
        while trimmed.hasSuffix("\r\n") || trimmed.hasSuffix("\n") {
            if trimmed.hasSuffix("\r\n") {
                trimmed.removeLast(2)
            } else {
                trimmed.removeLast()
            }
        }

        let missingBlock = missing.map(\.rawMarkdown).joined(separator: lineEnding)
        let trailing = hadTrailingNewline ? lineEnding : ""
        if trimmed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return missingBlock + trailing
        }
        return trimmed + lineEnding + lineEnding + missingBlock + trailing
    }

    private func serializeIncremental(
        blocks: [StoredBlock],
        trailingTrivia: String,
        lineEnding: String,
        normalizeDirtyAdjacentSeparators: Bool,
        escapingMode: EscapingMode = .none
    ) -> String {
        guard !blocks.isEmpty else { return trailingTrivia }

        var output = ""
        for (index, stored) in blocks.enumerated() {
            if index == 0 {
                output += stored.separatorBefore ?? ""
            } else {
                let adjacentToDirty = normalizeDirtyAdjacentSeparators
                    && (stored.block.isDirty || blocks[index - 1].block.isDirty)
                if adjacentToDirty {
                    output += canonicalSeparator(
                        between: blocks[index - 1].block.kind,
                        and: stored.block.kind,
                        lineEnding: lineEnding
                    )
                } else {
                    output += stored.separatorBefore ?? canonicalSeparator(
                        between: blocks[index - 1].block.kind,
                        and: stored.block.kind,
                        lineEnding: lineEnding
                    )
                }
            }

            if !stored.block.isDirty, let raw = stored.rawMarkdown {
                output += raw
            } else {
                output += serializeDirtyBlock(
                    at: index,
                    in: blocks,
                    lineEnding: lineEnding,
                    escapingMode: escapingMode
                )
            }
        }
        output += trailingTrivia
        return output
    }

    internal func canonicalTrailingNewline(from trailingTrivia: String, lineEnding: String) -> String {
        let hasBreak = trailingTrivia.utf8.contains(UInt8(ascii: "\n"))
            || trailingTrivia.utf8.contains(UInt8(ascii: "\r"))
        return hasBreak ? lineEnding : ""
    }

    internal func roundTripsSemantically(
        _ markdown: String,
        expected: [Block],
        parser: any MarkdownParsing
    ) -> Bool {
        let reparsed = parser.parse(markdown).blocks.map(\.block)
        return Self.areSemanticallyEquivalent(expected, reparsed)
    }

    internal static func areSemanticallyEquivalent(_ lhs: [Block], _ rhs: [Block]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (left, right) in zip(lhs, rhs) {
            if !areSemanticallyEquivalent(left, right) {
                return false
            }
        }
        return true
    }

    private static func areSemanticallyEquivalent(_ lhs: Block, _ rhs: Block) -> Bool {
        switch (lhs.kind, rhs.kind) {
        case (.paragraph, .paragraph):
            return normalizedRuns(lhs.runs) == normalizedRuns(rhs.runs)
        case (.heading(let l1), .heading(let l2)):
            return l1 == l2 && normalizedRuns(lhs.runs) == normalizedRuns(rhs.runs)
        case (.blockquote(let d1), .blockquote(let d2)):
            return d1 == d2 && normalizedRuns(lhs.runs) == normalizedRuns(rhs.runs)
        case (.listItem(let k1, let d1), .listItem(let k2, let d2)):
            return k1 == k2 && d1 == d2 && normalizedRuns(lhs.runs) == normalizedRuns(rhs.runs)
        case (.thematicBreak, .thematicBreak):
            return true
        case (.codeBlock(let lang1), .codeBlock(let lang2)):
            let normLang1 = lang1.trimmingCharacters(in: .whitespacesAndNewlines)
            let normLang2 = lang2.trimmingCharacters(in: .whitespacesAndNewlines)
            let normCode1 = lhs.plainText.replacingOccurrences(of: "\r\n", with: "\n")
            let normCode2 = rhs.plainText.replacingOccurrences(of: "\r\n", with: "\n")
            return normLang1 == normLang2 && normCode1 == normCode2
        case (.table(let t1), .table(let t2)):
            guard t1.alignments == t2.alignments,
                  t1.headers.count == t2.headers.count,
                  t1.rows.count == t2.rows.count else {
                return false
            }
            for (h1, h2) in zip(t1.headers, t2.headers) {
                if normalizedRuns(h1.runs) != normalizedRuns(h2.runs) {
                    return false
                }
            }
            for (r1, r2) in zip(t1.rows, t2.rows) {
                guard r1.count == r2.count else { return false }
                for (c1, c2) in zip(r1, r2) {
                    if normalizedRuns(c1.runs) != normalizedRuns(c2.runs) {
                        return false
                    }
                }
            }
            return true
        case (.image(let i1), .image(let i2)):
            return i1.source == i2.source
                && i1.altText == i2.altText
                && (i1.title ?? "") == (i2.title ?? "")
        case (.htmlComment, .htmlComment),
             (.htmlBlock, .htmlBlock),
             (.rawMarkdown, .rawMarkdown):
            let norm1 = lhs.plainText.replacingOccurrences(of: "\r\n", with: "\n")
            let norm2 = rhs.plainText.replacingOccurrences(of: "\r\n", with: "\n")
            return norm1 == norm2
        default:
            return false
        }
    }

    private static func normalizedRuns(_ runs: [InlineRun]) -> [InlineRun] {
        var result: [InlineRun] = []
        for run in runs where !run.text.isEmpty {
            result.appendMerged(run)
        }
        return result
    }

    func serializeCanonical(
        blocks: [StoredBlock],
        lineEnding: String = "\n",
        escapingMode: EscapingMode = .none
    ) -> String {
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
            output += serializeDirtyBlock(
                at: index,
                in: blocks,
                lineEnding: lineEnding,
                escapingMode: escapingMode
            )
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

    func serializeDirtyBlock(
        at index: Int,
        in blocks: [StoredBlock],
        lineEnding: String = "\n",
        escapingMode: EscapingMode = .none
    ) -> String {
        let stored = blocks[index]
        let block = stored.block
        switch block.kind {
        case .paragraph:
            let serialized = serializeRuns(block.runs, escapingMode: escapingMode)
            let startsWithProtectedRun = block.runs.first(where: { !$0.text.isEmpty }).map {
                $0.style.contains(.code) || $0.style.contains(.htmlComment)
            } ?? false
            guard escapingMode != .none, !startsWithProtectedRun else {
                return serialized
            }
            return escapeParagraphStart(serialized)
        case .heading(let level):
            let clamped = max(1, min(6, level))
            let prefix = String(repeating: "#", count: clamped)
            let content = serializeRuns(block.runs, escapingMode: escapingMode)
            return content.isEmpty ? prefix : "\(prefix) \(content)"
        case .blockquote(let depth):
            let clamped = max(1, depth)
            let prefix = Array(repeating: ">", count: clamped).joined(separator: " ")
            let content = serializeRuns(block.runs, escapingMode: escapingMode)
            return content.isEmpty ? prefix : "\(prefix) \(content)"
        case .listItem(let kind, let depth):
            let indentSpaces = requiredIndentSpaces(forListItemAt: index, depth: max(0, depth), in: blocks)
            let indent = String(repeating: " ", count: indentSpaces)
            let content = serializeRuns(block.runs, escapingMode: escapingMode)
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
            return serializeTable(table, lineEnding: lineEnding, escapingMode: escapingMode)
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

    private func serializeTable(
        _ table: TableData,
        lineEnding: String,
        escapingMode: EscapingMode = .none
    ) -> String {
        func formatRow(_ cells: [TableCell]) -> String {
            let formattedCells = cells.map { cell -> String in
                let raw = EditorSession.flattenLineBreaks(in: serializeRuns(cell.runs, escapingMode: escapingMode))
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

    func serializeRuns(_ runs: [InlineRun], escapingMode: EscapingMode = .none) -> String {
        var result = ""
        var index = 0
        while index < runs.count {
            let run = runs[index]
            if let destination = run.linkDestination {
                var groupContent = ""
                var cursor = index
                while cursor < runs.count, runs[cursor].linkDestination == destination {
                    groupContent += serializeStyledRun(
                        runs[cursor],
                        escapingMode: escapingMode,
                        insideLinkLabel: true
                    )
                    cursor += 1
                }
                if !groupContent.isEmpty {
                    let formattedDest = destination.contains(where: \.isWhitespace) ? "<\(destination)>" : destination
                    result += "[\(groupContent)](\(formattedDest))"
                }
                index = cursor
            } else {
                result += serializeStyledRun(
                    run,
                    escapingMode: escapingMode,
                    insideLinkLabel: false
                )
                index += 1
            }
        }
        return result
    }

    private func serializeStyledRun(
        _ run: InlineRun,
        escapingMode: EscapingMode,
        insideLinkLabel: Bool
    ) -> String {
        guard !run.text.isEmpty else { return "" }
        var piece = run.text
        if run.style.contains(.code) {
            piece = serializeInlineCode(piece)
        } else if !run.style.contains(.htmlComment) {
            switch escapingMode {
            case .none:
                break
            case .targeted:
                piece = escapeInlineTextTargeted(piece, insideLinkLabel: insideLinkLabel)
            case .conservative:
                piece = escapeInlineTextConservative(piece)
            }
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

    private func escapeParagraphStart(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var idx = text.startIndex
        var leadingSpaces = 0
        while idx < text.endIndex, text[idx] == " ", leadingSpaces < 4 {
            leadingSpaces += 1
            idx = text.index(after: idx)
        }
        guard leadingSpaces <= 3, idx < text.endIndex else { return text }
        let prefix = String(text[..<idx])
        let rest = text[idx...]
        let first = rest[rest.startIndex]

        // ATX heading: 1..6 '#' followed by space/tab/end.
        if first == "#" {
            var scan = rest.startIndex
            var count = 0
            while scan < rest.endIndex, rest[scan] == "#", count < 7 {
                count += 1
                scan = rest.index(after: scan)
            }
            if count <= 6, scan == rest.endIndex || rest[scan] == " " || rest[scan] == "\t" {
                return prefix + "\\" + String(rest)
            }
        }

        // Blockquote: '>'
        if first == ">" {
            return prefix + "\\" + String(rest)
        }

        // Unordered list marker or thematic break starting with '-', '+', '*', '_'
        if first == "-" || first == "+" || first == "*" || first == "_" {
            let afterFirst = rest.index(after: rest.startIndex)
            let isListStart = (first == "-" || first == "+" || first == "*")
                && (afterFirst == rest.endIndex || rest[afterFirst] == " " || rest[afterFirst] == "\t")
            let isThematicBreak = (first == "-" || first == "*" || first == "_")
                && isThematicBreakLine(rest, marker: first)
            if isListStart || isThematicBreak {
                return prefix + "\\" + String(rest)
            }
        }

        // Fenced code opener: ``` or ~~~
        if rest.hasPrefix("```") || rest.hasPrefix("~~~") {
            return prefix + "\\" + String(rest)
        }

        // Ordered list marker: 1..9 digits followed by '.' or ')' and space/tab/end.
        if first.isASCII && first.isNumber {
            var scan = rest.startIndex
            var digits = 0
            while scan < rest.endIndex, rest[scan].isASCII && rest[scan].isNumber, digits < 10 {
                digits += 1
                scan = rest.index(after: scan)
            }
            if digits <= 9, scan < rest.endIndex, rest[scan] == "." || rest[scan] == ")" {
                let afterDelim = rest.index(after: scan)
                if afterDelim == rest.endIndex || rest[afterDelim] == " " || rest[afterDelim] == "\t" {
                    let beforeDelim = text[..<scan]
                    let fromDelim = text[scan...]
                    return String(beforeDelim) + "\\" + String(fromDelim)
                }
            }
        }

        return text
    }

    private func isThematicBreakLine(_ slice: Substring, marker: Character) -> Bool {
        var count = 0
        for ch in slice {
            if ch == marker {
                count += 1
            } else if ch != " " && ch != "\t" {
                return false
            }
        }
        return count >= 3
    }

    private func escapeInlineTextTargeted(_ text: String, insideLinkLabel: Bool) -> String {
        let chars = Array(text)
        let hasBracketPair = insideLinkLabel || (chars.contains("[") && chars.contains("]"))
        var result = ""
        result.reserveCapacity(text.count + 4)

        for i in chars.indices {
            let ch = chars[i]
            let prev: Character? = i > 0 ? chars[i - 1] : nil
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil

            switch ch {
            case "\\":
                if let next, isASCIIPunctuation(next) {
                    result.append("\\")
                }
                result.append(ch)
            case "`":
                result.append("\\`")
            case "*":
                let prevIsSpace = prev == nil || prev!.isWhitespace
                let nextIsSpace = next == nil || next!.isWhitespace
                if !(prevIsSpace && nextIsSpace) {
                    result.append("\\")
                }
                result.append(ch)
            case "_":
                let prevIsWord = prev.map { $0.isLetter || $0.isNumber } ?? false
                let nextIsWord = next.map { $0.isLetter || $0.isNumber } ?? false
                if !(prevIsWord && nextIsWord) {
                    result.append("\\")
                }
                result.append(ch)
            case "~":
                if prev == "~" || next == "~" {
                    result.append("\\")
                }
                result.append(ch)
            case "[", "]":
                if hasBracketPair {
                    result.append("\\")
                }
                result.append(ch)
            case "<":
                if let next, next.isLetter || next == "/" || next == "!" || next == "?" {
                    result.append("\\")
                }
                result.append(ch)
            default:
                result.append(ch)
            }
        }
        return result
    }

    private func escapeInlineTextConservative(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count + 8)
        for ch in text {
            switch ch {
            case "\\", "`", "*", "_", "~", "[", "]", "<", ">", "!", "|", "#", "-", "+", "=", ".", ")":
                result.append("\\")
                result.append(ch)
            default:
                result.append(ch)
            }
        }
        return result
    }

    private func isASCIIPunctuation(_ ch: Character) -> Bool {
        guard let ascii = ch.asciiValue else { return false }
        return (ascii >= 0x21 && ascii <= 0x2F)
            || (ascii >= 0x3A && ascii <= 0x40)
            || (ascii >= 0x5B && ascii <= 0x60)
            || (ascii >= 0x7B && ascii <= 0x7E)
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
