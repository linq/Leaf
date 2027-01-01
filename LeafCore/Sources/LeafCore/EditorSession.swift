import Foundation

/// Primary deep-module seam for Leaf's editing engine.
/// Encapsulates Markdown parsing, Block AST mutations, Flow Segment projection,
/// Document Selection, IME composing gating, and Dirty-Block serialization behind a narrow public interface.
public final class EditorSession {
    internal struct NormalizedBlockRange {
        let startIndex: Int
        let startOffset: Int
        let endIndex: Int
        let endOffset: Int
    }

    public let assetStore: any AssetStore
    public private(set) var documentURL: URL?
    public private(set) var workspaceURL: URL?
    public internal(set) var mode: EditorMode = .rendered
    public internal(set) var selection: DocumentSelection?
    public internal(set) var activeTableCellSelection: TableCellSelection?
    public internal(set) var isComposing: Bool = false

    internal let parser: any MarkdownParsing
    internal let serializer = DirtyBlockSerializer()
    internal var storedBlocks: [StoredBlock] = []
    internal var trailingTrivia: String = ""
    internal var lineEnding: String = "\n"
    internal var lineEndingProfile: LineEndingProfile = .lf
    internal var referenceLinkDefinitions: [ReferenceLinkDefinition] = []
    internal var documentLeadingBOM: String = ""
    internal var frontMatterStorage: FrontMatterStorage? = nil
    internal var hasFrontMatterChanges: Bool = false
    internal var sourceBuffer: String = ""
    internal var hasSourceEdits: Bool = false
    internal struct SourceOutlineCache {
        let source: String
        let outline: DocumentOutline
        let headingUTF16Offsets: [Int]
    }
    internal var sourceOutlineCache: SourceOutlineCache?
    internal struct PendingTypingStyle: Equatable, Sendable {
        let style: TypingStyle
        let position: DocumentPosition
    }

    internal struct PendingTableCellTypingStyle: Equatable, Sendable {
        let style: TypingStyle
        let blockID: BlockID
        let coordinate: TableCellCoordinate
        let utf16Offset: Int
    }

    internal var hasStructuralChanges: Bool = false
    internal var flowSegmentTracker: [FlowSegmentEntry] = []
    internal var pendingTypingStyle: PendingTypingStyle?
    internal var pendingTableCellTypingStyle: PendingTableCellTypingStyle?
    internal var undoStack: [EditorHistorySnapshot] = []
    internal var redoStack: [EditorHistorySnapshot] = []
    internal var undoTransactionDepth: Int = 0

    public init(
        assetStore: any AssetStore = InMemoryAssetStore(),
        documentURL: URL? = nil,
        workspaceURL: URL? = nil
    ) {
        self.assetStore = assetStore
        self.documentURL = documentURL
        self.workspaceURL = workspaceURL
        self.parser = SwiftMarkdownParser()
        load(markdown: "", documentURL: documentURL)
    }

    public func setWorkspaceURL(_ url: URL?) {
        self.workspaceURL = url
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
        let frontMatterDirty = hasFrontMatterChanges || (frontMatterStorage?.isDirty ?? false)
        if mode == .source {
            return hasSourceEdits || hasStructuralChanges || frontMatterDirty || storedBlocks.contains { $0.block.isDirty }
        }
        return hasStructuralChanges || frontMatterDirty || storedBlocks.contains { $0.block.isDirty }
    }

    public var canvasProjection: CanvasProjection {
        var items: [CanvasItem] = []
        var segmentCursor = 0
        // Keep segment boundaries stable while typing. Structural edits refresh the tracker.
        for partition in partitionedBlocks(reuseBoundaries: true) {
            switch partition {
            case .flow(let flowBlocks):
                let segmentID = segmentCursor < flowSegmentTracker.count
                    ? flowSegmentTracker[segmentCursor].id
                    : flowBlocks[0].id.rawValue
                segmentCursor += 1
                items.append(.flowSegment(FlowSegment(id: segmentID, blocks: flowBlocks)))
            case .heavy(let block):
                items.append(.heavyBlock(block))
            }
        }
        return CanvasProjection(items: items)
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
        self.lineEndingProfile = parsed.lineEndingProfile
        self.referenceLinkDefinitions = parsed.referenceLinkDefinitions
        self.documentLeadingBOM = parsed.leadingBOM
        self.frontMatterStorage = parsed.frontMatter
        self.hasFrontMatterChanges = false
        self.sourceBuffer = markdown
        self.hasSourceEdits = false
        self.sourceOutlineCache = nil
        self.hasStructuralChanges = false
        self.isComposing = false
        self.activeTableCellSelection = nil
        pendingTypingStyle = nil
        pendingTableCellTypingStyle = nil
        clearHistory()
        syncFlowSegmentIDs(reset: true)
        if let firstBlock = storedBlocks.first?.block {
            self.selection = .collapsed(at: DocumentPosition(blockID: firstBlock.id, utf16Offset: 0))
        } else {
            self.selection = nil
        }
    }

    public func serializeMarkdown() -> String {
        if mode == .source {
            return sourceBuffer
        }
        return serializer.serialize(
            blocks: storedBlocks,
            trailingTrivia: trailingTrivia,
            lineEnding: lineEnding,
            lineEndingProfile: lineEndingProfile,
            referenceLinkDefinitions: referenceLinkDefinitions,
            frontMatter: frontMatterStorage,
            leadingBOM: documentLeadingBOM,
            parser: parser
        )
    }

    public func markSaved(documentURL: URL? = nil) {
        if let documentURL {
            self.documentURL = documentURL
        }
        if mode == .source {
            let parsed = parser.parse(sourceBuffer)
            self.storedBlocks = parsed.blocks
            self.trailingTrivia = parsed.trailingTrivia
            self.lineEnding = parsed.lineEnding
            self.lineEndingProfile = parsed.lineEndingProfile
            self.referenceLinkDefinitions = parsed.referenceLinkDefinitions
            self.documentLeadingBOM = parsed.leadingBOM
            self.frontMatterStorage = parsed.frontMatter
            self.hasFrontMatterChanges = false
            self.hasSourceEdits = false
            self.sourceOutlineCache = nil
            self.hasStructuralChanges = false
            syncFlowSegmentIDs(reset: true)
            return
        }
        let result = serializer.serializeWithFallback(
            blocks: storedBlocks,
            trailingTrivia: trailingTrivia,
            lineEnding: lineEnding,
            lineEndingProfile: lineEndingProfile,
            referenceLinkDefinitions: referenceLinkDefinitions,
            frontMatter: frontMatterStorage,
            leadingBOM: documentLeadingBOM,
            parser: parser
        )
        let dirtyIndices = Set(storedBlocks.indices.filter { storedBlocks[$0].block.isDirty })
        for index in storedBlocks.indices {
            switch result.stage {
            case .incremental:
                if index > 0, storedBlocks[index].separatorBefore == nil {
                    storedBlocks[index].separatorBefore = serializer.canonicalSeparator(
                        between: storedBlocks[index - 1],
                        and: storedBlocks[index],
                        lineEnding: lineEnding
                    )
                }
                if storedBlocks[index].block.isDirty {
                    storedBlocks[index].rawMarkdown = serializer.serializeDirtyBlock(
                        at: index,
                        in: storedBlocks,
                        lineEnding: lineEnding,
                        escapingMode: result.escapingMode
                    )
                    storedBlocks[index].block.isDirty = false
                }
            case .adjacentSeparatorsNormalized:
                if index > 0,
                   storedBlocks[index].separatorBefore == nil
                    || dirtyIndices.contains(index)
                    || dirtyIndices.contains(index - 1) {
                    storedBlocks[index].separatorBefore = serializer.canonicalSeparator(
                        between: storedBlocks[index - 1],
                        and: storedBlocks[index],
                        lineEnding: lineEnding
                    )
                }
                if storedBlocks[index].block.isDirty {
                    storedBlocks[index].rawMarkdown = serializer.serializeDirtyBlock(
                        at: index,
                        in: storedBlocks,
                        lineEnding: lineEnding,
                        escapingMode: result.escapingMode
                    )
                    storedBlocks[index].block.isDirty = false
                }
            case .canonical:
                if index == 0 {
                    storedBlocks[index].separatorBefore = ""
                } else {
                    storedBlocks[index].separatorBefore = serializer.canonicalSeparator(
                        between: storedBlocks[index - 1],
                        and: storedBlocks[index],
                        lineEnding: lineEnding
                    )
                }
                storedBlocks[index].rawMarkdown = serializer.serializeDirtyBlock(
                    at: index,
                    in: storedBlocks,
                    lineEnding: lineEnding,
                    escapingMode: result.escapingMode
                )
                storedBlocks[index].block.isDirty = false
            }
        }
        if result.stage == .canonical {
            trailingTrivia = serializer.canonicalTrailingNewline(from: trailingTrivia, lineEnding: lineEnding)
        }
        lineEndingProfile = LineEndingPreserver.analyze(result.bodyMarkdown)
        lineEnding = FrontMatterParser.resolveDocumentLineEnding(
            bodyMarkdown: result.bodyMarkdown,
            bodyProfile: lineEndingProfile,
            frontMatter: frontMatterStorage
        )
        frontMatterStorage?.isDirty = false
        hasFrontMatterChanges = false
        hasStructuralChanges = false
        hasSourceEdits = false
        markHistoryDirtyAfterSave()
    }

    // MARK: - Selection, IME State & Editing

    public func setSelection(_ selection: DocumentSelection?) {
        self.selection = selection
        if let selection,
           selection.isCollapsed,
           let currentCell = activeTableCellSelection,
           selection.focus.blockID == currentCell.blockID {
            // Keep active table cell selection only when selection remains collapsed on the same table block.
        } else {
            activeTableCellSelection = nil
        }
        if let selection, selection.isCollapsed, selection.focus == pendingTypingStyle?.position {
            return
        }
        pendingTypingStyle = nil
    }

    public func setTableCellSelection(_ cellSelection: TableCellSelection?) {
        guard let cellSelection,
              let index = blockIndex(for: cellSelection.blockID),
              case .table(let table) = storedBlocks[index].block.kind,
              let cell = table.cell(at: cellSelection.coordinate) else {
            activeTableCellSelection = nil
            return
        }
        let maxLen = cell.runs.utf16Length
        let lower = max(0, min(cellSelection.utf16Range.lowerBound, maxLen))
        let upper = max(lower, min(cellSelection.utf16Range.upperBound, maxLen))
        activeTableCellSelection = TableCellSelection(
            blockID: cellSelection.blockID,
            coordinate: cellSelection.coordinate,
            utf16Range: lower..<upper
        )
        if let pending = pendingTableCellTypingStyle,
           !(lower == upper && pending.blockID == cellSelection.blockID && pending.coordinate == cellSelection.coordinate && pending.utf16Offset == lower) {
            pendingTableCellTypingStyle = nil
        }
        selection = .collapsed(at: DocumentPosition(blockID: cellSelection.blockID, utf16Offset: 0))
    }

    public func setComposing(_ composing: Bool) {
        self.isComposing = composing
    }

    @discardableResult
    public func replaceText(in selection: DocumentSelection, with replacement: String) -> DocumentPosition {
        recordUndoMutation {
            replaceTextUnrecorded(in: selection, with: replacement)
        }
    }

    private func replaceTextUnrecorded(in selection: DocumentSelection, with replacement: String) -> DocumentPosition {
        guard let range = normalizedRange(for: selection) else {
            return selection.focus
        }
        activeTableCellSelection = nil

        let normalizedReplacement = replacement.replacingOccurrences(of: "\r\n", with: "\n")

        if range.startIndex == range.endIndex {
            switch storedBlocks[range.startIndex].block.kind {
            case .thematicBreak, .table, .image:
                pendingTypingStyle = nil
                if range.startOffset != range.endOffset {
                    return replaceSelectedAtomicHeavyBlock(at: range.startIndex, with: normalizedReplacement)
                }
                let caret = DocumentPosition(blockID: storedBlocks[range.startIndex].block.id, utf16Offset: 0)
                self.selection = .collapsed(at: caret)
                return caret
            case .codeBlock, .htmlBlock:
                pendingTypingStyle = nil
                let existing = storedBlocks[range.startIndex].block.plainText as NSString
                let replaceRange = NSRange(location: range.startOffset, length: range.endOffset - range.startOffset)
                let updated = existing.replacingCharacters(in: replaceRange, with: normalizedReplacement)
                storedBlocks[range.startIndex].markDirty(runs: [InlineRun(text: updated)])
                let newOffset = range.startOffset + (normalizedReplacement as NSString).length
                let caret = DocumentPosition(blockID: storedBlocks[range.startIndex].block.id, utf16Offset: newOffset)
                self.selection = .collapsed(at: caret)
                return caret
            case .paragraph, .heading, .blockquote, .listItem, .htmlComment, .rawMarkdown:
                break
            }
        } else {
            if let crossCaret = replaceCrossBlockRange(range, with: normalizedReplacement) {
                return crossCaret
            }
        }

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
                normalizeSeparatorAfterDeletion(at: range.startIndex + 1)
                renumberFollowingOrderedSiblings(after: range.startIndex)
                renumberJoinedOrderedList(at: range.startIndex + 1)
                hasStructuralChanges = true
                syncFlowSegmentIDs()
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
                normalizeSeparatorAfterDeletion(at: range.startIndex + 1)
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
            syncFlowSegmentIDs()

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
        recordUndoMutation {
            insertParagraphBreakUnrecorded(at: position)
        }
    }

    private func insertParagraphBreakUnrecorded(at position: DocumentPosition) -> DocumentPosition {
        guard let index = blockIndex(for: position.blockID) else {
            return position
        }
        pendingTypingStyle = nil

        let currentStored = storedBlocks[index]
        let currentKind = currentStored.block.kind
        let blockLen = currentStored.block.runs.utf16Length
        let clampedOffset = max(0, min(position.utf16Offset, blockLen))

        if case .thematicBreak = currentKind {
            return exitHeavyBlockBelow(at: position.blockID)
        }
        if case .table = currentKind {
            return exitHeavyBlockBelow(at: position.blockID)
        }
        if case .image = currentKind {
            return exitHeavyBlockBelow(at: position.blockID)
        }
        if case .codeBlock = currentKind {
            return replaceText(
                in: .collapsed(at: DocumentPosition(blockID: position.blockID, utf16Offset: clampedOffset)),
                with: "\n"
            )
        }
        if case .htmlBlock = currentKind {
            return replaceText(
                in: .collapsed(at: DocumentPosition(blockID: position.blockID, utf16Offset: clampedOffset)),
                with: "\n"
            )
        }

        // Enter-triggered Heavy Block Input Rules (`---`, ```lang, `| Col 1 | Col 2 |`).
        if mode == .rendered && !isComposing && clampedOffset == blockLen,
           let heavyKind = BlockInputRuleMatcher.matchOnEnter(
               runs: currentStored.block.runs,
               currentKind: currentKind
           ) {
            storedBlocks[index].markDirty(kind: heavyKind, runs: [InlineRun(text: "")])
            resetBoundarySeparatorsIfNeeded(at: index, oldKind: currentKind, newKind: heavyKind)
            hasStructuralChanges = true
            syncFlowSegmentIDs()
            let blockID = storedBlocks[index].block.id
            let caret = DocumentPosition(blockID: blockID, utf16Offset: 0)
            self.selection = .collapsed(at: caret)
            if case .table(let tableData) = heavyKind {
                let headersFilled = tableData.headers.contains { !$0.plainText.isEmpty }
                let targetRow = (headersFilled && !tableData.rows.isEmpty) ? 1 : 0
                self.activeTableCellSelection = TableCellSelection(
                    blockID: blockID,
                    coordinate: TableCellCoordinate(row: targetRow, column: 0),
                    utf16Range: 0..<0
                )
            } else {
                self.activeTableCellSelection = nil
            }
            return caret
        }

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
            case .paragraph, .heading, .thematicBreak, .codeBlock, .table, .image, .htmlComment, .htmlBlock, .rawMarkdown:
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
            syncFlowSegmentIDs()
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
            syncFlowSegmentIDs()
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
        syncFlowSegmentIDs()

        let caret = DocumentPosition(blockID: newBlock.block.id, utf16Offset: 0)
        self.selection = .collapsed(at: caret)
        return caret
    }

    @discardableResult
    public func deleteBackward(at position: DocumentPosition) -> DocumentPosition {
        recordUndoMutation {
            deleteBackwardUnrecorded(at: position)
        }
    }

    private func deleteBackwardUnrecorded(at position: DocumentPosition) -> DocumentPosition {
        guard let index = blockIndex(for: position.blockID) else {
            return position
        }
        pendingTypingStyle = nil

        let plainText = storedBlocks[index].block.plainText as NSString
        let clampedOffset = max(0, min(position.utf16Offset, plainText.length))
        let currentKind = storedBlocks[index].block.kind

        if case .thematicBreak = currentKind {
            return deleteHeavyBlock(at: position.blockID)
        }
        if case .image = currentKind {
            return deleteHeavyBlock(at: position.blockID)
        }
        activeTableCellSelection = nil

        if clampedOffset > 0 {
            let composedRange = plainText.rangeOfComposedCharacterSequence(at: clampedOffset - 1)
            let deleteSelection = DocumentSelection(
                anchor: DocumentPosition(blockID: position.blockID, utf16Offset: composedRange.location),
                focus: DocumentPosition(blockID: position.blockID, utf16Offset: clampedOffset)
            )
            return replaceText(in: deleteSelection, with: "")
        }

        if case .table = currentKind {
            let caret = DocumentPosition(blockID: position.blockID, utf16Offset: 0)
            self.selection = .collapsed(at: caret)
            return caret
        }

        if case .codeBlock = currentKind {
            if plainText.length == 0 {
                return deleteHeavyBlock(at: position.blockID)
            }
            let caret = DocumentPosition(blockID: position.blockID, utf16Offset: 0)
            self.selection = .collapsed(at: caret)
            return caret
        }

        if case .htmlBlock = currentKind {
            if plainText.length == 0 {
                return deleteHeavyBlock(at: position.blockID)
            }
            let caret = DocumentPosition(blockID: position.blockID, utf16Offset: 0)
            self.selection = .collapsed(at: caret)
            return caret
        }

        // At offset 0, downgrade or exit structured blocks before merging across blocks.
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
        case .paragraph, .thematicBreak, .codeBlock, .table, .image, .htmlComment, .htmlBlock, .rawMarkdown:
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
        let previousKind = storedBlocks[previousIndex].block.kind

        if case .thematicBreak = previousKind {
            let removedLeadingSeparator = previousIndex == 0 ? storedBlocks[0].separatorBefore : nil
            storedBlocks.remove(at: previousIndex)
            if previousIndex == 0 {
                storedBlocks[0].separatorBefore = removedLeadingSeparator ?? ""
            }
            renumberJoinedOrderedList(at: previousIndex)
            hasStructuralChanges = true
            syncFlowSegmentIDs()
            let caret = DocumentPosition(blockID: position.blockID, utf16Offset: 0)
            self.selection = .collapsed(at: caret)
            return caret
        }

        if case .table(let table) = previousKind {
            let tableID = storedBlocks[previousIndex].block.id
            let lastCoord = TableCellCoordinate(row: table.rowCount - 1, column: table.columnCount - 1)
            let lastLen = table.cell(at: lastCoord)?.runs.utf16Length ?? 0
            setTableCellSelection(
                TableCellSelection(blockID: tableID, coordinate: lastCoord, utf16Range: lastLen..<lastLen)
            )
            return DocumentPosition(blockID: tableID, utf16Offset: 0)
        }

        if case .codeBlock = previousKind {
            let previousLen = storedBlocks[previousIndex].block.runs.utf16Length
            let caret = DocumentPosition(blockID: storedBlocks[previousIndex].block.id, utf16Offset: previousLen)
            self.selection = .collapsed(at: caret)
            return caret
        }

        if case .htmlBlock = previousKind {
            let previousLen = storedBlocks[previousIndex].block.runs.utf16Length
            let caret = DocumentPosition(blockID: storedBlocks[previousIndex].block.id, utf16Offset: previousLen)
            self.selection = .collapsed(at: caret)
            return caret
        }

        if case .image = previousKind {
            let caret = DocumentPosition(blockID: storedBlocks[previousIndex].block.id, utf16Offset: 0)
            self.selection = .collapsed(at: caret)
            return caret
        }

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
        renumberJoinedOrderedList(at: index)
        hasStructuralChanges = true
        syncFlowSegmentIDs()
        let caret = DocumentPosition(blockID: storedBlocks[previousIndex].block.id, utf16Offset: previousLen)
        self.selection = .collapsed(at: caret)
        return caret
    }

    // MARK: - Heavy Block & Code Block Operations

    public func updateCodeBlock(at blockID: BlockID, code: String) {
        recordUndoMutation {
            guard let index = blockIndex(for: blockID),
                  case .codeBlock = storedBlocks[index].block.kind else {
                return
            }
            let normalized = code.replacingOccurrences(of: "\r\n", with: "\n")
            guard storedBlocks[index].block.plainText != normalized else { return }
            storedBlocks[index].markDirty(runs: [InlineRun(text: normalized)])
            clampSelectionOffsets(for: blockID, maxOffset: (normalized as NSString).length)
        }
    }

    public func updateHTMLBlock(at blockID: BlockID, html: String) {
        recordUndoMutation {
            guard let index = blockIndex(for: blockID),
                  case .htmlBlock = storedBlocks[index].block.kind else {
                return
            }
            let normalized = html.replacingOccurrences(of: "\r\n", with: "\n")
            guard storedBlocks[index].block.plainText != normalized else { return }
            storedBlocks[index].markDirty(runs: [InlineRun(text: normalized)])
            clampSelectionOffsets(for: blockID, maxOffset: (normalized as NSString).length)
        }
    }

    private func clampSelectionOffsets(for blockID: BlockID, maxOffset: Int) {
        guard var current = selection else { return }
        var changed = false
        if current.anchor.blockID == blockID && current.anchor.utf16Offset > maxOffset {
            current.anchor.utf16Offset = maxOffset
            changed = true
        }
        if current.focus.blockID == blockID && current.focus.utf16Offset > maxOffset {
            current.focus.utf16Offset = maxOffset
            changed = true
        }
        if changed {
            selection = current
        }
    }

    public func setCodeBlockLanguage(_ language: String, at blockID: BlockID) {
        recordUndoMutation {
            guard let index = blockIndex(for: blockID),
                  case .codeBlock(let current) = storedBlocks[index].block.kind else {
                return
            }
            let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed != current else { return }
            storedBlocks[index].markDirty(kind: .codeBlock(language: trimmed))
        }
    }

    public func syntaxHighlightSpans(forBlockID blockID: BlockID) -> [SyntaxHighlightSpan] {
        guard let index = blockIndex(for: blockID),
              case .codeBlock(let language) = storedBlocks[index].block.kind else {
            return []
        }
        return SyntaxHighlighter.highlight(
            code: storedBlocks[index].block.plainText,
            language: language
        )
    }

    @discardableResult
    public func exitHeavyBlockBelow(at blockID: BlockID) -> DocumentPosition {
        recordUndoMutation {
            guard let index = blockIndex(for: blockID) else {
                return selection?.focus ?? DocumentPosition(blockID: blockID, utf16Offset: 0)
            }
            pendingTypingStyle = nil
            let newBlock = StoredBlock(
                block: Block(kind: .paragraph, runs: [InlineRun(text: "")], isDirty: true),
                rawMarkdown: nil,
                separatorBefore: nil
            )
            storedBlocks.insert(newBlock, at: index + 1)
            hasStructuralChanges = true
            syncFlowSegmentIDs()
            let caret = DocumentPosition(blockID: newBlock.block.id, utf16Offset: 0)
            self.selection = .collapsed(at: caret)
            return caret
        }
    }

    @discardableResult
    public func deleteHeavyBlock(at blockID: BlockID) -> DocumentPosition {
        recordUndoMutation {
            deleteHeavyBlockUnrecorded(at: blockID)
        }
    }

    private func deleteHeavyBlockUnrecorded(at blockID: BlockID) -> DocumentPosition {
        guard let index = blockIndex(for: blockID),
              storedBlocks[index].block.kind.isHeavyBlock else {
            return selection?.focus ?? DocumentPosition(blockID: blockID, utf16Offset: 0)
        }
        pendingTypingStyle = nil
        activeTableCellSelection = nil
        let removedLeadingSeparator = index == 0 ? storedBlocks[0].separatorBefore : nil
        storedBlocks.remove(at: index)
        hasStructuralChanges = true

        if storedBlocks.isEmpty {
            let fallback = StoredBlock(
                block: Block(kind: .paragraph, runs: [InlineRun(text: "")], isDirty: true),
                rawMarkdown: nil,
                separatorBefore: ""
            )
            storedBlocks.append(fallback)
            syncFlowSegmentIDs()
            let caret = DocumentPosition(blockID: fallback.block.id, utf16Offset: 0)
            self.selection = .collapsed(at: caret)
            return caret
        }

        if index == 0 {
            storedBlocks[0].separatorBefore = removedLeadingSeparator ?? ""
        } else {
            renumberJoinedOrderedList(at: index)
        }

        syncFlowSegmentIDs()
        let caret: DocumentPosition
        if index > 0 {
            let prev = storedBlocks[index - 1].block
            caret = DocumentPosition(blockID: prev.id, utf16Offset: prev.runs.utf16Length)
        } else {
            let next = storedBlocks[0].block
            caret = DocumentPosition(blockID: next.id, utf16Offset: 0)
        }
        self.selection = .collapsed(at: caret)
        return caret
    }

    @discardableResult
    public func indentBlock(at blockID: BlockID) -> Bool {
        recordUndoMutation {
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
    }

    @discardableResult
    public func outdentBlock(at blockID: BlockID) -> Bool {
        recordUndoMutation {
            guard let index = blockIndex(for: blockID),
                  case .listItem(_, let depth) = storedBlocks[index].block.kind else {
                return false
            }
            guard depth > 0 else { return true }
            adjustListDepth(at: index, to: depth - 1)
            return true
        }
    }

    @discardableResult
    public func toggleTaskItem(at blockID: BlockID) -> Bool {
        recordUndoMutation {
            guard let index = blockIndex(for: blockID),
                  case .listItem(let kind, let depth) = storedBlocks[index].block.kind,
                  case .task(let checked) = kind else {
                return false
            }
            storedBlocks[index].markDirty(kind: .listItem(kind: .task(checked: !checked), depth: depth))
            return true
        }
    }

    // MARK: - Link Inspection & Editing

    public func link(at position: DocumentPosition, includeTrailingEdge: Bool = true) -> InlineLink? {
        guard mode == .rendered,
              let index = blockIndex(for: position.blockID),
              storedBlocks[index].block.kind.supportsInlineFormatting else {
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
              storedBlocks[range.startIndex].block.kind.supportsInlineFormatting else {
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
            let block = storedBlocks[range.startIndex].block
            guard !block.kind.isAtomicHeavyBlock else { return "" }
            return block.runs.sliced(utf16Start: range.startOffset, utf16End: range.endOffset).map(\.text).joined()
        }
        var parts: [String] = []
        for idx in range.startIndex...range.endIndex {
            let block = storedBlocks[idx].block
            if block.kind.isAtomicHeavyBlock {
                continue
            }
            let runs = block.runs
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
        destination: String,
        targetHeadingBlockID: BlockID? = nil
    ) -> DocumentPosition {
        recordUndoMutation {
            setLinkUnrecorded(
                in: selection,
                text: text,
                destination: destination,
                targetHeadingBlockID: targetHeadingBlockID
            )
        }
    }

    private func setLinkUnrecorded(
        in selection: DocumentSelection,
        text: String,
        destination: String,
        targetHeadingBlockID: BlockID? = nil
    ) -> DocumentPosition {
        guard let range = normalizedRange(for: selection),
              range.startIndex == range.endIndex,
              storedBlocks[range.startIndex].block.kind.supportsInlineFormatting else {
            return selection.focus
        }

        let trimmedDestination = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDestination.isEmpty else {
            return removeLink(in: selection)
        }

        let originalRuns = storedBlocks[range.startIndex].block.runs
        let (merged, newOffset) = Self.applyingLink(
            to: originalRuns,
            utf16Range: range.startOffset..<range.endOffset,
            text: text,
            destination: trimmedDestination
        )
        storedBlocks[range.startIndex].markDirty(runs: merged)

        var finalOffset = newOffset
        if let targetHeadingBlockID,
           let resolvedAnchor = headingAnchors.first(where: { $0.blockID == targetHeadingBlockID }),
           resolvedAnchor.fragment != trimmedDestination {
            let stableText = text.isEmpty ? trimmedDestination : text
            let (reanchoredRuns, reanchoredOffset) = Self.applyingLink(
                to: originalRuns,
                utf16Range: range.startOffset..<range.endOffset,
                text: stableText,
                destination: resolvedAnchor.fragment
            )
            storedBlocks[range.startIndex].markDirty(runs: reanchoredRuns)
            finalOffset = reanchoredOffset
        }

        let caret = DocumentPosition(blockID: storedBlocks[range.startIndex].block.id, utf16Offset: finalOffset)
        pendingTypingStyle = PendingTypingStyle(style: .plain, position: caret)
        self.selection = .collapsed(at: caret)
        return caret
    }

    @discardableResult
    public func removeLink(in selection: DocumentSelection) -> DocumentPosition {
        recordUndoMutation {
            removeLinkUnrecorded(in: selection)
        }
    }

    private func removeLinkUnrecorded(in selection: DocumentSelection) -> DocumentPosition {
        guard let range = normalizedRange(for: selection),
              range.startIndex == range.endIndex,
              storedBlocks[range.startIndex].block.kind.supportsInlineFormatting else {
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

        if let merged = Self.removingLink(from: storedBlocks[range.startIndex].block.runs, utf16Range: startOffset..<endOffset) {
            storedBlocks[range.startIndex].markDirty(runs: merged)
        } else {
            let caret = DocumentPosition(blockID: blockID, utf16Offset: endOffset)
            self.selection = .collapsed(at: caret)
            return caret
        }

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
        guard storedBlocks[blockIndex].block.kind.supportsInlineFormatting else { return false }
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

    internal func resetBoundarySeparatorsIfNeeded(at index: Int, oldKind: BlockKind, newKind: BlockKind) {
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
        case .paragraph, .heading, .thematicBreak, .codeBlock, .table, .image, .htmlComment, .htmlBlock, .rawMarkdown:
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
        case .paragraph, .heading, .thematicBreak, .codeBlock, .table, .image, .htmlComment, .htmlBlock, .rawMarkdown:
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
        case .paragraph, .heading, .thematicBreak, .codeBlock, .table, .image, .htmlComment, .htmlBlock, .rawMarkdown:
            return .paragraph
        }
    }

    private func precedingOrderedNumber(forDepth targetDepth: Int, beforeIndex index: Int) -> Int? {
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
                    return number
                }
                break
            }
            cursor -= 1
        }
        return nil
    }

    private func nextOrderedNumber(forDepth targetDepth: Int, beforeIndex index: Int) -> Int {
        precedingOrderedNumber(forDepth: targetDepth, beforeIndex: index).map { $0 + 1 } ?? 1
    }

    /// Renumbers ordered list items starting at `joinIndex` whenever a deletion or structural merge
    /// joins them directly onto a preceding ordered list at the same nesting depth.
    internal func renumberJoinedOrderedList(at joinIndex: Int) {
        guard joinIndex > 0 && joinIndex < storedBlocks.count else { return }
        var minSeenDepth = Int.max
        var cursor = joinIndex

        while cursor < storedBlocks.count {
            guard case .listItem(let kind, let depth) = storedBlocks[cursor].block.kind else {
                break
            }
            if depth < minSeenDepth {
                minSeenDepth = depth
                if case .ordered = kind,
                   let prevNumber = precedingOrderedNumber(forDepth: depth, beforeIndex: cursor) {
                    renumberOrderedSiblings(
                        atDepth: depth,
                        startingAt: cursor,
                        firstNumber: prevNumber + 1
                    )
                }
                if depth == 0 {
                    break
                }
            }
            cursor += 1
        }
    }

    /// Renumbers contiguous ordered siblings at `targetDepth` starting after `pivotIndex`,
    /// based on the preceding ordered sibling at `targetDepth` before `pivotIndex`.
    private func renumberOrderedRun(atDepth targetDepth: Int, startingAfter pivotIndex: Int) {
        let firstNumber = nextOrderedNumber(forDepth: targetDepth, beforeIndex: pivotIndex)
        renumberOrderedSiblings(
            atDepth: targetDepth,
            startingAt: pivotIndex + 1,
            firstNumber: firstNumber
        )
    }

    private func renumberOrderedSiblings(
        atDepth targetDepth: Int,
        startingAt startIndex: Int,
        firstNumber: Int
    ) {
        var expectedNumber = firstNumber
        var cursor = startIndex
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

    private enum BlockPartition {
        case flow([Block])
        case heavy(Block)
    }

    private static let softMaxBlocksPerFlowSegment = 40
    private static let hardMaxBlocksPerFlowSegment = 56
    private static let softMaxUTF16PerFlowSegment = 2_560

    private func partitionedBlocks(reuseBoundaries: Bool) -> [BlockPartition] {
        var partitions: [BlockPartition] = []
        var currentFlow: [Block] = []
        var segmentIndex = 0
        var textLength = 0
        func flushFlow() {
            guard !currentFlow.isEmpty else { return }
            partitions.append(.flow(currentFlow))
            currentFlow = []
            segmentIndex += 1
            textLength = 0
        }

        for stored in storedBlocks {
            let block = stored.block
            if block.kind.isHeavyBlock {
                flushFlow()
                partitions.append(.heavy(block))
                continue
            }

            if reuseBoundaries && segmentIndex < flowSegmentTracker.count {
                if currentFlow.count == flowSegmentTracker[segmentIndex].blockIDs.count {
                    flushFlow()
                }
            } else {
                // A handful of long paragraphs can cost more to shape than dozens of short ones.
                // Prefer splitting before a paragraph or heading so lists stay together.
                let reachedSoftLimit = currentFlow.count >= Self.softMaxBlocksPerFlowSegment
                    || textLength >= Self.softMaxUTF16PerFlowSegment
                let canSplit: Bool
                switch block.kind {
                case .heading, .paragraph: canSplit = true
                default: canSplit = false
                }
                if currentFlow.count >= Self.hardMaxBlocksPerFlowSegment || (reachedSoftLimit && canSplit) {
                    flushFlow()
                }
                textLength += block.runs.utf16Length
            }
            currentFlow.append(block)
        }
        flushFlow()
        return partitions
    }

    internal func syncFlowSegmentIDs(reset: Bool = false) {
        let previous = reset ? [] : flowSegmentTracker
        var claimedIDs = Set<UUID>()
        var updated: [FlowSegmentEntry] = []

        for partition in partitionedBlocks(reuseBoundaries: false) {
            guard case .flow(let flowBlocks) = partition else { continue }
            let runIDs = flowBlocks.map(\.id)
            let runSet = Set(runIDs)
            let matchedID = previous.first { entry in
                !claimedIDs.contains(entry.id) && entry.blockIDs.contains(where: runSet.contains)
            }?.id ?? UUID()
            claimedIDs.insert(matchedID)
            updated.append(FlowSegmentEntry(id: matchedID, blockIDs: runIDs))
        }
        flowSegmentTracker = updated
    }

    internal func blockIndex(for blockID: BlockID) -> Int? {
        storedBlocks.firstIndex { $0.block.id == blockID }
    }

    internal func maxSelectionOffset(for block: Block) -> Int {
        block.kind.isAtomicHeavyBlock ? AtomicBlockEdge.trailing : block.runs.utf16Length
    }

    internal func normalizedRange(for selection: DocumentSelection) -> NormalizedBlockRange? {
        guard let anchorIdx = blockIndex(for: selection.anchor.blockID),
              let focusIdx = blockIndex(for: selection.focus.blockID) else {
            return nil
        }

        let anchorLen = maxSelectionOffset(for: storedBlocks[anchorIdx].block)
        let focusLen = maxSelectionOffset(for: storedBlocks[focusIdx].block)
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
