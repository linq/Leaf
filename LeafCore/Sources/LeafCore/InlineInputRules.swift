import Foundation

internal struct InlineInputRuleOutcome: Equatable, Sendable {
    let runs: [InlineRun]
    let caretOffset: Int
    let triggeredAtCaret: Bool
}

internal enum InlineInputRuleEngine {
    private enum ASCII {
        static let asterisk = UInt16(UInt8(ascii: "*"))
        static let tilde = UInt16(UInt8(ascii: "~"))
        static let backtick = UInt16(UInt8(ascii: "`"))
        static let closeParen = UInt16(UInt8(ascii: ")"))
        static let openParen = UInt16(UInt8(ascii: "("))
        static let closeBracket = UInt16(UInt8(ascii: "]"))
        static let openBracket = UInt16(UInt8(ascii: "["))
        static let exclamation = UInt16(UInt8(ascii: "!"))
        static let backslash = UInt16(UInt8(ascii: "\\"))
        static let newline = UInt16(UInt8(ascii: "\n"))
        static let carriageReturn = UInt16(UInt8(ascii: "\r"))
    }

    private struct ScanContext {
        let endOffset: Int
        let ns: NSString
        let runs: [InlineRun]
        let editStartOffset: Int
        let caretOffset: Int

        var isAtCaret: Bool {
            endOffset == caretOffset
        }

        func isEscaped(at offset: Int) -> Bool {
            var backslashes = 0
            var cursor = offset - 1
            while cursor >= 0 && ns.character(at: cursor) == ASCII.backslash {
                backslashes += 1
                cursor -= 1
            }
            return backslashes % 2 == 1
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

        /// Defers closing an opener that predates `editStartOffset` only if the newly inserted chunk
        /// contains a matching closing delimiter later in `endOffset..<caretOffset` (so an opening
        /// delimiter inside the new chunk like `**确认**` pairs with its own closer instead of stale text).
        func canCommitMatch(openingOffset: Int, delimiter: UInt16, delimiterWidth: Int) -> Bool {
            if isAtCaret || openingOffset >= editStartOffset {
                return true
            }
            let searchStart = endOffset
            let searchEnd = min(caretOffset, ns.length)
            guard searchEnd - searchStart >= delimiterWidth else { return true }
            for pos in searchStart...(searchEnd - delimiterWidth) {
                var matches = true
                for offset in 0..<delimiterWidth where ns.character(at: pos + offset) != delimiter {
                    matches = false
                    break
                }
                if matches && !isEscaped(at: pos) && !isInsideCodeRun(at: pos) {
                    return false
                }
            }
            return true
        }
    }

    private struct Match {
        let replaceRange: Range<Int>
        let replacementRuns: [InlineRun]
    }

    static func apply(
        to runs: [InlineRun],
        editStartOffset: Int,
        caretOffset: Int
    ) -> InlineInputRuleOutcome? {
        guard caretOffset > editStartOffset else { return nil }

        var currentRuns = runs
        var currentCaret = caretOffset
        var didModify = false
        var triggeredAtCaret = false

        var scanPos = max(1, editStartOffset + 1)
        while scanPos <= currentCaret {
            let plain = currentRuns.map(\.text).joined()
            let ns = plain as NSString
            guard scanPos <= ns.length else { break }

            let ctx = ScanContext(
                endOffset: scanPos,
                ns: ns,
                runs: currentRuns,
                editStartOffset: editStartOffset,
                caretOffset: currentCaret
            )
            if let match = matchEnding(in: ctx) {
                var updated: [InlineRun] = []
                for run in currentRuns.sliced(utf16Start: 0, utf16End: match.replaceRange.lowerBound) {
                    updated.appendMerged(run)
                }
                for run in match.replacementRuns {
                    updated.appendMerged(run)
                }
                for run in currentRuns.sliced(utf16Start: match.replaceRange.upperBound, utf16End: ns.length) {
                    updated.appendMerged(run)
                }
                currentRuns = updated.isEmpty ? [InlineRun(text: "")] : updated

                let replacementLength = match.replacementRuns.utf16Length
                let delta = replacementLength - match.replaceRange.count
                currentCaret += delta
                scanPos += delta
                didModify = true
                if scanPos == currentCaret {
                    triggeredAtCaret = true
                }
            }
            scanPos += 1
        }

        guard didModify else { return nil }
        return InlineInputRuleOutcome(
            runs: currentRuns,
            caretOffset: max(0, currentCaret),
            triggeredAtCaret: triggeredAtCaret
        )
    }

    // MARK: - Pattern Matching

    private static func matchEnding(in ctx: ScanContext) -> Match? {
        guard ctx.endOffset >= 1, ctx.endOffset <= ctx.ns.length else { return nil }
        let lastChar = ctx.ns.character(at: ctx.endOffset - 1)

        switch lastChar {
        case ASCII.asterisk:
            if let bold = matchSymmetricDelimiter(
                delimiter: ASCII.asterisk,
                width: 2,
                style: .bold,
                allowEdgeWhitespace: false,
                disallowInnerDelimiter: false,
                in: ctx
            ) {
                return bold
            }
            return matchSymmetricDelimiter(
                delimiter: ASCII.asterisk,
                width: 1,
                style: .italic,
                allowEdgeWhitespace: false,
                disallowInnerDelimiter: false,
                in: ctx
            )

        case ASCII.tilde:
            return matchSymmetricDelimiter(
                delimiter: ASCII.tilde,
                width: 2,
                style: .strikethrough,
                allowEdgeWhitespace: false,
                disallowInnerDelimiter: true,
                in: ctx
            )

        case ASCII.backtick:
            return matchSymmetricDelimiter(
                delimiter: ASCII.backtick,
                width: 1,
                style: .code,
                allowEdgeWhitespace: true,
                disallowInnerDelimiter: true,
                in: ctx
            )

        case ASCII.closeParen:
            return matchLink(in: ctx)

        default:
            return nil
        }
    }

    private static func matchSymmetricDelimiter(
        delimiter: UInt16,
        width: Int,
        style: InlineStyle,
        allowEdgeWhitespace: Bool,
        disallowInnerDelimiter: Bool,
        in ctx: ScanContext
    ) -> Match? {
        let closeStart = ctx.endOffset - width
        guard closeStart >= width + 1 else { return nil }

        for offset in 0..<width {
            let idx = closeStart + offset
            guard ctx.ns.character(at: idx) == delimiter, !ctx.isInsideCodeRun(at: idx) else {
                return nil
            }
        }
        guard !ctx.isEscaped(at: closeStart) else { return nil }

        if width == 1 {
            guard ctx.ns.character(at: closeStart - 1) != delimiter,
                  (ctx.endOffset >= ctx.ns.length || ctx.ns.character(at: ctx.endOffset) != delimiter) else {
                return nil
            }
        }

        var pos = closeStart - width - 1
        while pos >= 0 {
            var matchesOpener = !ctx.isEscaped(at: pos)
            if matchesOpener {
                for offset in 0..<width {
                    let idx = pos + offset
                    if ctx.ns.character(at: idx) != delimiter || ctx.isInsideCodeRun(at: idx) {
                        matchesOpener = false
                        break
                    }
                }
            }
            if matchesOpener && width == 1 {
                if (pos > 0 && ctx.ns.character(at: pos - 1) == delimiter)
                    || ctx.ns.character(at: pos + 1) == delimiter {
                    matchesOpener = false
                }
            }

            if matchesOpener,
               ctx.canCommitMatch(openingOffset: pos, delimiter: delimiter, delimiterWidth: width) {
                let contentStart = pos + width
                let contentLen = closeStart - contentStart
                if contentLen > 0 {
                    let content = ctx.ns.substring(with: NSRange(location: contentStart, length: contentLen))
                    let validEdges = allowEdgeWhitespace
                        || (content.first.map { !$0.isWhitespace } == true
                            && content.last.map { !$0.isWhitespace } == true)
                    let validInner = (!disallowInnerDelimiter || !content.utf16.contains(delimiter))
                        && !content.utf16.allSatisfy({ $0 == delimiter })

                    if !content.isEmpty && validEdges && validInner {
                        let innerRuns = ctx.runs.sliced(utf16Start: contentStart, utf16End: closeStart).map { run in
                            InlineRun(text: run.text, style: run.style.union(style), linkDestination: run.linkDestination)
                        }
                        return Match(replaceRange: pos..<ctx.endOffset, replacementRuns: innerRuns)
                    }
                }
            }
            pos -= 1
        }
        return nil
    }

    private static func matchLink(in ctx: ScanContext) -> Match? {
        let closeParen = ctx.endOffset - 1
        guard closeParen >= 4,
              ctx.ns.character(at: closeParen) == ASCII.closeParen,
              !ctx.isEscaped(at: closeParen),
              !ctx.isInsideCodeRun(at: closeParen) else {
            return nil
        }

        var parenDepth = 0
        var openParen: Int? = nil
        var cursor = closeParen - 1
        while cursor >= 2 {
            let ch = ctx.ns.character(at: cursor)
            if ch == ASCII.newline || ch == ASCII.carriageReturn {
                return nil
            }
            if ch == ASCII.closeParen, !ctx.isEscaped(at: cursor) {
                parenDepth += 1
            } else if ch == ASCII.openParen, !ctx.isEscaped(at: cursor) {
                if parenDepth == 0 {
                    openParen = cursor
                    break
                }
                parenDepth -= 1
            }
            cursor -= 1
        }

        guard let openParen,
              openParen >= 2,
              ctx.ns.character(at: openParen - 1) == ASCII.closeBracket,
              !ctx.isEscaped(at: openParen - 1),
              !ctx.isInsideCodeRun(at: openParen),
              !ctx.isInsideCodeRun(at: openParen - 1) else {
            return nil
        }

        let closeBracket = openParen - 1
        var openBracket: Int? = nil
        var bracketCursor = closeBracket - 1
        while bracketCursor >= 0 {
            let ch = ctx.ns.character(at: bracketCursor)
            if ch == ASCII.closeBracket, !ctx.isEscaped(at: bracketCursor) {
                return nil
            }
            if ch == ASCII.openBracket, !ctx.isEscaped(at: bracketCursor),
               !ctx.isInsideCodeRun(at: bracketCursor) {
                openBracket = bracketCursor
                break
            }
            bracketCursor -= 1
        }

        guard let openBracket else { return nil }

        // Exclude image syntax `![alt](url)`
        if openBracket > 0,
           ctx.ns.character(at: openBracket - 1) == ASCII.exclamation,
           !ctx.isEscaped(at: openBracket - 1) {
            return nil
        }

        let labelLength = closeBracket - (openBracket + 1)
        let destLength = closeParen - (openParen + 1)
        guard labelLength > 0, destLength > 0 else { return nil }

        var destination = ctx.ns.substring(with: NSRange(location: openParen + 1, length: destLength))
        if destination.hasPrefix("<") && destination.hasSuffix(">") && destination.count >= 2 {
            destination = String(destination.dropFirst().dropLast())
        }
        guard !destination.isEmpty,
              !destination.contains(where: \.isWhitespace) else {
            return nil
        }

        let labelRuns = ctx.runs.sliced(utf16Start: openBracket + 1, utf16End: closeBracket).map { run in
            InlineRun(text: run.text, style: run.style, linkDestination: destination)
        }
        return Match(replaceRange: openBracket..<ctx.endOffset, replacementRuns: labelRuns)
    }
}
