import Foundation

/// Controlled value types supported by Leaf's YAML Front Matter editor,
/// plus `.rawYAML` for read-only preservation of complex YAML structures.
public enum FrontMatterValueKind: String, CaseIterable, Equatable, Hashable, Sendable {
    case text
    case list
    case number
    case checkbox
    case date
    case dateTime
    case rawYAML

    public static let editableKinds: [FrontMatterValueKind] = [
        .text,
        .list,
        .number,
        .checkbox,
        .date,
        .dateTime
    ]

    public var displayName: String {
        switch self {
        case .text: return "Text"
        case .list: return "List"
        case .number: return "Number"
        case .checkbox: return "Checkbox"
        case .date: return "Date"
        case .dateTime: return "Date & Time"
        case .rawYAML: return "Raw YAML"
        }
    }
}

/// Structured representation of a single YAML Front Matter property value.
public enum FrontMatterValue: Equatable, Hashable, Sendable {
    case text(String)
    case list([String])
    case number(Double)
    case checkbox(Bool)
    case date(String)
    case dateTime(String)
    case rawYAML(String)

    public var kind: FrontMatterValueKind {
        switch self {
        case .text: return .text
        case .list: return .list
        case .number: return .number
        case .checkbox: return .checkbox
        case .date: return .date
        case .dateTime: return .dateTime
        case .rawYAML: return .rawYAML
        }
    }

    public var isReadOnly: Bool {
        if case .rawYAML = self {
            return true
        }
        return false
    }

    public static func isValidISODate(_ text: String) -> Bool {
        FrontMatterParser.isValidISODate(text)
    }

    public static func isValidISODateTime(_ text: String) -> Bool {
        FrontMatterParser.isValidISODateTime(text)
    }

    public static func formatNumber(_ value: Double) -> String {
        FrontMatterRewriter.formatNumber(value)
    }
}

/// A single top-level property in a Document's YAML Front Matter.
public struct FrontMatterProperty: Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public var key: String
    public var value: FrontMatterValue

    public init(id: UUID = UUID(), key: String, value: FrontMatterValue) {
        self.id = id
        self.key = key
        self.value = value
    }

    public var isComplex: Bool {
        value.isReadOnly
    }

    /// Built-in list-compatible keys (`tags`, `aliases`) always represent lists in Front Matter.
    public var isBuiltInListKey: Bool {
        FrontMatterParser.isListCompatibleKey(key)
    }
}

/// Read-only snapshot of a Document's YAML Front Matter exposed by `EditorSession`.
public struct FrontMatterDocument: Equatable, Sendable {
    public var properties: [FrontMatterProperty]
    /// Exact YAML content between the opening and closing `---` delimiter lines.
    public var rawYAML: String
    /// Full Front Matter block including opening and closing `---` delimiter lines (excluding any UTF-8 BOM).
    public var rawBlock: String

    public init(properties: [FrontMatterProperty], rawYAML: String, rawBlock: String) {
        self.properties = properties
        self.rawYAML = rawYAML
        self.rawBlock = rawBlock
    }
}

// MARK: - Internal Raw-Line Storage & Minimal Rewriter

internal struct FrontMatterLine: Equatable, Sendable {
    var content: String
    var lineBreak: String

    var raw: String {
        content + lineBreak
    }
}

internal enum FrontMatterListStyle: Equatable, Sendable {
    case block(indent: Int)
    case flow
    case singleScalar
}

internal struct FrontMatterEntryRecord: Equatable, Sendable {
    var id: UUID
    var key: String
    var rawKeyToken: String
    var value: FrontMatterValue
    /// Range of indices in `FrontMatterStorage.bodyLines` owned by this top-level property.
    var lineRange: Range<Int>
    var listStyle: FrontMatterListStyle
    /// Optional trailing inline `# comment` (including leading whitespace before `#`) on a single-line entry.
    var inlineComment: String?

    var property: FrontMatterProperty {
        FrontMatterProperty(id: id, key: key, value: value)
    }
}

internal struct FrontMatterStorage: Equatable, Sendable {
    var openingLine: FrontMatterLine
    var bodyLines: [FrontMatterLine]
    var closingLine: FrontMatterLine
    /// Exact blank-line separator between `closingLine` and the start of the Markdown body.
    var trailingSeparator: String
    var entries: [FrontMatterEntryRecord]
    var isDirty: Bool

    var lineEnding: String {
        if openingLine.lineBreak == "\r\n" { return "\r\n" }
        if openingLine.lineBreak == "\n" { return "\n" }
        return "\n"
    }

    var rawYAML: String {
        bodyLines.map(\.raw).joined()
    }

    var rawBlock: String {
        openingLine.raw + rawYAML + closingLine.raw
    }

    var documentSnapshot: FrontMatterDocument {
        FrontMatterDocument(
            properties: entries.map(\.property),
            rawYAML: rawYAML,
            rawBlock: rawBlock
        )
    }

    func serializedPrefix(
        leadingBOM: String,
        bodyIsEmpty: Bool,
        fallbackLineEnding: String
    ) -> String {
        let eol = openingLine.lineBreak.isEmpty ? fallbackLineEnding : openingLine.lineBreak
        if bodyIsEmpty {
            return leadingBOM + rawBlock + trailingSeparator
        }
        if !closingLine.lineBreak.isEmpty {
            return leadingBOM + rawBlock + trailingSeparator
        }
        // Original Document ended immediately after closing `---` without a newline, and body now has text.
        let sep = trailingSeparator.isEmpty ? (eol + eol) : (eol + trailingSeparator)
        return leadingBOM + rawBlock + sep
    }
}

internal struct FrontMatterExtraction: Equatable, Sendable {
    var leadingBOM: String
    var frontMatter: FrontMatterStorage?
    var bodySource: String
    var prefixUTF16Length: Int
}

internal enum FrontMatterParser {
    private static let utf8BOM = "\u{FEFF}"
    internal static let yamlIndicatorStarts: Set<Character> = [
        "-", "?", ":", ",", "[", "]", "{", "}", "#", "&", "*", "!", "|", ">", "'", "\"", "%", "@", "`"
    ]

    static func resolveDocumentLineEnding(
        bodyMarkdown: String,
        bodyProfile: LineEndingProfile,
        frontMatter: FrontMatterStorage?
    ) -> String {
        let bodyHasLineBreaks = bodyMarkdown.utf8.contains(UInt8(ascii: "\n"))
            || bodyMarkdown.utf8.contains(UInt8(ascii: "\r"))
        if bodyHasLineBreaks {
            return bodyProfile.defaultLineEnding
        }
        if let frontMatter {
            return frontMatter.lineEnding
        }
        return bodyProfile.defaultLineEnding
    }

    static func extract(from source: String) -> FrontMatterExtraction {
        guard !source.isEmpty else {
            return FrontMatterExtraction(leadingBOM: "", frontMatter: nil, bodySource: source, prefixUTF16Length: 0)
        }

        var cursor = source.startIndex
        var leadingBOM = ""
        if source.hasPrefix(utf8BOM) {
            leadingBOM = utf8BOM
            cursor = source.index(after: cursor)
        }

        let afterBOM = source[cursor...]
        guard let (openingLine, afterOpening) = readFirstLine(in: afterBOM),
              isDelimiterLine(openingLine.content),
              !openingLine.lineBreak.isEmpty else {
            return FrontMatterExtraction(leadingBOM: "", frontMatter: nil, bodySource: source, prefixUTF16Length: 0)
        }

        var bodyLines: [FrontMatterLine] = []
        var scanCursor = afterOpening
        var closingLine: FrontMatterLine?
        var afterClosing = scanCursor

        while scanCursor < source.endIndex {
            guard let (line, nextCursor) = readFirstLine(in: source[scanCursor...]) else {
                break
            }
            if isDelimiterLine(line.content) {
                closingLine = line
                afterClosing = nextCursor
                break
            }
            bodyLines.append(line)
            scanCursor = nextCursor
        }

        guard let closingLine else {
            return FrontMatterExtraction(leadingBOM: "", frontMatter: nil, bodySource: source, prefixUTF16Length: 0)
        }

        guard let entries = parseEntries(from: bodyLines, preservingIDsFrom: []),
              !entries.isEmpty else {
            return FrontMatterExtraction(leadingBOM: "", frontMatter: nil, bodySource: source, prefixUTF16Length: 0)
        }

        // Capture consecutive completely empty lines immediately after the closing delimiter.
        let utf8 = source.utf8
        var sepEnd = afterClosing
        while sepEnd < utf8.endIndex {
            if utf8[sepEnd] == UInt8(ascii: "\n") {
                sepEnd = utf8.index(after: sepEnd)
            } else if utf8[sepEnd] == UInt8(ascii: "\r") {
                let next = utf8.index(after: sepEnd)
                if next < utf8.endIndex, utf8[next] == UInt8(ascii: "\n") {
                    sepEnd = utf8.index(after: next)
                } else {
                    break
                }
            } else {
                break
            }
        }

        let trailingSeparator = String(source[afterClosing..<sepEnd])
        let bodySource = String(source[sepEnd...])
        let prefixLength = (String(source[source.startIndex..<sepEnd]) as NSString).length

        let storage = FrontMatterStorage(
            openingLine: openingLine,
            bodyLines: bodyLines,
            closingLine: closingLine,
            trailingSeparator: trailingSeparator,
            entries: entries,
            isDirty: false
        )
        return FrontMatterExtraction(
            leadingBOM: leadingBOM,
            frontMatter: storage,
            bodySource: bodySource,
            prefixUTF16Length: prefixLength
        )
    }

    static func parseEntries(
        from lines: [FrontMatterLine],
        preservingIDsFrom previous: [FrontMatterEntryRecord]
    ) -> [FrontMatterEntryRecord]? {
        var records: [FrontMatterEntryRecord] = []
        var usedPreviousIDs: Set<UUID> = []
        var idx = 0

        while idx < lines.count {
            let trimmed = lines[idx].content.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                idx += 1
                continue
            }

            // A top-level mapping key must start at column 0.
            guard let firstChar = lines[idx].content.first, firstChar != " ", firstChar != "\t" else {
                return nil
            }
            guard let parsedKey = parseKeyColon(lines[idx].content) else {
                return nil
            }

            let startIdx = idx
            var lastContentIdx = idx
            let trimmedValuePart = stripInlineComment(from: parsedKey.valuePart).value.trimmingCharacters(in: .whitespaces)
            let startsBlockScalar = isBlockScalarHeader(trimmedValuePart)
            var flowDepth = netFlowDepth(in: parsedKey.valuePart)
            if flowDepth < 0 {
                return nil
            }

            idx += 1
            while idx < lines.count {
                let lineContent = lines[idx].content
                let lineTrimmed = lineContent.trimmingCharacters(in: .whitespaces)

                if flowDepth > 0 {
                    if !lineTrimmed.isEmpty {
                        lastContentIdx = idx
                    }
                    flowDepth += netFlowDepth(in: lineContent)
                    if flowDepth < 0 {
                        return nil
                    }
                    idx += 1
                    continue
                }

                if lineTrimmed.isEmpty {
                    // Blank line belongs to this entry only if a continuation line follows it.
                    if hasContinuationLine(
                        afterBlankStartingAt: idx,
                        in: lines,
                        inlineValueIsEmpty: trimmedValuePart.isEmpty,
                        isBlockScalar: startsBlockScalar
                    ) {
                        idx += 1
                        continue
                    }
                    break
                }

                let isIndented = lineContent.first == " " || lineContent.first == "\t"
                if startsBlockScalar {
                    if isIndented {
                        lastContentIdx = idx
                        idx += 1
                        continue
                    }
                    break
                }

                if isIndented {
                    if lineTrimmed.hasPrefix("#") && !trimmedValuePart.isEmpty {
                        // Indented comment after a single-line scalar does not belong to the scalar.
                        break
                    }
                    lastContentIdx = idx
                    idx += 1
                    continue
                }

                // Compact column-0 block sequence items (`tags:\n- swift`) belong to an empty-value key.
                if trimmedValuePart.isEmpty && isBlockSequenceItemLine(lineContent) {
                    lastContentIdx = idx
                    idx += 1
                    continue
                }

                break
            }

            if flowDepth != 0 {
                return nil
            }

            let lineRange = startIdx..<(lastContentIdx + 1)
            let classified = classifyEntry(
                key: parsedKey.decodedKey,
                valuePart: parsedKey.valuePart,
                lines: Array(lines[lineRange])
            )

            let stableID = resolveStableID(
                forKey: parsedKey.decodedKey,
                entryIndex: records.count,
                previous: previous,
                used: &usedPreviousIDs
            )

            records.append(
                FrontMatterEntryRecord(
                    id: stableID,
                    key: parsedKey.decodedKey,
                    rawKeyToken: parsedKey.rawKeyToken,
                    value: classified.value,
                    lineRange: lineRange,
                    listStyle: classified.listStyle,
                    inlineComment: classified.inlineComment
                )
            )
            idx = lastContentIdx + 1
        }

        return records
    }

    static func splitLines(_ text: String, defaultLineEnding: String) -> [FrontMatterLine] {
        var result: [FrontMatterLine] = []
        var cursor = text.startIndex
        while cursor < text.endIndex {
            guard let (line, next) = readFirstLine(in: text[cursor...]) else { break }
            result.append(line)
            cursor = next
        }
        if let last = result.last, last.lineBreak.isEmpty {
            result[result.count - 1].lineBreak = defaultLineEnding
        }
        return result
    }

    // MARK: - Classification Helpers

    private static func resolveStableID(
        forKey key: String,
        entryIndex: Int,
        previous: [FrontMatterEntryRecord],
        used: inout Set<UUID>
    ) -> UUID {
        if let exact = previous.first(where: { $0.key == key && !used.contains($0.id) }) {
            used.insert(exact.id)
            return exact.id
        }
        if entryIndex < previous.count && !used.contains(previous[entryIndex].id) {
            let candidate = previous[entryIndex].id
            used.insert(candidate)
            return candidate
        }
        return UUID()
    }

    private struct ClassifiedEntry {
        var value: FrontMatterValue
        var listStyle: FrontMatterListStyle
        var inlineComment: String?
    }

    private static func classifyEntry(
        key: String,
        valuePart: String,
        lines: [FrontMatterLine]
    ) -> ClassifiedEntry {
        let isListKey = isListCompatibleKey(key)

        if lines.count > 1 {
            let (inlineVal, inlineComment) = stripInlineComment(from: valuePart)
            let trimmedInline = inlineVal.trimmingCharacters(in: .whitespaces)
            if trimmedInline.isEmpty, let blockList = parseSimpleBlockList(from: Array(lines.dropFirst())) {
                return ClassifiedEntry(
                    value: .list(blockList.items),
                    listStyle: .block(indent: blockList.indent),
                    inlineComment: inlineComment
                )
            }
            return ClassifiedEntry(
                value: .rawYAML(rawMultilineDisplay(valuePart: valuePart, continuationLines: Array(lines.dropFirst()))),
                listStyle: .block(indent: 2),
                inlineComment: nil
            )
        }

        let (rawVal, inlineComment) = stripInlineComment(from: valuePart)
        let trimmed = rawVal.trimmingCharacters(in: .whitespaces)

        if trimmed.isEmpty {
            if isListKey {
                return ClassifiedEntry(value: .list([]), listStyle: .singleScalar, inlineComment: inlineComment)
            }
            return ClassifiedEntry(value: .text(""), listStyle: .singleScalar, inlineComment: inlineComment)
        }

        if let first = trimmed.first {
            // Complex YAML constructs on a single line stay read-only rawYAML.
            if first == "&" || first == "*" || first == "!" || first == "{" || first == "|" || first == ">" {
                return ClassifiedEntry(value: .rawYAML(trimmed), listStyle: .singleScalar, inlineComment: inlineComment)
            }

            if first == "[" {
                if let flowItems = parseSimpleFlowSequence(trimmed) {
                    return ClassifiedEntry(value: .list(flowItems), listStyle: .flow, inlineComment: inlineComment)
                }
                return ClassifiedEntry(value: .rawYAML(trimmed), listStyle: .singleScalar, inlineComment: inlineComment)
            }

            if first == "\"" || first == "'" {
                if let unquoted = unquoteYAMLScalar(trimmed) {
                    if isListKey {
                        return ClassifiedEntry(
                            value: .list(unquoted.isEmpty ? [] : [unquoted]),
                            listStyle: .singleScalar,
                            inlineComment: inlineComment
                        )
                    }
                    return ClassifiedEntry(value: .text(unquoted), listStyle: .singleScalar, inlineComment: inlineComment)
                }
                return ClassifiedEntry(value: .rawYAML(trimmed), listStyle: .singleScalar, inlineComment: inlineComment)
            }
        }

        if isListKey {
            let lower = trimmed.lowercased()
            if lower == "null" || trimmed == "~" {
                return ClassifiedEntry(value: .list([]), listStyle: .singleScalar, inlineComment: inlineComment)
            }
            return ClassifiedEntry(value: .list([trimmed]), listStyle: .singleScalar, inlineComment: inlineComment)
        }

        let lower = trimmed.lowercased()
        if lower == "null" || trimmed == "~" {
            return ClassifiedEntry(value: .text(""), listStyle: .singleScalar, inlineComment: inlineComment)
        }

        if trimmed == "true" || trimmed == "True" || trimmed == "TRUE" {
            return ClassifiedEntry(value: .checkbox(true), listStyle: .singleScalar, inlineComment: inlineComment)
        }
        if trimmed == "false" || trimmed == "False" || trimmed == "FALSE" {
            return ClassifiedEntry(value: .checkbox(false), listStyle: .singleScalar, inlineComment: inlineComment)
        }

        if isValidISODate(trimmed) {
            return ClassifiedEntry(value: .date(trimmed), listStyle: .singleScalar, inlineComment: inlineComment)
        }

        if isValidISODateTime(trimmed) {
            return ClassifiedEntry(value: .dateTime(trimmed), listStyle: .singleScalar, inlineComment: inlineComment)
        }

        if let number = parseYAMLNumber(trimmed) {
            return ClassifiedEntry(value: .number(number), listStyle: .singleScalar, inlineComment: inlineComment)
        }

        return ClassifiedEntry(value: .text(trimmed), listStyle: .singleScalar, inlineComment: inlineComment)
    }

    private static func parseSimpleBlockList(from continuationLines: [FrontMatterLine]) -> (items: [String], indent: Int)? {
        var items: [String] = []
        var detectedIndent: Int?

        for line in continuationLines {
            let content = line.content
            let trimmed = content.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                // Blank lines inside a block list -> preserve as rawYAML to avoid dropping blank lines on rewrite.
                return nil
            }
            if trimmed.hasPrefix("#") {
                // Preserve internal list comments verbatim as rawYAML.
                return nil
            }

            let indent = leadingSpaceCount(in: content)
            guard !content.prefix(indent).contains("\t") else { return nil }
            let afterIndent = content.dropFirst(indent)
            guard afterIndent.hasPrefix("- ") || afterIndent == "-" else {
                return nil
            }
            if let existing = detectedIndent {
                if indent != existing { return nil }
            } else {
                detectedIndent = indent
            }

            let rawItem = afterIndent == "-" ? "" : String(afterIndent.dropFirst(2))
            let (itemValue, itemComment) = stripInlineComment(from: rawItem)
            if itemComment != nil {
                // Preserve per-item inline comments verbatim.
                return nil
            }
            let itemTrimmed = itemValue.trimmingCharacters(in: .whitespaces)

            if itemTrimmed.isEmpty {
                items.append("")
                continue
            }

            guard let first = itemTrimmed.first else {
                items.append("")
                continue
            }

            if first == "\"" || first == "'" {
                guard let decoded = unquoteYAMLScalar(itemTrimmed) else { return nil }
                items.append(decoded)
                continue
            }

            // Reject complex list items: nested mappings (`- a: b`), nested sequences, anchors/aliases, block scalars.
            if first == "[" || first == "{" || first == "&" || first == "*" || first == "!" || first == "|" || first == ">" {
                return nil
            }
            if parseKeyColon(itemTrimmed) != nil {
                return nil
            }

            items.append(itemTrimmed)
        }

        guard !items.isEmpty else { return nil }
        return (items, detectedIndent ?? 2)
    }

    private static func parseSimpleFlowSequence(_ trimmed: String) -> [String]? {
        guard trimmed.hasPrefix("["), trimmed.hasSuffix("]") else { return nil }
        let inner = String(trimmed.dropFirst().dropLast())
        if inner.trimmingCharacters(in: .whitespaces).isEmpty {
            return []
        }

        var items: [String] = []
        var current = ""
        var inSingleQuote = false
        var inDoubleQuote = false
        var escaped = false

        for ch in inner {
            if inDoubleQuote {
                current.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inDoubleQuote = false
                }
                continue
            }
            if inSingleQuote {
                current.append(ch)
                if ch == "'" {
                    inSingleQuote = false
                }
                continue
            }
            if ch == "\"" {
                inDoubleQuote = true
                current.append(ch)
            } else if ch == "'" {
                inSingleQuote = true
                current.append(ch)
            } else if ch == "[" || ch == "]" || ch == "{" || ch == "}" {
                // Nested flow structure -> rawYAML.
                return nil
            } else if ch == "," {
                guard let decoded = decodeFlowScalar(current) else { return nil }
                items.append(decoded)
                current = ""
            } else {
                current.append(ch)
            }
        }

        guard !inSingleQuote, !inDoubleQuote else { return nil }
        let tailTrimmed = current.trimmingCharacters(in: .whitespaces)
        if !tailTrimmed.isEmpty {
            guard let decoded = decodeFlowScalar(current) else { return nil }
            items.append(decoded)
        }
        return items
    }

    private static func decodeFlowScalar(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("\"") || trimmed.hasPrefix("'") {
            return unquoteYAMLScalar(trimmed)
        }
        if let first = trimmed.first,
           first == "&" || first == "*" || first == "!" || first == "|" || first == ">" {
            return nil
        }
        return trimmed
    }

    private static func rawMultilineDisplay(
        valuePart: String,
        continuationLines: [FrontMatterLine]
    ) -> String {
        var displayLines: [String] = []
        let trimmedHeader = valuePart.trimmingCharacters(in: .whitespaces)
        if !trimmedHeader.isEmpty {
            displayLines.append(trimmedHeader)
        }
        for line in continuationLines {
            displayLines.append(line.content)
        }
        return displayLines.joined(separator: "\n")
    }

    // MARK: - Low-Level Line & Token Scanning

    static func isListCompatibleKey(_ key: String) -> Bool {
        let lower = key.lowercased()
        return lower == "tags" || lower == "aliases"
    }

    static func isDelimiterLine(_ lineContent: String) -> Bool {
        var end = lineContent.endIndex
        while end > lineContent.startIndex {
            let prev = lineContent.index(before: end)
            if lineContent[prev] == " " || lineContent[prev] == "\t" {
                end = prev
            } else {
                break
            }
        }
        return lineContent[..<end] == "---"
    }

    private static func readFirstLine(in slice: Substring) -> (FrontMatterLine, String.Index)? {
        let utf8 = slice.utf8
        guard utf8.startIndex < utf8.endIndex else { return nil }
        var cursor = utf8.startIndex
        while cursor < utf8.endIndex {
            let byte = utf8[cursor]
            if byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") {
                break
            }
            cursor = utf8.index(after: cursor)
        }
        let content = String(utf8[utf8.startIndex..<cursor]) ?? ""
        var lineBreak = ""
        if cursor < utf8.endIndex {
            if utf8[cursor] == UInt8(ascii: "\r") {
                let next = utf8.index(after: cursor)
                if next < utf8.endIndex, utf8[next] == UInt8(ascii: "\n") {
                    lineBreak = "\r\n"
                    cursor = utf8.index(after: next)
                } else {
                    lineBreak = "\r"
                    cursor = next
                }
            } else {
                lineBreak = "\n"
                cursor = utf8.index(after: cursor)
            }
        }
        return (FrontMatterLine(content: content, lineBreak: lineBreak), cursor)
    }

    internal struct ParsedKeyLine {
        var rawKeyToken: String
        var decodedKey: String
        var valuePart: String
    }

    internal static func parseKeyColon(_ lineContent: String) -> ParsedKeyLine? {
        guard let first = lineContent.first else { return nil }

        if first == "\"" {
            var idx = lineContent.index(after: lineContent.startIndex)
            var escaped = false
            while idx < lineContent.endIndex {
                let ch = lineContent[idx]
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    let tokenEnd = lineContent.index(after: idx)
                    let rawToken = String(lineContent[..<tokenEnd])
                    guard let decoded = unquoteYAMLScalar(rawToken), !decoded.isEmpty else { return nil }
                    return finishKeyColon(lineContent, afterKey: tokenEnd, rawKeyToken: rawToken, decodedKey: decoded)
                }
                idx = lineContent.index(after: idx)
            }
            return nil
        }

        if first == "'" {
            var idx = lineContent.index(after: lineContent.startIndex)
            while idx < lineContent.endIndex {
                if lineContent[idx] == "'" {
                    let next = lineContent.index(after: idx)
                    if next < lineContent.endIndex && lineContent[next] == "'" {
                        idx = lineContent.index(after: next)
                        continue
                    }
                    let rawToken = String(lineContent[..<next])
                    guard let decoded = unquoteYAMLScalar(rawToken), !decoded.isEmpty else { return nil }
                    return finishKeyColon(lineContent, afterKey: next, rawKeyToken: rawToken, decodedKey: decoded)
                }
                idx = lineContent.index(after: idx)
            }
            return nil
        }

        // Disallow YAML indicator starts on unquoted top-level keys.
        if first == " " || first == "\t" || Self.yamlIndicatorStarts.contains(first) {
            return nil
        }

        var idx = lineContent.startIndex
        while idx < lineContent.endIndex {
            if lineContent[idx] == ":" {
                let afterColon = lineContent.index(after: idx)
                let validColonFollow = afterColon == lineContent.endIndex
                    || lineContent[afterColon] == " "
                    || lineContent[afterColon] == "\t"
                if validColonFollow {
                    let rawPrefix = String(lineContent[..<idx])
                    let decoded = rawPrefix.trimmingCharacters(in: .whitespaces)
                    guard !decoded.isEmpty else { return nil }
                    let valuePart = String(lineContent[afterColon...])
                    return ParsedKeyLine(rawKeyToken: rawPrefix, decodedKey: decoded, valuePart: valuePart)
                }
            }
            idx = lineContent.index(after: idx)
        }
        return nil
    }

    private static func finishKeyColon(
        _ lineContent: String,
        afterKey: String.Index,
        rawKeyToken: String,
        decodedKey: String
    ) -> ParsedKeyLine? {
        var idx = afterKey
        while idx < lineContent.endIndex && (lineContent[idx] == " " || lineContent[idx] == "\t") {
            idx = lineContent.index(after: idx)
        }
        guard idx < lineContent.endIndex && lineContent[idx] == ":" else { return nil }
        let afterColon = lineContent.index(after: idx)
        guard afterColon == lineContent.endIndex
            || lineContent[afterColon] == " "
            || lineContent[afterColon] == "\t" else {
            return nil
        }
        let fullRawKey = String(lineContent[..<idx])
        let valuePart = String(lineContent[afterColon...])
        return ParsedKeyLine(rawKeyToken: fullRawKey, decodedKey: decodedKey, valuePart: valuePart)
    }

    private static func stripInlineComment(from text: String) -> (value: String, comment: String?) {
        var inSingle = false
        var inDouble = false
        var escaped = false
        var idx = text.startIndex

        while idx < text.endIndex {
            let ch = text[idx]
            if inDouble {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inDouble = false
                }
            } else if inSingle {
                if ch == "'" {
                    let next = text.index(after: idx)
                    if next < text.endIndex && text[next] == "'" {
                        idx = next
                    } else {
                        inSingle = false
                    }
                }
            } else {
                if ch == "\"" {
                    inDouble = true
                } else if ch == "'" {
                    inSingle = true
                } else if ch == "#" {
                    let precededBySpace = idx == text.startIndex
                        || text[text.index(before: idx)] == " "
                        || text[text.index(before: idx)] == "\t"
                    if precededBySpace {
                        // Include preceding horizontal whitespace in the comment token so rewrites preserve spacing.
                        var commentStart = idx
                        while commentStart > text.startIndex {
                            let prev = text.index(before: commentStart)
                            if text[prev] == " " || text[prev] == "\t" {
                                commentStart = prev
                            } else {
                                break
                            }
                        }
                        return (String(text[..<commentStart]), String(text[commentStart...]))
                    }
                }
            }
            idx = text.index(after: idx)
        }
        return (text, nil)
    }

    private static func isBlockScalarHeader(_ trimmed: String) -> Bool {
        guard let first = trimmed.first, first == "|" || first == ">" else { return false }
        let rest = trimmed.dropFirst()
        if rest.isEmpty { return true }
        var sawSign = false
        var sawDigit = false
        for ch in rest {
            if (ch == "-" || ch == "+") && !sawSign {
                sawSign = true
            } else if ch >= "1" && ch <= "9" && !sawDigit {
                sawDigit = true
            } else {
                return false
            }
        }
        return true
    }

    private static func netFlowDepth(in text: String) -> Int {
        let (withoutComment, _) = stripInlineComment(from: text)
        var depth = 0
        var inSingle = false
        var inDouble = false
        var escaped = false

        var idx = withoutComment.startIndex
        while idx < withoutComment.endIndex {
            let ch = withoutComment[idx]
            if inDouble {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inDouble = false
                }
            } else if inSingle {
                if ch == "'" {
                    let next = withoutComment.index(after: idx)
                    if next < withoutComment.endIndex && withoutComment[next] == "'" {
                        idx = next
                    } else {
                        inSingle = false
                    }
                }
            } else {
                if ch == "\"" {
                    inDouble = true
                } else if ch == "'" {
                    inSingle = true
                } else if ch == "[" || ch == "{" {
                    depth += 1
                } else if ch == "]" || ch == "}" {
                    depth -= 1
                }
            }
            idx = withoutComment.index(after: idx)
        }
        return depth
    }

    private static func hasContinuationLine(
        afterBlankStartingAt blankIdx: Int,
        in lines: [FrontMatterLine],
        inlineValueIsEmpty: Bool,
        isBlockScalar: Bool
    ) -> Bool {
        var scan = blankIdx + 1
        while scan < lines.count {
            let content = lines[scan].content
            let trimmed = content.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                scan += 1
                continue
            }
            let isIndented = content.first == " " || content.first == "\t"
            if isBlockScalar {
                return isIndented
            }
            if isIndented {
                return inlineValueIsEmpty || !trimmed.hasPrefix("#")
            }
            if inlineValueIsEmpty && isBlockSequenceItemLine(content) {
                return true
            }
            return false
        }
        return false
    }

    private static func isBlockSequenceItemLine(_ lineContent: String) -> Bool {
        lineContent == "-" || lineContent.hasPrefix("- ") || lineContent.hasPrefix("-\t")
    }

    private static func leadingSpaceCount(in text: String) -> Int {
        var count = 0
        for ch in text {
            if ch == " " {
                count += 1
            } else {
                break
            }
        }
        return count
    }

    internal static func unquoteYAMLScalar(_ trimmed: String) -> String? {
        guard trimmed.count >= 2 else { return nil }
        if trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"") {
            let inner = trimmed.dropFirst().dropLast()
            var result = ""
            result.reserveCapacity(inner.count)
            var idx = inner.startIndex
            while idx < inner.endIndex {
                let ch = inner[idx]
                if ch == "\\" {
                    let next = inner.index(after: idx)
                    guard next < inner.endIndex else { return nil }
                    switch inner[next] {
                    case "\"": result.append("\"")
                    case "\\": result.append("\\")
                    case "n": result.append("\n")
                    case "r": result.append("\r")
                    case "t": result.append("\t")
                    case "/": result.append("/")
                    default:
                        result.append("\\")
                        result.append(inner[next])
                    }
                    idx = inner.index(after: next)
                } else if ch == "\"" {
                    // Unescaped quote in the middle -> invalid single double-quoted scalar.
                    return nil
                } else {
                    result.append(ch)
                    idx = inner.index(after: idx)
                }
            }
            return result
        }

        if trimmed.hasPrefix("'") && trimmed.hasSuffix("'") {
            let inner = trimmed.dropFirst().dropLast()
            var result = ""
            result.reserveCapacity(inner.count)
            var idx = inner.startIndex
            while idx < inner.endIndex {
                if inner[idx] == "'" {
                    let next = inner.index(after: idx)
                    guard next < inner.endIndex && inner[next] == "'" else {
                        return nil
                    }
                    result.append("'")
                    idx = inner.index(after: next)
                } else {
                    result.append(inner[idx])
                    idx = inner.index(after: idx)
                }
            }
            return result
        }

        return nil
    }

    internal static func isValidISODate(_ text: String) -> Bool {
        let utf8 = Array(text.utf8)
        guard utf8.count == 10,
              utf8[4] == UInt8(ascii: "-"),
              utf8[7] == UInt8(ascii: "-") else {
            return false
        }
        guard let year = parseFixedDigits(utf8, 0..<4),
              let month = parseFixedDigits(utf8, 5..<7),
              let day = parseFixedDigits(utf8, 8..<10) else {
            return false
        }
        return year >= 1 && (1...12).contains(month) && (1...31).contains(day)
    }

    internal static func isValidISODateTime(_ text: String) -> Bool {
        let utf8 = Array(text.utf8)
        guard utf8.count >= 16,
              utf8[4] == UInt8(ascii: "-"),
              utf8[7] == UInt8(ascii: "-"),
              (utf8[10] == UInt8(ascii: "T") || utf8[10] == UInt8(ascii: "t") || utf8[10] == UInt8(ascii: " ")),
              utf8[13] == UInt8(ascii: ":") else {
            return false
        }
        guard let year = parseFixedDigits(utf8, 0..<4),
              let month = parseFixedDigits(utf8, 5..<7),
              let day = parseFixedDigits(utf8, 8..<10),
              let hour = parseFixedDigits(utf8, 11..<13),
              let minute = parseFixedDigits(utf8, 14..<16),
              year >= 1,
              (1...12).contains(month),
              (1...31).contains(day),
              (0...23).contains(hour),
              (0...59).contains(minute) else {
            return false
        }

        var cursor = 16
        if cursor < utf8.count && utf8[cursor] == UInt8(ascii: ":") {
            guard cursor + 3 <= utf8.count,
                  let second = parseFixedDigits(utf8, (cursor + 1)..<(cursor + 3)),
                  (0...60).contains(second) else {
                return false
            }
            cursor += 3
            if cursor < utf8.count && utf8[cursor] == UInt8(ascii: ".") {
                cursor += 1
                let fracStart = cursor
                while cursor < utf8.count && utf8[cursor] >= UInt8(ascii: "0") && utf8[cursor] <= UInt8(ascii: "9") {
                    cursor += 1
                }
                guard cursor > fracStart else { return false }
            }
        }

        if cursor == utf8.count {
            return true
        }
        if utf8[cursor] == UInt8(ascii: "Z") || utf8[cursor] == UInt8(ascii: "z") {
            return cursor + 1 == utf8.count
        }
        if utf8[cursor] == UInt8(ascii: "+") || utf8[cursor] == UInt8(ascii: "-") {
            cursor += 1
            guard cursor + 2 <= utf8.count,
                  let tzHour = parseFixedDigits(utf8, cursor..<(cursor + 2)),
                  (0...23).contains(tzHour) else {
                return false
            }
            cursor += 2
            if cursor < utf8.count && utf8[cursor] == UInt8(ascii: ":") {
                cursor += 1
            }
            guard cursor + 2 == utf8.count,
                  let tzMin = parseFixedDigits(utf8, cursor..<(cursor + 2)),
                  (0...59).contains(tzMin) else {
                return false
            }
            return true
        }
        return false
    }

    internal static func parseYAMLNumber(_ text: String) -> Double? {
        guard !text.isEmpty else { return nil }
        var slice = text[...]
        if slice.first == "-" {
            slice = slice.dropFirst()
        }
        guard !slice.isEmpty else { return nil }

        let parts = slice.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return nil }
        let intPart = parts[0]
        guard !intPart.isEmpty, intPart.allSatisfy({ $0 >= "0" && $0 <= "9" }) else {
            return nil
        }
        if intPart.count > 1 && intPart.first == "0" {
            return nil
        }
        if parts.count == 2 {
            let fracPart = parts[1]
            guard !fracPart.isEmpty, fracPart.allSatisfy({ $0 >= "0" && $0 <= "9" }) else {
                return nil
            }
        }
        guard let value = Double(text), value.isFinite else { return nil }
        return value
    }

    private static func parseFixedDigits(_ bytes: [UInt8], _ range: Range<Int>) -> Int? {
        var value = 0
        for idx in range {
            let b = bytes[idx]
            guard b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") else { return nil }
            value = value * 10 + Int(b - UInt8(ascii: "0"))
        }
        return value
    }
}

// MARK: - Minimal Line Rewriter

internal enum FrontMatterRewriter {
    static func createStorage(
        key: String,
        value: FrontMatterValue,
        lineEnding: String,
        bodyHasContent: Bool
    ) -> FrontMatterStorage? {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return nil }

        let keyToken = formatYAMLKey(trimmedKey)
        let lines = formatEntryLines(
            keyToken: keyToken,
            value: value,
            listStyle: .block(indent: 2),
            inlineComment: nil,
            lineEnding: lineEnding
        )
        guard let entries = FrontMatterParser.parseEntries(from: lines, preservingIDsFrom: []),
              !entries.isEmpty else {
            return nil
        }

        return FrontMatterStorage(
            openingLine: FrontMatterLine(content: "---", lineBreak: lineEnding),
            bodyLines: lines,
            closingLine: FrontMatterLine(content: "---", lineBreak: lineEnding),
            trailingSeparator: bodyHasContent ? lineEnding : "",
            entries: entries,
            isDirty: true
        )
    }

    static func setProperty(
        in storage: inout FrontMatterStorage,
        key: String,
        value: FrontMatterValue
    ) -> Bool {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return false }

        let eol = storage.lineEnding
        if let entryIndex = storage.entries.firstIndex(where: { $0.key == trimmedKey }) {
            let entry = storage.entries[entryIndex]
            let targetStyle: FrontMatterListStyle
            if case .list = value {
                switch entry.listStyle {
                case .flow:
                    targetStyle = .flow
                case .block(let indent):
                    targetStyle = .block(indent: indent)
                case .singleScalar:
                    targetStyle = .block(indent: 2)
                }
            } else {
                targetStyle = .singleScalar
            }

            let replacement = formatEntryLines(
                keyToken: entry.rawKeyToken,
                value: value,
                listStyle: targetStyle,
                inlineComment: entry.inlineComment,
                lineEnding: eol
            )

            var updatedLines = storage.bodyLines
            updatedLines.replaceSubrange(entry.lineRange, with: replacement)
            guard let reparsed = FrontMatterParser.parseEntries(
                from: updatedLines,
                preservingIDsFrom: storage.entries
            ) else {
                return false
            }
            storage.bodyLines = updatedLines
            storage.entries = reparsed
            storage.isDirty = true
            return true
        }

        // Append new property without modifying any existing lines.
        var updatedLines = storage.bodyLines
        if let last = updatedLines.last, last.lineBreak.isEmpty {
            updatedLines[updatedLines.count - 1].lineBreak = eol
        }
        let keyToken = formatYAMLKey(trimmedKey)
        let newLines = formatEntryLines(
            keyToken: keyToken,
            value: value,
            listStyle: .block(indent: 2),
            inlineComment: nil,
            lineEnding: eol
        )
        updatedLines.append(contentsOf: newLines)
        guard let reparsed = FrontMatterParser.parseEntries(
            from: updatedLines,
            preservingIDsFrom: storage.entries
        ) else {
            return false
        }
        storage.bodyLines = updatedLines
        storage.entries = reparsed
        storage.isDirty = true
        return true
    }

    static func renameProperty(
        in storage: inout FrontMatterStorage,
        from oldKey: String,
        to newKey: String
    ) -> Bool {
        let trimmedNew = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedNew.isEmpty else { return false }
        guard let entryIndex = storage.entries.firstIndex(where: { $0.key == oldKey }) else {
            return false
        }
        if trimmedNew == oldKey {
            return false
        }
        // Reject colliding with another existing key.
        if storage.entries.contains(where: { $0.key == trimmedNew }) {
            return false
        }

        let entry = storage.entries[entryIndex]
        let firstLineIdx = entry.lineRange.lowerBound
        let oldLine = storage.bodyLines[firstLineIdx]
        guard oldLine.content.hasPrefix(entry.rawKeyToken) else { return false }

        let remainder = oldLine.content.dropFirst(entry.rawKeyToken.count)
        let newKeyToken = formatYAMLKey(trimmedNew)
        var updatedLines = storage.bodyLines
        updatedLines[firstLineIdx].content = newKeyToken + remainder

        var previousForIDs = storage.entries
        previousForIDs[entryIndex].key = trimmedNew
        guard let reparsed = FrontMatterParser.parseEntries(
            from: updatedLines,
            preservingIDsFrom: previousForIDs
        ) else {
            return false
        }
        storage.bodyLines = updatedLines
        storage.entries = reparsed
        storage.isDirty = true
        return true
    }

    static func removeProperty(
        from storage: inout FrontMatterStorage,
        key: String
    ) -> (removed: Bool, isEmptyAfterRemoval: Bool) {
        guard let entryIndex = storage.entries.firstIndex(where: { $0.key == key }) else {
            return (false, false)
        }
        let entry = storage.entries[entryIndex]
        var updatedLines = storage.bodyLines
        updatedLines.removeSubrange(entry.lineRange)

        guard let reparsed = FrontMatterParser.parseEntries(
            from: updatedLines,
            preservingIDsFrom: storage.entries.filter { $0.id != entry.id }
        ) else {
            return (false, false)
        }

        if reparsed.isEmpty {
            return (true, true)
        }
        storage.bodyLines = updatedLines
        storage.entries = reparsed
        storage.isDirty = true
        return (true, false)
    }

    static func replaceRawYAML(
        in existing: FrontMatterStorage?,
        with rawYAML: String,
        defaultLineEnding: String,
        bodyHasContent: Bool
    ) -> (success: Bool, didChange: Bool, updated: FrontMatterStorage?) {
        if rawYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (true, existing != nil, nil)
        }

        let eol = existing?.lineEnding ?? defaultLineEnding
        let lines = FrontMatterParser.splitLines(rawYAML, defaultLineEnding: eol)
        // Reject raw YAML containing a bare column-0 `---` delimiter line that would break framing.
        if lines.contains(where: { FrontMatterParser.isDelimiterLine($0.content) }) {
            return (false, false, existing)
        }

        guard let entries = FrontMatterParser.parseEntries(
            from: lines,
            preservingIDsFrom: existing?.entries ?? []
        ), !entries.isEmpty else {
            return (false, false, existing)
        }

        if var storage = existing {
            if storage.bodyLines == lines {
                return (true, false, storage)
            }
            storage.bodyLines = lines
            storage.entries = entries
            storage.isDirty = true
            return (true, true, storage)
        }

        let storage = FrontMatterStorage(
            openingLine: FrontMatterLine(content: "---", lineBreak: eol),
            bodyLines: lines,
            closingLine: FrontMatterLine(content: "---", lineBreak: eol),
            trailingSeparator: bodyHasContent ? eol : "",
            entries: entries,
            isDirty: true
        )
        return (true, true, storage)
    }

    static func convertValue(
        _ value: FrontMatterValue,
        to targetKind: FrontMatterValueKind,
        now: Date = Date()
    ) -> FrontMatterValue? {
        guard !value.isReadOnly, targetKind != .rawYAML else { return nil }
        if value.kind == targetKind { return value }

        switch targetKind {
        case .text:
            switch value {
            case .text(let s): return .text(s)
            case .list(let items): return .text(items.joined(separator: ", "))
            case .number(let n): return .text(formatNumber(n))
            case .checkbox(let b): return .text(b ? "true" : "false")
            case .date(let d): return .text(d)
            case .dateTime(let dt): return .text(dt)
            case .rawYAML: return nil
            }

        case .list:
            switch value {
            case .list(let items): return .list(items)
            case .text(let s):
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { return .list([]) }
                if trimmed.contains(",") {
                    let parts = trimmed.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    return .list(parts)
                }
                return .list([trimmed])
            case .number(let n): return .list([formatNumber(n)])
            case .checkbox(let b): return .list([b ? "true" : "false"])
            case .date(let d): return .list([d])
            case .dateTime(let dt): return .list([dt])
            case .rawYAML: return nil
            }

        case .number:
            switch value {
            case .number(let n): return .number(n)
            case .text(let s):
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return .number(Double(trimmed) ?? 0)
            case .checkbox(let b): return .number(b ? 1 : 0)
            case .list(let items):
                if let first = items.first, let n = Double(first.trimmingCharacters(in: .whitespaces)) {
                    return .number(n)
                }
                return .number(0)
            case .date, .dateTime: return .number(0)
            case .rawYAML: return nil
            }

        case .checkbox:
            switch value {
            case .checkbox(let b): return .checkbox(b)
            case .text(let s):
                let lower = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return .checkbox(lower == "true" || lower == "yes" || lower == "1" || lower == "on")
            case .number(let n): return .checkbox(n != 0)
            case .list(let items): return .checkbox(!items.isEmpty)
            case .date, .dateTime: return .checkbox(false)
            case .rawYAML: return nil
            }

        case .date:
            switch value {
            case .date(let d): return .date(d)
            case .dateTime(let dt):
                let prefix = String(dt.prefix(10))
                return .date(FrontMatterParser.isValidISODate(prefix) ? prefix : formatTodayDate(now))
            case .text(let s):
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if FrontMatterParser.isValidISODate(trimmed) { return .date(trimmed) }
                let prefix = String(trimmed.prefix(10))
                if FrontMatterParser.isValidISODate(prefix) { return .date(prefix) }
                return .date(formatTodayDate(now))
            case .list, .number, .checkbox:
                return .date(formatTodayDate(now))
            case .rawYAML: return nil
            }

        case .dateTime:
            switch value {
            case .dateTime(let dt): return .dateTime(dt)
            case .date(let d): return .dateTime("\(d)T00:00:00")
            case .text(let s):
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if FrontMatterParser.isValidISODateTime(trimmed) { return .dateTime(trimmed) }
                if FrontMatterParser.isValidISODate(trimmed) { return .dateTime("\(trimmed)T00:00:00") }
                return .dateTime(formatNowDateTime(now))
            case .list, .number, .checkbox:
                return .dateTime(formatNowDateTime(now))
            case .rawYAML: return nil
            }

        case .rawYAML:
            return nil
        }
    }

    // MARK: - Formatting Helpers

    static func formatNumber(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        if value == 0 { return "0" }
        if value.truncatingRemainder(dividingBy: 1) == 0 && abs(value) < 1e15 {
            return String(Int64(value))
        }
        return String(value)
    }

    static func formatEntryLines(
        keyToken: String,
        value: FrontMatterValue,
        listStyle: FrontMatterListStyle,
        inlineComment: String?,
        lineEnding: String
    ) -> [FrontMatterLine] {
        let commentSuffix = inlineComment ?? ""
        switch value {
        case .text(let text):
            let formatted = formatYAMLTextScalar(text)
            return [FrontMatterLine(content: "\(keyToken): \(formatted)\(commentSuffix)", lineBreak: lineEnding)]

        case .number(let num):
            return [FrontMatterLine(content: "\(keyToken): \(formatNumber(num))\(commentSuffix)", lineBreak: lineEnding)]

        case .checkbox(let checked):
            return [FrontMatterLine(content: "\(keyToken): \(checked ? "true" : "false")\(commentSuffix)", lineBreak: lineEnding)]

        case .date(let dateStr):
            let trimmed = dateStr.trimmingCharacters(in: .whitespacesAndNewlines)
            let formatted = FrontMatterParser.isValidISODate(trimmed) ? trimmed : formatYAMLTextScalar(trimmed)
            return [FrontMatterLine(content: "\(keyToken): \(formatted)\(commentSuffix)", lineBreak: lineEnding)]

        case .dateTime(let dateTimeStr):
            let trimmed = dateTimeStr.trimmingCharacters(in: .whitespacesAndNewlines)
            let formatted = FrontMatterParser.isValidISODateTime(trimmed) ? trimmed : formatYAMLTextScalar(trimmed)
            return [FrontMatterLine(content: "\(keyToken): \(formatted)\(commentSuffix)", lineBreak: lineEnding)]

        case .list(let items):
            if items.isEmpty {
                return [FrontMatterLine(content: "\(keyToken): []\(commentSuffix)", lineBreak: lineEnding)]
            }
            if case .flow = listStyle {
                let encoded = items.map { formatYAMLFlowListItem($0) }.joined(separator: ", ")
                return [FrontMatterLine(content: "\(keyToken): [\(encoded)]\(commentSuffix)", lineBreak: lineEnding)]
            }
            let indentCount: Int
            if case .block(let indent) = listStyle {
                indentCount = max(0, indent)
            } else {
                indentCount = 2
            }
            let indent = String(repeating: " ", count: indentCount)
            var lines: [FrontMatterLine] = [
                FrontMatterLine(content: "\(keyToken):\(commentSuffix)", lineBreak: lineEnding)
            ]
            for item in items {
                let formatted = formatYAMLListItemScalar(item)
                lines.append(FrontMatterLine(content: "\(indent)- \(formatted)", lineBreak: lineEnding))
            }
            return lines

        case .rawYAML(let raw):
            let rawLines = raw.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if rawLines.count <= 1 {
                let single = rawLines.first ?? ""
                return [FrontMatterLine(content: "\(keyToken): \(single)", lineBreak: lineEnding)]
            }
            var lines: [FrontMatterLine] = [
                FrontMatterLine(content: "\(keyToken):", lineBreak: lineEnding)
            ]
            for sub in rawLines {
                lines.append(FrontMatterLine(content: sub, lineBreak: lineEnding))
            }
            return lines
        }
    }

    static func formatYAMLKey(_ key: String) -> String {
        if needsKeyQuoting(key) {
            return doubleQuoteYAML(key)
        }
        return key
    }

    private static func containsLineBreakOrTab(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0 == "\n" || $0 == "\r" || $0 == "\t" }
    }

    private static func needsKeyQuoting(_ key: String) -> Bool {
        guard let first = key.first else { return true }
        if key.first?.isWhitespace == true || key.last?.isWhitespace == true {
            return true
        }
        if FrontMatterParser.yamlIndicatorStarts.contains(first) {
            return true
        }
        if key.contains(":") || key.contains("#") || containsLineBreakOrTab(key) {
            return true
        }
        return false
    }

    static func formatYAMLTextScalar(_ text: String) -> String {
        if needsTextQuoting(text) {
            return doubleQuoteYAML(text)
        }
        return text
    }

    private static func formatYAMLListItemScalar(_ text: String) -> String {
        if text.isEmpty {
            return "\"\""
        }
        if text.first?.isWhitespace == true || text.last?.isWhitespace == true {
            return doubleQuoteYAML(text)
        }
        if containsLineBreakOrTab(text) {
            return doubleQuoteYAML(text)
        }
        if let first = text.first, FrontMatterParser.yamlIndicatorStarts.contains(first) {
            return doubleQuoteYAML(text)
        }
        if text.contains(": ") || text.contains(":\t") || text.hasSuffix(":")
            || text.contains(" #") || text.contains("\t#") {
            return doubleQuoteYAML(text)
        }
        return text
    }

    private static func formatYAMLFlowListItem(_ text: String) -> String {
        if text.isEmpty || text.contains(",") || text.contains("[") || text.contains("]")
            || text.contains("{") || text.contains("}") {
            return doubleQuoteYAML(text)
        }
        return formatYAMLListItemScalar(text)
    }

    /// Returns `true` when an unquoted YAML scalar would be ambiguous with another YAML type
    /// (bool, null, number, date, dateTime, flow collection, comment, or mapping) or contain unsafe characters.
    static func needsTextQuoting(_ text: String) -> Bool {
        guard !text.isEmpty else { return true }
        if text.first?.isWhitespace == true || text.last?.isWhitespace == true {
            return true
        }
        if containsLineBreakOrTab(text) {
            return true
        }
        if text.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return true
        }

        let lower = text.lowercased()
        let reservedKeywords: Set<String> = [
            "true", "false", "yes", "no", "on", "off", "y", "n",
            "null", "~", ".nan", ".inf", "+.inf", "-.inf"
        ]
        if reservedKeywords.contains(lower) {
            return true
        }

        if FrontMatterParser.parseYAMLNumber(text) != nil
            || looksLikeOtherYAMLNumber(text)
            || FrontMatterParser.isValidISODate(text)
            || FrontMatterParser.isValidISODateTime(text) {
            return true
        }

        if let first = text.first, FrontMatterParser.yamlIndicatorStarts.contains(first) {
            return true
        }

        if text.contains(": ") || text.contains(":\t") || text.hasSuffix(":") {
            return true
        }
        if text.contains(" #") || text.contains("\t#") {
            return true
        }
        return false
    }

    private static func looksLikeOtherYAMLNumber(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.hasPrefix("0x") || lower.hasPrefix("0o") || lower.hasPrefix("+") {
            return true
        }
        // Scientific notation or leading-zero integer/float (e.g. `1e5`, `0123`, `.5`).
        if Double(text) != nil {
            return true
        }
        return false
    }

    static func doubleQuoteYAML(_ text: String) -> String {
        var escaped = "\""
        escaped.reserveCapacity(text.count + 2)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": escaped += "\\\\"
            case "\"": escaped += "\\\""
            case "\n": escaped += "\\n"
            case "\r": escaped += "\\r"
            case "\t": escaped += "\\t"
            default: escaped.unicodeScalars.append(scalar)
            }
        }
        escaped += "\""
        return escaped
    }

    private static func formatTodayDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private static func formatNowDateTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter.string(from: date)
    }
}
