import Foundation

internal extension Array where Element == InlineRun {
    var utf16Length: Int {
        reduce(0) { $0 + ($1.text as NSString).length }
    }

    mutating func appendMerged(_ run: InlineRun) {
        guard !run.text.isEmpty else { return }
        if var last = self.last, last.style == run.style, last.linkDestination == run.linkDestination {
            last.text += run.text
            self[count - 1] = last
        } else {
            append(run)
        }
    }

    func styleAtInsertion(utf16Offset: Int, isReplacingRange: Bool = false) -> TypingStyle {
        var cursor = 0
        for run in self {
            let len = (run.text as NSString).length
            let runStart = cursor
            let runEnd = cursor + len
            cursor = runEnd

            if utf16Offset < runEnd {
                if !isReplacingRange && utf16Offset == runStart && runStart == 0 {
                    if run.style.contains(.code) || run.style.contains(.htmlComment) || run.linkDestination != nil {
                        return .plain
                    }
                }
                return TypingStyle(style: run.style, linkDestination: run.linkDestination)
            }
            if utf16Offset == runEnd {
                if !isReplacingRange && (run.style.contains(.code) || run.style.contains(.htmlComment) || run.linkDestination != nil) {
                    return .plain
                }
                return TypingStyle(style: run.style, linkDestination: run.linkDestination)
            }
        }
        return .plain
    }

    func inlineLink(at utf16Offset: Int, blockID: BlockID, includeTrailingEdge: Bool = true) -> InlineLink? {
        var links: [InlineLink] = []
        var cursor = 0
        var activeStart: Int? = nil
        var activeDest: String? = nil
        var activeText = ""

        for run in self {
            let len = (run.text as NSString).length
            let runStart = cursor
            let runEnd = cursor + len
            cursor = runEnd

            if let dest = run.linkDestination, len > 0 {
                if activeDest == dest {
                    activeText += run.text
                } else {
                    if let start = activeStart, let prevDest = activeDest {
                        links.append(InlineLink(blockID: blockID, utf16Range: start..<runStart, text: activeText, destination: prevDest))
                    }
                    activeStart = runStart
                    activeDest = dest
                    activeText = run.text
                }
            } else {
                if let start = activeStart, let prevDest = activeDest {
                    links.append(InlineLink(blockID: blockID, utf16Range: start..<runStart, text: activeText, destination: prevDest))
                    activeStart = nil
                    activeDest = nil
                    activeText = ""
                }
            }
        }
        if let start = activeStart, let prevDest = activeDest {
            links.append(InlineLink(blockID: blockID, utf16Range: start..<cursor, text: activeText, destination: prevDest))
        }

        if let exact = links.first(where: { utf16Offset >= $0.utf16Range.lowerBound && utf16Offset < $0.utf16Range.upperBound }) {
            return exact
        }
        if includeTrailingEdge,
           let trailing = links.first(where: { utf16Offset == $0.utf16Range.upperBound }) {
            return trailing
        }
        return nil
    }

    func sliced(utf16Start: Int, utf16End: Int) -> [InlineRun] {
        guard utf16Start < utf16End else { return [] }
        var result: [InlineRun] = []
        var cursor = 0
        for run in self {
            let nsText = run.text as NSString
            let len = nsText.length
            let runStart = cursor
            let runEnd = cursor + len
            cursor = runEnd

            let overlapStart = Swift.max(utf16Start, runStart)
            let overlapEnd = Swift.min(utf16End, runEnd)
            guard overlapStart < overlapEnd else { continue }

            let localRange = NSRange(location: overlapStart - runStart, length: overlapEnd - overlapStart)
            let sub = nsText.substring(with: localRange)
            result.appendMerged(InlineRun(text: sub, style: run.style, linkDestination: run.linkDestination))
        }
        return result
    }
}
