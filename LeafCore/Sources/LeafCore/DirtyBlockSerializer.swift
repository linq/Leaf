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

        let canonicalSeparator = lineEnding + lineEnding
        var output = ""
        for (index, stored) in blocks.enumerated() {
            if index == 0 {
                output += stored.separatorBefore ?? ""
            } else {
                output += stored.separatorBefore ?? canonicalSeparator
            }

            if !stored.block.isDirty, let raw = stored.rawMarkdown {
                output += raw
            } else {
                output += serializeDirtyBlock(stored.block)
            }
        }
        output += trailingTrivia
        return output
    }

    func serializeDirtyBlock(_ block: Block) -> String {
        switch block.kind {
        case .paragraph:
            return serializeRuns(block.runs)
        case .heading(let level):
            let clamped = max(1, min(6, level))
            let prefix = String(repeating: "#", count: clamped)
            let content = serializeRuns(block.runs)
            return content.isEmpty ? prefix : "\(prefix) \(content)"
        case .rawMarkdown:
            return block.plainText
        }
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
