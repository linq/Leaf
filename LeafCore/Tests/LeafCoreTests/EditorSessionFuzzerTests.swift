import Foundation
import Testing
import LeafCore

// MARK: - Deterministic PRNG (SplitMix64, zero external dependencies)

private struct SplitMix64: RandomNumberGenerator, Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(in range: Range<Int>) -> Int {
        precondition(!range.isEmpty, "Range must not be empty")
        let span = UInt64(range.upperBound - range.lowerBound)
        return range.lowerBound + Int(next() % span)
    }

    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        nextInt(in: range.lowerBound..<(range.upperBound + 1))
    }

    mutating func nextBool(percentTrue: Int = 50) -> Bool {
        nextInt(in: 0..<100) < percentTrue
    }

    mutating func pick<T>(from items: [T]) -> T {
        precondition(!items.isEmpty, "Cannot pick from empty array")
        return items[nextInt(in: 0..<items.count)]
    }

    mutating func pickWeighted<T>(from items: [(weight: Int, value: T)]) -> T {
        let total = items.reduce(0) { $0 + max(0, $1.weight) }
        precondition(total > 0, "Total weight must be positive")
        var roll = nextInt(in: 0..<total)
        for item in items {
            let w = max(0, item.weight)
            if roll < w {
                return item.value
            }
            roll -= w
        }
        return items[items.count - 1].value
    }
}

// MARK: - Seed Documents

private struct FuzzSeedDocument: Sendable {
    let name: String
    let markdown: String
}

private enum FuzzSeeds {
    static let empty = FuzzSeedDocument(
        name: "empty",
        markdown: ""
    )

    static let comprehensive = FuzzSeedDocument(
        name: "comprehensive",
        markdown: """
        # Leaf Reliability Spec

        Intro paragraph with **bold**, *italic*, ~~strike~~, `code`, [Leaf](https://leaf.app), and 中文🌿 text.

        ## Quotes and Lists

        > Outer quote line
        >
        > > Nested quote line

        - Bullet alpha
          - Nested bullet beta
        - [ ] Open task item
        - [x] Completed task item

        1. First ordered item
           1. Nested ordered child
        2. Second ordered item

        | Feature | Status | Score |
        | :--- | :---: | ---: |
        | **Parser** | `ready` | 100 |
        | *Editor* | [docs](https://example.com) | 95 |

        ```swift
        func greet(_ name: String) -> String {
            return "Hello, \\(name)!"
        }
        ```

        ![Architecture Diagram](./assets/arch.png "System Overview")

        ---

        <!-- standalone html comment -->

        <div align="center">
          <h3>Leaf Native</h3>
        </div>

        Closing paragraph after heavy blocks.
        """ + "\n"
    )

    static let externalRefLinksAndMixedLineEndings = FuzzSeedDocument(
        name: "external_ref_links_mixed_crlf",
        markdown:
            "#   Legacy Heading  ###\r\n" +
            "\r\n" +
            "Read [Leaf Docs][leaf] and [Spec][spec] with *untouched* styling.\r\n" +
            "\r\n" +
            "[leaf]: https://leaf.app \"Leaf Website\"\r\n" +
            "[spec]: https://commonmark.org\n" +
            "  \"CommonMark Spec\"\n" +
            "\n" +
            "- Keep asterisk item\n" +
            "- Second item with **bold**\r\n" +
            "\r\n" +
            "```markdown\r\n" +
            "[fake]: https://not-a-definition.example\n" +
            "let x = 1\r\n" +
            "```\n" +
            "\n" +
            "| Col A | Col B |\r\n" +
            "| --- | ---: |\r\n" +
            "| alpha | 42 |\n" +
            "\n" +
            "Footer paragraph.\r\n"
    )

    static let referenceDefinitionsOnly = FuzzSeedDocument(
        name: "ref_defs_only",
        markdown: "[alpha]: https://alpha.example \"Alpha\"\n[beta]: https://beta.example\n"
    )

    static let all: [FuzzSeedDocument] = [
        empty,
        comprehensive,
        externalRefLinksAndMixedLineEndings,
        referenceDefinitionsOnly
    ]
}

// MARK: - Configuration & Failure Reporting

private struct FuzzConfig: Sendable {
    let startSeed: UInt64
    let seedCount: Int
    let stepsPerSeed: Int
    let documentFilter: String?
    let isEnvOverridden: Bool

    static func load(defaultSeedCount: Int, defaultSteps: Int) -> FuzzConfig {
        let env = ProcessInfo.processInfo.environment
        let startSeed = env["LEAF_FUZZ_SEED_START"].flatMap(UInt64.init) ?? 1
        let seedCount = env["LEAF_FUZZ_SEEDS"].flatMap(Int.init).map { max(1, $0) } ?? defaultSeedCount
        let stepsPerSeed = env["LEAF_FUZZ_STEPS"].flatMap(Int.init).map { max(1, $0) } ?? defaultSteps
        let documentFilter = env["LEAF_FUZZ_DOCUMENT"].flatMap { $0.isEmpty ? nil : $0 }
        let overridden = env["LEAF_FUZZ_SEED_START"] != nil
            || env["LEAF_FUZZ_SEEDS"] != nil
            || env["LEAF_FUZZ_STEPS"] != nil
            || documentFilter != nil
        return FuzzConfig(
            startSeed: startSeed,
            seedCount: seedCount,
            stepsPerSeed: stepsPerSeed,
            documentFilter: documentFilter,
            isEnvOverridden: overridden
        )
    }

    var documents: [FuzzSeedDocument] {
        guard let documentFilter else { return FuzzSeeds.all }
        let filtered = FuzzSeeds.all.filter { $0.name == documentFilter }
        return filtered.isEmpty ? FuzzSeeds.all : filtered
    }
}

private struct FuzzContext: Sendable {
    let testName: String
    let seed: UInt64
    let documentName: String
    let step: Int
    let totalSteps: Int
    let trace: [String]
}

private struct FuzzFailure: Error, CustomStringConvertible {
    let context: FuzzContext
    let reason: String

    var description: String {
        let trace = context.trace
        let recentTrace = trace.suffix(30).enumerated().map { idx, entry in
            let stepIndex = max(0, trace.count - min(30, trace.count)) + idx + 1
            return "  [\(stepIndex)] \(entry)"
        }.joined(separator: "\n")
        return """
        Fuzz invariant failure: \(reason)
        Reproduce: LEAF_FUZZ_SEED_START=\(context.seed) LEAF_FUZZ_SEEDS=1 LEAF_FUZZ_STEPS=\(context.totalSteps) LEAF_FUZZ_DOCUMENT=\(context.documentName) swift test --package-path LeafCore --filter EditorSessionFuzzerTests/\(context.testName)
        Test: \(context.testName) | Seed: \(context.seed) | Document: \(context.documentName) | Step: \(context.step)/\(context.totalSteps)
        Recent operations (\(min(30, trace.count)) of \(trace.count)):
        \(recentTrace)
        """
    }
}

// MARK: - Invariant Checker (Strict Public Seam Only)

private enum FuzzInvariantChecker {
    static func verifyAll(
        session: EditorSession,
        context: FuzzContext
    ) throws {
        func fail(_ message: String) throws -> Never {
            throw FuzzFailure(context: context, reason: message)
        }

        let blocks = session.blocks

        // 1. blocks non-empty and all BlockIDs unique
        if blocks.isEmpty {
            try fail("session.blocks is empty")
        }
        var blockByID: [BlockID: (index: Int, block: Block)] = [:]
        blockByID.reserveCapacity(blocks.count)
        for (idx, block) in blocks.enumerated() {
            if blockByID[block.id] != nil {
                try fail("Duplicate BlockID \(block.id.rawValue) at index \(idx)")
            }
            blockByID[block.id] = (idx, block)
        }

        // 2. Block and InlineRun structural validity
        for (idx, block) in blocks.enumerated() {
            try verifyBlockStructure(block, index: idx, fail: fail)
        }

        // 3. Selection and TableCellSelection validity
        if session.mode == .rendered {
            if let selection = session.selection {
                guard let anchorInfo = blockByID[selection.anchor.blockID] else {
                    try fail("selection.anchor references missing blockID \(selection.anchor.blockID.rawValue)")
                }
                guard let focusInfo = blockByID[selection.focus.blockID] else {
                    try fail("selection.focus references missing blockID \(selection.focus.blockID.rawValue)")
                }
                let anchorMax = maxSelectionOffset(for: anchorInfo.block)
                let focusMax = maxSelectionOffset(for: focusInfo.block)
                if selection.anchor.utf16Offset < 0 || selection.anchor.utf16Offset > anchorMax {
                    try fail("selection.anchor.utf16Offset \(selection.anchor.utf16Offset) out of bounds 0...\(anchorMax) for block \(anchorInfo.index) (\(anchorInfo.block.kind))")
                }
                if selection.focus.utf16Offset < 0 || selection.focus.utf16Offset > focusMax {
                    try fail("selection.focus.utf16Offset \(selection.focus.utf16Offset) out of bounds 0...\(focusMax) for block \(focusInfo.index) (\(focusInfo.block.kind))")
                }
                // Exercise observable selection queries to ensure no out-of-bounds crash.
                _ = session.plainText(in: selection)
                _ = session.hasCrossBlockSelection
                _ = session.usesCanvasCrossSegmentHighlight
                _ = session.currentTypingStyle
                for block in blocks {
                    _ = session.selectionHighlight(forBlockID: block.id)
                }
            }

            if let cellSel = session.activeTableCellSelection {
                guard let info = blockByID[cellSel.blockID] else {
                    try fail("activeTableCellSelection references missing blockID \(cellSel.blockID.rawValue)")
                }
                guard case .table(let table) = info.block.kind else {
                    try fail("activeTableCellSelection points to non-table block \(info.index) (\(info.block.kind))")
                }
                let coord = cellSel.coordinate
                if coord.row < 0 || coord.row >= table.rowCount || coord.column < 0 || coord.column >= table.columnCount {
                    try fail("activeTableCellSelection coordinate (\(coord.row), \(coord.column)) out of bounds for table \(table.rowCount)x\(table.columnCount)")
                }
                guard let cell = table.cell(at: coord) else {
                    try fail("table.cell(at:) returned nil for in-bounds coordinate (\(coord.row), \(coord.column))")
                }
                let cellLen = (cell.plainText as NSString).length
                if cellSel.utf16Range.lowerBound < 0
                    || cellSel.utf16Range.upperBound > cellLen
                    || cellSel.utf16Range.lowerBound > cellSel.utf16Range.upperBound {
                    try fail("activeTableCellSelection utf16Range \(cellSel.utf16Range) out of bounds 0...\(cellLen)")
                }
                _ = session.tableCellPlainText(in: cellSel)
            }
        } else {
            if session.activeTableCellSelection != nil {
                try fail("activeTableCellSelection must be nil in Source Mode")
            }
            if session.sourceText != session.serializeMarkdown() {
                try fail("In Source Mode, sourceText diverged from serializeMarkdown()")
            }
        }

        // 4. CanvasProjection coverage, ordering, uniqueness, and non-adjacent FlowSegments
        let projection = session.canvasProjection
        var projectedBlocks: [Block] = []
        projectedBlocks.reserveCapacity(blocks.count)
        var seenItemIDs: Set<UUID> = []
        var previousWasFlow = false

        for (itemIdx, item) in projection.items.enumerated() {
            if !seenItemIDs.insert(item.id).inserted {
                try fail("Duplicate CanvasItem.id \(item.id) at projection index \(itemIdx)")
            }
            switch item {
            case .flowSegment(let segment):
                if segment.blocks.isEmpty {
                    try fail("Empty FlowSegment at projection index \(itemIdx)")
                }
                if previousWasFlow {
                    try fail("Adjacent FlowSegments found at projection index \(itemIdx - 1) and \(itemIdx)")
                }
                for block in segment.blocks {
                    if block.kind.isHeavyBlock {
                        try fail("Heavy Block \(block.kind) placed inside FlowSegment at projection index \(itemIdx)")
                    }
                    projectedBlocks.append(block)
                }
                // Exercise segment UTF-16 offset projection invariants.
                let segLen = (segment.plainText as NSString).length
                if let startPos = segment.documentPosition(forSegmentUTF16Offset: 0) {
                    if startPos.blockID != segment.blocks[0].id || startPos.utf16Offset != 0 {
                        try fail("FlowSegment offset 0 mapped to unexpected position \(startPos)")
                    }
                } else {
                    try fail("FlowSegment.documentPosition(forSegmentUTF16Offset: 0) returned nil")
                }
                if let endPos = segment.documentPosition(forSegmentUTF16Offset: segLen),
                   let lastBlock = segment.blocks.last {
                    let expectedEnd = (lastBlock.plainText as NSString).length
                    if endPos.blockID != lastBlock.id || endPos.utf16Offset != expectedEnd {
                        try fail("FlowSegment end offset \(segLen) mapped to unexpected position \(endPos)")
                    }
                    if segment.segmentUTF16Offset(for: endPos) != segLen {
                        try fail("FlowSegment round-trip segmentUTF16Offset failed for end position")
                    }
                }
                if let selRange = session.flowSegmentSelectedRange(for: segment) {
                    if selRange.lowerBound < 0 || selRange.upperBound > segLen || selRange.lowerBound > selRange.upperBound {
                        try fail("flowSegmentSelectedRange \(selRange) out of bounds 0...\(segLen)")
                    }
                }
                previousWasFlow = true

            case .heavyBlock(let block):
                if !block.kind.isHeavyBlock {
                    try fail("Non-heavy block \(block.kind) projected as .heavyBlock at projection index \(itemIdx)")
                }
                projectedBlocks.append(block)
                previousWasFlow = false
            }
        }

        if projectedBlocks.count != blocks.count {
            try fail("canvasProjection block count \(projectedBlocks.count) != session.blocks count \(blocks.count)")
        }
        for idx in blocks.indices {
            if projectedBlocks[idx] != blocks[idx] {
                try fail("canvasProjection block mismatch at index \(idx)")
            }
        }

        // 5. Outline consistency in Rendered Mode
        if session.mode == .rendered {
            let expectedHeadingIDs = blocks.compactMap { block -> BlockID? in
                if case .heading = block.kind { return block.id }
                return nil
            }
            let outlineIDs = session.outline.items.map(\.id)
            if outlineIDs != expectedHeadingIDs {
                try fail("Outline heading IDs (\(outlineIDs.count)) do not match document heading blocks (\(expectedHeadingIDs.count))")
            }
        }
    }

    private static func verifyBlockStructure(
        _ block: Block,
        index: Int,
        fail: (String) throws -> Never
    ) throws {
        if block.runs.isEmpty {
            try fail("Block \(index) (\(block.kind)) has empty runs array")
        }
        if block.runs.count > 1 {
            for (rIdx, run) in block.runs.enumerated() where run.text.isEmpty {
                try fail("Block \(index) (\(block.kind)) has empty InlineRun at index \(rIdx) among \(block.runs.count) runs")
            }
        }
        for (rIdx, run) in block.runs.enumerated() {
            if let dest = run.linkDestination, dest.isEmpty {
                try fail("Block \(index) run \(rIdx) has empty string linkDestination instead of nil")
            }
            if !block.kind.supportsInlineFormatting && (!run.style.isEmpty || run.linkDestination != nil) {
                try fail("Non-formatted block \(index) (\(block.kind)) run \(rIdx) carries unexpected inline style \(run.style) or link \(String(describing: run.linkDestination))")
            }
            if block.kind.isAtomicHeavyBlock && !run.text.isEmpty {
                try fail("Atomic heavy block \(index) (\(block.kind)) run \(rIdx) carries unexpected text '\(run.text)'")
            }
        }

        switch block.kind {
        case .heading(let level):
            if !(1...6).contains(level) {
                try fail("Block \(index) heading has invalid level \(level)")
            }
        case .blockquote(let depth):
            if depth < 1 {
                try fail("Block \(index) blockquote has invalid depth \(depth)")
            }
        case .listItem(_, let depth):
            if depth < 0 {
                try fail("Block \(index) listItem has negative depth \(depth)")
            }
        case .table(let table):
            if table.columnCount < 1 {
                try fail("Table block \(index) has columnCount \(table.columnCount) < 1")
            }
            if table.alignments.count != table.columnCount || table.headers.count != table.columnCount {
                try fail("Table block \(index) header/alignment column mismatch")
            }
            for (rowIdx, row) in table.rows.enumerated() {
                if row.count != table.columnCount {
                    try fail("Table block \(index) row \(rowIdx) column count \(row.count) != \(table.columnCount)")
                }
                for (colIdx, cell) in row.enumerated() {
                    try verifyTableCell(cell, blockIndex: index, row: rowIdx + 1, col: colIdx, fail: fail)
                }
            }
            for (colIdx, cell) in table.headers.enumerated() {
                try verifyTableCell(cell, blockIndex: index, row: 0, col: colIdx, fail: fail)
            }
        case .image(let image):
            if !image.scale.isFinite || image.scale < ImageData.minScale || image.scale > ImageData.maxScale {
                try fail("Image block \(index) has invalid scale \(image.scale)")
            }
        case .paragraph, .codeBlock, .thematicBreak, .htmlComment, .htmlBlock, .rawMarkdown:
            break
        }
    }

    private static func verifyTableCell(
        _ cell: TableCell,
        blockIndex: Int,
        row: Int,
        col: Int,
        fail: (String) throws -> Never
    ) throws {
        if cell.runs.isEmpty {
            try fail("Table block \(blockIndex) cell (\(row), \(col)) has empty runs")
        }
        if cell.runs.count > 1 {
            for (rIdx, run) in cell.runs.enumerated() where run.text.isEmpty {
                try fail("Table block \(blockIndex) cell (\(row), \(col)) has empty run at \(rIdx)")
            }
        }
    }

    static func verifyRoundTrip(
        session: EditorSession,
        context: FuzzContext
    ) throws {
        func fail(_ message: String) throws -> Never {
            throw FuzzFailure(context: context, reason: "Round-trip failure: \(message)")
        }

        let serialized = session.serializeMarkdown()
        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: serialized)

        // Reloaded session itself must satisfy all structural invariants.
        let reloadContext = FuzzContext(
            testName: context.testName,
            seed: context.seed,
            documentName: context.documentName,
            step: context.step,
            totalSteps: context.totalSteps,
            trace: context.trace + ["[roundTrip reload]"]
        )
        try verifyAll(session: reloaded, context: reloadContext)

        // Reload -> serialize -> reload must always be semantically idempotent.
        let reserialized = reloaded.serializeMarkdown()
        let reloadedTwice = EditorSession(assetStore: InMemoryAssetStore())
        reloadedTwice.load(markdown: reserialized)
        if let diff = semanticDifference(reloaded.blocks, reloadedTwice.blocks) {
            try fail("Reloaded document is not idempotent on second save/reload: \(diff)\nMarkdown:\n\(serialized)")
        }

        // In Rendered Mode, when the document does not contain constructs CommonMark fundamentally
        // cannot round-trip (like empty/whitespace-only paragraphs between blocks, or edge whitespace),
        // assert exact semantic equivalence between in-memory blocks and reloaded blocks.
        guard session.mode == .rendered else { return }
        guard isStrictlyMarkdownRoundTrippable(session.blocks) else { return }

        if let diff = semanticDifference(session.blocks, reloaded.blocks) {
            try fail("In-memory blocks diverged after serializeMarkdown() + load(): \(diff)\nSerialized:\n---\n\(serialized)\n---")
        }
    }

    /// Identifies documents free of inherently non-representable Markdown transient states
    /// (such as empty paragraphs in a multi-block document, orphaned nested list depth, or
    /// CommonMark edge whitespace trimming).
    private static func isStrictlyMarkdownRoundTrippable(_ blocks: [Block]) -> Bool {
        if blocks.count > 1 {
            for block in blocks {
                if block.kind == .paragraph && block.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return false
                }
            }
        }
        // Single whitespace-only paragraph cannot preserve spaces through CommonMark.
        if blocks.count == 1,
           blocks[0].kind == .paragraph,
           !blocks[0].plainText.isEmpty,
           blocks[0].plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }

        var previousListDepth: Int? = nil
        for (idx, block) in blocks.enumerated() {
            switch block.kind {
            case .listItem(_, let depth):
                if let prev = previousListDepth {
                    if depth > prev + 1 { return false }
                } else if depth > 0 {
                    // Orphaned nested list item with no preceding list parent cannot round-trip depth in CommonMark.
                    return false
                }
                previousListDepth = depth
            default:
                previousListDepth = nil
            }

            // An empty blockquote adjacent to another blockquote becomes a blank `>` line in CommonMark.
            if case .blockquote = block.kind,
               block.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let prevIsQuote: Bool
                if idx > 0, case .blockquote = blocks[idx - 1].kind { prevIsQuote = true } else { prevIsQuote = false }
                let nextIsQuote: Bool
                if idx + 1 < blocks.count, case .blockquote = blocks[idx + 1].kind { nextIsQuote = true } else { nextIsQuote = false }
                if prevIsQuote || nextIsQuote {
                    return false
                }
            }

            switch block.kind {
            case .paragraph, .heading, .blockquote, .listItem:
                let plain = block.plainText
                if plain.hasPrefix(" ") || plain.hasSuffix(" ") || plain.hasPrefix("\t") || plain.hasSuffix("\t") {
                    return false
                }
                // Consecutive newlines or raw tabs inside inline text normalize in CommonMark.
                if plain.contains("\n") || plain.contains("\r") || plain.contains("\t") {
                    return false
                }
                if hasUnflankableEmphasisBoundary(in: block.runs) {
                    return false
                }
            case .table(let table):
                for cell in table.headers + table.rows.flatMap({ $0 }) {
                    let plain = cell.plainText
                    if plain.hasPrefix(" ") || plain.hasSuffix(" ") || plain.contains("\n") || plain.contains("\t") {
                        return false
                    }
                    if hasUnflankableEmphasisBoundary(in: cell.runs) {
                        return false
                    }
                }
            case .image(let image):
                if image.source.isEmpty { return false }
                if image.source.contains("\n") || image.altText.contains("\n") { return false }
            case .htmlComment:
                // Only strictly round-trippable as .htmlComment while its literal text remains pure HTML comment(s).
                if !HTMLBlockParser.isHTMLCommentOnly(block.plainText) {
                    return false
                }
            case .htmlBlock:
                // Valid single HTML blocks (like `<div ...>...</div>` or `<p>...</p>`) strictly round-trip;
                // only skip if raw edits broke the HTML tag syntax or inserted blank lines.
                if !isValidRoundTrippableHTMLBlock(block.plainText) {
                    return false
                }
            case .rawMarkdown:
                // Verbatim raw Markdown reparses according to its literal syntax;
                // idempotence is still verified on reload -> save -> reload.
                return false
            case .codeBlock, .thematicBreak:
                break
            }
        }
        return true
    }

    private static func isValidRoundTrippableHTMLBlock(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !HTMLBlockParser.isHTMLCommentOnly(trimmed),
              !trimmed.contains("\n\n"),
              !trimmed.contains("\r\n\r\n") else {
            return false
        }
        // CommonMark Type 6 HTML block starts with `<` or `</` followed by a standard block tag name
        // and ends with `>` on the opening tag, with no trailing non-tag text breaking the block.
        let lower = trimmed.lowercased()
        let blockTags = ["div", "p", "table", "section", "article", "header", "footer", "nav", "aside", "blockquote", "details", "figure", "center", "ul", "ol", "h1", "h2", "h3", "h4", "h5", "h6"]
        guard lower.hasPrefix("<") else { return false }
        let afterOpen = lower.dropFirst()
        let matchedTag = blockTags.first { tag in
            guard afterOpen.hasPrefix(tag) else { return false }
            let rest = afterOpen.dropFirst(tag.count)
            guard let next = rest.first else { return false }
            return next == ">" || next == " " || next == "\t" || next == "\n" || next == "/"
        }
        return matchedTag != nil && lower.contains(">")
    }

    private static func hasUnflankableEmphasisBoundary(in runs: [InlineRun]) -> Bool {
        let nonEmpty = runs.filter { !$0.text.isEmpty }
        let emphasisMask: InlineStyle = [.bold, .italic, .strikethrough]

        func isCommonMarkPunctuation(_ ch: Character) -> Bool {
            // CommonMark/cmark-gfm treats Unicode P* categories and ASCII symbols ($+<=>^`|~)
            // as punctuation, while emoji (So) like 🌿 are non-punctuation, non-whitespace characters.
            let asciiSymbols: Set<UInt32> = [0x24, 0x2B, 0x3C, 0x3D, 0x3E, 0x5E, 0x60, 0x7C, 0x7E]
            return ch.unicodeScalars.allSatisfy { scalar in
                CharacterSet.punctuationCharacters.contains(scalar) || asciiSymbols.contains(scalar.value)
            }
        }

        for i in nonEmpty.indices {
            let run = nonEmpty[i]
            if run.style.contains(.htmlComment) { return true }
            if !run.style.isEmpty || run.linkDestination != nil {
                if run.text.first?.isWhitespace == true || run.text.last?.isWhitespace == true {
                    return true
                }
            }

            let runEmphasis = run.style.intersection(emphasisMask)
            guard !runEmphasis.isEmpty else { continue }

            // Check opening boundary for any emphasis style opening at `i`.
            if i > 0 {
                let prev = nonEmpty[i - 1]
                let openedHere = prev.linkDestination != run.linkDestination
                    ? runEmphasis
                    : runEmphasis.subtracting(prev.style.intersection(emphasisMask))
                if !openedHere.isEmpty, let first = run.text.first, let prevLast = prev.text.last {
                    let hasNestedInnerOpener = openedHere.rawValue.nonzeroBitCount > 1 || run.style.contains(.code)
                    let insideStartsPunct = hasNestedInnerOpener || isCommonMarkPunctuation(first)
                    let outsideEndsWord = !prevLast.isWhitespace && !isCommonMarkPunctuation(prevLast) && !prev.style.contains(.code)
                    if insideStartsPunct && outsideEndsWord {
                        return true
                    }
                }
            }

            // Check closing boundary for any emphasis style closing at `i`.
            if i + 1 < nonEmpty.count {
                let next = nonEmpty[i + 1]
                let closedHere = next.linkDestination != run.linkDestination
                    ? runEmphasis
                    : runEmphasis.subtracting(next.style.intersection(emphasisMask))
                if !closedHere.isEmpty, let last = run.text.last, let nextFirst = next.text.first {
                    let hasNestedInnerCloser = closedHere.rawValue.nonzeroBitCount > 1 || run.style.contains(.code)
                    let insideEndsPunct = hasNestedInnerCloser || isCommonMarkPunctuation(last)
                    let outsideStartsWord = !nextFirst.isWhitespace && !isCommonMarkPunctuation(nextFirst) && !next.style.contains(.code)
                    if insideEndsPunct && outsideStartsWord {
                        return true
                    }
                }
            }
        }
        return false
    }

    static func semanticDifference(_ lhs: [Block], _ rhs: [Block]) -> String? {
        if lhs.count != rhs.count {
            return "block count mismatch (\(lhs.count) vs \(rhs.count))"
        }
        for idx in lhs.indices {
            if let diff = blockDifference(lhs[idx], rhs[idx], index: idx) {
                return diff
            }
        }
        return nil
    }

    private static func blockDifference(_ lhs: Block, _ rhs: Block, index: Int) -> String? {
        switch (lhs.kind, rhs.kind) {
        case (.paragraph, .paragraph):
            return runsDifference(lhs.runs, rhs.runs, context: "paragraph[\(index)]")
        case (.heading(let l1), .heading(let l2)):
            if l1 != l2 { return "heading[\(index)] level \(l1) != \(l2)" }
            return runsDifference(lhs.runs, rhs.runs, context: "heading[\(index)]")
        case (.blockquote(let d1), .blockquote(let d2)):
            if d1 != d2 { return "blockquote[\(index)] depth \(d1) != \(d2)" }
            return runsDifference(lhs.runs, rhs.runs, context: "blockquote[\(index)]")
        case (.listItem(let k1, let d1), .listItem(let k2, let d2)):
            if k1 != k2 || d1 != d2 { return "listItem[\(index)] (\(k1), \(d1)) != (\(k2), \(d2))" }
            return runsDifference(lhs.runs, rhs.runs, context: "listItem[\(index)]")
        case (.thematicBreak, .thematicBreak):
            return nil
        case (.codeBlock(let lang1), .codeBlock(let lang2)):
            let nLang1 = lang1.trimmingCharacters(in: .whitespacesAndNewlines)
            let nLang2 = lang2.trimmingCharacters(in: .whitespacesAndNewlines)
            let nCode1 = lhs.plainText.replacingOccurrences(of: "\r\n", with: "\n")
            let nCode2 = rhs.plainText.replacingOccurrences(of: "\r\n", with: "\n")
            if nLang1 != nLang2 || nCode1 != nCode2 {
                return "codeBlock[\(index)] mismatch (lang '\(nLang1)' vs '\(nLang2)', code \(nCode1.debugDescription) vs \(nCode2.debugDescription))"
            }
            return nil
        case (.table(let t1), .table(let t2)):
            if t1.alignments != t2.alignments {
                return "table[\(index)] alignments \(t1.alignments) != \(t2.alignments)"
            }
            if t1.headers.count != t2.headers.count || t1.rows.count != t2.rows.count {
                return "table[\(index)] shape (\(t1.rowCount)x\(t1.columnCount)) != (\(t2.rowCount)x\(t2.columnCount))"
            }
            for col in t1.headers.indices {
                if let diff = runsDifference(t1.headers[col].runs, t2.headers[col].runs, context: "table[\(index)].header[\(col)]") {
                    return diff
                }
            }
            for row in t1.rows.indices {
                for col in t1.rows[row].indices {
                    if let diff = runsDifference(t1.rows[row][col].runs, t2.rows[row][col].runs, context: "table[\(index)].cell[\(row + 1),\(col)]") {
                        return diff
                    }
                }
            }
            return nil
        case (.image(let i1), .image(let i2)):
            if i1.source != i2.source || i1.altText != i2.altText || (i1.title ?? "") != (i2.title ?? "") {
                return "image[\(index)] mismatch (\(i1) vs \(i2))"
            }
            return nil
        case (.htmlComment, .htmlComment),
             (.htmlBlock, .htmlBlock),
             (.rawMarkdown, .rawMarkdown):
            let n1 = lhs.plainText.replacingOccurrences(of: "\r\n", with: "\n")
            let n2 = rhs.plainText.replacingOccurrences(of: "\r\n", with: "\n")
            if n1 != n2 {
                return "literalBlock[\(index)] text mismatch (\(n1.debugDescription) vs \(n2.debugDescription))"
            }
            return nil
        default:
            return "block[\(index)] kind mismatch (\(lhs.kind) vs \(rhs.kind))"
        }
    }

    private static func runsDifference(_ lhs: [InlineRun], _ rhs: [InlineRun], context: String) -> String? {
        let normL = normalizedRuns(lhs)
        let normR = normalizedRuns(rhs)
        if normL != normR {
            return "\(context) runs mismatch: \(normL) vs \(normR)"
        }
        return nil
    }

    private static func normalizedRuns(_ runs: [InlineRun]) -> [InlineRun] {
        var result: [InlineRun] = []
        for run in runs where !run.text.isEmpty {
            if var last = result.last, last.style == run.style, last.linkDestination == run.linkDestination {
                last.text += run.text
                result[result.count - 1] = last
            } else {
                result.append(run)
            }
        }
        return result
    }

    static func maxSelectionOffset(for block: Block) -> Int {
        block.kind.isAtomicHeavyBlock ? 1 : (block.plainText as NSString).length
    }
}

// MARK: - Randomized Edit Driver

private struct FuzzDriver {
    struct Options: Sendable {
        let allowSourceMode: Bool
        let verifyReturnToInitialOnFullUndo: Bool
        let roundTripInterval: Int
    }

    private struct StateSnapshot: Equatable {
        let blocks: [Block]
        let selection: DocumentSelection?
        let activeTableCellSelection: TableCellSelection?
        let canvasProjection: CanvasProjection
        let serializedMarkdown: String
    }

    private enum ActionKind {
        case moveSelectionSingle
        case selectCrossBlockOrAll
        case dragOrExtendSelection
        case insertPlainText
        case imeCompositionCycle
        case triggerBlockInputRule
        case triggerInlineInputRule
        case insertParagraphBreak
        case replaceSelectionWithBreak
        case deleteBackwardOrSelection
        case deleteForward
        case listIndentOutdentOrToggle
        case tableEditOrNavigate
        case insertOrMutateTableStructure
        case editCodeOrHTMLBlock
        case insertOrUpdateImage
        case insertThematicBreak
        case deleteHeavyOrExitBelow
        case editInlineLink
        case findAndReplace
        case clipboardCopyCutPaste
        case undoOrRedo
        case markSaved
        case sourceModeRoundTrip
    }

    private struct ActiveComposition {
        var blockID: BlockID
        var startOffset: Int
        var endOffset: Int
    }

    private var rng: SplitMix64
    private let session: EditorSession
    private let testName: String
    private let seed: UInt64
    private let document: FuzzSeedDocument
    private let totalSteps: Int
    private let options: Options

    private var trace: [String] = []
    private var lastClipboard: ClipboardPayload? = nil
    private var activeComposition: ActiveComposition? = nil

    init(testName: String, seed: UInt64, document: FuzzSeedDocument, steps: Int, options: Options) {
        self.rng = SplitMix64(seed: seed)
        self.session = EditorSession(
            assetStore: InMemoryAssetStore(),
            documentURL: URL(fileURLWithPath: "/tmp/leaf-fuzz/doc.md"),
            workspaceURL: URL(fileURLWithPath: "/tmp/leaf-fuzz")
        )
        self.testName = testName
        self.seed = seed
        self.document = document
        self.totalSteps = steps
        self.options = options
    }

    private func makeContext(step: Int) -> FuzzContext {
        FuzzContext(
            testName: testName,
            seed: seed,
            documentName: document.name,
            step: step,
            totalSteps: totalSteps,
            trace: trace
        )
    }

    mutating func run() throws {
        session.load(markdown: document.markdown)
        try verifyStep(0)

        let initialSnapshot = captureSnapshot()

        for step in 1...totalSteps {
            let actionSummary = performRandomStep()
            trace.append(actionSummary)
            try verifyStep(step)

            if step % options.roundTripInterval == 0 {
                try FuzzInvariantChecker.verifyRoundTrip(
                    session: session,
                    context: makeContext(step: step)
                )
            }
        }

        // Exit IME / Source Mode cleanly before end-of-run checks.
        if session.isComposing {
            session.setComposing(false)
            activeComposition = nil
            trace.append("cleanup: setComposing(false)")
        }
        if session.mode == .source {
            session.setMode(.rendered)
            trace.append("cleanup: setMode(.rendered)")
            try verifyStep(totalSteps)
        }

        // End-of-run round-trip check
        try FuzzInvariantChecker.verifyRoundTrip(
            session: session,
            context: makeContext(step: totalSteps)
        )

        // End-of-run full Undo -> full Redo verification
        try verifyFullUndoRedo(initialSnapshot: initialSnapshot)
    }

    private func verifyStep(_ step: Int) throws {
        try FuzzInvariantChecker.verifyAll(
            session: session,
            context: makeContext(step: step)
        )
    }

    private func captureSnapshot() -> StateSnapshot {
        StateSnapshot(
            blocks: session.blocks,
            selection: session.selection,
            activeTableCellSelection: session.activeTableCellSelection,
            canvasProjection: session.canvasProjection,
            serializedMarkdown: session.serializeMarkdown()
        )
    }

    private mutating func verifyFullUndoRedo(initialSnapshot: StateSnapshot) throws {
        let finalSnapshot = captureSnapshot()
        var undoCount = 0
        let undoSafetyCap = 500

        while session.canUndo {
            let didUndo = session.undo()
            if !didUndo {
                throw FuzzFailure(
                    context: makeContext(step: totalSteps),
                    reason: "canUndo was true but undo() returned false at undo step \(undoCount + 1)"
                )
            }
            undoCount += 1
            if undoCount > undoSafetyCap {
                throw FuzzFailure(
                    context: makeContext(step: totalSteps),
                    reason: "Undo loop exceeded safety cap (\(undoSafetyCap))"
                )
            }
            trace.append("verify: undo #\(undoCount)")
            try verifyStep(totalSteps)
        }

        let bottomSnapshot = captureSnapshot()
        if options.verifyReturnToInitialOnFullUndo && undoCount < 200 {
            if let diff = FuzzInvariantChecker.semanticDifference(initialSnapshot.blocks, bottomSnapshot.blocks) {
                throw FuzzFailure(
                    context: makeContext(step: totalSteps),
                    reason: "Full undo (\(undoCount) steps) did not return to initial blocks: \(diff)"
                )
            }
            if bottomSnapshot.serializedMarkdown != initialSnapshot.serializedMarkdown {
                throw FuzzFailure(
                    context: makeContext(step: totalSteps),
                    reason: "Full undo (\(undoCount) steps) serialized Markdown diverged from initial seed"
                )
            }
        }

        // Redo exactly `undoCount` steps to return to `finalSnapshot`
        // (the redo stack may also hold pre-existing entries if random steps ended with `undo`).
        for redoIdx in 1...max(1, undoCount) where undoCount > 0 {
            if !session.canRedo {
                throw FuzzFailure(
                    context: makeContext(step: totalSteps),
                    reason: "canRedo became false at redo step \(redoIdx) of \(undoCount)"
                )
            }
            let didRedo = session.redo()
            if !didRedo {
                throw FuzzFailure(
                    context: makeContext(step: totalSteps),
                    reason: "canRedo was true but redo() returned false at redo step \(redoIdx)"
                )
            }
            trace.append("verify: redo #\(redoIdx)")
            try verifyStep(totalSteps)
        }

        let restoredSnapshot = captureSnapshot()
        if restoredSnapshot.blocks != finalSnapshot.blocks {
            throw FuzzFailure(
                context: makeContext(step: totalSteps),
                reason: "Full undo (\(undoCount)) + redo (\(undoCount)) failed to restore identical blocks"
            )
        }
        if restoredSnapshot.selection != finalSnapshot.selection
            || restoredSnapshot.activeTableCellSelection != finalSnapshot.activeTableCellSelection {
            throw FuzzFailure(
                context: makeContext(step: totalSteps),
                reason: "Full undo + redo failed to restore selection (expected \(String(describing: finalSnapshot.selection)) / \(String(describing: finalSnapshot.activeTableCellSelection)), got \(String(describing: restoredSnapshot.selection)) / \(String(describing: restoredSnapshot.activeTableCellSelection)))"
            )
        }
        if restoredSnapshot.canvasProjection != finalSnapshot.canvasProjection {
            throw FuzzFailure(
                context: makeContext(step: totalSteps),
                reason: "Full undo + redo failed to restore identical canvasProjection"
            )
        }
        if restoredSnapshot.serializedMarkdown != finalSnapshot.serializedMarkdown {
            throw FuzzFailure(
                context: makeContext(step: totalSteps),
                reason: "Full undo + redo failed to restore identical serializedMarkdown"
            )
        }

        // Also drain any pre-existing redo entries to confirm they preserve all invariants.
        var extraRedoCount = 0
        while session.canRedo {
            let didRedo = session.redo()
            if !didRedo {
                throw FuzzFailure(
                    context: makeContext(step: totalSteps),
                    reason: "canRedo was true but redo() returned false on pre-existing redo entry #\(extraRedoCount + 1)"
                )
            }
            extraRedoCount += 1
            if extraRedoCount > undoSafetyCap {
                throw FuzzFailure(
                    context: makeContext(step: totalSteps),
                    reason: "Extra redo loop exceeded safety cap (\(undoSafetyCap))"
                )
            }
            trace.append("verify: extraRedo #\(extraRedoCount)")
            try verifyStep(totalSteps)
        }
    }

    // MARK: - Random Step Dispatcher

    private mutating func performRandomStep() -> String {
        // If currently in Source Mode, either edit source, find/replace in source, save, or return to Rendered Mode.
        if session.mode == .source {
            return performSourceModeStep()
        }

        // If currently mid-IME composition, run multi-step composition update, mid-composition gating check,
        // or commit/cancel so invariants are verified while `isComposing == true`.
        if session.isComposing {
            return performComposingStep()
        }

        let blockCount = session.blocks.count
        let growthWeight = blockCount > 28 ? 2 : 8
        let deleteWeight = blockCount > 24 ? 14 : 9

        var weighted: [(Int, ActionKind)] = [
            (7, .moveSelectionSingle),
            (7, .selectCrossBlockOrAll),
            (6, .dragOrExtendSelection),
            (12, .insertPlainText),
            (6, .imeCompositionCycle),
            (7, .triggerBlockInputRule),
            (7, .triggerInlineInputRule),
            (growthWeight, .insertParagraphBreak),
            (5, .replaceSelectionWithBreak),
            (deleteWeight, .deleteBackwardOrSelection),
            (deleteWeight, .deleteForward),
            (6, .listIndentOutdentOrToggle),
            (8, .tableEditOrNavigate),
            (6, .insertOrMutateTableStructure),
            (6, .editCodeOrHTMLBlock),
            (4, .insertOrUpdateImage),
            (3, .insertThematicBreak),
            (5, .deleteHeavyOrExitBelow),
            (5, .editInlineLink),
            (6, .findAndReplace),
            (7, .clipboardCopyCutPaste),
            (8, .undoOrRedo),
            (3, .markSaved)
        ]
        if options.allowSourceMode {
            weighted.append((4, .sourceModeRoundTrip))
        }

        let action = rng.pickWeighted(from: weighted)
        switch action {
        case .moveSelectionSingle: return actionMoveSelectionSingle()
        case .selectCrossBlockOrAll: return actionSelectCrossBlockOrAll()
        case .dragOrExtendSelection: return actionDragOrExtendSelection()
        case .insertPlainText: return actionInsertPlainText()
        case .imeCompositionCycle: return actionIMECompositionCycle()
        case .triggerBlockInputRule: return actionTriggerBlockInputRule()
        case .triggerInlineInputRule: return actionTriggerInlineInputRule()
        case .insertParagraphBreak: return actionInsertParagraphBreak()
        case .replaceSelectionWithBreak: return actionReplaceSelectionWithBreak()
        case .deleteBackwardOrSelection: return actionDeleteBackwardOrSelection()
        case .deleteForward: return actionDeleteForward()
        case .listIndentOutdentOrToggle: return actionListIndentOutdentOrToggle()
        case .tableEditOrNavigate: return actionTableEditOrNavigate()
        case .insertOrMutateTableStructure: return actionInsertOrMutateTableStructure()
        case .editCodeOrHTMLBlock: return actionEditCodeOrHTMLBlock()
        case .insertOrUpdateImage: return actionInsertOrUpdateImage()
        case .insertThematicBreak: return actionInsertThematicBreak()
        case .deleteHeavyOrExitBelow: return actionDeleteHeavyOrExitBelow()
        case .editInlineLink: return actionEditInlineLink()
        case .findAndReplace: return actionFindAndReplace()
        case .clipboardCopyCutPaste: return actionClipboardCopyCutPaste()
        case .undoOrRedo: return actionUndoOrRedo()
        case .markSaved: return actionMarkSaved()
        case .sourceModeRoundTrip: return actionEnterSourceMode()
        }
    }

    // MARK: - Selection Helpers

    private mutating func randomValidOffset(in block: Block) -> Int {
        if block.kind.isAtomicHeavyBlock {
            return rng.nextBool() ? 0 : 1
        }
        return randomComposedBoundaryOffset(in: block.plainText)
    }

    private mutating func randomComposedBoundaryOffset(in text: String) -> Int {
        let ns = text as NSString
        let len = ns.length
        guard len > 0 else { return 0 }
        let raw = rng.nextInt(in: 0...len)
        if raw == 0 || raw == len { return raw }
        let composed = ns.rangeOfComposedCharacterSequence(at: raw)
        return rng.nextBool() ? composed.location : NSMaxRange(composed)
    }

    private mutating func randomPosition() -> DocumentPosition {
        let blocks = session.blocks
        let block = rng.pick(from: blocks)
        return DocumentPosition(blockID: block.id, utf16Offset: randomValidOffset(in: block))
    }

    private mutating func randomFlowBlock() -> Block? {
        let candidates = session.blocks.filter { !$0.kind.isHeavyBlock }
        guard !candidates.isEmpty else { return nil }
        return rng.pick(from: candidates)
    }

    private mutating func randomEditableInlineBlock() -> Block? {
        let candidates = session.blocks.filter { $0.kind.supportsInlineFormatting }
        guard !candidates.isEmpty else { return nil }
        return rng.pick(from: candidates)
    }

    private mutating func randomSelection(allowCrossBlock: Bool = true) -> DocumentSelection {
        let blocks = session.blocks
        let b1 = rng.pick(from: blocks)
        let b2 = allowCrossBlock ? rng.pick(from: blocks) : b1
        let p1 = DocumentPosition(blockID: b1.id, utf16Offset: randomValidOffset(in: b1))
        let p2 = DocumentPosition(blockID: b2.id, utf16Offset: randomValidOffset(in: b2))
        return DocumentSelection(anchor: p1, focus: p2)
    }

    private mutating func randomTextSnippet(allowNewlines: Bool = false) -> String {
        var pool = [
            "alpha",
            "beta ",
            "中文",
            "🌿",
            "Leaf!",
            "foo_bar",
            "C#",
            "(a + b)",
            "123",
            "x",
            "hello world",
            "Café😀"
        ]
        if allowNewlines {
            pool.append(contentsOf: ["line1\nline2", "第一行\n第二行", "\n"])
        }
        return rng.pick(from: pool)
    }

    // MARK: - Individual Actions

    private mutating func actionMoveSelectionSingle() -> String {
        let choice = rng.nextInt(in: 0..<4)
        switch choice {
        case 0:
            let pos = randomPosition()
            session.setSelection(.collapsed(at: pos))
            return "setSelection(collapsed at offset \(pos.utf16Offset))"
        case 1:
            let headingItems = session.outline.items
            if !headingItems.isEmpty {
                let item = rng.pick(from: headingItems)
                _ = session.navigateToOutlineItem(blockID: item.id)
                return "navigateToOutlineItem('\(item.title)')"
            }
            let pos = randomPosition()
            session.setSelection(.collapsed(at: pos))
            return "setSelection(collapsed fallback)"
        case 2:
            let toStart = rng.nextBool()
            _ = session.collapseSelection(toStart: toStart)
            return "collapseSelection(toStart: \(toStart))"
        default:
            let snap = session.captureSelectionSnapshot()
            session.restoreSelection(from: snap)
            return "capture+restoreSelectionSnapshot"
        }
    }

    private mutating func actionSelectCrossBlockOrAll() -> String {
        if rng.nextBool(percentTrue: 25) {
            _ = session.selectAll()
            return "selectAll()"
        }
        let sel = randomSelection(allowCrossBlock: true)
        session.setSelection(sel)
        return "setSelection(cross-block)"
    }

    private mutating func actionDragOrExtendSelection() -> String {
        let mode = rng.nextInt(in: 0..<4)
        switch mode {
        case 0:
            let anchor = randomPosition()
            let focus = randomPosition()
            let didDrag = rng.nextBool()
            _ = session.updateDragSelection(anchor: anchor, focus: focus, didDrag: didDrag)
            return "updateDragSelection(didDrag: \(didDrag))"
        case 1:
            let target = randomPosition()
            _ = session.extendSelection(to: target)
            return "extendSelection(to offset \(target.utf16Offset))"
        case 2:
            let dir: SelectionVerticalDirection = rng.nextBool() ? .down : .up
            _ = session.extendSelectionVertically(dir)
            return "extendSelectionVertically(\(dir))"
        default:
            let tables = session.blocks.filter { if case .table = $0.kind { return true }; return false }
            if let tableBlock = tables.isEmpty ? nil : rng.pick(from: tables) {
                let target = randomPosition()
                _ = session.promoteTableDragToCrossBlock(tableBlockID: tableBlock.id, target: target)
                return "promoteTableDragToCrossBlock"
            }
            let dir: SelectionVerticalDirection = rng.nextBool() ? .down : .up
            _ = session.extendSelectionVertically(dir)
            return "extendSelectionVertically(\(dir))"
        }
    }

    private mutating func actionInsertPlainText() -> String {
        if let cellSel = session.activeTableCellSelection, rng.nextBool(percentTrue: 55) {
            let text = randomTextSnippet(allowNewlines: false)
            _ = session.replaceTextInTableCell(
                blockID: cellSel.blockID,
                coordinate: cellSel.coordinate,
                utf16Range: cellSel.utf16Range,
                with: text
            )
            return "replaceTextInTableCell('\(text)')"
        }
        let sel = session.selection ?? randomSelection(allowCrossBlock: false)
        let useCurrent = rng.nextBool(percentTrue: 60)
        let targetSel = useCurrent ? sel : randomSelection(allowCrossBlock: rng.nextBool(percentTrue: 30))
        let allowNewline = session.blocks.count < 24 && rng.nextBool(percentTrue: 20)
        let text = randomTextSnippet(allowNewlines: allowNewline)
        _ = session.replaceText(in: targetSel, with: text)
        return "replaceText('\(text.replacingOccurrences(of: "\n", with: "\\n"))')"
    }

    private mutating func actionIMECompositionCycle() -> String {
        guard let block = randomEditableInlineBlock() else {
            return "ime(skipped: no inline block)"
        }
        let startOffset = randomComposedBoundaryOffset(in: block.plainText)
        let provisional = rng.pick(from: ["nihao", "# ", "**zh**", "zhongwen", "`code`", "---"])

        // Start composition and return immediately so invariants are checked while `isComposing == true`.
        session.setComposing(true)
        let afterProvisional = session.replaceText(
            in: .collapsed(at: DocumentPosition(blockID: block.id, utf16Offset: startOffset)),
            with: provisional
        )
        activeComposition = ActiveComposition(
            blockID: afterProvisional.blockID,
            startOffset: min(startOffset, afterProvisional.utf16Offset),
            endOffset: afterProvisional.utf16Offset
        )
        return "ime(start '\(provisional)')"
    }

    private mutating func performComposingStep() -> String {
        let comp = activeComposition
        let op = rng.nextInt(in: 0..<10)

        // Helper to resolve the provisional selection if the block still exists.
        func resolvedRange() -> DocumentSelection? {
            guard let comp,
                  let block = session.blocks.first(where: { $0.id == comp.blockID }) else {
                return nil
            }
            let len = (block.plainText as NSString).length
            let start = max(0, min(comp.startOffset, len))
            let end = max(start, min(comp.endOffset, len))
            return DocumentSelection(
                anchor: DocumentPosition(blockID: comp.blockID, utf16Offset: start),
                focus: DocumentPosition(blockID: comp.blockID, utf16Offset: end)
            )
        }

        if op < 3, let range = resolvedRange() {
            // Update provisional text while still composing.
            let nextProvisional = rng.pick(from: ["nihaoma", "shuru", "**zh**", "> ", "```swift"])
            let afterUpdate = session.replaceText(in: range, with: nextProvisional)
            activeComposition = ActiveComposition(
                blockID: afterUpdate.blockID,
                startOffset: min(range.anchor.utf16Offset, afterUpdate.utf16Offset),
                endOffset: afterUpdate.utf16Offset
            )
            return "ime(update '\(nextProvisional)')"
        }

        if op < 5 {
            // Exercise mid-composition gating on undo/redo/paste/enter while `isComposing == true`.
            switch rng.nextInt(in: 0..<4) {
            case 0:
                let ok = session.undo()
                return "ime(mid-undo -> \(ok))"
            case 1:
                let ok = session.redo()
                return "ime(mid-redo -> \(ok))"
            case 2:
                let ok = session.paste(ClipboardContent(plainText: "blocked"), asPlainText: false)
                return "ime(mid-paste -> \(ok))"
            default:
                if let focus = session.selection?.focus {
                    _ = session.insertParagraphBreak(at: focus)
                    activeComposition = nil
                    return "ime(mid-insertParagraphBreak)"
                }
                return "ime(mid-noop)"
            }
        }

        // End composition: commit (30%) or cancel (20%).
        let cancel = op >= 8
        session.setComposing(false)
        activeComposition = nil
        guard let range = resolvedRange() else {
            return "ime(\(cancel ? "cancel" : "commit") after block change)"
        }
        if cancel {
            _ = session.replaceText(in: range, with: "")
            return "ime(cancel)"
        } else {
            let committed = rng.pick(from: ["你好", "测试🌿", "**加粗**", "> 引用", ""])
            _ = session.replaceText(in: range, with: committed)
            return "ime(commit '\(committed)')"
        }
    }

    private mutating func actionTriggerBlockInputRule() -> String {
        guard let block = randomFlowBlock() else {
            return "blockInputRule(skipped)"
        }
        let triggers = [
            "# ", "## ", "### ", "> ", "- ", "* ", "1. ", "- [ ] ", "- [x] ",
            "---", "```swift", "```mermaid", "| Col1 | Col2 |", "![alt](./assets/pic.png)"
        ]
        let trigger = rng.pick(from: triggers)
        let blockLen = (block.plainText as NSString).length

        // Heavy-block enter triggers require paragraph text + Enter
        if trigger == "---" || trigger.hasPrefix("```") || trigger.hasPrefix("|") || trigger.hasPrefix("![") {
            let fullSel = DocumentSelection(
                anchor: DocumentPosition(blockID: block.id, utf16Offset: 0),
                focus: DocumentPosition(blockID: block.id, utf16Offset: blockLen)
            )
            let endPos = session.replaceText(in: fullSel, with: trigger)
            _ = session.insertParagraphBreak(at: endPos)
            return "blockInputRule(enter '\(trigger)')"
        } else {
            _ = session.replaceText(
                in: .collapsed(at: DocumentPosition(blockID: block.id, utf16Offset: 0)),
                with: trigger
            )
            return "blockInputRule(prefix '\(trigger)')"
        }
    }

    private mutating func actionTriggerInlineInputRule() -> String {
        let snippets = [
            "**bold**",
            "*italic*",
            "~~strike~~",
            "`inline`",
            "[Leaf](https://leaf.app)",
            "**中文**"
        ]
        let snippet = rng.pick(from: snippets)

        if let cellSel = session.activeTableCellSelection, rng.nextBool(percentTrue: 35) {
            _ = session.replaceTextInTableCell(
                blockID: cellSel.blockID,
                coordinate: cellSel.coordinate,
                utf16Range: cellSel.utf16Range,
                with: snippet
            )
            return "inlineInputRule(tableCell '\(snippet)')"
        }

        guard let block = randomEditableInlineBlock() else {
            return "inlineInputRule(skipped)"
        }
        let offset = randomComposedBoundaryOffset(in: block.plainText)
        _ = session.replaceText(
            in: .collapsed(at: DocumentPosition(blockID: block.id, utf16Offset: offset)),
            with: snippet
        )
        return "inlineInputRule('\(snippet)')"
    }

    private mutating func actionInsertParagraphBreak() -> String {
        let pos: DocumentPosition
        if let sel = session.selection, rng.nextBool(percentTrue: 55) {
            pos = sel.focus
        } else {
            pos = randomPosition()
        }
        _ = session.insertParagraphBreak(at: pos)
        return "insertParagraphBreak(offset \(pos.utf16Offset))"
    }

    private mutating func actionReplaceSelectionWithBreak() -> String {
        let useExplicit = rng.nextBool()
        if useExplicit {
            let sel = randomSelection(allowCrossBlock: rng.nextBool(percentTrue: 40))
            _ = session.replaceSelectionWithParagraphBreak(sel)
            return "replaceSelectionWithParagraphBreak(explicit)"
        } else {
            _ = session.replaceSelectionWithParagraphBreak()
            return "replaceSelectionWithParagraphBreak(current)"
        }
    }

    private mutating func actionDeleteBackwardOrSelection() -> String {
        if let cellSel = session.activeTableCellSelection, rng.nextBool(percentTrue: 50) {
            _ = session.deleteBackwardInTableCell(
                blockID: cellSel.blockID,
                coordinate: cellSel.coordinate,
                utf16Offset: cellSel.utf16Range.lowerBound
            )
            return "deleteBackwardInTableCell"
        }
        if rng.nextBool(percentTrue: 45) {
            _ = session.deleteSelection()
            return "deleteSelection()"
        }
        let pos: DocumentPosition
        if rng.nextBool(percentTrue: 50) {
            // Bias toward offset 0 to exercise block downgrade/merge and heavy block interactions.
            let block = rng.pick(from: session.blocks)
            pos = DocumentPosition(blockID: block.id, utf16Offset: 0)
        } else {
            pos = randomPosition()
        }
        _ = session.deleteBackward(at: pos)
        return "deleteBackward(offset \(pos.utf16Offset))"
    }

    private mutating func actionDeleteForward() -> String {
        let blocks = session.blocks
        let blockIdx = rng.nextInt(in: 0..<blocks.count)
        let block = blocks[blockIdx]

        if block.kind.isAtomicHeavyBlock {
            _ = session.deleteHeavyBlock(at: block.id)
            return "deleteForward(atomic heavy block \(blockIdx))"
        }

        let ns = block.plainText as NSString
        let len = ns.length
        let offset = randomComposedBoundaryOffset(in: block.plainText)
        if offset < len {
            let composed = ns.rangeOfComposedCharacterSequence(at: offset)
            let forwardSel = DocumentSelection(
                anchor: DocumentPosition(blockID: block.id, utf16Offset: offset),
                focus: DocumentPosition(blockID: block.id, utf16Offset: NSMaxRange(composed))
            )
            _ = session.replaceText(in: forwardSel, with: "")
            return "deleteForward(char at \(offset) in block \(blockIdx))"
        } else if blockIdx + 1 < blocks.count {
            // Cross-block forward delete from end of current block to start of next block
            let nextBlock = blocks[blockIdx + 1]
            let nextEnd = nextBlock.kind.isAtomicHeavyBlock ? 1 : 0
            let forwardSel = DocumentSelection(
                anchor: DocumentPosition(blockID: block.id, utf16Offset: len),
                focus: DocumentPosition(blockID: nextBlock.id, utf16Offset: nextEnd)
            )
            _ = session.replaceText(in: forwardSel, with: "")
            return "deleteForward(merge block \(blockIdx) with \(blockIdx + 1))"
        }
        return "deleteForward(at EOF no-op)"
    }

    private mutating func actionListIndentOutdentOrToggle() -> String {
        let listBlocks = session.blocks.filter {
            if case .listItem = $0.kind { return true }
            return false
        }
        guard !listBlocks.isEmpty else {
            return "listAction(no list items)"
        }
        let target = rng.pick(from: listBlocks)
        let op = rng.nextInt(in: 0..<3)
        switch op {
        case 0:
            _ = session.indentBlock(at: target.id)
            return "indentBlock"
        case 1:
            _ = session.outdentBlock(at: target.id)
            return "outdentBlock"
        default:
            _ = session.toggleTaskItem(at: target.id)
            return "toggleTaskItem"
        }
    }

    private mutating func actionTableEditOrNavigate() -> String {
        let tableBlocks = session.blocks.filter {
            if case .table = $0.kind { return true }
            return false
        }
        guard !tableBlocks.isEmpty else {
            let newID = session.insertTable(columns: rng.nextInt(in: 2...4), bodyRows: rng.nextInt(in: 1...2))
            return "insertTable(fallback \(newID.rawValue.uuidString.prefix(4)))"
        }
        let block = rng.pick(from: tableBlocks)
        guard case .table(let table) = block.kind else { return "tableNav(skipped)" }

        let coord: TableCellCoordinate
        if let active = session.activeTableCellSelection, active.blockID == block.id {
            coord = active.coordinate
        } else {
            coord = TableCellCoordinate(
                row: rng.nextInt(in: 0..<table.rowCount),
                column: rng.nextInt(in: 0..<table.columnCount)
            )
        }
        let cellLen = (table.cell(at: coord)?.plainText as NSString?)?.length ?? 0

        let op = rng.nextInt(in: 0..<8)
        switch op {
        case 0:
            let a = rng.nextInt(in: 0...cellLen)
            let b = rng.nextInt(in: 0...cellLen)
            session.setTableCellSelection(
                TableCellSelection(blockID: block.id, coordinate: coord, utf16Range: min(a, b)..<max(a, b))
            )
            return "setTableCellSelection(\(coord.row),\(coord.column))"
        case 1:
            _ = session.moveToNextTableCell(in: block.id, from: coord)
            return "moveToNextTableCell(\(coord.row),\(coord.column))"
        case 2:
            _ = session.moveToPreviousTableCell(in: block.id, from: coord)
            return "moveToPreviousTableCell(\(coord.row),\(coord.column))"
        case 3:
            let delta = rng.nextBool() ? 1 : -1
            _ = session.moveTableCellVertically(in: block.id, from: coord, deltaRow: delta)
            return "moveTableCellVertically(\(coord.row),\(coord.column), delta: \(delta))"
        case 4:
            _ = session.exitTableBelow(at: block.id)
            return "exitTableBelow"
        case 5:
            let a = rng.nextInt(in: 0...cellLen)
            let b = rng.nextInt(in: 0...cellLen)
            let text = rng.pick(from: ["val", "a | b", "**hi**", "中", ""])
            _ = session.replaceTextInTableCell(
                blockID: block.id,
                coordinate: coord,
                utf16Range: min(a, b)..<max(a, b),
                with: text
            )
            return "replaceTextInTableCell(\(coord.row),\(coord.column), '\(text)')"
        case 6:
            let a = rng.nextInt(in: 0...cellLen)
            let b = rng.nextInt(in: 0...cellLen)
            _ = session.setTableCellLink(
                blockID: block.id,
                coordinate: coord,
                utf16Range: min(a, b)..<max(a, b),
                text: "ref",
                destination: "https://leaf.app"
            )
            return "setTableCellLink(\(coord.row),\(coord.column))"
        default:
            let a = rng.nextInt(in: 0...cellLen)
            let b = rng.nextInt(in: 0...cellLen)
            _ = session.removeTableCellLink(blockID: block.id, coordinate: coord, utf16Range: min(a, b)..<max(a, b))
            return "removeTableCellLink(\(coord.row),\(coord.column))"
        }
    }

    private mutating func actionInsertOrMutateTableStructure() -> String {
        let tableBlocks = session.blocks.filter {
            if case .table = $0.kind { return true }
            return false
        }
        if tableBlocks.isEmpty || (session.blocks.count < 20 && rng.nextBool(percentTrue: 25)) {
            let afterID = rng.nextBool() ? rng.pick(from: session.blocks).id : nil
            _ = session.insertTable(
                after: afterID,
                columns: rng.nextInt(in: 1...4),
                bodyRows: rng.nextInt(in: 1...2)
            )
            return "insertTable"
        }

        let block = rng.pick(from: tableBlocks)
        guard case .table(let table) = block.kind else { return "tableStruct(skipped)" }

        let op = rng.nextInt(in: 0..<5)
        switch op {
        case 0:
            if table.rowCount < 6 {
                let afterRow = rng.nextInt(in: 0..<table.rowCount)
                _ = session.insertTableRow(in: block.id, afterRow: afterRow)
                return "insertTableRow(after: \(afterRow))"
            }
            let delRow = rng.nextInt(in: 1..<table.rowCount)
            _ = session.deleteTableRow(in: block.id, atRow: delRow)
            return "deleteTableRow(row: \(delRow))"
        case 1:
            if table.rowCount > 1 {
                let delRow = rng.nextInt(in: 1..<table.rowCount)
                _ = session.deleteTableRow(in: block.id, atRow: delRow)
                return "deleteTableRow(row: \(delRow))"
            }
            _ = session.insertTableRow(in: block.id, afterRow: nil)
            return "insertTableRow(append)"
        case 2:
            if table.columnCount < 5 {
                let afterCol = rng.nextInt(in: 0..<table.columnCount)
                _ = session.insertTableColumn(in: block.id, afterColumn: afterCol)
                return "insertTableColumn(after: \(afterCol))"
            }
            let delCol = rng.nextInt(in: 0..<table.columnCount)
            _ = session.deleteTableColumn(in: block.id, atColumn: delCol)
            return "deleteTableColumn(col: \(delCol))"
        case 3:
            let delCol = rng.nextInt(in: 0..<table.columnCount)
            _ = session.deleteTableColumn(in: block.id, atColumn: delCol)
            return "deleteTableColumn(col: \(delCol))"
        default:
            let col = rng.nextInt(in: 0..<table.columnCount)
            let alignment: TableColumnAlignment = rng.pick(from: [.left, .center, .right])
            _ = session.setTableColumnAlignment(alignment, in: block.id, column: col)
            return "setTableColumnAlignment(\(alignment), col: \(col))"
        }
    }

    private mutating func actionEditCodeOrHTMLBlock() -> String {
        let codeBlocks = session.blocks.filter {
            if case .codeBlock = $0.kind { return true }
            return false
        }
        let htmlBlocks = session.blocks.filter {
            if case .htmlBlock = $0.kind { return true }
            return false
        }

        if !htmlBlocks.isEmpty && (codeBlocks.isEmpty || rng.nextBool(percentTrue: 30)) {
            let htmlBlock = rng.pick(from: htmlBlocks)
            let sample = rng.pick(from: [
                "<div align=\"center\">\n  <h3>Updated</h3>\n</div>",
                "<p>Simple HTML</p>",
                "<div><span>Leaf</span></div>"
            ])
            session.updateHTMLBlock(at: htmlBlock.id, html: sample)
            return "updateHTMLBlock"
        }

        if !codeBlocks.isEmpty {
            let codeBlock = rng.pick(from: codeBlocks)
            let op = rng.nextInt(in: 0..<3)
            switch op {
            case 0:
                let code = rng.pick(from: [
                    "let value = 42\nprint(value)",
                    "flowchart TD\n  A --> B",
                    "const s = \"```\";\nreturn s;",
                    ""
                ])
                session.updateCodeBlock(at: codeBlock.id, code: code)
                _ = session.syntaxHighlightSpans(forBlockID: codeBlock.id)
                return "updateCodeBlock"
            case 1:
                let lang = rng.pick(from: ["swift", "python", "mermaid", "json", "markdown", ""])
                session.setCodeBlockLanguage(lang, at: codeBlock.id)
                _ = session.syntaxHighlightSpans(forBlockID: codeBlock.id)
                return "setCodeBlockLanguage('\(lang)')"
            default:
                let len = (codeBlock.plainText as NSString).length
                let pos = rng.nextInt(in: 0...len)
                _ = session.replaceText(
                    in: .collapsed(at: DocumentPosition(blockID: codeBlock.id, utf16Offset: pos)),
                    with: rng.pick(from: ["\n// comment", "x = 1", "```"])
                )
                return "replaceText(in codeBlock)"
            }
        }

        // Insert a code block via Enter input rule if none exist
        if let para = session.blocks.first(where: { $0.kind == .paragraph }) {
            let len = (para.plainText as NSString).length
            let endPos = session.replaceText(
                in: DocumentSelection(
                    anchor: DocumentPosition(blockID: para.id, utf16Offset: 0),
                    focus: DocumentPosition(blockID: para.id, utf16Offset: len)
                ),
                with: "```swift"
            )
            _ = session.insertParagraphBreak(at: endPos)
            return "createCodeBlock(via input rule)"
        }
        return "editCodeOrHTMLBlock(no target)"
    }

    private mutating func actionInsertOrUpdateImage() -> String {
        let imageBlocks = session.blocks.filter {
            if case .image = $0.kind { return true }
            return false
        }

        if !imageBlocks.isEmpty && rng.nextBool(percentTrue: 55) {
            let img = rng.pick(from: imageBlocks)
            let newAlt = rng.pick(from: ["Diagram", "截图", "Alt [1]", ""])
            let newSource = rng.pick(from: ["./assets/updated.png", "https://example.com/a.png", "./assets/my image.png"])
            let newScale = rng.pick(from: [0.25, 0.5, 0.75, 1.0])
            let newTitle: String? = rng.nextBool() ? "Title" : nil
            _ = session.updateImage(at: img.id, altText: newAlt, source: newSource, title: .some(newTitle), scale: newScale)
            return "updateImage(scale: \(newScale))"
        }

        let afterID = rng.nextBool() ? rng.pick(from: session.blocks).id : nil
        if rng.nextBool(percentTrue: 40) {
            _ = try? session.insertPastedImage(
                data: Data([0x89, 0x50, 0x4E, 0x47]),
                suggestedFilename: "shot.png",
                altText: "Shot",
                after: afterID
            )
            return "insertPastedImage"
        } else {
            let src = rng.pick(from: ["./assets/pic.png", "https://leaf.app/logo.png"])
            _ = session.insertImage(source: src, altText: "Pic", title: rng.nextBool() ? "Caption" : nil, after: afterID)
            return "insertImage('\(src)')"
        }
    }

    private mutating func actionInsertThematicBreak() -> String {
        guard session.blocks.count < 30 else { return "insertThematicBreak(capped)" }
        let block = rng.pick(from: session.blocks)
        let afterPos = session.exitHeavyBlockBelow(at: block.id)
        let endPos = session.replaceText(in: .collapsed(at: afterPos), with: "---")
        _ = session.insertParagraphBreak(at: endPos)
        return "insertThematicBreak"
    }

    private mutating func actionDeleteHeavyOrExitBelow() -> String {
        let heavyBlocks = session.blocks.filter { $0.kind.isHeavyBlock }
        guard !heavyBlocks.isEmpty else {
            return "heavyOp(no heavy blocks)"
        }
        let target = rng.pick(from: heavyBlocks)
        if rng.nextBool(percentTrue: 55) {
            _ = session.deleteHeavyBlock(at: target.id)
            return "deleteHeavyBlock(\(target.kind))"
        } else {
            _ = session.exitHeavyBlockBelow(at: target.id)
            return "exitHeavyBlockBelow(\(target.kind))"
        }
    }

    private mutating func actionEditInlineLink() -> String {
        guard let block = randomEditableInlineBlock() else {
            return "editInlineLink(no inline block)"
        }
        let a = randomComposedBoundaryOffset(in: block.plainText)
        let b = randomComposedBoundaryOffset(in: block.plainText)
        let sel = DocumentSelection(
            anchor: DocumentPosition(blockID: block.id, utf16Offset: min(a, b)),
            focus: DocumentPosition(blockID: block.id, utf16Offset: max(a, b))
        )
        _ = session.link(in: sel)
        if rng.nextBool(percentTrue: 60) {
            let dest = rng.pick(from: ["https://leaf.app", "https://example.org/docs", ""])
            _ = session.setLink(in: sel, text: rng.pick(from: ["Link", "文档", ""]), destination: dest)
            return "setLink('\(dest)')"
        } else {
            _ = session.removeLink(in: sel)
            return "removeLink"
        }
    }

    private mutating func actionFindAndReplace() -> String {
        let query = rng.pick(from: ["a", "e", "Leaf", "alpha", "中", "item", "1"])
        let opts = FindOptions(isCaseSensitive: rng.nextBool())
        let matches = session.findMatches(for: query, options: opts)
        guard !matches.isEmpty else {
            return "find('\(query)' -> 0 matches)"
        }

        let op = rng.nextInt(in: 0..<4)
        switch op {
        case 0:
            let idx = session.initialFindMatchIndex(in: matches) ?? 0
            let nextIdx = session.nextFindMatchIndex(from: idx, in: matches, backwards: rng.nextBool()) ?? 0
            _ = session.selectFindMatch(matches[nextIdx])
            return "selectFindMatch('\(query)' #\(nextIdx))"
        case 1:
            let match = rng.pick(from: matches)
            let replacement = rng.pick(from: ["Z", "Leaf2", "文", ""])
            _ = session.replaceMatch(match, with: replacement, query: query, options: opts)
            return "replaceMatch('\(query)' -> '\(replacement)')"
        case 2:
            let replacement = rng.pick(from: ["Q", "ok", "新"])
            _ = session.replaceAll(matching: query, with: replacement, options: opts)
            return "replaceAll('\(query)' -> '\(replacement)')"
        default:
            for item in session.canvasProjection.items {
                if case .flowSegment(let seg) = item {
                    _ = session.flowSegmentFindRanges(for: seg, matches: matches, currentMatchIndex: 0)
                }
            }
            return "flowSegmentFindRanges('\(query)')"
        }
    }

    private mutating func actionClipboardCopyCutPaste() -> String {
        let op = rng.nextInt(in: 0..<5)
        switch op {
        case 0:
            let sel = rng.nextBool() ? nil : randomSelection(allowCrossBlock: true)
            if let payload = session.copySelection(sel) {
                lastClipboard = payload
                return "copySelection(len \(payload.markdown.count))"
            }
            return "copySelection(nil)"
        case 1:
            let sel = rng.nextBool() ? nil : randomSelection(allowCrossBlock: true)
            if let payload = session.cutSelection(sel) {
                lastClipboard = payload
                return "cutSelection(len \(payload.markdown.count))"
            }
            return "cutSelection(nil)"
        case 2:
            if let clip = lastClipboard, session.blocks.count < 22, clip.markdown.count < 300 {
                let content = ClipboardContent(plainText: clip.markdown, html: clip.html)
                _ = session.paste(content, asPlainText: false)
                return "paste(previous clipboard smart)"
            }
            let sample = rng.pick(from: [
                ClipboardContent(plainText: "**pasted** *md*", html: nil),
                ClipboardContent(plainText: nil, html: "<p>Hello <strong>HTML</strong> and <a href=\"https://leaf.app\">link</a></p>"),
                ClipboardContent(plainText: "- pasted item\n- second item", html: nil)
            ])
            _ = session.paste(sample, asPlainText: false)
            return "paste(sample smart)"
        case 3:
            let text = rng.pick(from: ["**literal** # text", "plain line 1\nplain line 2", "中文粘贴"])
            _ = session.paste(ClipboardContent(plainText: text), asPlainText: true)
            return "paste(asPlainText)"
        default:
            let text = rng.pick(from: ["raw_text", "a | b | c", "> not a quote"])
            _ = session.pastePlainText(text)
            return "pastePlainText('\(text)')"
        }
    }

    private mutating func actionUndoOrRedo() -> String {
        let steps = rng.nextInt(in: 1...3)
        let doUndo = rng.nextBool(percentTrue: 65)
        var performed = 0
        for _ in 0..<steps {
            let ok = doUndo ? session.undo() : session.redo()
            if ok { performed += 1 } else { break }
        }
        return "\(doUndo ? "undo" : "redo")(\(performed)/\(steps))"
    }

    private mutating func actionMarkSaved() -> String {
        session.markSaved()
        return "markSaved()"
    }

    private mutating func actionEnterSourceMode() -> String {
        if rng.nextBool() {
            session.setMode(.source)
        } else {
            session.toggleMode()
        }
        return "enterSourceMode"
    }

    private mutating func performSourceModeStep() -> String {
        let op = rng.nextInt(in: 0..<5)
        switch op {
        case 0:
            let addition = rng.pick(from: [
                "\n\nAdded in source mode.\n",
                "\n\n## Source Heading\n\nBody text.\n",
                "\n\n[src]: https://source.example\n"
            ])
            let current = session.sourceText
            let updated = current.count > 2_000 ? "# Reset in Source\n\nShort body.\n" : (current + addition)
            _ = session.updateSourceText(updated)
            _ = session.sourceHighlightSpans()
            _ = session.outline
            return "sourceMode: updateSourceText"
        case 1:
            let matches = session.findMatches(for: "a")
            if let first = matches.first {
                _ = session.selectFindMatch(first)
                _ = session.replaceMatch(first, with: "A", query: "a")
            }
            return "sourceMode: find+replace"
        case 2:
            session.markSaved()
            return "sourceMode: markSaved"
        default:
            if rng.nextBool() {
                session.setMode(.rendered)
            } else {
                session.toggleMode()
            }
            return "sourceMode: returnToRendered"
        }
    }
}

// MARK: - Test Suite

@Suite("LeafCore Deterministic Edit Fuzzer and Engine Invariants")
struct EditorSessionFuzzerTests {
    @Test("deterministic fuzzer holds all invariants across full edit action pool and all seed documents")
    func fullEditActionPoolFuzzer() throws {
        // Default CI budget: 8 seeds x 4 seed documents x 80 steps = 2,560 randomized steps (~0.5s).
        // Override with LEAF_FUZZ_SEED_START / LEAF_FUZZ_SEEDS / LEAF_FUZZ_STEPS / LEAF_FUZZ_DOCUMENT.
        try runFuzzBatch(
            testName: "fullEditActionPoolFuzzer",
            defaultSeedCount: 8,
            defaultSteps: 80,
            defaultSeedOffset: 0,
            maxSteps: nil,
            options: FuzzDriver.Options(
                allowSourceMode: true,
                verifyReturnToInitialOnFullUndo: false,
                roundTripInterval: 20
            )
        )
    }

    @Test("deterministic rendered-mode fuzzer guarantees full undo returns to exact initial document and full redo restores final state")
    func renderedModeFullUndoRedoFuzzer() throws {
        // Keeps step count <= 120 (< maxUndoDepth 200) and stays in Rendered Mode so history is never cleared,
        // proving full undo returns all the way to the initial seed document and full redo restores the final state.
        try runFuzzBatch(
            testName: "renderedModeFullUndoRedoFuzzer",
            defaultSeedCount: 6,
            defaultSteps: 90,
            defaultSeedOffset: 10_000,
            maxSteps: 120,
            options: FuzzDriver.Options(
                allowSourceMode: false,
                verifyReturnToInitialOnFullUndo: true,
                roundTripInterval: 25
            )
        )
    }

    private func runFuzzBatch(
        testName: String,
        defaultSeedCount: Int,
        defaultSteps: Int,
        defaultSeedOffset: UInt64,
        maxSteps: Int?,
        options: FuzzDriver.Options
    ) throws {
        let config = FuzzConfig.load(defaultSeedCount: defaultSeedCount, defaultSteps: defaultSteps)
        let steps = maxSteps.map { min(config.stepsPerSeed, $0) } ?? config.stepsPerSeed

        for offset in 0..<config.seedCount {
            let baseSeed = config.startSeed &+ UInt64(offset) &+ (config.isEnvOverridden ? 0 : defaultSeedOffset)
            for (docIndex, seedDoc) in config.documents.enumerated() {
                let derivedSeed = baseSeed &* 1_000_003 &+ UInt64(docIndex + 1)
                let seed = (config.isEnvOverridden && config.seedCount == 1) ? baseSeed : derivedSeed
                var driver = FuzzDriver(
                    testName: testName,
                    seed: seed,
                    document: seedDoc,
                    steps: steps,
                    options: options
                )
                try driver.run()
            }
        }
    }
}
