import Foundation

/// Primary deep-module seam for Leaf's editing engine.
/// Encapsulates Markdown parsing, Block AST mutations, Flow Segment projection,
/// Document Selection, IME composing gating, and Dirty-Block serialization behind a narrow public interface.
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
    public private(set) var isComposing: Bool = false

    private let parser: any MarkdownParsing
    private let serializer = DirtyBlockSerializer()
    private var storedBlocks: [StoredBlock] = []
    private var trailingTrivia: String = ""
    private var lineEnding: String = "\n"
    private struct PendingTypingStyle {
        let style: TypingStyle
        let position: DocumentPosition
    }

    private var hasStructuralChanges: Bool = false
    private let primaryFlowSegmentID = UUID()
    private var pendingTypingStyle: PendingTypingStyle?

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

    public var currentTypingStyle: TypingStyle {
        guard let selection else { return .plain }
        if selection.isCollapsed,
           let pending = pendingTypingStyle,
           pending.position == selection.focus {
            return pending.style
        }
        guard let index = blockIndex(for: selection.focus.blockID) else {
            return .plain
        }
        return storedBlocks[index].block.runs.styleAtInsertion(
            utf16Offset: selection.focus.utf16Offset,
            isReplacingRange: !selection.isCollapsed
        )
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
        self.isComposing = false
        pendingTypingStyle = nil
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
        for index in storedBlocks.indices {
            if index > 0, storedBlocks[index].separatorBefore == nil {
                storedBlocks[index].separatorBefore = serializer.canonicalSeparator(
                    between: storedBlocks[index - 1].block.kind,
                    and: storedBlocks[index].block.kind,
                    lineEnding: lineEnding
                )
            }
            if storedBlocks[index].block.isDirty {
                storedBlocks[index].rawMarkdown = serializer.serializeDirtyBlock(at: index, in: storedBlocks)
                storedBlocks[index].block.isDirty = false
            }
        }
        hasStructuralChanges = false
    }

    // MARK: - Selection, IME State & Editing

    public func setSelection(_ selection: DocumentSelection?) {
        self.selection = selection
        if let selection, selection.isCollapsed, selection.focus == pendingTypingStyle?.position {
            return
        }
        pendingTypingStyle = nil
    }

    public func setComposing(_ composing: Bool) {
        self.isComposing = composing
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
        let insertionStyle: TypingStyle
        if selection.isCollapsed,
           let pending = pendingTypingStyle,
           pending.position == selection.focus {
            insertionStyle = pending.style
        } else {
            insertionStyle = storedBlocks[range.startIndex].block.runs.styleAtInsertion(
                utf16Offset: range.startOffset,
                isReplacingRange: !selection.isCollapsed
            )
        }
        pendingTypingStyle = nil

        if lines.count == 1 {
            var mergedRuns = prefixRuns
            mergedRuns.appendMerged(
                InlineRun(
                    text: lines[0],
                    style: insertionStyle.style,
                    linkDestination: insertionStyle.linkDestination
                )
            )
            for run in suffixRuns {
                mergedRuns.appendMerged(run)
            }
            storedBlocks[range.startIndex].markDirty(runs: mergedRuns)

            if range.endIndex > range.startIndex {
                storedBlocks.removeSubrange((range.startIndex + 1)...range.endIndex)
                hasStructuralChanges = true
            }

            var newOffset = range.startOffset + (lines[0] as NSString).length
            var inlineEditStart = range.startOffset
            var resetTypingStyleToPlain = false
            if !lines[0].isEmpty {
                let offsetBeforeBlockRules = newOffset
                applyBlockInputRules(
                    at: range.startIndex,
                    editStartOffset: range.startOffset,
                    caretOffset: &newOffset
                )
                let removedPrefix = max(0, offsetBeforeBlockRules - newOffset)
                inlineEditStart = max(0, inlineEditStart - removedPrefix)
                resetTypingStyleToPlain = applyInlineInputRules(
                    at: range.startIndex,
                    editStartOffset: inlineEditStart,
                    caretOffset: &newOffset
                )
            }

            let caret = DocumentPosition(blockID: storedBlocks[range.startIndex].block.id, utf16Offset: newOffset)
            if resetTypingStyleToPlain {
                pendingTypingStyle = PendingTypingStyle(style: .plain, position: caret)
            }
            self.selection = .collapsed(at: caret)
            return caret
        } else {
            var firstRuns = prefixRuns
            firstRuns.appendMerged(
                InlineRun(
                    text: lines[0],
                    style: insertionStyle.style,
                    linkDestination: insertionStyle.linkDestination
                )
            )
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

            var firstOffset = range.startOffset + (lines[0] as NSString).length
            if !lines[0].isEmpty {
                let before = firstOffset
                applyBlockInputRules(
                    at: range.startIndex,
                    editStartOffset: range.startOffset,
                    caretOffset: &firstOffset
                )
                let removed = max(0, before - firstOffset)
                _ = applyInlineInputRules(
                    at: range.startIndex,
                    editStartOffset: max(0, range.startOffset - removed),
                    caretOffset: &firstOffset
                )
            }

            let lastInsertedIndex = range.startIndex + inserted.count
            var lastCaretOffset = (lines[lines.count - 1] as NSString).length
            var resetLastTypingStyleToPlain = false
            for idx in (range.startIndex + 1)...lastInsertedIndex {
                if idx == lastInsertedIndex {
                    applyBlockInputRules(at: idx, editStartOffset: 0, caretOffset: &lastCaretOffset)
                    if !lines[lines.count - 1].isEmpty {
                        resetLastTypingStyleToPlain = applyInlineInputRules(
                            at: idx,
                            editStartOffset: 0,
                            caretOffset: &lastCaretOffset
                        )
                    }
                } else {
                    var tempOffset = storedBlocks[idx].block.runs.utf16Length
                    applyBlockInputRules(at: idx, editStartOffset: 0, caretOffset: &tempOffset)
                    _ = applyInlineInputRules(at: idx, editStartOffset: 0, caretOffset: &tempOffset)
                }
            }

            let caret = DocumentPosition(
                blockID: storedBlocks[lastInsertedIndex].block.id,
                utf16Offset: lastCaretOffset
            )
            if resetLastTypingStyleToPlain {
                pendingTypingStyle = PendingTypingStyle(style: .plain, position: caret)
            }
            self.selection = .collapsed(at: caret)
            return caret
        }
    }

    @discardableResult
    public func insertParagraphBreak(at position: DocumentPosition) -> DocumentPosition {
        guard let index = blockIndex(for: position.blockID) else {
            return position
        }
        pendingTypingStyle = nil

        let currentStored = storedBlocks[index]
        let currentKind = currentStored.block.kind
        let blockLen = currentStored.block.runs.utf16Length
        let clampedOffset = max(0, min(position.utf16Offset, blockLen))

        // Pressing Enter on an empty blockquote or list item exits back to a plain paragraph.
        if blockLen == 0 {
            switch currentKind {
            case .blockquote, .listItem:
                storedBlocks[index].markDirty(kind: .paragraph)
                resetBoundarySeparatorsIfNeeded(at: index, oldKind: currentKind, newKind: .paragraph)
                if case .listItem(.ordered, let oldDepth) = currentKind {
                    renumberOrderedRun(atDepth: oldDepth, startingAfter: index)
                }
                hasStructuralChanges = true
                let caret = DocumentPosition(blockID: storedBlocks[index].block.id, utf16Offset: 0)
                self.selection = .collapsed(at: caret)
                return caret
            case .paragraph, .heading, .rawMarkdown:
                break
            }
        }

        let continuationKind = continuationKindAfter(currentKind)
        let inheritedFormatting = currentStored.listFormatting

        if clampedOffset == blockLen {
            let newBlock = StoredBlock(
                block: Block(kind: continuationKind, runs: [InlineRun(text: "")], isDirty: true),
                rawMarkdown: nil,
                separatorBefore: nil,
                listFormatting: inheritedFormatting
            )
            storedBlocks.insert(newBlock, at: index + 1)
            renumberFollowingOrderedSiblings(after: index + 1)
            hasStructuralChanges = true
            let caret = DocumentPosition(blockID: newBlock.block.id, utf16Offset: 0)
            self.selection = .collapsed(at: caret)
            return caret
        }

        if clampedOffset == 0 {
            let originalSeparator = storedBlocks[index].separatorBefore
            let insertedKind = leadingInsertedKind(before: currentKind)
            let newBlock = StoredBlock(
                block: Block(kind: insertedKind, runs: [InlineRun(text: "")], isDirty: true),
                rawMarkdown: nil,
                separatorBefore: originalSeparator,
                listFormatting: inheritedFormatting
            )
            storedBlocks[index].separatorBefore = nil
            storedBlocks.insert(newBlock, at: index)
            renumberFollowingOrderedSiblings(after: index)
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
                kind: continuationKind,
                runs: suffixRuns.isEmpty ? [InlineRun(text: "")] : suffixRuns,
                isDirty: true
            ),
            rawMarkdown: nil,
            separatorBefore: nil,
            listFormatting: inheritedFormatting
        )
        storedBlocks.insert(newBlock, at: index + 1)
        renumberFollowingOrderedSiblings(after: index + 1)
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
        pendingTypingStyle = nil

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

        // At offset 0, downgrade or exit structured blocks before merging across blocks.
        let currentKind = storedBlocks[index].block.kind
        let downgradedKind: BlockKind?
        switch currentKind {
        case .heading:
            downgradedKind = .paragraph
        case .blockquote(let depth):
            downgradedKind = depth > 1 ? .blockquote(depth: depth - 1) : .paragraph
        case .listItem(_, let depth):
            if depth > 0 {
                adjustListDepth(at: index, to: depth - 1)
                let caret = DocumentPosition(blockID: position.blockID, utf16Offset: 0)
                self.selection = .collapsed(at: caret)
                return caret
            }
            downgradedKind = .paragraph
        case .paragraph, .rawMarkdown:
            downgradedKind = nil
        }

        if let nextKind = downgradedKind {
            storedBlocks[index].markDirty(kind: nextKind)
            resetBoundarySeparatorsIfNeeded(at: index, oldKind: currentKind, newKind: nextKind)
            if case .listItem(.ordered, let oldDepth) = currentKind {
                renumberOrderedRun(atDepth: oldDepth, startingAfter: index)
            }
            hasStructuralChanges = true
            let caret = DocumentPosition(blockID: position.blockID, utf16Offset: 0)
            self.selection = .collapsed(at: caret)
            return caret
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

    @discardableResult
    public func indentBlock(at blockID: BlockID) -> Bool {
        guard let index = blockIndex(for: blockID),
              case .listItem(_, let depth) = storedBlocks[index].block.kind else {
            return false
        }
        let maxDepth = 6
        let maxAllowedDepth = min(maxDepth, maxIndentDepth(forListItemAt: index))
        guard depth < maxAllowedDepth else { return true }
        adjustListDepth(at: index, to: depth + 1)
        return true
    }

    @discardableResult
    public func outdentBlock(at blockID: BlockID) -> Bool {
        guard let index = blockIndex(for: blockID),
              case .listItem(_, let depth) = storedBlocks[index].block.kind else {
            return false
        }
        guard depth > 0 else { return true }
        adjustListDepth(at: index, to: depth - 1)
        return true
    }

    @discardableResult
    public func toggleTaskItem(at blockID: BlockID) -> Bool {
        guard let index = blockIndex(for: blockID),
              case .listItem(let kind, let depth) = storedBlocks[index].block.kind,
              case .task(let checked) = kind else {
            return false
        }
        storedBlocks[index].markDirty(kind: .listItem(kind: .task(checked: !checked), depth: depth))
        return true
    }

    // MARK: - Link Inspection & Editing

    public func link(at position: DocumentPosition, includeTrailingEdge: Bool = true) -> InlineLink? {
        guard mode == .rendered,
              let index = blockIndex(for: position.blockID),
              storedBlocks[index].block.kind != .rawMarkdown else {
            return nil
        }
        return storedBlocks[index].block.runs.inlineLink(
            at: position.utf16Offset,
            blockID: position.blockID,
            includeTrailingEdge: includeTrailingEdge
        )
    }

    public func link(in selection: DocumentSelection) -> InlineLink? {
        guard mode == .rendered,
              let range = normalizedRange(for: selection),
              range.startIndex == range.endIndex,
              storedBlocks[range.startIndex].block.kind != .rawMarkdown else {
            return nil
        }
        let blockID = storedBlocks[range.startIndex].block.id
        if range.startOffset == range.endOffset {
            return link(at: DocumentPosition(blockID: blockID, utf16Offset: range.startOffset), includeTrailingEdge: true)
        }
        guard let startLink = link(at: DocumentPosition(blockID: blockID, utf16Offset: range.startOffset), includeTrailingEdge: false),
              let endLink = link(at: DocumentPosition(blockID: blockID, utf16Offset: range.endOffset), includeTrailingEdge: true),
              startLink == endLink else {
            return nil
        }
        return startLink
    }

    public func plainText(in selection: DocumentSelection) -> String {
        guard let range = normalizedRange(for: selection) else { return "" }
        if range.startIndex == range.endIndex {
            let runs = storedBlocks[range.startIndex].block.runs
            return runs.sliced(utf16Start: range.startOffset, utf16End: range.endOffset).map(\.text).joined()
        }
        var parts: [String] = []
        for idx in range.startIndex...range.endIndex {
            let runs = storedBlocks[idx].block.runs
            let len = runs.utf16Length
            let start = (idx == range.startIndex) ? range.startOffset : 0
            let end = (idx == range.endIndex) ? range.endOffset : len
            parts.append(runs.sliced(utf16Start: start, utf16End: end).map(\.text).joined())
        }
        return parts.joined(separator: "\n")
    }

    @discardableResult
    public func setLink(
        in selection: DocumentSelection,
        text: String,
        destination: String
    ) -> DocumentPosition {
        guard let range = normalizedRange(for: selection),
              range.startIndex == range.endIndex,
              storedBlocks[range.startIndex].block.kind != .rawMarkdown else {
            return selection.focus
        }

        let trimmedDestination = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDestination.isEmpty else {
            return removeLink(in: selection)
        }

        let blockRuns = storedBlocks[range.startIndex].block.runs
        let totalLen = blockRuns.utf16Length
        let prefixRuns = blockRuns.sliced(utf16Start: 0, utf16End: range.startOffset)
        let targetRuns = blockRuns.sliced(utf16Start: range.startOffset, utf16End: range.endOffset)
        let suffixRuns = blockRuns.sliced(utf16Start: range.endOffset, utf16End: totalLen)

        let existingText = targetRuns.map(\.text).joined()
        let resolvedText = text.isEmpty ? trimmedDestination : text

        let replacementRuns: [InlineRun]
        if existingText == resolvedText && !targetRuns.isEmpty {
            replacementRuns = targetRuns.map { run in
                InlineRun(text: run.text, style: run.style, linkDestination: trimmedDestination)
            }
        } else {
            let uniformStyle: InlineStyle
            if let first = targetRuns.first,
               targetRuns.allSatisfy({ $0.style == first.style }) {
                uniformStyle = first.style
            } else {
                uniformStyle = []
            }
            replacementRuns = [
                InlineRun(text: resolvedText, style: uniformStyle, linkDestination: trimmedDestination)
            ]
        }

        var merged = prefixRuns
        for run in replacementRuns {
            merged.appendMerged(run)
        }
        for run in suffixRuns {
            merged.appendMerged(run)
        }
        storedBlocks[range.startIndex].markDirty(runs: merged)

        let newOffset = range.startOffset + (resolvedText as NSString).length
        let caret = DocumentPosition(blockID: storedBlocks[range.startIndex].block.id, utf16Offset: newOffset)
        pendingTypingStyle = PendingTypingStyle(style: .plain, position: caret)
        self.selection = .collapsed(at: caret)
        return caret
    }

    @discardableResult
    public func removeLink(in selection: DocumentSelection) -> DocumentPosition {
        guard let range = normalizedRange(for: selection),
              range.startIndex == range.endIndex,
              storedBlocks[range.startIndex].block.kind != .rawMarkdown else {
            return selection.focus
        }

        let blockID = storedBlocks[range.startIndex].block.id
        let startOffset: Int
        let endOffset: Int
        if range.startOffset == range.endOffset,
           let expanded = link(at: DocumentPosition(blockID: blockID, utf16Offset: range.startOffset)) {
            startOffset = expanded.utf16Range.lowerBound
            endOffset = expanded.utf16Range.upperBound
        } else {
            startOffset = range.startOffset
            endOffset = range.endOffset
        }

        let blockRuns = storedBlocks[range.startIndex].block.runs
        let totalLen = blockRuns.utf16Length
        let targetRuns = blockRuns.sliced(utf16Start: startOffset, utf16End: endOffset)
        guard targetRuns.contains(where: { $0.linkDestination != nil }) else {
            let caret = DocumentPosition(blockID: blockID, utf16Offset: endOffset)
            self.selection = .collapsed(at: caret)
            return caret
        }

        var merged = blockRuns.sliced(utf16Start: 0, utf16End: startOffset)
        for run in targetRuns {
            merged.appendMerged(InlineRun(text: run.text, style: run.style, linkDestination: nil))
        }
        for run in blockRuns.sliced(utf16Start: endOffset, utf16End: totalLen) {
            merged.appendMerged(run)
        }
        storedBlocks[range.startIndex].markDirty(runs: merged)

        pendingTypingStyle = nil
        let caret = DocumentPosition(blockID: blockID, utf16Offset: endOffset)
        self.selection = .collapsed(at: caret)
        return caret
    }

    // MARK: - Helpers

    private func applyInlineInputRules(
        at blockIndex: Int,
        editStartOffset: Int,
        caretOffset: inout Int
    ) -> Bool {
        guard mode == .rendered && !isComposing else { return false }
        guard storedBlocks[blockIndex].block.kind != .rawMarkdown else { return false }
        guard let outcome = InlineInputRuleEngine.apply(
            to: storedBlocks[blockIndex].block.runs,
            editStartOffset: editStartOffset,
            caretOffset: caretOffset
        ) else {
            return false
        }
        storedBlocks[blockIndex].markDirty(runs: outcome.runs)
        caretOffset = outcome.caretOffset
        return outcome.triggeredAtCaret
    }

    private func maxIndentDepth(forListItemAt index: Int) -> Int {
        guard index > 0, case .listItem(_, let previousDepth) = storedBlocks[index - 1].block.kind else {
            return 0
        }
        return previousDepth + 1
    }

    private func adjustListDepth(at index: Int, to targetDepth: Int) {
        guard case .listItem(let oldListKind, let oldDepth) = storedBlocks[index].block.kind else {
            return
        }
        let adjustedKind: ListItemKind
        if case .ordered = oldListKind {
            adjustedKind = .ordered(number: nextOrderedNumber(forDepth: targetDepth, beforeIndex: index))
        } else {
            adjustedKind = oldListKind
        }
        storedBlocks[index].markDirty(kind: .listItem(kind: adjustedKind, depth: targetDepth))
        hasStructuralChanges = true

        if case .ordered = oldListKind {
            renumberOrderedRun(atDepth: oldDepth, startingAfter: index)
            renumberFollowingOrderedSiblings(after: index)
        }
    }

    private func applyBlockInputRules(
        at blockIndex: Int,
        editStartOffset: Int,
        caretOffset: inout Int
    ) {
        guard mode == .rendered && !isComposing else { return }
        var effectiveEditStart = editStartOffset

        while true {
            let current = storedBlocks[blockIndex]
            let text = current.block.plainText
            guard let match = BlockInputRuleMatcher.match(
                text: text,
                currentKind: current.block.kind,
                currentFormatting: current.listFormatting
            ), effectiveEditStart < match.prefixUTF16Length else {
                break
            }

            let oldKind = current.block.kind
            let totalLen = current.block.runs.utf16Length
            let remainingRuns = current.block.runs.sliced(
                utf16Start: match.prefixUTF16Length,
                utf16End: totalLen
            )
            storedBlocks[blockIndex].markDirty(kind: match.newKind, runs: remainingRuns)
            if let formatting = match.listFormatting {
                storedBlocks[blockIndex].listFormatting = formatting
            }
            resetBoundarySeparatorsIfNeeded(at: blockIndex, oldKind: oldKind, newKind: match.newKind)

            caretOffset = max(0, caretOffset - match.prefixUTF16Length)
            effectiveEditStart = max(0, effectiveEditStart - match.prefixUTF16Length)
            hasStructuralChanges = true
        }
    }

    private func resetBoundarySeparatorsIfNeeded(at index: Int, oldKind: BlockKind, newKind: BlockKind) {
        let familyChanged = blockFamily(oldKind) != blockFamily(newKind)
        let blockquoteDepthChanged: Bool
        if case .blockquote(let d1) = oldKind, case .blockquote(let d2) = newKind, d1 != d2 {
            blockquoteDepthChanged = true
        } else {
            blockquoteDepthChanged = false
        }

        guard familyChanged || blockquoteDepthChanged else { return }
        if index > 0 {
            storedBlocks[index].separatorBefore = nil
        }
        if index + 1 < storedBlocks.count {
            let nextKind = storedBlocks[index + 1].block.kind
            if blockquoteDepthChanged && blockFamily(nextKind) == .blockquote {
                storedBlocks[index + 1].separatorBefore = nil
            } else if familyChanged && (blockFamily(nextKind) == blockFamily(oldKind) || blockFamily(nextKind) == blockFamily(newKind)) {
                storedBlocks[index + 1].separatorBefore = nil
            }
        }
    }

    private enum BlockFamily: Equatable {
        case standard
        case blockquote
        case listItem
    }

    private func blockFamily(_ kind: BlockKind) -> BlockFamily {
        switch kind {
        case .blockquote:
            return .blockquote
        case .listItem:
            return .listItem
        case .paragraph, .heading, .rawMarkdown:
            return .standard
        }
    }

    private func leadingInsertedKind(before kind: BlockKind) -> BlockKind {
        switch kind {
        case .blockquote:
            return kind
        case .listItem(let listKind, let depth):
            if case .task = listKind {
                return .listItem(kind: .task(checked: false), depth: depth)
            }
            return kind
        case .paragraph, .heading, .rawMarkdown:
            return .paragraph
        }
    }

    private func continuationKindAfter(_ kind: BlockKind) -> BlockKind {
        switch kind {
        case .blockquote(let depth):
            return .blockquote(depth: depth)
        case .listItem(let listKind, let depth):
            switch listKind {
            case .unordered:
                return .listItem(kind: .unordered, depth: depth)
            case .ordered(let number):
                return .listItem(kind: .ordered(number: number + 1), depth: depth)
            case .task:
                return .listItem(kind: .task(checked: false), depth: depth)
            }
        case .paragraph, .heading, .rawMarkdown:
            return .paragraph
        }
    }

    private func nextOrderedNumber(forDepth targetDepth: Int, beforeIndex index: Int) -> Int {
        var cursor = index - 1
        while cursor >= 0 {
            guard case .listItem(let kind, let depth) = storedBlocks[cursor].block.kind else {
                break
            }
            if depth < targetDepth {
                break
            }
            if depth == targetDepth {
                if case .ordered(let number) = kind {
                    return number + 1
                }
                break
            }
            cursor -= 1
        }
        return 1
    }

    /// Renumbers contiguous ordered siblings at `targetDepth` starting after `pivotIndex`,
    /// based on the preceding ordered sibling at `targetDepth` before `pivotIndex`.
    private func renumberOrderedRun(atDepth targetDepth: Int, startingAfter pivotIndex: Int) {
        var expectedNumber = nextOrderedNumber(forDepth: targetDepth, beforeIndex: pivotIndex)
        var cursor = pivotIndex + 1
        while cursor < storedBlocks.count {
            guard case .listItem(let nextKind, let nextDepth) = storedBlocks[cursor].block.kind else {
                break
            }
            if nextDepth < targetDepth {
                break
            }
            if nextDepth == targetDepth {
                guard case .ordered(let existingNumber) = nextKind else { break }
                if existingNumber != expectedNumber {
                    storedBlocks[cursor].markDirty(
                        kind: .listItem(kind: .ordered(number: expectedNumber), depth: targetDepth)
                    )
                }
                expectedNumber += 1
            }
            cursor += 1
        }
    }

    private func renumberFollowingOrderedSiblings(after index: Int) {
        guard index < storedBlocks.count,
              case .listItem(let insertedKind, let targetDepth) = storedBlocks[index].block.kind,
              case .ordered(var runningNumber) = insertedKind else {
            return
        }
        var cursor = index + 1
        while cursor < storedBlocks.count {
            guard case .listItem(let nextKind, let nextDepth) = storedBlocks[cursor].block.kind else {
                break
            }
            if nextDepth < targetDepth {
                break
            }
            if nextDepth == targetDepth {
                guard case .ordered(let existingNumber) = nextKind else { break }
                runningNumber += 1
                if existingNumber != runningNumber {
                    storedBlocks[cursor].markDirty(
                        kind: .listItem(kind: .ordered(number: runningNumber), depth: targetDepth)
                    )
                }
            }
            cursor += 1
        }
    }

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
