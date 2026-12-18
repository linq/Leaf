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
                output += serializeDirtyBlock(at: index, in: blocks)
            }
        }
        output += trailingTrivia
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

    func serializeDirtyBlock(at index: Int, in blocks: [StoredBlock]) -> String {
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
        case .rawMarkdown:
            return block.plainText
        }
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

    private func serializeRuns(_ runs: [InlineRun]) -> String {
        var result = ""
        for run in runs {
            var piece = run.text
            if run.style.contains(.code) {
                piece = "`\(piece)`"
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
            if let destination = run.linkDestination {
                piece = "[\(piece)](\(destination))"
            }
            result += piece
        }
        return result
    }
}
