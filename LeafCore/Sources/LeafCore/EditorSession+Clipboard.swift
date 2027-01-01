import Foundation

/// Dual-format clipboard export payload written to `public.utf8-plain-text` (canonical Markdown)
/// and `public.html` (semantic HTML).
public struct ClipboardPayload: Equatable, Hashable, Sendable {
    public var markdown: String
    public var html: String

    public init(markdown: String, html: String) {
        self.markdown = markdown
        self.html = html
    }
}

/// Incoming clipboard representations provided to `EditorSession.paste(_:asPlainText:)`.
public struct ClipboardContent: Equatable, Hashable, Sendable {
    public var plainText: String?
    public var html: String?

    public init(plainText: String? = nil, html: String? = nil) {
        self.plainText = plainText
        self.html = html
    }
}

extension EditorSession {
    // MARK: - Copy & Cut (Dual-Format Markdown + Semantic HTML)

    /// Exports the active (or explicit) Document Selection or Table Cell selection into both
    /// canonical Markdown and semantic HTML. Returns `nil` when nothing is selected or in Source Mode.
    public func copySelection(_ explicitSelection: DocumentSelection? = nil) -> ClipboardPayload? {
        guard mode == .rendered else { return nil }

        let htmlSerializer = ClipboardHTMLSerializer()

        // 1. Active Table Cell selection takes precedence when no explicit DocumentSelection is supplied.
        if explicitSelection == nil, let cellSelection = activeTableCellSelection {
            guard !cellSelection.isCollapsed,
                  let index = blockIndex(for: cellSelection.blockID),
                  case .table(let table) = storedBlocks[index].block.kind,
                  let cell = table.cell(at: cellSelection.coordinate) else {
                return nil
            }
            let totalLen = cell.runs.utf16Length
            let start = max(0, min(cellSelection.utf16Range.lowerBound, totalLen))
            let end = max(start, min(cellSelection.utf16Range.upperBound, totalLen))
            guard start < end else { return nil }
            let slicedRuns = cell.runs.sliced(utf16Start: start, utf16End: end)
            return ClipboardPayload(
                markdown: serializer.serializeRuns(slicedRuns),
                html: htmlSerializer.serializeInlineRuns(slicedRuns)
            )
        }

        guard let targetSelection = explicitSelection ?? selection,
              let range = normalizedRange(for: targetSelection) else {
            return nil
        }

        // 2. Single-block selection handling (partial inline, full block, or focused atomic Heavy Block).
        if range.startIndex == range.endIndex {
            let stored = storedBlocks[range.startIndex]
            let block = stored.block

            if block.kind.isAtomicHeavyBlock {
                // Collapsed focus on an image or thematic break copies that atomic block;
                // a collapsed table without a range (when not in a cell) requires non-collapsed selection.
                let isCopyableCollapsedAtomic: Bool
                switch block.kind {
                case .image, .thematicBreak:
                    isCopyableCollapsedAtomic = true
                default:
                    isCopyableCollapsedAtomic = false
                }
                guard range.startOffset != range.endOffset || isCopyableCollapsedAtomic else {
                    return nil
                }
                let markdown = serializer.serializeCanonical(blocks: [stored], lineEnding: "\n")
                let html = htmlSerializer.serialize(blocks: [block])
                return ClipboardPayload(markdown: markdown, html: html)
            }

            guard range.startOffset < range.endOffset else {
                return nil
            }

            let totalLen = block.runs.utf16Length
            let isFullBlock = range.startOffset == 0 && range.endOffset >= totalLen

            if case .codeBlock = block.kind {
                if isFullBlock {
                    let markdown = serializer.serializeCanonical(blocks: [stored], lineEnding: "\n")
                    let html = htmlSerializer.serialize(blocks: [block])
                    return ClipboardPayload(markdown: markdown, html: html)
                }
                let ns = block.plainText as NSString
                let sub = ns.substring(with: NSRange(location: range.startOffset, length: range.endOffset - range.startOffset))
                let escaped = htmlSerializer.escapeHTMLText(sub)
                let html = sub.contains("\n") ? "<pre><code>\(escaped)</code></pre>" : "<code>\(escaped)</code>"
                return ClipboardPayload(markdown: sub, html: html)
            }

            let slicedRuns = block.runs.sliced(utf16Start: range.startOffset, utf16End: range.endOffset)
            if isFullBlock {
                let copyStored = StoredBlock(
                    block: Block(id: block.id, kind: block.kind, runs: slicedRuns, isDirty: true),
                    rawMarkdown: nil,
                    separatorBefore: nil,
                    listFormatting: stored.listFormatting
                )
                let markdown = serializer.serializeCanonical(blocks: [copyStored], lineEnding: "\n")
                let html = htmlSerializer.serialize(blocks: [copyStored.block])
                return ClipboardPayload(markdown: markdown, html: html)
            } else {
                return ClipboardPayload(
                    markdown: serializer.serializeRuns(slicedRuns),
                    html: htmlSerializer.serializeInlineRuns(slicedRuns)
                )
            }
        }

        // 3. Multi-block selection spanning Flow blocks and/or Heavy Blocks.
        var exportedStored: [StoredBlock] = []
        for idx in range.startIndex...range.endIndex {
            let stored = storedBlocks[idx]
            let block = stored.block

            if block.kind.isAtomicHeavyBlock {
                // Skip leading atomic block only if selection starts strictly at its trailing edge,
                // or trailing atomic block if selection ends strictly at its leading edge.
                if idx == range.startIndex && range.startOffset >= AtomicBlockEdge.trailing {
                    continue
                }
                if idx == range.endIndex && range.endOffset <= AtomicBlockEdge.leading {
                    continue
                }
                exportedStored.append(
                    StoredBlock(
                        block: Block(id: block.id, kind: block.kind, runs: block.runs, isDirty: true),
                        rawMarkdown: nil,
                        separatorBefore: nil,
                        listFormatting: stored.listFormatting
                    )
                )
                continue
            }

            let totalLen = block.runs.utf16Length
            let sliceStart = (idx == range.startIndex) ? range.startOffset : 0
            let sliceEnd = (idx == range.endIndex) ? range.endOffset : totalLen

            // Skip empty trailing/leading boundary blocks that have zero selected characters.
            if idx == range.startIndex && sliceStart >= totalLen && totalLen > 0 {
                continue
            }
            if idx == range.endIndex && sliceEnd == 0 && totalLen > 0 {
                continue
            }

            if case .codeBlock(let language) = block.kind {
                let ns = block.plainText as NSString
                let clampedStart = max(0, min(sliceStart, ns.length))
                let clampedEnd = max(clampedStart, min(sliceEnd, ns.length))
                let sub = ns.substring(with: NSRange(location: clampedStart, length: clampedEnd - clampedStart))
                exportedStored.append(
                    StoredBlock(
                        block: Block(id: block.id, kind: .codeBlock(language: language), runs: [InlineRun(text: sub)], isDirty: true),
                        rawMarkdown: nil,
                        separatorBefore: nil
                    )
                )
                continue
            }

            let slicedRuns = block.runs.sliced(utf16Start: sliceStart, utf16End: sliceEnd)
            let resolvedRuns = slicedRuns.isEmpty ? [InlineRun(text: "")] : slicedRuns
            let resolvedKind: BlockKind
            if idx == range.startIndex && sliceStart > 0 {
                // Partial tail of a heading behaves as paragraph text when pasted standalone.
                if case .heading = block.kind {
                    resolvedKind = .paragraph
                } else {
                    resolvedKind = block.kind
                }
            } else {
                resolvedKind = block.kind
            }
            exportedStored.append(
                StoredBlock(
                    block: Block(id: block.id, kind: resolvedKind, runs: resolvedRuns, isDirty: true),
                    rawMarkdown: nil,
                    separatorBefore: nil,
                    listFormatting: stored.listFormatting
                )
            )
        }

        guard !exportedStored.isEmpty else { return nil }
        let markdown = serializer.serializeCanonical(blocks: exportedStored, lineEnding: "\n")
        let html = htmlSerializer.serialize(blocks: exportedStored.map(\.block))
        return ClipboardPayload(markdown: markdown, html: html)
    }

    /// Cuts the active (or explicit) selection into a dual-format `ClipboardPayload`
    /// and deletes the selected content as a single atomic Undo transaction.
    @discardableResult
    public func cutSelection(_ explicitSelection: DocumentSelection? = nil) -> ClipboardPayload? {
        guard mode == .rendered, !isComposing else { return nil }
        return recordUndoMutation {
            if explicitSelection == nil, let cellSelection = activeTableCellSelection {
                guard let payload = copySelection(nil) else { return nil }
                _ = replaceTextInTableCell(
                    blockID: cellSelection.blockID,
                    coordinate: cellSelection.coordinate,
                    utf16Range: cellSelection.utf16Range,
                    with: ""
                )
                return payload
            }

            guard let targetSelection = explicitSelection ?? selection,
                  let payload = copySelection(targetSelection) else {
                return nil
            }

            if !targetSelection.isCollapsed {
                _ = replaceText(in: targetSelection, with: "")
            } else if let idx = blockIndex(for: targetSelection.focus.blockID),
                      storedBlocks[idx].block.kind.isAtomicHeavyBlock {
                _ = deleteHeavyBlock(at: targetSelection.focus.blockID)
            }
            return payload
        }
    }

    // MARK: - Paste (Markdown, Sanitized HTML, and Explicit Plain Text)

    /// Inserts clipboard content at the active selection as a single atomic Undo step.
    /// - When `asPlainText` is `true` (`Cmd+Shift+V`), inserts literal plain text without
    ///   parsing Markdown or HTML or triggering Input Rules.
    /// - When `asPlainText` is `false` (`Cmd+V`), parses Markdown or sanitizes HTML into
    ///   v1 CommonMark + GFM Blocks and Inline Runs, splitting or merging Flow Segments as needed.
    @discardableResult
    public func paste(_ content: ClipboardContent, asPlainText: Bool = false) -> Bool {
        guard mode == .rendered, !isComposing else { return false }

        if asPlainText {
            guard let text = content.plainText, !text.isEmpty else { return false }
            return pastePlainText(text)
        }

        let plain = content.plainText
        let hasPlain = plain.map { !$0.isEmpty } ?? false
        let html = content.html
        let hasHTML = html.map { !$0.isEmpty } ?? false
        guard hasPlain || hasHTML else { return false }

        return recordUndoMutation {
            pasteSmartUnrecorded(plainText: plain, html: html)
        }
    }

    /// Forces literal plain-text insertion at the active selection (`Cmd+Shift+V`),
    /// bypassing all Markdown/HTML parsing and Input Rules, as a single atomic Undo step.
    @discardableResult
    public func pastePlainText(_ text: String) -> Bool {
        guard mode == .rendered, !isComposing, !text.isEmpty else { return false }
        return recordUndoMutation {
            pastePlainTextUnrecorded(text)
        }
    }

    // MARK: - Internal Paste Implementations

    private func pasteSmartUnrecorded(plainText: String?, html: String?) -> Bool {
        // 1. Inside a Table Cell: parse inline formatting and flatten line breaks.
        if let cellSelection = activeTableCellSelection {
            let parsedBlocks = resolveSmartPasteBlocks(plainText: plainText, html: html)
            let runs = flattenBlocksToInlineRuns(parsedBlocks)
            guard !runs.isEmpty || !cellSelection.isCollapsed else { return false }
            return spliceRunsIntoTableCellUnrecorded(
                blockID: cellSelection.blockID,
                coordinate: cellSelection.coordinate,
                utf16Range: cellSelection.utf16Range,
                insertedRuns: runs
            )
        }

        // 2. Inside a single Code Block or HTML Block: always insert raw text without creating Blocks.
        if let current = selection,
           let range = normalizedRange(for: current),
           range.startIndex == range.endIndex,
           storedBlocks[range.startIndex].block.kind.isTextEditableHeavyBlock {
            let rawText: String
            if let plainText, !plainText.isEmpty {
                rawText = plainText
            } else if let html, !html.isEmpty {
                rawText = ClipboardHTMLConverter().convert(html).plainText
            } else {
                rawText = ""
            }
            guard !rawText.isEmpty || range.startOffset != range.endOffset else { return false }
            _ = replaceText(in: current, with: rawText)
            return true
        }

        // 3. Flow Blocks, Heavy Blocks, or cross-block selection: parse into Blocks and splice.
        let pastedBlocks = resolveSmartPasteBlocks(plainText: plainText, html: html)
        guard !pastedBlocks.isEmpty else {
            if let current = selection, !current.isCollapsed {
                _ = replaceText(in: current, with: "")
                return true
            }
            return false
        }
        return spliceParsedBlocksUnrecorded(pastedBlocks)
    }

    private func resolveSmartPasteBlocks(plainText: String?, html: String?) -> [StoredBlock] {
        let hasPlain = plainText.map { !$0.isEmpty } ?? false
        let hasHTML = html.map { !$0.isEmpty } ?? false

        if let html, hasHTML {
            let converted = ClipboardHTMLConverter().convert(html)
            if converted.hasSemanticFormatting && !converted.blocks.isEmpty {
                return converted.blocks
            }
            // Non-semantic HTML (e.g. syntax-colored spans from VS Code or plain wrapper divs):
            // prefer Markdown parsing of plainText when available.
            if let plainText, hasPlain {
                return parseMarkdownForPaste(plainText)
            }
            return converted.blocks
        }

        if let plainText, hasPlain {
            return parseMarkdownForPaste(plainText)
        }
        return []
    }

    internal func parseMarkdownForPaste(_ raw: String) -> [StoredBlock] {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        guard !normalized.isEmpty else { return [] }

        let isSingleLine = !normalized.contains("\n")
        if isSingleLine && normalized.allSatisfy({ $0 == " " || $0 == "\t" }) {
            return [
                StoredBlock(
                    block: Block(kind: .paragraph, runs: [InlineRun(text: normalized)], isDirty: true),
                    rawMarkdown: nil,
                    separatorBefore: nil
                )
            ]
        }

        let parsed = parser.parse(normalized)
        var blocks: [StoredBlock] = parsed.blocks.map { stored in
            StoredBlock(
                block: Block(
                    id: BlockID(),
                    kind: stored.block.kind,
                    runs: stored.block.runs,
                    isDirty: true
                ),
                rawMarkdown: nil,
                separatorBefore: nil,
                listFormatting: stored.listFormatting
            )
        }

        // Preserve leading/trailing spaces on single-line inline Markdown paste (cmark trims paragraph edges).
        if isSingleLine,
           blocks.count == 1,
           blocks[0].block.kind == .paragraph {
            let leadingSpaces = String(normalized.prefix(while: { $0 == " " }))
            let trailingSpaces = String(normalized.reversed().prefix(while: { $0 == " " }).reversed())
            if !leadingSpaces.isEmpty || !trailingSpaces.isEmpty {
                var runs: [InlineRun] = []
                if !leadingSpaces.isEmpty {
                    runs.appendMerged(InlineRun(text: leadingSpaces))
                }
                for run in blocks[0].block.runs {
                    runs.appendMerged(run)
                }
                if !trailingSpaces.isEmpty {
                    runs.appendMerged(InlineRun(text: trailingSpaces))
                }
                blocks[0].block.runs = runs.isEmpty ? [InlineRun(text: "")] : runs
            }
        }

        return blocks
    }

    private func pastePlainTextUnrecorded(_ raw: String) -> Bool {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")

        // 1. Inside a Table Cell: flatten line breaks and insert literal plain run without Input Rules.
        if let cellSelection = activeTableCellSelection {
            let singleLine = Self.flattenLineBreaks(in: normalized)
            let insertionStyle = currentTableCellTypingStyle(
                blockID: cellSelection.blockID,
                coordinate: cellSelection.coordinate,
                utf16Offset: cellSelection.utf16Range.lowerBound,
                isReplacingRange: !cellSelection.isCollapsed
            )
            let run = InlineRun(
                text: singleLine,
                style: insertionStyle.style,
                linkDestination: insertionStyle.linkDestination
            )
            return spliceRunsIntoTableCellUnrecorded(
                blockID: cellSelection.blockID,
                coordinate: cellSelection.coordinate,
                utf16Range: cellSelection.utf16Range,
                insertedRuns: singleLine.isEmpty ? [] : [run]
            )
        }

        // 2. Inside a single Code Block or HTML Block: insert raw text directly.
        if let current = selection,
           let range = normalizedRange(for: current),
           range.startIndex == range.endIndex,
           storedBlocks[range.startIndex].block.kind.isTextEditableHeavyBlock {
            _ = replaceText(in: current, with: normalized)
            return true
        }

        // 3. Delete any non-collapsed selection first, then splice literal plain lines without Input Rules.
        if let current = selection, !current.isCollapsed {
            _ = replaceText(in: current, with: "")
        }

        guard let caret = resolvedCaretPosition(),
              let targetIndex = blockIndex(for: caret.blockID) else {
            return false
        }

        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        // If focused on an atomic Heavy Block, insert plain paragraphs below it without deleting it.
        if storedBlocks[targetIndex].block.kind.isAtomicHeavyBlock {
            let newBlocks = lines.map { line in
                StoredBlock(
                    block: Block(kind: .paragraph, runs: [InlineRun(text: line)], isDirty: true),
                    rawMarkdown: nil,
                    separatorBefore: nil
                )
            }
            storedBlocks.insert(contentsOf: newBlocks, at: targetIndex + 1)
            let last = newBlocks[newBlocks.count - 1].block
            finalizeStructuralPaste(
                insertionStartIndex: targetIndex + 1,
                followingIndex: targetIndex + 1 + newBlocks.count,
                caret: DocumentPosition(blockID: last.id, utf16Offset: last.runs.utf16Length)
            )
            pendingTypingStyle = nil
            return true
        }

        let targetRuns = storedBlocks[targetIndex].block.runs
        let totalLen = targetRuns.utf16Length
        let offset = max(0, min(caret.utf16Offset, totalLen))
        let prefixRuns = targetRuns.sliced(utf16Start: 0, utf16End: offset)
        let suffixRuns = targetRuns.sliced(utf16Start: offset, utf16End: totalLen)
        pendingTypingStyle = nil

        if lines.count == 1 {
            var merged = prefixRuns
            if !lines[0].isEmpty {
                merged.appendMerged(InlineRun(text: lines[0]))
            }
            for run in suffixRuns {
                merged.appendMerged(run)
            }
            storedBlocks[targetIndex].markDirty(runs: merged)
            let nextCaret = DocumentPosition(
                blockID: storedBlocks[targetIndex].block.id,
                utf16Offset: offset + (lines[0] as NSString).length
            )
            self.selection = .collapsed(at: nextCaret)
            return true
        }

        var firstRuns = prefixRuns
        if !lines[0].isEmpty {
            firstRuns.appendMerged(InlineRun(text: lines[0]))
        }
        storedBlocks[targetIndex].markDirty(runs: firstRuns)

        var inserted: [StoredBlock] = []
        for idx in 1..<lines.count {
            let isLast = idx == lines.count - 1
            var runs: [InlineRun] = []
            if !lines[idx].isEmpty {
                runs.appendMerged(InlineRun(text: lines[idx]))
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

        storedBlocks.insert(contentsOf: inserted, at: targetIndex + 1)
        let lastBlock = inserted[inserted.count - 1].block
        let lastLineLen = (lines[lines.count - 1] as NSString).length
        finalizeStructuralPaste(
            insertionStartIndex: targetIndex + 1,
            followingIndex: targetIndex + 1 + inserted.count,
            caret: DocumentPosition(blockID: lastBlock.id, utf16Offset: lastLineLen)
        )
        return true
    }

    private func spliceRunsIntoTableCellUnrecorded(
        blockID: BlockID,
        coordinate: TableCellCoordinate,
        utf16Range: Range<Int>,
        insertedRuns: [InlineRun]
    ) -> Bool {
        guard let index = blockIndex(for: blockID),
              case .table(var table) = storedBlocks[index].block.kind,
              let cell = table.cell(at: coordinate) else {
            return false
        }

        let totalLen = cell.runs.utf16Length
        let start = max(0, min(utf16Range.lowerBound, totalLen))
        let end = max(start, min(utf16Range.upperBound, totalLen))
        pendingTableCellTypingStyle = nil

        var merged = cell.runs.sliced(utf16Start: 0, utf16End: start)
        for run in insertedRuns {
            let flattened = Self.flattenLineBreaks(in: run.text)
            guard !flattened.isEmpty else { continue }
            merged.appendMerged(InlineRun(text: flattened, style: run.style, linkDestination: run.linkDestination))
        }
        let insertedLen = insertedRuns.reduce(0) { $0 + (Self.flattenLineBreaks(in: $1.text) as NSString).length }
        for run in cell.runs.sliced(utf16Start: end, utf16End: totalLen) {
            merged.appendMerged(run)
        }
        if merged.isEmpty {
            merged = [InlineRun(text: "")]
        }

        table.setCell(TableCell(runs: merged), at: coordinate)
        storedBlocks[index].markDirty(kind: .table(table))

        let caretOffset = start + insertedLen
        if let lastInserted = insertedRuns.last,
           lastInserted.style.contains(.code) || lastInserted.linkDestination != nil {
            pendingTableCellTypingStyle = PendingTableCellTypingStyle(
                style: .plain,
                blockID: blockID,
                coordinate: coordinate,
                utf16Offset: caretOffset
            )
        }
        activeTableCellSelection = TableCellSelection(
            blockID: blockID,
            coordinate: coordinate,
            utf16Range: caretOffset..<caretOffset
        )
        selection = .collapsed(at: DocumentPosition(blockID: blockID, utf16Offset: 0))
        return true
    }

    private func spliceParsedBlocksUnrecorded(_ pastedBlocks: [StoredBlock]) -> Bool {
        guard !pastedBlocks.isEmpty else { return false }

        var replacedWholeBlock = false
        if let current = selection, !current.isCollapsed {
            if let range = normalizedRange(for: current),
               range.startIndex == range.endIndex,
               range.startOffset == 0,
               range.endOffset >= maxSelectionOffset(for: storedBlocks[range.startIndex].block) {
                replacedWholeBlock = true
            }
            _ = replaceText(in: current, with: "")
        }

        guard let caret = resolvedCaretPosition(),
              let targetIndex = blockIndex(for: caret.blockID) else {
            return false
        }

        pendingTypingStyle = nil
        activeTableCellSelection = nil

        let targetBlock = storedBlocks[targetIndex].block

        // Case 0: Caret sits on an atomic Heavy Block -> insert pasted blocks immediately below it.
        if targetBlock.kind.isAtomicHeavyBlock {
            storedBlocks.insert(contentsOf: pastedBlocks, at: targetIndex + 1)
            finalizeStructuralPaste(
                insertionStartIndex: targetIndex + 1,
                followingIndex: targetIndex + 1 + pastedBlocks.count,
                caret: trailingCaretPosition(for: pastedBlocks[pastedBlocks.count - 1].block)
            )
            return true
        }

        let targetRuns = targetBlock.runs
        let totalLen = targetRuns.utf16Length
        let offset = max(0, min(caret.utf16Offset, totalLen))

        // Case 1: Single pasted paragraph -> splice its InlineRuns into the current Flow block.
        if pastedBlocks.count == 1 && pastedBlocks[0].block.kind == .paragraph {
            let insertedRuns = pastedBlocks[0].block.runs
            var merged = targetRuns.sliced(utf16Start: 0, utf16End: offset)
            for run in insertedRuns {
                merged.appendMerged(run)
            }
            for run in targetRuns.sliced(utf16Start: offset, utf16End: totalLen) {
                merged.appendMerged(run)
            }
            storedBlocks[targetIndex].markDirty(runs: merged)
            let nextCaret = DocumentPosition(
                blockID: targetBlock.id,
                utf16Offset: offset + insertedRuns.utf16Length
            )
            if let lastInserted = insertedRuns.last,
               lastInserted.style.contains(.code) || lastInserted.linkDestination != nil {
                pendingTypingStyle = PendingTypingStyle(style: .plain, position: nextCaret)
            }
            self.selection = .collapsed(at: nextCaret)
            return true
        }

        // Case 2: Current block is an empty paragraph, OR was emptied by replacing a whole block selection ->
        // replace it in place so structured blocks (e.g. `# Old` replaced by `## New` or a table) leave no orphan.
        if totalLen == 0 && (targetBlock.kind == .paragraph || replacedWholeBlock) {
            let leadingSeparator = targetIndex == 0 ? storedBlocks[0].separatorBefore : nil
            var replacement = pastedBlocks
            if targetIndex == 0 {
                replacement[0].separatorBefore = leadingSeparator ?? ""
            }
            storedBlocks.replaceSubrange(targetIndex...targetIndex, with: replacement)
            finalizeStructuralPaste(
                insertionStartIndex: targetIndex,
                followingIndex: targetIndex + replacement.count,
                caret: trailingCaretPosition(for: replacement[replacement.count - 1].block)
            )
            return true
        }

        // Case 3: Multi-block or non-paragraph block pasted into a non-empty Flow block.
        let prefixRuns = targetRuns.sliced(utf16Start: 0, utf16End: offset)
        let suffixRuns = targetRuns.sliced(utf16Start: offset, utf16End: totalLen)

        var blocksToInsert = pastedBlocks
        let insertionIndex = targetIndex + 1

        if offset == 0 {
            // Insert before targetBlock; preserve leading document separator if index 0.
            let leadingSeparator = targetIndex == 0 ? storedBlocks[0].separatorBefore : nil
            if targetIndex == 0 {
                blocksToInsert[0].separatorBefore = leadingSeparator ?? ""
                storedBlocks[0].separatorBefore = nil
            }
            // Only merge a trailing pasted paragraph into targetBlock when targetBlock is also a plain paragraph;
            // structured blocks (heading/blockquote/listItem) keep their block kind intact below the pasted blocks.
            if blocksToInsert.last?.block.kind == .paragraph && targetBlock.kind == .paragraph {
                let lastIdx = blocksToInsert.count - 1
                let pastedLen = blocksToInsert[lastIdx].block.runs.utf16Length
                var merged = blocksToInsert[lastIdx].block.runs
                for run in targetRuns {
                    merged.appendMerged(run)
                }
                blocksToInsert[lastIdx].block.runs = merged.isEmpty ? [InlineRun(text: "")] : merged
                storedBlocks.replaceSubrange(targetIndex...targetIndex, with: blocksToInsert)
                finalizeStructuralPaste(
                    insertionStartIndex: targetIndex,
                    followingIndex: targetIndex + blocksToInsert.count,
                    caret: DocumentPosition(blockID: blocksToInsert[lastIdx].block.id, utf16Offset: pastedLen)
                )
                return true
            }

            storedBlocks.insert(contentsOf: blocksToInsert, at: targetIndex)
            finalizeStructuralPaste(
                insertionStartIndex: targetIndex,
                followingIndex: targetIndex + blocksToInsert.count,
                caret: trailingCaretPosition(for: blocksToInsert[blocksToInsert.count - 1].block)
            )
            return true
        }

        // offset > 0:
        if blocksToInsert[0].block.kind == .paragraph {
            var firstMerged = prefixRuns
            for run in blocksToInsert[0].block.runs {
                firstMerged.appendMerged(run)
            }
            storedBlocks[targetIndex].markDirty(runs: firstMerged)
            blocksToInsert.removeFirst()
        } else if offset < totalLen {
            storedBlocks[targetIndex].markDirty(runs: prefixRuns)
        }
        // Note: if offset == totalLen and blocksToInsert[0] is NOT a paragraph,
        // targetBlock is untouched and intentionally stays clean (preserving its rawMarkdown!).

        let finalCaret: DocumentPosition
        if !suffixRuns.isEmpty {
            if let lastIdx = blocksToInsert.indices.last,
               blocksToInsert[lastIdx].block.kind == .paragraph {
                let pastedLen = blocksToInsert[lastIdx].block.runs.utf16Length
                var lastMerged = blocksToInsert[lastIdx].block.runs
                for run in suffixRuns {
                    lastMerged.appendMerged(run)
                }
                blocksToInsert[lastIdx].block.runs = lastMerged.isEmpty ? [InlineRun(text: "")] : lastMerged
                finalCaret = DocumentPosition(
                    blockID: blocksToInsert[lastIdx].block.id,
                    utf16Offset: pastedLen
                )
            } else {
                let trailingKind: BlockKind
                if case .heading = targetBlock.kind {
                    trailingKind = .paragraph
                } else {
                    trailingKind = targetBlock.kind
                }
                let trailingBlock = StoredBlock(
                    block: Block(kind: trailingKind, runs: suffixRuns, isDirty: true),
                    rawMarkdown: nil,
                    separatorBefore: nil,
                    listFormatting: storedBlocks[targetIndex].listFormatting
                )
                let caretBlock = blocksToInsert.last?.block ?? storedBlocks[targetIndex].block
                finalCaret = trailingCaretPosition(for: caretBlock)
                blocksToInsert.append(trailingBlock)
            }
        } else {
            let caretBlock = blocksToInsert.last?.block ?? storedBlocks[targetIndex].block
            finalCaret = trailingCaretPosition(for: caretBlock)
        }

        storedBlocks.insert(contentsOf: blocksToInsert, at: insertionIndex)
        finalizeStructuralPaste(
            insertionStartIndex: insertionIndex,
            followingIndex: insertionIndex + blocksToInsert.count,
            caret: finalCaret
        )
        return true
    }

    private func finalizeStructuralPaste(
        insertionStartIndex: Int,
        followingIndex: Int,
        caret: DocumentPosition
    ) {
        resetSeparatorIfNeeded(at: followingIndex)
        renumberJoinedOrderedList(at: insertionStartIndex)
        renumberJoinedOrderedList(at: followingIndex)
        hasStructuralChanges = true
        syncFlowSegmentIDs()
        self.selection = .collapsed(at: caret)
    }

    private func flattenBlocksToInlineRuns(_ blocks: [StoredBlock]) -> [InlineRun] {
        var result: [InlineRun] = []
        for (idx, stored) in blocks.enumerated() {
            if idx > 0 && !result.isEmpty {
                result.appendMerged(InlineRun(text: " "))
            }
            let block = stored.block
            switch block.kind {
            case .table(let table):
                let allRows = [table.headers] + table.rows
                for (rIdx, row) in allRows.enumerated() {
                    if rIdx > 0 { result.appendMerged(InlineRun(text: " ")) }
                    for (cIdx, cell) in row.enumerated() {
                        if cIdx > 0 { result.appendMerged(InlineRun(text: " ")) }
                        for run in cell.runs {
                            result.appendMerged(run)
                        }
                    }
                }
            case .image(let image):
                let label = image.altText.isEmpty ? image.source : image.altText
                if !label.isEmpty {
                    result.appendMerged(InlineRun(text: label))
                }
            case .thematicBreak:
                break
            case .codeBlock:
                let flat = Self.flattenLineBreaks(in: block.plainText)
                if !flat.isEmpty {
                    result.appendMerged(InlineRun(text: flat, style: .code))
                }
            case .paragraph, .heading, .blockquote, .listItem, .htmlComment, .htmlBlock, .rawMarkdown:
                for run in block.runs {
                    result.appendMerged(run)
                }
            }
        }
        return result
    }

    private func resolvedCaretPosition() -> DocumentPosition? {
        if let focus = selection?.focus, blockIndex(for: focus.blockID) != nil {
            return focus
        }
        if let last = storedBlocks.last?.block {
            return trailingCaretPosition(for: last)
        }
        return nil
    }

    private func trailingCaretPosition(for block: Block) -> DocumentPosition {
        if block.kind.isAtomicHeavyBlock {
            return DocumentPosition(blockID: block.id, utf16Offset: AtomicBlockEdge.leading)
        }
        return DocumentPosition(blockID: block.id, utf16Offset: block.runs.utf16Length)
    }

    private func resetSeparatorIfNeeded(at index: Int) {
        guard index > 0 && index < storedBlocks.count else { return }
        let prevKind = storedBlocks[index - 1].block.kind
        let currKind = storedBlocks[index].block.kind
        let expected = serializer.canonicalSeparator(between: prevKind, and: currKind, lineEnding: lineEnding)
        if let existing = storedBlocks[index].separatorBefore, existing != expected {
            let existingHasBlankLine = existing.contains("\n\n") || existing.contains("\r\n\r\n")
            let expectedHasBlankLine = expected.contains("\n\n") || expected.contains("\r\n\r\n")
            if existingHasBlankLine != expectedHasBlankLine {
                storedBlocks[index].separatorBefore = nil
            }
        }
    }
}
