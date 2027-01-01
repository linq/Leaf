import Foundation

public struct BlockID: Hashable, Sendable, Codable {
    public let rawValue: UUID

    public init(_ rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

public enum EditorMode: Equatable, Sendable {
    case rendered
    case source
}

public struct InlineStyle: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let bold = InlineStyle(rawValue: 1 << 0)
    public static let italic = InlineStyle(rawValue: 1 << 1)
    public static let strikethrough = InlineStyle(rawValue: 1 << 2)
    public static let code = InlineStyle(rawValue: 1 << 3)
    public static let htmlComment = InlineStyle(rawValue: 1 << 4)
}

public struct InlineRun: Equatable, Sendable {
    public var text: String
    public var style: InlineStyle
    public var linkDestination: String?

    public init(text: String, style: InlineStyle = [], linkDestination: String? = nil) {
        self.text = text
        self.style = style
        self.linkDestination = linkDestination
    }
}

public struct TypingStyle: Equatable, Hashable, Sendable {
    public var style: InlineStyle
    public var linkDestination: String?

    public init(style: InlineStyle = [], linkDestination: String? = nil) {
        self.style = style
        self.linkDestination = linkDestination
    }

    public static let plain = TypingStyle()
}

public struct InlineLink: Equatable, Hashable, Sendable {
    public var blockID: BlockID
    public var utf16Range: Range<Int>
    public var text: String
    public var destination: String

    public init(blockID: BlockID, utf16Range: Range<Int>, text: String, destination: String) {
        self.blockID = blockID
        self.utf16Range = utf16Range
        self.text = text
        self.destination = destination
    }

    public var selection: DocumentSelection {
        DocumentSelection(
            anchor: DocumentPosition(blockID: blockID, utf16Offset: utf16Range.lowerBound),
            focus: DocumentPosition(blockID: blockID, utf16Offset: utf16Range.upperBound)
        )
    }
}

public enum ListItemKind: Equatable, Hashable, Sendable {
    case unordered
    case ordered(number: Int)
    case task(checked: Bool)
}

public enum TableColumnAlignment: String, Equatable, Hashable, Sendable, Codable {
    case left
    case center
    case right
}

public struct TableCellCoordinate: Equatable, Hashable, Sendable {
    /// Row 0 is the header row; rows 1... are body rows.
    public var row: Int
    public var column: Int

    public init(row: Int, column: Int) {
        self.row = row
        self.column = column
    }
}

public struct TableCell: Equatable, Sendable {
    public var runs: [InlineRun]

    public init(runs: [InlineRun] = [InlineRun(text: "")]) {
        self.runs = runs.isEmpty ? [InlineRun(text: "")] : runs
    }

    public init(text: String) {
        self.runs = [InlineRun(text: text)]
    }

    public var plainText: String {
        runs.map(\.text).joined()
    }
}

public struct TableData: Equatable, Sendable {
    public var alignments: [TableColumnAlignment]
    public var headers: [TableCell]
    public var rows: [[TableCell]]

    public init(
        alignments: [TableColumnAlignment],
        headers: [TableCell],
        rows: [[TableCell]]
    ) {
        let colCount = max(1, headers.count)
        var normalizedHeaders = Array(headers.prefix(colCount))
        while normalizedHeaders.count < colCount {
            normalizedHeaders.append(TableCell())
        }

        var normalizedAlignments = Array(alignments.prefix(colCount))
        while normalizedAlignments.count < colCount {
            normalizedAlignments.append(.left)
        }

        let normalizedRows: [[TableCell]] = rows.map { row in
            var copy = Array(row.prefix(colCount))
            while copy.count < colCount {
                copy.append(TableCell())
            }
            return copy
        }

        self.alignments = normalizedAlignments
        self.headers = normalizedHeaders
        self.rows = normalizedRows
    }

    public var columnCount: Int {
        headers.count
    }

    /// Total row count including the header row at index 0.
    public var rowCount: Int {
        1 + rows.count
    }

    public func cell(at coordinate: TableCellCoordinate) -> TableCell? {
        guard coordinate.column >= 0 && coordinate.column < columnCount else { return nil }
        if coordinate.row == 0 {
            return headers[coordinate.column]
        }
        let bodyIndex = coordinate.row - 1
        guard bodyIndex >= 0 && bodyIndex < rows.count else { return nil }
        return rows[bodyIndex][coordinate.column]
    }

    public mutating func setCell(_ cell: TableCell, at coordinate: TableCellCoordinate) {
        guard coordinate.column >= 0 && coordinate.column < columnCount else { return }
        if coordinate.row == 0 {
            headers[coordinate.column] = cell
            return
        }
        let bodyIndex = coordinate.row - 1
        guard bodyIndex >= 0 && bodyIndex < rows.count else { return }
        rows[bodyIndex][coordinate.column] = cell
    }
}

public struct TableCellSelection: Equatable, Hashable, Sendable {
    public var blockID: BlockID
    public var coordinate: TableCellCoordinate
    public var utf16Range: Range<Int>

    public init(blockID: BlockID, coordinate: TableCellCoordinate, utf16Range: Range<Int>) {
        self.blockID = blockID
        self.coordinate = coordinate
        self.utf16Range = utf16Range
    }

    public var isCollapsed: Bool {
        utf16Range.lowerBound == utf16Range.upperBound
    }
}

public enum TableNavigationResult: Equatable, Sendable {
    case movedToCell(TableCellCoordinate, didAppendRow: Bool)
    case exitedAbove(DocumentPosition?)
    case exitedBelow(DocumentPosition?)
}

public struct ImageData: Equatable, Hashable, Sendable {
    public static let minScale: Double = 0.1
    public static let maxScale: Double = 1.0
    public static let scalePresets: [Double] = [0.25, 0.5, 0.75, 1.0]

    public var source: String
    public var altText: String
    public var title: String?
    public var scale: Double

    public init(
        source: String,
        altText: String = "",
        title: String? = nil,
        scale: Double = 1.0
    ) {
        self.source = source
        self.altText = altText
        self.title = title
        self.scale = Self.clampedScale(scale)
    }

    public static func clampedScale(_ value: Double) -> Double {
        guard value.isFinite else { return 1.0 }
        return max(minScale, min(maxScale, value))
    }

    public static func isRemoteSource(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")
    }

    public static func scalePercentLabel(for scale: Double) -> String {
        "\(Int((clampedScale(scale) * 100).rounded()))%"
    }

    public static func matchesPreset(_ scale: Double, preset: Double) -> Bool {
        abs(clampedScale(scale) - preset) < 0.02
    }

    public var isRemoteURL: Bool {
        Self.isRemoteSource(source)
    }
}

public enum BlockKind: Equatable, Sendable {
    case paragraph
    case heading(level: Int)
    case blockquote(depth: Int)
    case listItem(kind: ListItemKind, depth: Int)
    case thematicBreak
    case codeBlock(language: String)
    case table(TableData)
    case image(ImageData)
    /// Standalone HTML comment block (`<!-- ... -->`), rendered as subtle monospace comment inside a Flow Segment.
    case htmlComment
    /// Standalone HTML block (such as centered README headers or `<p class="fragment">` blocks),
    /// rendered as a Heavy Block with preview and inline HTML source editing.
    case htmlBlock
    /// Top-level Markdown block not yet natively editable as a structured Block in this slice,
    /// preserved verbatim unless explicitly modified.
    case rawMarkdown

    public var isHeavyBlock: Bool {
        switch self {
        case .thematicBreak, .codeBlock, .table, .image, .htmlBlock:
            return true
        case .paragraph, .heading, .blockquote, .listItem, .htmlComment, .rawMarkdown:
            return false
        }
    }

    /// Heavy Blocks that select as an indivisible whole unit when included in a cross-block Document Selection.
    public var isAtomicHeavyBlock: Bool {
        switch self {
        case .thematicBreak, .table, .image:
            return true
        case .paragraph, .heading, .blockquote, .listItem, .codeBlock, .htmlComment, .htmlBlock, .rawMarkdown:
            return false
        }
    }

    /// Heavy Blocks that edit raw literal text directly (code blocks and HTML blocks).
    internal var isTextEditableHeavyBlock: Bool {
        isHeavyBlock && !isAtomicHeavyBlock
    }

    public var supportsInlineFormatting: Bool {
        !isHeavyBlock && self != .rawMarkdown && self != .htmlComment
    }

    /// Whether this Block represents a fenced Mermaid diagram (`mermaid`, case-insensitive).
    public var isMermaidCodeBlock: Bool {
        guard case .codeBlock(let language) = self else { return false }
        return SyntaxLanguage.isMermaidIdentifier(language)
    }
}

public struct Block: Identifiable, Equatable, Sendable {
    public let id: BlockID
    public var kind: BlockKind
    public var runs: [InlineRun]
    public var isDirty: Bool

    public init(
        id: BlockID = BlockID(),
        kind: BlockKind,
        runs: [InlineRun],
        isDirty: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.runs = runs
        self.isDirty = isDirty
    }

    public var plainText: String {
        runs.map(\.text).joined()
    }

    public var isMermaidCodeBlock: Bool {
        kind.isMermaidCodeBlock
    }
}

public struct DocumentPosition: Equatable, Hashable, Sendable {
    public var blockID: BlockID
    public var utf16Offset: Int

    public init(blockID: BlockID, utf16Offset: Int) {
        self.blockID = blockID
        self.utf16Offset = utf16Offset
    }
}

public struct DocumentSelection: Equatable, Hashable, Sendable {
    public var anchor: DocumentPosition
    public var focus: DocumentPosition

    public init(anchor: DocumentPosition, focus: DocumentPosition) {
        self.anchor = anchor
        self.focus = focus
    }

    public static func collapsed(at position: DocumentPosition) -> DocumentSelection {
        DocumentSelection(anchor: position, focus: position)
    }

    public var isCollapsed: Bool {
        anchor == focus
    }
}

public enum BlockSelectionHighlight: Equatable, Hashable, Sendable {
    case none
    case textRange(Range<Int>)
    case wholeBlock
}

public enum SelectionVerticalDirection: Equatable, Hashable, Sendable {
    case up
    case down
}

/// Structural selection snapshot resilient to full document re-parses (where BlockIDs regenerate).
public enum SelectionSnapshot: Equatable, Hashable, Sendable {
    case text(
        anchorBlockIndex: Int,
        anchorUTF16Offset: Int,
        focusBlockIndex: Int,
        focusUTF16Offset: Int
    )
    case tableCell(
        blockIndex: Int,
        coordinate: TableCellCoordinate,
        utf16Range: Range<Int>
    )
}

public struct FlowSegment: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var blocks: [Block]

    public init(id: UUID = UUID(), blocks: [Block]) {
        self.id = id
        self.blocks = blocks
    }

    public var plainText: String {
        blocks.map(\.plainText).joined(separator: "\n")
    }

    public func documentPosition(forSegmentUTF16Offset offset: Int) -> DocumentPosition? {
        guard !blocks.isEmpty else { return nil }
        let clamped = max(0, offset)
        var cursor = 0
        for (index, block) in blocks.enumerated() {
            let blockLen = (block.plainText as NSString).length
            let blockEnd = cursor + blockLen
            if clamped <= blockEnd || index == blocks.count - 1 {
                let localOffset = max(0, min(clamped - cursor, blockLen))
                return DocumentPosition(blockID: block.id, utf16Offset: localOffset)
            }
            // +1 for the '\n' separator between blocks in a Flow Segment.
            cursor = blockEnd + 1
        }
        return nil
    }

    public func segmentUTF16Offset(for position: DocumentPosition) -> Int? {
        var cursor = 0
        for block in blocks {
            let blockLen = (block.plainText as NSString).length
            if block.id == position.blockID {
                return cursor + max(0, min(position.utf16Offset, blockLen))
            }
            cursor += blockLen + 1
        }
        return nil
    }
}

public enum CanvasItem: Identifiable, Equatable, Sendable {
    case flowSegment(FlowSegment)
    case heavyBlock(Block)

    public var id: UUID {
        switch self {
        case .flowSegment(let segment):
            return segment.id
        case .heavyBlock(let block):
            return block.id.rawValue
        }
    }
}

public struct CanvasProjection: Equatable, Sendable {
    public var items: [CanvasItem]

    public init(items: [CanvasItem]) {
        self.items = items
    }
}
