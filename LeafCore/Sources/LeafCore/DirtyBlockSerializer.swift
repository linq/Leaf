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
        frontMatter: FrontMatterStorage? = nil,
        leadingBOM: String = "",
        parser: (any MarkdownParsing)? = nil
    ) -> String {
        serializeWithFallback(
            blocks: blocks,
            trailingTrivia: trailingTrivia,
            lineEnding: lineEnding,
            lineEndingProfile: lineEndingProfile,
            referenceLinkDefinitions: referenceLinkDefinitions,
            frontMatter: frontMatter,
            leadingBOM: leadingBOM,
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
        let bodyMarkdown: String
        let stage: SerializationStage
        let escapingMode: EscapingMode
    }

    func serializeWithFallback(
        blocks: [StoredBlock],
        trailingTrivia: String,
        lineEnding: String,
        lineEndingProfile: LineEndingProfile = .lf,
        referenceLinkDefinitions: [ReferenceLinkDefinition] = [],
        frontMatter: FrontMatterStorage? = nil,
        leadingBOM: String = "",
        parser: (any MarkdownParsing)? = nil
    ) -> SerializationResult {
        func prefix(for body: String) -> String {
            guard let frontMatter else {
                return leadingBOM
            }
            return frontMatter.serializedPrefix(
                leadingBOM: leadingBOM,
                bodyIsEmpty: body.isEmpty,
                fallbackLineEnding: lineEnding
            )
        }

        func finalize(
            _ bodyCandidate: String,
            stage: SerializationStage,
            escapingMode: EscapingMode
        ) -> SerializationResult {
            let restoredBody = LineEndingPreserver.restore(in: bodyCandidate, profile: lineEndingProfile)
            let fullMarkdown = prefix(for: restoredBody) + restoredBody
            return SerializationResult(
                markdown: fullMarkdown,
                bodyMarkdown: restoredBody,
                stage: stage,
                escapingMode: escapingMode
            )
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
            let fullCandidate = prefix(for: candidate) + candidate
            guard roundTripsSemantically(fullCandidate, expected: expectedBlocks, parser: parser) else {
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
            existing = ReferenceLinkDefinitionExtractor.extract(from: candidate).definitions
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
            trimmed.removeLast()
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
                        between: blocks[index - 1],
                        and: stored,
                        lineEnding: lineEnding
                    )
                } else {
                    output += stored.separatorBefore ?? canonicalSeparator(
                        between: blocks[index - 1],
                        and: stored,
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
                    between: blocks[index - 1],
                    and: stored,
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
        between previous: StoredBlock,
        and current: StoredBlock,
        lineEnding: String
    ) -> String {
        if case .listItem(_, let prevDepth) = previous.block.kind,
           case .listItem(.unordered, let currDepth) = current.block.kind,
           currDepth > prevDepth,
           current.block.plainText.isEmpty,
           current.listFormatting.unorderedMarker == .hyphen {
            // A bare indented `-` immediately after a list item paragraph is parsed by CommonMark
            // as a Setext H2 underline; separate with a blank line so it stays a nested list item.
            return lineEnding + lineEnding
        }
        return canonicalSeparator(between: previous.block.kind, and: current.block.kind, lineEnding: lineEnding)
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
            guard escapingMode != .none, !startsWithProtectedInlineRun(block.runs) else {
                return serialized
            }
            return escapeParagraphStart(serialized)
        case .heading(let level):
            let clamped = max(1, min(6, level))
            let prefix = String(repeating: "#", count: clamped)
            var content = serializeRuns(block.runs, escapingMode: escapingMode)
            if escapingMode != .none {
                content = escapeTrailingHeadingHashes(content)
            }
            return content.isEmpty ? prefix : "\(prefix) \(content)"
        case .blockquote(let depth):
            let clamped = max(1, depth)
            let prefix = Array(repeating: ">", count: clamped).joined(separator: " ")
            var content = serializeRuns(block.runs, escapingMode: escapingMode)
            if escapingMode != .none && !startsWithProtectedInlineRun(block.runs) {
                content = escapeParagraphStart(content)
            }
            return content.isEmpty ? prefix : "\(prefix) \(content)"
        case .listItem(let kind, let depth):
            let indentSpaces = requiredIndentSpaces(forListItemAt: index, depth: max(0, depth), in: blocks)
            let indent = String(repeating: " ", count: indentSpaces)
            var content = serializeRuns(block.runs, escapingMode: escapingMode)
            if escapingMode != .none && !startsWithProtectedInlineRun(block.runs) {
                content = escapeParagraphStart(content)
                if case .unordered = kind,
                   content.hasPrefix("[ ] ") || content.hasPrefix("[x] ") || content.hasPrefix("[X] ") {
                    content = "\\" + content
                }
            }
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
        let nonEmpty = runs.filter { !$0.text.isEmpty }
        var result = ""
        var index = 0
        while index < nonEmpty.count {
            if let destination = nonEmpty[index].linkDestination {
                var cursor = index + 1
                while cursor < nonEmpty.count, nonEmpty[cursor].linkDestination == destination {
                    cursor += 1
                }
                let groupContent = serializeStyledGroup(
                    nonEmpty[index..<cursor],
                    escapingMode: escapingMode,
                    insideLinkLabel: true
                )
                if !groupContent.isEmpty {
                    let formattedDest = serializeLinkDestination(destination)
                    result += "[\(groupContent)](\(formattedDest))"
                }
                index = cursor
            } else {
                var cursor = index + 1
                while cursor < nonEmpty.count, nonEmpty[cursor].linkDestination == nil {
                    cursor += 1
                }
                result += serializeStyledGroup(
                    nonEmpty[index..<cursor],
                    escapingMode: escapingMode,
                    insideLinkLabel: false
                )
                index = cursor
            }
        }
        return result
    }

    private func serializeLinkDestination(_ destination: String) -> String {
        let needsAngleBrackets = destination.contains(where: \.isWhitespace)
            || destination.hasPrefix("<")
        let unbalancedParens = needsAngleBrackets
            ? Set<String.Index>()
            : unbalancedParenthesisIndices(in: destination)
        let preservePathHashEscapes: Bool
        if let (scheme, _) = LinkDestinationSyntax.extractExplicitScheme(from: destination),
           scheme != "file" {
            preservePathHashEscapes = false
        } else {
            preservePathHashEscapes = true
        }

        var result = ""
        result.reserveCapacity(destination.count + 4)
        var inFragment = false
        var idx = destination.startIndex

        while idx < destination.endIndex {
            let ch = destination[idx]
            if ch == "\\" {
                var runEnd = idx
                var slashCount = 0
                while runEnd < destination.endIndex, destination[runEnd] == "\\" {
                    slashCount += 1
                    runEnd = destination.index(after: runEnd)
                }

                // Before the first unescaped `#` in a local/file destination, backslash runs
                // immediately preceding `#` already encode path `#` parity (e.g. `guide\#v2.md#intro`,
                // `a\\#intro`, `guide\\\#v2.md#intro`) and must be emitted verbatim.
                if preservePathHashEscapes, !inFragment, runEnd < destination.endIndex, destination[runEnd] == "#" {
                    result.append(contentsOf: destination[idx...runEnd])
                    if slashCount % 2 == 0 {
                        inFragment = true
                    }
                    idx = destination.index(after: runEnd)
                    continue
                }

                // Otherwise each literal `\` must be escaped when followed by another `\`,
                // CommonMark ASCII punctuation (including an unbalanced paren or angle bracket),
                // or the closing delimiter (`)` or `>`) at the end of the destination.
                let nextAfterRun = runEnd < destination.endIndex ? destination[runEnd] : nil
                let escapesFollowing = nextAfterRun == nil || isASCIIPunctuation(nextAfterRun!)
                if escapesFollowing {
                    result.append(contentsOf: repeatElement("\\", count: slashCount * 2))
                } else {
                    result.append(contentsOf: repeatElement("\\", count: (slashCount - 1) * 2 + 1))
                }
                idx = runEnd
                continue
            }

            // cmark decodes character references in destinations on every parse.
            // Protect literal references without rewriting ordinary URL query separators.
            if ch == "&", destination[idx...].starts(with: /&(?:[A-Za-z][A-Za-z0-9]*|#[0-9]+|#[xX][0-9a-fA-F]+);/) {
                result.append("&amp;")
            } else if ch == "#", !inFragment {
                inFragment = true
                result.append(ch)
            } else if needsAngleBrackets, ch == "<" || ch == ">" {
                result.append("\\")
                result.append(ch)
            } else if !needsAngleBrackets, unbalancedParens.contains(idx) {
                result.append("\\")
                result.append(ch)
            } else {
                result.append(ch)
            }
            idx = destination.index(after: idx)
        }

        return needsAngleBrackets ? "<\(result)>" : result
    }

    private func unbalancedParenthesisIndices(in text: String) -> Set<String.Index> {
        var openStack: [String.Index] = []
        var unbalanced: Set<String.Index> = []
        for idx in text.indices {
            let ch = text[idx]
            if ch == "(" {
                openStack.append(idx)
            } else if ch == ")" {
                if openStack.isEmpty {
                    unbalanced.insert(idx)
                } else {
                    openStack.removeLast()
                }
            }
        }
        for openIdx in openStack {
            unbalanced.insert(openIdx)
        }
        return unbalanced
    }

    private func serializeStyledGroup(
        _ slice: ArraySlice<InlineRun>,
        escapingMode: EscapingMode,
        insideLinkLabel: Bool
    ) -> String {
        let wrapperOrder: [(style: InlineStyle, marker: String)] = [
            (.strikethrough, "~~"),
            (.italic, "*"),
            (.bold, "**")
        ]

        var result = ""
        var idx = slice.startIndex
        while idx < slice.endIndex {
            let currentStyle = slice[idx].style

            // Pick the wrapper style present on `slice[idx]` that covers the longest contiguous prefix
            // (breaking ties by canonical outer-to-inner order: strikethrough -> italic -> bold).
            var bestWrapper: (style: InlineStyle, marker: String)? = nil
            var bestEnd = idx
            var bestCount = 0

            for candidate in wrapperOrder where currentStyle.contains(candidate.style) {
                var end = slice.index(after: idx)
                var count = 1
                while end < slice.endIndex && slice[end].style.contains(candidate.style) {
                    end = slice.index(after: end)
                    count += 1
                }
                if count > bestCount {
                    bestCount = count
                    bestEnd = end
                    bestWrapper = candidate
                }
            }

            if let wrapper = bestWrapper {
                let stripped = slice[idx..<bestEnd].map { run in
                    InlineRun(
                        text: run.text,
                        style: run.style.subtracting(wrapper.style),
                        linkDestination: run.linkDestination
                    )
                }
                let inner = serializeStyledGroup(
                    stripped[...],
                    escapingMode: escapingMode,
                    insideLinkLabel: insideLinkLabel
                )
                result += "\(wrapper.marker)\(inner)\(wrapper.marker)"
                idx = bestEnd
            } else {
                result += serializeLeafRun(
                    slice[idx],
                    escapingMode: escapingMode,
                    insideLinkLabel: insideLinkLabel
                )
                idx = slice.index(after: idx)
            }
        }
        return result
    }

    private func serializeLeafRun(
        _ run: InlineRun,
        escapingMode: EscapingMode,
        insideLinkLabel: Bool
    ) -> String {
        guard !run.text.isEmpty else { return "" }
        if run.style.contains(.code) {
            return serializeInlineCode(run.text)
        }
        if run.style.contains(.htmlComment) {
            return run.text
        }
        switch escapingMode {
        case .none:
            return run.text
        case .targeted:
            return escapeInlineTextTargeted(run.text, insideLinkLabel: insideLinkLabel)
        case .conservative:
            return escapeInlineTextConservative(run.text)
        }
    }

    private func startsWithProtectedInlineRun(_ runs: [InlineRun]) -> Bool {
        runs.first(where: { !$0.text.isEmpty }).map {
            $0.style.contains(.code) || $0.style.contains(.htmlComment)
        } ?? false
    }

    private func escapeTrailingHeadingHashes(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var end = text.endIndex
        while end > text.startIndex {
            let prev = text.index(before: end)
            if text[prev] == " " || text[prev] == "\t" {
                end = prev
            } else {
                break
            }
        }
        var hashStart = end
        while hashStart > text.startIndex {
            let prev = text.index(before: hashStart)
            if text[prev] == "#" {
                hashStart = prev
            } else {
                break
            }
        }
        guard hashStart < end else { return text }
        let isClosingSequence = hashStart == text.startIndex
            || text[text.index(before: hashStart)] == " "
            || text[text.index(before: hashStart)] == "\t"
        guard isClosingSequence else { return text }
        return String(text[..<hashStart]) + "\\" + String(text[hashStart...])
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
