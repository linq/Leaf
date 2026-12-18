import Foundation

/// Primary deep-module seam for Leaf's editing engine.
/// Encapsulates Markdown parsing, Block AST mutations, Flow Segment projection,
/// Document Selection, and Dirty-Block serialization behind a narrow public interface.
public final class EditorSession {
    private struct NormalizedBlockRange {
        let startIndex: Int
        let startOffset: Int
        let endIndex: Int
        let endOffset: Int
    }

    public let assetStore: any AssetStore
    public private(set) var documentURL: URL?
    public private(set) var mode: EditorMode = .rendered
    public private(set) var selection: DocumentSelection?

    private let parser: any MarkdownParsing
    private let serializer = DirtyBlockSerializer()
    private var storedBlocks: [StoredBlock] = []
    private var trailingTrivia: String = ""
    private var lineEnding: String = "\n"
    private var hasStructuralChanges: Bool = false
    private let primaryFlowSegmentID = UUID()

    public init(
        assetStore: any AssetStore = InMemoryAssetStore(),
        documentURL: URL? = nil
    ) {
        self.assetStore = assetStore
        self.documentURL = documentURL
        self.parser = SwiftMarkdownParser()
        load(markdown: "", documentURL: documentURL)
    }

    internal init(
        assetStore: any AssetStore,
        documentURL: URL?,
        parser: any MarkdownParsing
    ) {
        self.assetStore = assetStore
        self.documentURL = documentURL
        self.parser = parser
        load(markdown: "", documentURL: documentURL)
    }

    // MARK: - Observable State

    public var blocks: [Block] {
        storedBlocks.map(\.block)
    }

    public var hasDirtyBlocks: Bool {
        hasStructuralChanges || storedBlocks.contains { $0.block.isDirty }
    }

    public var canvasProjection: CanvasProjection {
        CanvasProjection(items: [
            .flowSegment(FlowSegment(id: primaryFlowSegmentID, blocks: blocks))
        ])
    }

    // MARK: - Document Lifecycle

    public func load(markdown: String, documentURL: URL? = nil) {
        if let documentURL {
            self.documentURL = documentURL
        }
        let parsed = parser.parse(markdown)
        self.storedBlocks = parsed.blocks
        self.trailingTrivia = parsed.trailingTrivia
        self.lineEnding = parsed.lineEnding
        self.hasStructuralChanges = false
        if let firstBlock = storedBlocks.first?.block {
            self.selection = .collapsed(at: DocumentPosition(blockID: firstBlock.id, utf16Offset: 0))
        } else {
            self.selection = nil
        }
    }

    public func serializeMarkdown() -> String {
        serializer.serialize(
            blocks: storedBlocks,
            trailingTrivia: trailingTrivia,
            lineEnding: lineEnding
        )
    }

    public func markSaved(documentURL: URL? = nil) {
        if let documentURL {
            self.documentURL = documentURL
        }
        let canonicalSeparator = lineEnding + lineEnding
        for index in storedBlocks.indices {
            if index > 0, storedBlocks[index].separatorBefore == nil {
                storedBlocks[index].separatorBefore = canonicalSeparator
            }
            if storedBlocks[index].block.isDirty {
                storedBlocks[index].rawMarkdown = serializer.serializeDirtyBlock(storedBlocks[index].block)
                storedBlocks[index].block.isDirty = false
            }
        }
        hasStructuralChanges = false
    }

    // MARK: - Selection & Editing

    public func setSelection(_ selection: DocumentSelection?) {
        self.selection = selection
    }

    @discardableResult
    public func replaceText(in selection: DocumentSelection, with replacement: String) -> DocumentPosition {
        guard let range = normalizedRange(for: selection) else {
            return selection.focus
        }

        let normalizedReplacement = replacement.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalizedReplacement.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        let prefixRuns = storedBlocks[range.startIndex].block.runs.sliced(utf16Start: 0, utf16End: range.startOffset)
        let endRuns = storedBlocks[range.endIndex].block.runs
        let suffixRuns = endRuns.sliced(utf16Start: range.endOffset, utf16End: endRuns.utf16Length)
        let insertionStyle = storedBlocks[range.startIndex].block.runs.styleAtInsertion(utf16Offset: range.startOffset)

        if lines.count == 1 {
            var mergedRuns = prefixRuns
            mergedRuns.appendMerged(InlineRun(text: lines[0], style: insertionStyle.style, linkDestination: insertionStyle.link))
            for run in suffixRuns {
                mergedRuns.appendMerged(run)
            }
            storedBlocks[range.startIndex].markDirty(runs: mergedRuns)

            if range.endIndex > range.startIndex {
                storedBlocks.removeSubrange((range.startIndex + 1)...range.endIndex)
                hasStructuralChanges = true
            }

            let newOffset = range.startOffset + (lines[0] as NSString).length
            let caret = DocumentPosition(blockID: storedBlocks[range.startIndex].block.id, utf16Offset: newOffset)
            self.selection = .collapsed(at: caret)
            return caret
        } else {
            var firstRuns = prefixRuns
            firstRuns.appendMerged(InlineRun(text: lines[0], style: insertionStyle.style, linkDestination: insertionStyle.link))
            storedBlocks[range.startIndex].markDirty(runs: firstRuns)

            if range.endIndex > range.startIndex {
                storedBlocks.removeSubrange((range.startIndex + 1)...range.endIndex)
            }

            var inserted: [StoredBlock] = []
            for lineIdx in 1..<lines.count {
                let isLast = lineIdx == lines.count - 1
                var runs: [InlineRun] = []
                if !lines[lineIdx].isEmpty {
                    runs.appendMerged(InlineRun(text: lines[lineIdx]))
                }
                if isLast {
                    for run in suffixRuns {
                        runs.appendMerged(run)
                    }
                }
                if runs.isEmpty {
                    runs = [InlineRun(text: "")]
                }
                inserted.append(
                    StoredBlock(
                        block: Block(kind: .paragraph, runs: runs, isDirty: true),
                        rawMarkdown: nil,
                        separatorBefore: nil
                    )
                )
            }

            storedBlocks.insert(contentsOf: inserted, at: range.startIndex + 1)
            hasStructuralChanges = true
            let lastInserted = inserted[inserted.count - 1]
            let caret = DocumentPosition(
                blockID: lastInserted.block.id,
                utf16Offset: (lines[lines.count - 1] as NSString).length
            )
            self.selection = .collapsed(at: caret)
            return caret
        }
    }

    @discardableResult
    public func insertParagraphBreak(at position: DocumentPosition) -> DocumentPosition {
        guard let index = blockIndex(for: position.blockID) else {
            return position
        }

        let blockLen = storedBlocks[index].block.runs.utf16Length
        let clampedOffset = max(0, min(position.utf16Offset, blockLen))

        if clampedOffset == blockLen {
            let newBlock = StoredBlock(
                block: Block(kind: .paragraph, runs: [InlineRun(text: "")], isDirty: true),
                rawMarkdown: nil,
                separatorBefore: nil
            )
            storedBlocks.insert(newBlock, at: index + 1)
            hasStructuralChanges = true
            let caret = DocumentPosition(blockID: newBlock.block.id, utf16Offset: 0)
            self.selection = .collapsed(at: caret)
            return caret
        }

        if clampedOffset == 0 {
            let originalSeparator = storedBlocks[index].separatorBefore
            let newBlock = StoredBlock(
                block: Block(kind: .paragraph, runs: [InlineRun(text: "")], isDirty: true),
                rawMarkdown: nil,
                separatorBefore: index == 0 ? originalSeparator : nil
            )
            if index == 0 {
                storedBlocks[index].separatorBefore = nil
            }
            storedBlocks.insert(newBlock, at: index)
            hasStructuralChanges = true
            let caret = DocumentPosition(blockID: storedBlocks[index + 1].block.id, utf16Offset: 0)
            self.selection = .collapsed(at: caret)
            return caret
        }

        let prefixRuns = storedBlocks[index].block.runs.sliced(utf16Start: 0, utf16End: clampedOffset)
        let suffixRuns = storedBlocks[index].block.runs.sliced(utf16Start: clampedOffset, utf16End: blockLen)

        storedBlocks[index].markDirty(runs: prefixRuns)

        let newBlock = StoredBlock(
            block: Block(
                kind: .paragraph,
                runs: suffixRuns.isEmpty ? [InlineRun(text: "")] : suffixRuns,
                isDirty: true
            ),
            rawMarkdown: nil,
            separatorBefore: nil
        )
        storedBlocks.insert(newBlock, at: index + 1)
        hasStructuralChanges = true

        let caret = DocumentPosition(blockID: newBlock.block.id, utf16Offset: 0)
        self.selection = .collapsed(at: caret)
        return caret
    }

    @discardableResult
    public func deleteBackward(at position: DocumentPosition) -> DocumentPosition {
        guard let index = blockIndex(for: position.blockID) else {
            return position
        }

        let plainText = storedBlocks[index].block.plainText as NSString
        let clampedOffset = max(0, min(position.utf16Offset, plainText.length))

        if clampedOffset > 0 {
            let composedRange = plainText.rangeOfComposedCharacterSequence(at: clampedOffset - 1)
            let deleteSelection = DocumentSelection(
                anchor: DocumentPosition(blockID: position.blockID, utf16Offset: composedRange.location),
                focus: DocumentPosition(blockID: position.blockID, utf16Offset: clampedOffset)
            )
            return replaceText(in: deleteSelection, with: "")
        }

        guard index > 0 else {
            let caret = DocumentPosition(blockID: position.blockID, utf16Offset: 0)
            self.selection = .collapsed(at: caret)
            return caret
        }

        let previousIndex = index - 1
        let previousLen = storedBlocks[previousIndex].block.runs.utf16Length
        let trailingRuns = storedBlocks[index].block.runs
        let hasTrailingContent = trailingRuns.contains { !$0.text.isEmpty }

        if hasTrailingContent {
            var merged = storedBlocks[previousIndex].block.runs
            if merged.count == 1 && merged[0].text.isEmpty {
                merged = []
            }
            for run in trailingRuns {
                merged.appendMerged(run)
            }
            storedBlocks[previousIndex].markDirty(runs: merged)
        }

        storedBlocks.remove(at: index)
        hasStructuralChanges = true
        let caret = DocumentPosition(blockID: storedBlocks[previousIndex].block.id, utf16Offset: previousLen)
        self.selection = .collapsed(at: caret)
        return caret
    }

    // MARK: - Helpers

    private func blockIndex(for blockID: BlockID) -> Int? {
        storedBlocks.firstIndex { $0.block.id == blockID }
    }

    private func normalizedRange(for selection: DocumentSelection) -> NormalizedBlockRange? {
        guard let anchorIdx = blockIndex(for: selection.anchor.blockID),
              let focusIdx = blockIndex(for: selection.focus.blockID) else {
            return nil
        }

        let anchorLen = storedBlocks[anchorIdx].block.runs.utf16Length
        let focusLen = storedBlocks[focusIdx].block.runs.utf16Length
        let clampedAnchor = max(0, min(selection.anchor.utf16Offset, anchorLen))
        let clampedFocus = max(0, min(selection.focus.utf16Offset, focusLen))

        if anchorIdx < focusIdx || (anchorIdx == focusIdx && clampedAnchor <= clampedFocus) {
            return NormalizedBlockRange(
                startIndex: anchorIdx,
                startOffset: clampedAnchor,
                endIndex: focusIdx,
                endOffset: clampedFocus
            )
        } else {
            return NormalizedBlockRange(
                startIndex: focusIdx,
                startOffset: clampedFocus,
                endIndex: anchorIdx,
                endOffset: clampedAnchor
            )
        }
    }
}
