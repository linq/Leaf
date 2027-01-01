import Foundation

internal struct OriginalLine: Equatable, Sendable {
    let content: String
    let lineBreak: String // "\r\n", "\n", "\r", or ""
}

internal struct LineEndingProfile: Equatable, Sendable {
    let defaultLineEnding: String
    /// Non-empty only when the source Document mixes LF and CRLF; single-style Documents use the fast path.
    let originalLines: [OriginalLine]

    var isMixed: Bool {
        !originalLines.isEmpty
    }

    static let lf = LineEndingProfile(defaultLineEnding: "\n", originalLines: [])
}

internal enum LineEndingPreserver {
    static func analyze(_ source: String) -> LineEndingProfile {
        guard !source.isEmpty else { return .lf }
        let lines = splitLines(source)
        var lfCount = 0
        var crlfCount = 0
        for line in lines {
            if line.lineBreak == "\r\n" {
                crlfCount += 1
            } else if line.lineBreak == "\n" {
                lfCount += 1
            }
        }
        if crlfCount > 0 && lfCount > 0 {
            let dominant = crlfCount > lfCount ? "\r\n" : "\n"
            return LineEndingProfile(defaultLineEnding: dominant, originalLines: lines)
        }
        let defaultEnding = crlfCount > 0 ? "\r\n" : "\n"
        return LineEndingProfile(defaultLineEnding: defaultEnding, originalLines: [])
    }

    static func restore(in serialized: String, profile: LineEndingProfile) -> String {
        guard profile.isMixed, !serialized.isEmpty else {
            return serialized
        }

        let outLines = splitLines(serialized)
        let origLines = profile.originalLines
        guard !outLines.isEmpty, !origLines.isEmpty else {
            return serialized
        }

        var matchedOrigIndex = Array<Int?>(repeating: nil, count: outLines.count)

        // 1. Common prefix
        var prefix = 0
        let minCount = min(outLines.count, origLines.count)
        while prefix < minCount, outLines[prefix].content == origLines[prefix].content {
            matchedOrigIndex[prefix] = prefix
            prefix += 1
        }

        // 2. Common suffix
        var suffix = 0
        while outLines.count - 1 - suffix >= prefix,
              origLines.count - 1 - suffix >= prefix,
              outLines[outLines.count - 1 - suffix].content == origLines[origLines.count - 1 - suffix].content {
            matchedOrigIndex[outLines.count - 1 - suffix] = origLines.count - 1 - suffix
            suffix += 1
        }

        // 3. Middle alignment
        let outMidStart = prefix
        let outMidEnd = outLines.count - suffix
        let origMidStart = prefix
        let origMidEnd = origLines.count - suffix
        let outMidCount = outMidEnd - outMidStart
        let origMidCount = origMidEnd - origMidStart

        if outMidCount > 0 && origMidCount > 0 {
            if outMidCount * origMidCount <= 250_000 {
                alignMiddleWithLCS(
                    outLines: outLines,
                    outStart: outMidStart,
                    outCount: outMidCount,
                    origLines: origLines,
                    origStart: origMidStart,
                    origCount: origMidCount,
                    matchedOrigIndex: &matchedOrigIndex
                )
            } else {
                alignMiddleGreedily(
                    outLines: outLines,
                    outStart: outMidStart,
                    outCount: outMidCount,
                    origLines: origLines,
                    origStart: origMidStart,
                    origCount: origMidCount,
                    matchedOrigIndex: &matchedOrigIndex
                )
            }
        }

        // Resolve line break per output line
        var resolvedBreaks = Array<String>(repeating: "", count: outLines.count)
        for i in outLines.indices {
            guard !outLines[i].lineBreak.isEmpty else {
                resolvedBreaks[i] = ""
                continue
            }
            if let origIdx = matchedOrigIndex[i], !origLines[origIdx].lineBreak.isEmpty {
                resolvedBreaks[i] = origLines[origIdx].lineBreak
            } else if let neighbor = nearestMatchedLineBreak(
                around: i,
                matchedOrigIndex: matchedOrigIndex,
                origLines: origLines
            ) {
                resolvedBreaks[i] = neighbor
            } else {
                resolvedBreaks[i] = profile.defaultLineEnding
            }
        }

        var result = ""
        result.reserveCapacity(serialized.count + outLines.count)
        for i in outLines.indices {
            result += outLines[i].content
            result += resolvedBreaks[i]
        }
        return result
    }

    private static func alignMiddleWithLCS(
        outLines: [OriginalLine],
        outStart: Int,
        outCount: Int,
        origLines: [OriginalLine],
        origStart: Int,
        origCount: Int,
        matchedOrigIndex: inout [Int?]
    ) {
        let cols = origCount + 1
        var dp = Array(repeating: 0, count: (outCount + 1) * cols)
        for i in 1...outCount {
            let outContent = outLines[outStart + i - 1].content
            let rowOffset = i * cols
            let prevRowOffset = (i - 1) * cols
            for j in 1...origCount {
                if outContent == origLines[origStart + j - 1].content {
                    dp[rowOffset + j] = dp[prevRowOffset + (j - 1)] + 1
                } else {
                    let up = dp[prevRowOffset + j]
                    let left = dp[rowOffset + (j - 1)]
                    dp[rowOffset + j] = up >= left ? up : left
                }
            }
        }

        var i = outCount
        var j = origCount
        while i > 0 && j > 0 {
            if outLines[outStart + i - 1].content == origLines[origStart + j - 1].content {
                matchedOrigIndex[outStart + i - 1] = origStart + j - 1
                i -= 1
                j -= 1
            } else if dp[(i - 1) * cols + j] >= dp[i * cols + (j - 1)] {
                i -= 1
            } else {
                j -= 1
            }
        }
    }

    private static func alignMiddleGreedily(
        outLines: [OriginalLine],
        outStart: Int,
        outCount: Int,
        origLines: [OriginalLine],
        origStart: Int,
        origCount: Int,
        matchedOrigIndex: inout [Int?]
    ) {
        var origCursor = origStart
        let origEnd = origStart + origCount
        let maxLookahead = 64

        for offset in 0..<outCount {
            let outIdx = outStart + offset
            let target = outLines[outIdx].content
            let limit = min(origEnd, origCursor + maxLookahead)
            var found: Int? = nil
            var scan = origCursor
            while scan < limit {
                if origLines[scan].content == target {
                    found = scan
                    break
                }
                scan += 1
            }
            if let match = found {
                matchedOrigIndex[outIdx] = match
                origCursor = match + 1
            }
        }
    }

    private static func nearestMatchedLineBreak(
        around index: Int,
        matchedOrigIndex: [Int?],
        origLines: [OriginalLine]
    ) -> String? {
        var back = index - 1
        while back >= 0 {
            if let origIdx = matchedOrigIndex[back], !origLines[origIdx].lineBreak.isEmpty {
                return origLines[origIdx].lineBreak
            }
            back -= 1
        }
        var forward = index + 1
        while forward < matchedOrigIndex.count {
            if let origIdx = matchedOrigIndex[forward], !origLines[origIdx].lineBreak.isEmpty {
                return origLines[origIdx].lineBreak
            }
            forward += 1
        }
        return nil
    }

    private static func splitLines(_ text: String) -> [OriginalLine] {
        var lines: [OriginalLine] = []
        let utf8 = text.utf8
        var cursor = utf8.startIndex

        while cursor < utf8.endIndex {
            let lineStart = cursor
            while cursor < utf8.endIndex {
                let byte = utf8[cursor]
                if byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") {
                    break
                }
                cursor = utf8.index(after: cursor)
            }
            let content = String(utf8[lineStart..<cursor]) ?? ""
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
            lines.append(OriginalLine(content: content, lineBreak: lineBreak))
        }
        return lines
    }
}
