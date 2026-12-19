import Foundation

public struct FindOptions: Equatable, Hashable, Sendable {
    public var isCaseSensitive: Bool

    public init(isCaseSensitive: Bool = false) {
        self.isCaseSensitive = isCaseSensitive
    }
}

public enum FindMatchLocation: Equatable, Hashable, Sendable {
    case block(BlockID)
    case tableCell(blockID: BlockID, coordinate: TableCellCoordinate)
    case sourceBuffer

    public var blockID: BlockID? {
        switch self {
        case .block(let id):
            return id
        case .tableCell(let id, _):
            return id
        case .sourceBuffer:
            return nil
        }
    }
}

public struct FindMatch: Equatable, Hashable, Sendable {
    public var location: FindMatchLocation
    public var utf16Range: Range<Int>

    public init(location: FindMatchLocation, utf16Range: Range<Int>) {
        self.location = location
        self.utf16Range = utf16Range
    }
}

public struct FlowSegmentFindHighlights: Equatable, Sendable {
    public var allRanges: [Range<Int>]
    public var activeRange: Range<Int>?

    public init(allRanges: [Range<Int>], activeRange: Range<Int>?) {
        self.allRanges = allRanges
        self.activeRange = activeRange
    }
}

public struct FindReplaceResult: Equatable, Sendable {
    public var replacedCount: Int
    public var remainingMatches: [FindMatch]
    public var nextMatchIndex: Int?

    public init(
        replacedCount: Int,
        remainingMatches: [FindMatch],
        nextMatchIndex: Int?
    ) {
        self.replacedCount = replacedCount
        self.remainingMatches = remainingMatches
        self.nextMatchIndex = nextMatchIndex
    }
}

extension EditorSession {
    // MARK: - Document-Wide Find

    /// Finds all non-overlapping matches for `query` in exact document order across
    /// all Flow Segments (paragraphs, headings, blockquotes, lists), GFM table cells
    /// (header row then body rows, left to right), and fenced code blocks.
    /// When in Source Mode, searches the raw Markdown source buffer directly.
    public func findMatches(
        for query: String,
        options: FindOptions = FindOptions()
    ) -> [FindMatch] {
        guard !query.isEmpty else { return [] }

        if mode == .source {
            return Self.utf16MatchRanges(in: sourceBuffer, query: query, options: options).map {
                FindMatch(location: .sourceBuffer, utf16Range: $0)
            }
        }

        var results: [FindMatch] = []
        for stored in storedBlocks {
            let block = stored.block
            switch block.kind {
            case .paragraph, .heading, .blockquote, .listItem, .htmlComment, .htmlBlock, .rawMarkdown, .codeBlock:
                for range in Self.utf16MatchRanges(in: block.plainText, query: query, options: options) {
                    results.append(FindMatch(location: .block(block.id), utf16Range: range))
                }
            case .table(let table):
                for row in 0..<table.rowCount {
                    for col in 0..<table.columnCount {
                        let coord = TableCellCoordinate(row: row, column: col)
                        guard let cell = table.cell(at: coord) else { continue }
                        for range in Self.utf16MatchRanges(in: cell.plainText, query: query, options: options) {
                            results.append(
                                FindMatch(
                                    location: .tableCell(blockID: block.id, coordinate: coord),
                                    utf16Range: range
                                )
                            )
                        }
                    }
                }
            case .thematicBreak, .image:
                break
            }
        }
        return results
    }

    /// Computes the next or previous match index with wrap-around across `matches`.
    public func nextFindMatchIndex(
        from currentIndex: Int?,
        in matches: [FindMatch],
        backwards: Bool = false
    ) -> Int? {
        guard !matches.isEmpty else { return nil }
        guard let currentIndex else {
            return backwards ? matches.count - 1 : 0
        }
        let clamped = max(0, min(currentIndex, matches.count - 1))
        if backwards {
            return (clamped - 1 + matches.count) % matches.count
        }
        return (clamped + 1) % matches.count
    }

    /// Returns the index of the first match at or after the current selection/caret, wrapping to `0`.
    public func initialFindMatchIndex(in matches: [FindMatch], sourceCaretUTF16Offset: Int? = nil) -> Int? {
        guard !matches.isEmpty else { return nil }

        if mode == .source {
            let caret = max(0, sourceCaretUTF16Offset ?? 0)
            return matches.firstIndex { $0.utf16Range.lowerBound >= caret } ?? 0
        }

        let anchorKey: FindOrderKey?
        if let cellSel = activeTableCellSelection,
           let blockIdx = blockIndex(for: cellSel.blockID) {
            anchorKey = FindOrderKey(
                blockIndex: blockIdx,
                slot: .tableCell(row: cellSel.coordinate.row, column: cellSel.coordinate.column),
                utf16Offset: cellSel.utf16Range.lowerBound
            )
        } else if let sel = selection,
                  let range = normalizedRange(for: sel) {
            anchorKey = FindOrderKey(
                blockIndex: range.startIndex,
                slot: .block,
                utf16Offset: range.startOffset
            )
        } else {
            anchorKey = nil
        }

        guard let anchorKey else { return 0 }
        return matches.firstIndex { match in
            guard let key = orderKey(for: match) else { return false }
            return key >= anchorKey
        } ?? 0
    }

    /// Moves the session's selection to the exact range of `match`.
    @discardableResult
    public func selectFindMatch(_ match: FindMatch) -> Bool {
        if mode == .source {
            guard match.location == .sourceBuffer else { return false }
            let totalLen = (sourceBuffer as NSString).length
            return match.utf16Range.lowerBound >= 0 && match.utf16Range.upperBound <= totalLen
        }

        switch match.location {
        case .sourceBuffer:
            return false

        case .block(let blockID):
            guard let index = blockIndex(for: blockID) else { return false }
            let block = storedBlocks[index].block
            guard !block.kind.isAtomicHeavyBlock else { return false }
            let totalLen = block.runs.utf16Length
            let start = max(0, min(match.utf16Range.lowerBound, totalLen))
            let end = max(start, min(match.utf16Range.upperBound, totalLen))
            setSelection(
                DocumentSelection(
                    anchor: DocumentPosition(blockID: blockID, utf16Offset: start),
                    focus: DocumentPosition(blockID: blockID, utf16Offset: end)
                )
            )
            return true

        case .tableCell(let blockID, let coordinate):
            guard let index = blockIndex(for: blockID),
                  case .table(let table) = storedBlocks[index].block.kind,
                  let cell = table.cell(at: coordinate) else {
                return false
            }
            let totalLen = cell.runs.utf16Length
            let start = max(0, min(match.utf16Range.lowerBound, totalLen))
            let end = max(start, min(match.utf16Range.upperBound, totalLen))
            setTableCellSelection(
                TableCellSelection(
                    blockID: blockID,
                    coordinate: coordinate,
                    utf16Range: start..<end
                )
            )
            return true
        }
    }

    /// Replaces a single `FindMatch` literally (without triggering Input Rules), preserves inline styling
    /// and untouched sibling Blocks, records one Undo step, and computes remaining matches + next index.
    @discardableResult
    public func replaceMatch(
        _ match: FindMatch,
        with replacement: String,
        query: String,
        options: FindOptions = FindOptions()
    ) -> FindReplaceResult {
        if mode == .source {
            guard match.location == .sourceBuffer else {
                return FindReplaceResult(replacedCount: 0, remainingMatches: findMatches(for: query, options: options), nextMatchIndex: nil)
            }
            let nsSource = sourceBuffer as NSString
            let totalLen = nsSource.length
            guard match.utf16Range.lowerBound >= 0,
                  match.utf16Range.upperBound <= totalLen,
                  match.utf16Range.lowerBound <= match.utf16Range.upperBound else {
                return FindReplaceResult(replacedCount: 0, remainingMatches: findMatches(for: query, options: options), nextMatchIndex: nil)
            }
            let nsRange = NSRange(
                location: match.utf16Range.lowerBound,
                length: match.utf16Range.count
            )
            let updated = nsSource.replacingCharacters(in: nsRange, with: replacement)
            if updated != sourceBuffer {
                sourceBuffer = updated
                hasSourceEdits = true
                sourceOutlineCache = nil
            }
            let replacementEnd = match.utf16Range.lowerBound + (replacement as NSString).length
            let remaining = findMatches(for: query, options: options)
            let nextIdx = nextFindMatchIndex(afterSourceUTF16Offset: replacementEnd, in: remaining)
            return FindReplaceResult(
                replacedCount: 1,
                remainingMatches: remaining,
                nextMatchIndex: nextIdx
            )
        }

        let outcome: SingleReplaceOutcome? = recordUndoMutation {
            replaceSingleMatchUnrecorded(match, with: replacement)
        }

        guard let outcome else {
            let remaining = findMatches(for: query, options: options)
            return FindReplaceResult(replacedCount: 0, remainingMatches: remaining, nextMatchIndex: remaining.isEmpty ? nil : 0)
        }

        let remaining = findMatches(for: query, options: options)
        let nextIdx: Int?
        if remaining.isEmpty {
            nextIdx = nil
        } else {
            nextIdx = remaining.firstIndex { candidate in
                guard let key = orderKey(for: candidate) else { return false }
                return key >= outcome.afterKey
            } ?? 0
        }
        return FindReplaceResult(
            replacedCount: outcome.didMutate ? 1 : 0,
            remainingMatches: remaining,
            nextMatchIndex: nextIdx
        )
    }

    /// Returns the first Source Mode match at or after `utf16Offset`, wrapping around to `0`.
    public func nextFindMatchIndex(
        afterSourceUTF16Offset utf16Offset: Int,
        in matches: [FindMatch]
    ) -> Int? {
        guard !matches.isEmpty else { return nil }
        return matches.firstIndex { $0.utf16Range.lowerBound >= utf16Offset } ?? 0
    }

    /// Replaces all matches for `query` across Flow Segments, table cells, and code blocks
    /// as a single atomic Undo transaction, marking only affected Blocks dirty while keeping
    /// untouched Blocks verbatim. Also supports Source Mode.
    @discardableResult
    public func replaceAll(
        matching query: String,
        with replacement: String,
        options: FindOptions = FindOptions()
    ) -> FindReplaceResult {
        guard !query.isEmpty else {
            return FindReplaceResult(replacedCount: 0, remainingMatches: [], nextMatchIndex: nil)
        }

        if mode == .source {
            let ranges = Self.utf16MatchRanges(in: sourceBuffer, query: query, options: options)
            guard !ranges.isEmpty else {
                return FindReplaceResult(replacedCount: 0, remainingMatches: [], nextMatchIndex: nil)
            }
            let updated = Self.replacingUTF16Ranges(ranges, in: sourceBuffer, with: replacement)
            if updated != sourceBuffer {
                sourceBuffer = updated
                hasSourceEdits = true
                sourceOutlineCache = nil
            }
            let remaining = findMatches(for: query, options: options)
            return FindReplaceResult(
                replacedCount: ranges.count,
                remainingMatches: remaining,
                nextMatchIndex: remaining.isEmpty ? nil : 0
            )
        }

        let replacedCount: Int = recordUndoMutation {
            replaceAllUnrecorded(matching: query, with: replacement, options: options)
        }
        let remaining = findMatches(for: query, options: options)
        return FindReplaceResult(
            replacedCount: replacedCount,
            remainingMatches: remaining,
            nextMatchIndex: remaining.isEmpty ? nil : 0
        )
    }

    private func replaceAllUnrecorded(
        matching query: String,
        with replacement: String,
        options: FindOptions
    ) -> Int {
        var totalReplaced = 0
        let flattened = Self.flattenLineBreaks(in: replacement)
        let codeNormalized = replacement.replacingOccurrences(of: "\r\n", with: "\n")

        for index in storedBlocks.indices {
            let block = storedBlocks[index].block
            switch block.kind {
            case .codeBlock, .htmlBlock:
                let ranges = Self.utf16MatchRanges(in: block.plainText, query: query, options: options)
                guard !ranges.isEmpty else { continue }
                let updated = Self.replacingUTF16Ranges(ranges, in: block.plainText, with: codeNormalized)
                guard updated != block.plainText else { continue }
                storedBlocks[index].markDirty(runs: [InlineRun(text: updated)])
                totalReplaced += Self.changedRangeCount(ranges, in: block.plainText, replacement: codeNormalized)

            case .paragraph, .heading, .blockquote, .listItem, .htmlComment, .rawMarkdown:
                let ranges = Self.utf16MatchRanges(in: block.plainText, query: query, options: options)
                guard !ranges.isEmpty else { continue }
                let updatedRuns = Self.replacingUTF16Ranges(ranges, in: block.runs, with: flattened)
                guard updatedRuns != block.runs else { continue }
                storedBlocks[index].markDirty(runs: updatedRuns)
                totalReplaced += Self.changedRangeCount(ranges, in: block.plainText, replacement: flattened)

            case .table(var table):
                var tableChanged = false
                for row in 0..<table.rowCount {
                    for col in 0..<table.columnCount {
                        let coord = TableCellCoordinate(row: row, column: col)
                        guard let cell = table.cell(at: coord) else { continue }
                        let ranges = Self.utf16MatchRanges(in: cell.plainText, query: query, options: options)
                        guard !ranges.isEmpty else { continue }
                        let updatedRuns = Self.replacingUTF16Ranges(ranges, in: cell.runs, with: flattened)
                        guard updatedRuns != cell.runs else { continue }
                        table.setCell(TableCell(runs: updatedRuns), at: coord)
                        tableChanged = true
                        totalReplaced += Self.changedRangeCount(ranges, in: cell.plainText, replacement: flattened)
                    }
                }
                if tableChanged {
                    storedBlocks[index].markDirty(kind: .table(table))
                }

            case .thematicBreak, .image:
                break
            }
        }

        if totalReplaced > 0 {
            pendingTypingStyle = nil
            pendingTableCellTypingStyle = nil
            clampSelectionAfterBulkReplacement()
        }
        return totalReplaced
    }

    private func clampSelectionAfterBulkReplacement() {
        if let cellSel = activeTableCellSelection {
            setTableCellSelection(cellSel)
            return
        }
        guard let current = selection,
              let anchorIdx = blockIndex(for: current.anchor.blockID),
              let focusIdx = blockIndex(for: current.focus.blockID) else {
            return
        }
        let anchorBlock = storedBlocks[anchorIdx].block
        let focusBlock = storedBlocks[focusIdx].block
        let clampedAnchor = DocumentPosition(
            blockID: anchorBlock.id,
            utf16Offset: max(0, min(current.anchor.utf16Offset, maxSelectionOffset(for: anchorBlock)))
        )
        let clampedFocus = DocumentPosition(
            blockID: focusBlock.id,
            utf16Offset: max(0, min(current.focus.utf16Offset, maxSelectionOffset(for: focusBlock)))
        )
        selection = DocumentSelection(anchor: clampedAnchor, focus: clampedFocus)
    }

    internal static func replacingUTF16Ranges(
        _ sortedRanges: [Range<Int>],
        in text: String,
        with replacement: String
    ) -> String {
        guard !sortedRanges.isEmpty else { return text }
        let mutable = NSMutableString(string: text)
        for range in sortedRanges.reversed() {
            let start = max(0, min(range.lowerBound, mutable.length))
            let end = max(start, min(range.upperBound, mutable.length))
            mutable.replaceCharacters(in: NSRange(location: start, length: end - start), with: replacement)
        }
        return mutable as String
    }

    // MARK: - Internal Replace & Ordering Helpers

    private struct SingleReplaceOutcome {
        let afterKey: FindOrderKey
        let didMutate: Bool
    }

    internal enum FindSlotOrder: Comparable {
        case block
        case tableCell(row: Int, column: Int)

        static func < (lhs: FindSlotOrder, rhs: FindSlotOrder) -> Bool {
            switch (lhs, rhs) {
            case (.block, .block):
                return false
            case (.block, .tableCell):
                return true
            case (.tableCell, .block):
                return false
            case (.tableCell(let lr, let lc), .tableCell(let rr, let rc)):
                return lr != rr ? lr < rr : lc < rc
            }
        }
    }

    internal struct FindOrderKey: Comparable {
        let blockIndex: Int
        let slot: FindSlotOrder
        let utf16Offset: Int

        static func < (lhs: FindOrderKey, rhs: FindOrderKey) -> Bool {
            if lhs.blockIndex != rhs.blockIndex { return lhs.blockIndex < rhs.blockIndex }
            if lhs.slot != rhs.slot { return lhs.slot < rhs.slot }
            return lhs.utf16Offset < rhs.utf16Offset
        }
    }

    internal func orderKey(for match: FindMatch) -> FindOrderKey? {
        switch match.location {
        case .sourceBuffer:
            return FindOrderKey(blockIndex: 0, slot: .block, utf16Offset: match.utf16Range.lowerBound)
        case .block(let blockID):
            guard let blockIdx = blockIndex(for: blockID) else { return nil }
            return FindOrderKey(blockIndex: blockIdx, slot: .block, utf16Offset: match.utf16Range.lowerBound)
        case .tableCell(let blockID, let coordinate):
            guard let blockIdx = blockIndex(for: blockID) else { return nil }
            return FindOrderKey(
                blockIndex: blockIdx,
                slot: .tableCell(row: coordinate.row, column: coordinate.column),
                utf16Offset: match.utf16Range.lowerBound
            )
        }
    }

    private static func changedRangeCount(
        _ ranges: [Range<Int>],
        in text: String,
        replacement: String
    ) -> Int {
        let ns = text as NSString
        var count = 0
        for range in ranges {
            let nsRange = NSRange(location: range.lowerBound, length: range.count)
            if NSMaxRange(nsRange) <= ns.length, ns.substring(with: nsRange) != replacement {
                count += 1
            }
        }
        return count
    }

    private func replaceSingleMatchUnrecorded(
        _ match: FindMatch,
        with replacement: String
    ) -> SingleReplaceOutcome? {
        switch match.location {
        case .sourceBuffer:
            return nil

        case .block(let blockID):
            guard let index = blockIndex(for: blockID) else { return nil }
            let block = storedBlocks[index].block
            switch block.kind {
            case .codeBlock, .htmlBlock:
                let nsText = block.plainText as NSString
                let totalLen = nsText.length
                guard match.utf16Range.lowerBound >= 0,
                      match.utf16Range.upperBound <= totalLen,
                      match.utf16Range.lowerBound <= match.utf16Range.upperBound else {
                    return nil
                }
                let normalized = replacement.replacingOccurrences(of: "\r\n", with: "\n")
                let nsRange = NSRange(location: match.utf16Range.lowerBound, length: match.utf16Range.count)
                let updated = nsText.replacingCharacters(in: nsRange, with: normalized)
                let didMutate = (updated != block.plainText)
                if didMutate {
                    storedBlocks[index].markDirty(runs: [InlineRun(text: updated)])
                }
                let endOffset = match.utf16Range.lowerBound + (normalized as NSString).length
                activeTableCellSelection = nil
                pendingTypingStyle = nil
                selection = .collapsed(at: DocumentPosition(blockID: blockID, utf16Offset: endOffset))
                return SingleReplaceOutcome(
                    afterKey: FindOrderKey(blockIndex: index, slot: .block, utf16Offset: endOffset),
                    didMutate: didMutate
                )

            case .paragraph, .heading, .blockquote, .listItem, .htmlComment, .rawMarkdown:
                let totalLen = block.runs.utf16Length
                guard match.utf16Range.lowerBound >= 0,
                      match.utf16Range.upperBound <= totalLen,
                      match.utf16Range.lowerBound <= match.utf16Range.upperBound else {
                    return nil
                }
                let sanitized = Self.flattenLineBreaks(in: replacement)
                let updatedRuns = Self.replacingUTF16Ranges(
                    [match.utf16Range],
                    in: block.runs,
                    with: sanitized
                )
                let didMutate = (updatedRuns != block.runs)
                if didMutate {
                    storedBlocks[index].markDirty(runs: updatedRuns)
                }
                let endOffset = match.utf16Range.lowerBound + (sanitized as NSString).length
                activeTableCellSelection = nil
                pendingTypingStyle = nil
                selection = .collapsed(at: DocumentPosition(blockID: blockID, utf16Offset: endOffset))
                return SingleReplaceOutcome(
                    afterKey: FindOrderKey(blockIndex: index, slot: .block, utf16Offset: endOffset),
                    didMutate: didMutate
                )

            case .table, .thematicBreak, .image:
                return nil
            }

        case .tableCell(let blockID, let coordinate):
            guard let index = blockIndex(for: blockID),
                  case .table(var table) = storedBlocks[index].block.kind,
                  let cell = table.cell(at: coordinate) else {
                return nil
            }
            let totalLen = cell.runs.utf16Length
            guard match.utf16Range.lowerBound >= 0,
                  match.utf16Range.upperBound <= totalLen,
                  match.utf16Range.lowerBound <= match.utf16Range.upperBound else {
                return nil
            }
            let sanitized = Self.flattenLineBreaks(in: replacement)
            let updatedRuns = Self.replacingUTF16Ranges(
                [match.utf16Range],
                in: cell.runs,
                with: sanitized
            )
            let didMutate = (updatedRuns != cell.runs)
            if didMutate {
                table.setCell(TableCell(runs: updatedRuns), at: coordinate)
                storedBlocks[index].markDirty(kind: .table(table))
            }
            let endOffset = match.utf16Range.lowerBound + (sanitized as NSString).length
            pendingTableCellTypingStyle = nil
            activeTableCellSelection = TableCellSelection(
                blockID: blockID,
                coordinate: coordinate,
                utf16Range: endOffset..<endOffset
            )
            selection = .collapsed(at: DocumentPosition(blockID: blockID, utf16Offset: 0))
            return SingleReplaceOutcome(
                afterKey: FindOrderKey(
                    blockIndex: index,
                    slot: .tableCell(row: coordinate.row, column: coordinate.column),
                    utf16Offset: endOffset
                ),
                didMutate: didMutate
            )
        }
    }

    internal static func replacingUTF16Ranges(
        _ sortedRanges: [Range<Int>],
        in runs: [InlineRun],
        with replacement: String
    ) -> [InlineRun] {
        guard !sortedRanges.isEmpty else { return runs }
        let totalLen = runs.utf16Length
        var merged: [InlineRun] = []
        var cursor = 0

        for range in sortedRanges {
            let start = max(cursor, min(range.lowerBound, totalLen))
            let end = max(start, min(range.upperBound, totalLen))
            if start > cursor {
                for run in runs.sliced(utf16Start: cursor, utf16End: start) {
                    merged.appendMerged(run)
                }
            }
            if !replacement.isEmpty {
                let style: TypingStyle
                if let replacedFirst = runs.sliced(utf16Start: start, utf16End: end).first {
                    style = TypingStyle(
                        style: replacedFirst.style,
                        linkDestination: replacedFirst.linkDestination
                    )
                } else {
                    style = runs.styleAtInsertion(utf16Offset: start, isReplacingRange: true)
                }
                merged.appendMerged(
                    InlineRun(
                        text: replacement,
                        style: style.style,
                        linkDestination: style.linkDestination
                    )
                )
            }
            cursor = end
        }

        if cursor < totalLen {
            for run in runs.sliced(utf16Start: cursor, utf16End: totalLen) {
                merged.appendMerged(run)
            }
        }
        return merged.isEmpty ? [InlineRun(text: "")] : merged
    }

    /// Projects document-wide `FindMatch`es into segment-relative UTF-16 ranges for a `FlowSegment`.
    public func flowSegmentFindRanges(
        for segment: FlowSegment,
        matches: [FindMatch],
        currentMatchIndex: Int?
    ) -> FlowSegmentFindHighlights {
        guard !matches.isEmpty, !segment.blocks.isEmpty else {
            return FlowSegmentFindHighlights(allRanges: [], activeRange: nil)
        }

        var blockBaseOffsets: [BlockID: Int] = [:]
        var cursor = 0
        for block in segment.blocks {
            blockBaseOffsets[block.id] = cursor
            cursor += (block.plainText as NSString).length + 1
        }

        var allRanges: [Range<Int>] = []
        var activeRange: Range<Int>?

        for (index, match) in matches.enumerated() {
            guard case .block(let blockID) = match.location,
                  let baseOffset = blockBaseOffsets[blockID] else {
                continue
            }
            let segRange = (baseOffset + match.utf16Range.lowerBound)..<(baseOffset + match.utf16Range.upperBound)
            allRanges.append(segRange)
            if currentMatchIndex == index {
                activeRange = segRange
            }
        }

        return FlowSegmentFindHighlights(allRanges: allRanges, activeRange: activeRange)
    }

    // MARK: - Internal Search Helper

    internal static func utf16MatchRanges(
        in text: String,
        query: String,
        options: FindOptions
    ) -> [Range<Int>] {
        guard !query.isEmpty, !text.isEmpty else { return [] }
        let nsText = text as NSString
        let totalLen = nsText.length
        let compareOptions: NSString.CompareOptions = options.isCaseSensitive ? [.literal] : [.caseInsensitive]

        var ranges: [Range<Int>] = []
        var searchLocation = 0

        while searchLocation < totalLen {
            let searchRange = NSRange(location: searchLocation, length: totalLen - searchLocation)
            let found = nsText.range(of: query, options: compareOptions, range: searchRange)
            guard found.location != NSNotFound else { break }
            if found.length > 0 {
                ranges.append(found.location..<NSMaxRange(found))
                searchLocation = NSMaxRange(found)
            } else {
                searchLocation = found.location + 1
            }
        }
        return ranges
    }
}
