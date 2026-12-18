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

    func styleAtInsertion(utf16Offset: Int) -> (style: InlineStyle, link: String?) {
        var cursor = 0
        for run in self {
            let len = (run.text as NSString).length
            if utf16Offset <= cursor + len {
                return (run.style, run.linkDestination)
            }
            cursor += len
        }
        if let last {
            return (last.style, last.linkDestination)
        }
        return ([], nil)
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
