import Foundation

/// Recovers explicit paired TeX formulas (`$...$` / `$$...$$`) from clipboard `plainText`
/// when semantically formatted HTML omitted those expressions while surrounding prose still
/// corresponds between the two clipboard representations.
internal struct ClipboardFormulaRecovery: Sendable {
    internal struct FormulaSpan: Equatable, Sendable {
        let range: Range<Int>
        let source: String
        let inner: String
        let isDisplay: Bool
    }

    private static let placeholderPrefix = "\u{E000}LEAFMATH"
    private static let placeholderSuffix = "\u{E001}"

    func recoverMissingFormulas(
        htmlBlocks: [StoredBlock],
        plainText: String,
        parseMarkdown: (String) -> [StoredBlock]
    ) -> [StoredBlock] {
        guard !htmlBlocks.isEmpty, !plainText.isEmpty else {
            return htmlBlocks
        }

        let normalizedPlain = plainText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let spans = extractFormulaSpans(in: normalizedPlain)
        guard !spans.isEmpty else {
            return htmlBlocks
        }

        // Protect formula literals from CommonMark emphasis/escape mangling while letting
        // cmark-gfm parse surrounding Markdown formatting and block boundaries cleanly.
        let protectedPlain = replaceSpansWithPlaceholders(in: normalizedPlain, spans: spans)
        let plainBlocks = parseMarkdown(protectedPlain)
        guard !plainBlocks.isEmpty else {
            return htmlBlocks
        }

        // Filter to spans that survived outside code blocks / inline code spans.
        let survivingIndices = collectPlaceholderIndices(in: plainBlocks)
        guard !survivingIndices.isEmpty else {
            return htmlBlocks
        }

        // Check if HTML already contains all formulas (by normalized expression count).
        if allFormulasAlreadyPresent(spans: spans, survivingIndices: survivingIndices, in: htmlBlocks) {
            return htmlBlocks
        }

        // Strategy 1 (preferred): Block-aligned surgical local repair (and insertion of
        // standalone display formula blocks), preserving HTML formatting in every block.
        if let repaired = attemptBlockAlignedRepair(
            htmlBlocks: htmlBlocks,
            plainBlocks: plainBlocks,
            spans: spans
        ) {
            return repaired
        }

        // Strategy 2: Whole-document fallback ONLY when correspondence holds across the
        // entire document's non-formula prose (e.g. HTML collapsed paragraphs around a
        // display formula). Never choose by length and never concatenate both copies.
        if let fallback = attemptWholeDocumentFallback(
            htmlBlocks: htmlBlocks,
            plainBlocks: plainBlocks,
            spans: spans
        ) {
            return fallback
        }

        return htmlBlocks
    }

    // MARK: - Block-Aligned Surgical Local Repair

    private func attemptBlockAlignedRepair(
        htmlBlocks: [StoredBlock],
        plainBlocks: [StoredBlock],
        spans: [FormulaSpan]
    ) -> [StoredBlock]? {
        var result: [StoredBlock] = []
        result.reserveCapacity(max(htmlBlocks.count, plainBlocks.count))

        var hIdx = 0
        var pIdx = 0
        var didModify = false
        var matchedProseBlocks = 0

        while hIdx < htmlBlocks.count && pIdx < plainBlocks.count {
            let htmlBlock = htmlBlocks[hIdx]
            let plainBlock = plainBlocks[pIdx]

            let plainPlaceholders = extractPlaceholders(from: plainBlock.block.plainText)
            let plainProseNormalized = normalizeProse(stripPlaceholders(from: plainBlock.block.plainText))

            // Standalone formula-only block in plainText (e.g. `$$E = mc^2$$`) omitted from HTML.
            if !plainPlaceholders.isEmpty && plainProseNormalized.isEmpty {
                let htmlProseNormalized = normalizeProse(htmlBlock.block.plainText)
                if !htmlProseNormalized.isEmpty {
                    let restored = restorePlaceholders(in: plainBlock, spans: spans)
                    result.append(restored)
                    didModify = true
                    pIdx += 1
                    continue
                }
            }

            // Skip code blocks / non-flow blocks if they match directly by text.
            let htmlProseNormalized = normalizeProse(htmlBlock.block.plainText)

            if plainPlaceholders.isEmpty {
                guard htmlProseNormalized == plainProseNormalized else {
                    return nil
                }
                result.append(htmlBlock)
                if !htmlProseNormalized.isEmpty {
                    matchedProseBlocks += 1
                }
                hIdx += 1
                pIdx += 1
                continue
            }

            // `plainBlock` has formulas. Check whether `htmlBlock` already has them.
            if blockAlreadyContainsFormulas(htmlBlock, placeholderIndices: plainPlaceholders, spans: spans) {
                result.append(htmlBlock)
                matchedProseBlocks += 1
                hIdx += 1
                pIdx += 1
                continue
            }

            // Surrounding prose must match before repairing this block.
            guard !plainProseNormalized.isEmpty, htmlProseNormalized == plainProseNormalized else {
                return nil
            }

            matchedProseBlocks += 1

            // Prefer surgical inline splice into HTML runs so bold/italic/links survive.
            if htmlBlock.block.kind.supportsInlineFormatting,
               let splicedRuns = spliceFormulasIntoHTMLRuns(
                   htmlRuns: htmlBlock.block.runs,
                   plainTextWithPlaceholders: plainBlock.block.plainText,
                   spans: spans
               ) {
                var repairedBlock = htmlBlock
                repairedBlock.block.runs = splicedRuns
                repairedBlock.block.isDirty = true
                repairedBlock.rawMarkdown = nil
                result.append(repairedBlock)
                didModify = true
            } else {
                // Whole-paragraph fallback for this aligned paragraph only.
                let restored = restorePlaceholders(in: plainBlock, spans: spans)
                result.append(restored)
                didModify = true
            }

            hIdx += 1
            pIdx += 1
        }

        // Trailing standalone formula-only blocks in plainText (e.g. display formula at the end).
        while pIdx < plainBlocks.count {
            let plainBlock = plainBlocks[pIdx]
            let plainPlaceholders = extractPlaceholders(from: plainBlock.block.plainText)
            let plainProseNormalized = normalizeProse(stripPlaceholders(from: plainBlock.block.plainText))
            guard !plainPlaceholders.isEmpty && plainProseNormalized.isEmpty else {
                return nil
            }
            let restored = restorePlaceholders(in: plainBlock, spans: spans)
            result.append(restored)
            didModify = true
            pIdx += 1
        }

        guard hIdx == htmlBlocks.count, pIdx == plainBlocks.count, didModify, matchedProseBlocks > 0 else {
            return nil
        }

        return result
    }

    // MARK: - Whole-Document Fallback

    private func attemptWholeDocumentFallback(
        htmlBlocks: [StoredBlock],
        plainBlocks: [StoredBlock],
        spans: [FormulaSpan]
    ) -> [StoredBlock]? {
        // Never allow whole-document fallback if HTML contains rich structures (tables, images,
        // code blocks) that don't correspond structurally, unless plainText is pure prose+formulas
        // matching all HTML text.
        let htmlAllProse = normalizeProse(
            htmlBlocks.map { blockTextForProseComparison($0) }.joined(separator: " ")
        )
        let plainAllProse = normalizeProse(
            plainBlocks.map { stripPlaceholders(from: blockTextForProseComparison($0)) }.joined(separator: " ")
        )

        guard !htmlAllProse.isEmpty, htmlAllProse == plainAllProse else {
            return nil
        }

        return plainBlocks.map { restorePlaceholders(in: $0, spans: spans) }
    }

    private func blockTextForProseComparison(_ stored: StoredBlock) -> String {
        switch stored.block.kind {
        case .table(let table):
            let headerText = table.headers.map(\.plainText).joined(separator: " ")
            let rowText = table.rows.flatMap { $0.map(\.plainText) }.joined(separator: " ")
            return "\(headerText) \(rowText)"
        case .image(let img):
            return img.altText
        default:
            return stored.block.plainText
        }
    }

    // MARK: - Surgical Inline Splice

    /// Computes exact insertion offsets in `htmlRuns` by walking non-whitespace characters
    /// of `htmlRuns` alongside `plainTextWithPlaceholders`, then splices each formula as an
    /// unstyled `InlineRun` so adjacent HTML formatting (bold, italic, links) stays intact.
    private func spliceFormulasIntoHTMLRuns(
        htmlRuns: [InlineRun],
        plainTextWithPlaceholders: String,
        spans: [FormulaSpan]
    ) -> [InlineRun]? {
        let htmlString = htmlRuns.map(\.text).joined()
        let htmlChars = Array(htmlString)
        let segments = splitIntoTextAndPlaceholders(plainTextWithPlaceholders)

        struct Insertion {
            let htmlCharOffset: Int
            let text: String
        }

        var insertions: [Insertion] = []
        var htmlCursor = 0

        for segIndex in segments.indices {
            switch segments[segIndex] {
            case .text(let plainChunk):
                for ch in plainChunk where !isIgnorableProseWhitespace(ch) {
                    while htmlCursor < htmlChars.count && isIgnorableProseWhitespace(htmlChars[htmlCursor]) {
                        htmlCursor += 1
                    }
                    guard htmlCursor < htmlChars.count && htmlChars[htmlCursor] == ch else {
                        return nil
                    }
                    htmlCursor += 1
                }

            case .placeholder(let formulaIndex):
                guard formulaIndex >= 0 && formulaIndex < spans.count else { return nil }
                let formulaText = spans[formulaIndex].source

                let prevPlainEndedWithSpace: Bool = {
                    guard segIndex > 0, case .text(let prev) = segments[segIndex - 1] else {
                        return false
                    }
                    return prev.last.map(isIgnorableProseWhitespace) ?? false
                }()
                let nextPlainStartsWithSpace: Bool = {
                    guard segIndex + 1 < segments.count, case .text(let next) = segments[segIndex + 1] else {
                        return false
                    }
                    return next.first.map(isIgnorableProseWhitespace) ?? false
                }()

                // Position insertion cleanly: if HTML already has a space right after `htmlCursor`
                // and plainText had a space before the formula, advance past one space in HTML so
                // we don't duplicate spaces.
                var insertOffset = htmlCursor
                var needsLeadingSpace = prevPlainEndedWithSpace
                if insertOffset < htmlChars.count && isIgnorableProseWhitespace(htmlChars[insertOffset]) {
                    if prevPlainEndedWithSpace {
                        insertOffset += 1
                        needsLeadingSpace = false
                    }
                } else if insertOffset > 0 && isIgnorableProseWhitespace(htmlChars[insertOffset - 1]) {
                    needsLeadingSpace = false
                }

                var needsTrailingSpace = nextPlainStartsWithSpace
                if insertOffset < htmlChars.count && isIgnorableProseWhitespace(htmlChars[insertOffset]) {
                    needsTrailingSpace = false
                }
                if insertOffset == htmlChars.count {
                    needsTrailingSpace = false
                }

                var inserted = ""
                if needsLeadingSpace {
                    inserted += " "
                }
                inserted += formulaText
                if needsTrailingSpace {
                    inserted += " "
                }

                insertions.append(Insertion(htmlCharOffset: insertOffset, text: inserted))
                htmlCursor = insertOffset
            }
        }

        // Verify no unmatched non-whitespace characters remain in HTML.
        while htmlCursor < htmlChars.count && isIgnorableProseWhitespace(htmlChars[htmlCursor]) {
            htmlCursor += 1
        }
        guard htmlCursor == htmlChars.count, !insertions.isEmpty else {
            return nil
        }

        // Rebuild runs by splicing each insertion at its character offset with neutral InlineStyle.
        var resultRuns: [InlineRun] = []
        var insertionIdx = 0
        var globalOffset = 0

        func emitInsertions(at offset: Int) {
            while insertionIdx < insertions.count && insertions[insertionIdx].htmlCharOffset == offset {
                resultRuns.appendMerged(InlineRun(text: insertions[insertionIdx].text))
                insertionIdx += 1
            }
        }

        emitInsertions(at: 0)

        for run in htmlRuns {
            let runChars = Array(run.text)
            let runStart = globalOffset
            let runEnd = runStart + runChars.count

            var localCursor = 0
            while insertionIdx < insertions.count && insertions[insertionIdx].htmlCharOffset < runEnd {
                let targetLocal = insertions[insertionIdx].htmlCharOffset - runStart
                if targetLocal > localCursor {
                    let slice = String(runChars[localCursor..<targetLocal])
                    resultRuns.appendMerged(
                        InlineRun(text: slice, style: run.style, linkDestination: run.linkDestination)
                    )
                    localCursor = targetLocal
                }
                resultRuns.appendMerged(InlineRun(text: insertions[insertionIdx].text))
                insertionIdx += 1
            }

            if localCursor < runChars.count {
                let tail = String(runChars[localCursor..<runChars.count])
                resultRuns.appendMerged(
                    InlineRun(text: tail, style: run.style, linkDestination: run.linkDestination)
                )
            }

            globalOffset = runEnd
            emitInsertions(at: globalOffset)
        }

        guard insertionIdx == insertions.count else {
            return nil
        }
        return resultRuns
    }

    // MARK: - Paired Formula Scanner (with Price, Escape, Code & Unclosed Guards)

    internal func extractFormulaSpans(in text: String) -> [FormulaSpan] {
        let chars = Array(text)
        let count = chars.count
        var spans: [FormulaSpan] = []
        var i = 0
        var atLineStart = true
        var activeFenceChar: Character? = nil
        var activeFenceLength = 0

        while i < count {
            // Track fenced code blocks (``` or ~~~) at line start (up to 3 leading spaces).
            if atLineStart {
                if let fence = matchFenceLine(chars: chars, from: i) {
                    if let currentChar = activeFenceChar {
                        if fence.char == currentChar && fence.length >= activeFenceLength && fence.restIsWhitespaceOnly {
                            activeFenceChar = nil
                            activeFenceLength = 0
                        }
                    } else {
                        activeFenceChar = fence.char
                        activeFenceLength = fence.length
                    }
                    i = fence.nextLineStart
                    atLineStart = true
                    continue
                }
                if activeFenceChar != nil {
                    i = advanceToNextLine(chars: chars, from: i)
                    atLineStart = true
                    continue
                }
            }

            let ch = chars[i]
            if ch == "\n" {
                atLineStart = true
                i += 1
                continue
            }
            atLineStart = false

            // Skip backslash-escaped characters (e.g., `\$`, `\\`, `` \` ``).
            if ch == "\\" && i + 1 < count {
                i += 2
                continue
            }

            // Skip inline code spans (`...` with matching backtick run length).
            if ch == "`" {
                var tickCount = 0
                while i + tickCount < count && chars[i + tickCount] == "`" {
                    tickCount += 1
                }
                if let closeEnd = findClosingBackticks(chars: chars, from: i + tickCount, tickCount: tickCount) {
                    i = closeEnd
                    continue
                } else {
                    i += tickCount
                    continue
                }
            }

            guard ch == "$" else {
                i += 1
                continue
            }

            // Display math: $$ ... $$
            if i + 1 < count && chars[i + 1] == "$" {
                if let closeIdx = findClosingDisplayDollar(chars: chars, from: i + 2) {
                    let rawBody = String(chars[(i + 2)..<closeIdx])
                    let trimmedBody = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedBody.isEmpty {
                        let endOffset = closeIdx + 2
                        let source = String(chars[i..<endOffset])
                        spans.append(FormulaSpan(range: i..<endOffset, source: source, inner: trimmedBody, isDisplay: true))
                        i = endOffset
                        continue
                    }
                }
                i += 2
                continue
            }

            // Inline math: $ ... $
            // Guard: opening `$` cannot be immediately preceded by ASCII alphanumeric
            // or immediately followed by whitespace/newline.
            if i > 0 && isASCIIAlphanumeric(chars[i - 1]) {
                i += 1
                continue
            }
            guard i + 1 < count, !isInlineWhitespaceOrNewline(chars[i + 1]) else {
                i += 1
                continue
            }

            if let closeIdx = findClosingInlineDollar(chars: chars, from: i + 1) {
                let rawBody = String(chars[(i + 1)..<closeIdx])
                if isPlausibleInlineMath(rawBody) {
                    let endOffset = closeIdx + 1
                    let source = String(chars[i..<endOffset])
                    spans.append(
                        FormulaSpan(
                            range: i..<endOffset,
                            source: source,
                            inner: rawBody.trimmingCharacters(in: .whitespacesAndNewlines),
                            isDisplay: false
                        )
                    )
                    i = endOffset
                    continue
                }
            }

            i += 1
        }

        return spans
    }

    private func matchFenceLine(
        chars: [Character],
        from start: Int
    ) -> (char: Character, length: Int, restIsWhitespaceOnly: Bool, nextLineStart: Int)? {
        let count = chars.count
        var cursor = start
        var leadingSpaces = 0
        while cursor < count && chars[cursor] == " " && leadingSpaces < 3 {
            cursor += 1
            leadingSpaces += 1
        }
        guard cursor < count, chars[cursor] == "`" || chars[cursor] == "~" else {
            return nil
        }
        let fenceChar = chars[cursor]
        var fenceLen = 0
        while cursor < count && chars[cursor] == fenceChar {
            cursor += 1
            fenceLen += 1
        }
        guard fenceLen >= 3 else { return nil }

        var restIsWhitespaceOnly = true
        while cursor < count && chars[cursor] != "\n" {
            if chars[cursor] != " " && chars[cursor] != "\t" {
                // Backtick info strings cannot contain backticks per CommonMark.
                if fenceChar == "`" && chars[cursor] == "`" {
                    return nil
                }
                restIsWhitespaceOnly = false
            }
            cursor += 1
        }
        let nextLineStart = cursor < count ? cursor + 1 : count
        return (fenceChar, fenceLen, restIsWhitespaceOnly, nextLineStart)
    }

    private func advanceToNextLine(chars: [Character], from start: Int) -> Int {
        var cursor = start
        while cursor < chars.count && chars[cursor] != "\n" {
            cursor += 1
        }
        return cursor < chars.count ? cursor + 1 : chars.count
    }

    private func findClosingBackticks(chars: [Character], from start: Int, tickCount: Int) -> Int? {
        let count = chars.count
        var i = start
        while i < count {
            if chars[i] == "`" {
                var run = 0
                while i + run < count && chars[i + run] == "`" {
                    run += 1
                }
                if run == tickCount {
                    return i + run
                }
                i += run
            } else {
                i += 1
            }
        }
        return nil
    }

    private func findClosingDisplayDollar(chars: [Character], from start: Int) -> Int? {
        let count = chars.count
        var i = start
        while i + 1 < count {
            if chars[i] == "\\" {
                i += 2
                continue
            }
            // Do not cross blank lines inside a single display formula.
            if chars[i] == "\n" && chars[i + 1] == "\n" {
                return nil
            }
            if chars[i] == "$" && chars[i + 1] == "$" {
                return i
            }
            i += 1
        }
        return nil
    }

    private func findClosingInlineDollar(chars: [Character], from start: Int) -> Int? {
        let count = chars.count
        var i = start
        while i < count {
            let ch = chars[i]
            if ch == "\n" {
                return nil
            }
            if ch == "\\" && i + 1 < count {
                i += 2
                continue
            }
            if ch == "`" {
                // Do not span inline math across a code span.
                return nil
            }
            if ch == "$" {
                // Do not match `$$` as an inline closer.
                if i + 1 < count && chars[i + 1] == "$" {
                    return nil
                }
                // Closing `$` cannot be preceded by whitespace.
                if i == start || isInlineWhitespaceOrNewline(chars[i - 1]) {
                    return nil
                }
                // Closing `$` cannot be immediately followed by an ASCII alphanumeric
                // (rejects prices `$10 to $20` and shell variables `$HOME/$USER`).
                if i + 1 < count && isASCIIAlphanumeric(chars[i + 1]) {
                    return nil
                }
                return i
            }
            i += 1
        }
        return nil
    }

    private func isPlausibleInlineMath(_ body: String) -> Bool {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        // Reject pure numbers / currency amounts like `10`, `10.50`, `1,000`.
        if trimmed.allSatisfy({ $0.isNumber || $0 == "." || $0 == "," || $0 == " " }) {
            return false
        }

        // Check for explicit math signals.
        let hasMathSignal = trimmed.contains(where: { ch in
            switch ch {
            case "=", "+", "-", "*", "/", "^", "_", "\\", "<", ">", "(", ")", "[", "]", "{", "}", "|", "!", "×", "÷", "±", "≤", "≥", "≠", "≈", "∑", "∏", "∫", "√", "∞", "→", "←", "⇒", "∈", "∀", "∃":
                return true
            default:
                // Greek letters are strong math signals.
                if let scalar = ch.unicodeScalars.first, (0x0370...0x03FF).contains(scalar.value) {
                    return true
                }
                return false
            }
        })

        if hasMathSignal {
            return true
        }

        // Single short identifier (e.g. `$x$`, `$n$`, `$P$`, `$dx$`).
        if !trimmed.contains(where: \.isWhitespace) && trimmed.count <= 3 && trimmed.allSatisfy(\.isLetter) {
            return true
        }

        return false
    }

    // MARK: - Placeholder & Presence Helpers

    private enum PlainSegment {
        case text(String)
        case placeholder(Int)
    }

    private func replaceSpansWithPlaceholders(in text: String, spans: [FormulaSpan]) -> String {
        let chars = Array(text)
        var out = ""
        out.reserveCapacity(chars.count + spans.count * 16)
        var cursor = 0
        for (idx, span) in spans.enumerated() {
            if span.range.lowerBound > cursor {
                out.append(contentsOf: chars[cursor..<span.range.lowerBound])
            }
            out += "\(Self.placeholderPrefix)\(idx)\(Self.placeholderSuffix)"
            cursor = span.range.upperBound
        }
        if cursor < chars.count {
            out.append(contentsOf: chars[cursor..<chars.count])
        }
        return out
    }

    private func splitIntoTextAndPlaceholders(_ text: String) -> [PlainSegment] {
        var segments: [PlainSegment] = []
        var searchStart = text.startIndex

        while searchStart < text.endIndex {
            guard let prefixRange = text.range(of: Self.placeholderPrefix, range: searchStart..<text.endIndex),
                  let suffixRange = text.range(of: Self.placeholderSuffix, range: prefixRange.upperBound..<text.endIndex),
                  let idx = Int(text[prefixRange.upperBound..<suffixRange.lowerBound]) else {
                segments.append(.text(String(text[searchStart..<text.endIndex])))
                break
            }
            if prefixRange.lowerBound > searchStart {
                segments.append(.text(String(text[searchStart..<prefixRange.lowerBound])))
            }
            segments.append(.placeholder(idx))
            searchStart = suffixRange.upperBound
        }

        return segments
    }

    private func extractPlaceholders(from text: String) -> [Int] {
        splitIntoTextAndPlaceholders(text).compactMap { segment in
            if case .placeholder(let idx) = segment { return idx }
            return nil
        }
    }

    private func stripPlaceholders(from text: String) -> String {
        splitIntoTextAndPlaceholders(text).compactMap { segment in
            if case .text(let s) = segment { return s }
            return nil
        }.joined()
    }

    private func collectPlaceholderIndices(in blocks: [StoredBlock]) -> [Int] {
        var indices: [Int] = []
        for stored in blocks {
            guard stored.block.kind.supportsInlineFormatting else { continue }
            for run in stored.block.runs where !run.style.contains(.code) {
                indices.append(contentsOf: extractPlaceholders(from: run.text))
            }
        }
        return indices
    }

    private func restorePlaceholders(in stored: StoredBlock, spans: [FormulaSpan]) -> StoredBlock {
        var updated = stored
        updated.block.runs = restoreAndSanitizeRuns(stored.block.runs, spans: spans)
        if case .table(var tableData) = updated.block.kind {
            tableData.headers = tableData.headers.map { cell in
                TableCell(runs: restoreAndSanitizeRuns(cell.runs, spans: spans))
            }
            tableData.rows = tableData.rows.map { row in
                row.map { cell in
                    TableCell(runs: restoreAndSanitizeRuns(cell.runs, spans: spans))
                }
            }
            updated.block.kind = .table(tableData)
        }
        updated.block.isDirty = true
        updated.rawMarkdown = nil
        return updated
    }

    private func restoreAndSanitizeRuns(_ runs: [InlineRun], spans: [FormulaSpan]) -> [InlineRun] {
        var merged: [InlineRun] = []
        merged.reserveCapacity(runs.count)
        for run in runs {
            let restoredText: String
            if run.text.contains(Self.placeholderPrefix) {
                var out = ""
                for segment in splitIntoTextAndPlaceholders(run.text) {
                    switch segment {
                    case .text(let t):
                        out += t
                    case .placeholder(let idx):
                        if idx >= 0 && idx < spans.count {
                            out += spans[idx].source
                        }
                    }
                }
                restoredText = out
            } else {
                restoredText = run.text
            }

            let safeLink = run.linkDestination.flatMap { ClipboardHTMLConverter.sanitizeURL($0) }
            merged.appendMerged(
                InlineRun(text: restoredText, style: run.style, linkDestination: safeLink)
            )
        }
        return merged.isEmpty ? [InlineRun(text: "")] : merged
    }

    private func allFormulasAlreadyPresent(
        spans: [FormulaSpan],
        survivingIndices: [Int],
        in htmlBlocks: [StoredBlock]
    ) -> Bool {
        let htmlCompact = normalizeMathText(htmlBlocks.map { blockTextForProseComparison($0) }.joined(separator: " "))
        var neededCounts: [String: Int] = [:]
        for idx in survivingIndices {
            let key = normalizeMathText(spans[idx].inner)
            neededCounts[key, default: 0] += 1
        }
        for (key, needed) in neededCounts {
            guard !key.isEmpty else { continue }
            if countOccurrences(of: key, in: htmlCompact) < needed {
                return false
            }
        }
        return true
    }

    private func blockAlreadyContainsFormulas(
        _ htmlBlock: StoredBlock,
        placeholderIndices: [Int],
        spans: [FormulaSpan]
    ) -> Bool {
        let htmlCompact = normalizeMathText(htmlBlock.block.plainText)
        var neededCounts: [String: Int] = [:]
        for idx in placeholderIndices {
            let key = normalizeMathText(spans[idx].inner)
            neededCounts[key, default: 0] += 1
        }
        for (key, needed) in neededCounts {
            guard !key.isEmpty else { continue }
            if countOccurrences(of: key, in: htmlCompact) < needed {
                return false
            }
        }
        return true
    }

    private func countOccurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var searchStart = haystack.startIndex
        while let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
            count += 1
            searchStart = range.upperBound
        }
        return count
    }

    private func normalizeProse(_ text: String) -> String {
        String(text.filter { !isIgnorableProseWhitespace($0) })
    }

    private func normalizeMathText(_ text: String) -> String {
        String(text.filter { !isIgnorableProseWhitespace($0) && $0 != "$" })
    }

    private func isIgnorableProseWhitespace(_ ch: Character) -> Bool {
        ch.isWhitespace || ch == "\u{00A0}" || ch == "\u{200B}" || ch == "\u{FEFF}"
    }

    private func isInlineWhitespaceOrNewline(_ ch: Character) -> Bool {
        ch == " " || ch == "\t" || ch == "\n" || ch == "\r" || ch == "\u{00A0}"
    }

    private func isASCIIAlphanumeric(_ ch: Character) -> Bool {
        guard let ascii = ch.asciiValue else { return false }
        return (ascii >= 0x30 && ascii <= 0x39)
            || (ascii >= 0x41 && ascii <= 0x5A)
            || (ascii >= 0x61 && ascii <= 0x7A)
    }
}
