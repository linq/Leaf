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

public enum BlockKind: Equatable, Sendable {
    case paragraph
    case heading(level: Int)
    case blockquote(depth: Int)
    case listItem(kind: ListItemKind, depth: Int)
    case thematicBreak
    case codeBlock(language: String)
    /// Top-level Markdown block not yet natively editable as a structured Block in this slice,
    /// preserved verbatim unless explicitly modified.
    case rawMarkdown

    public var isHeavyBlock: Bool {
        switch self {
        case .thematicBreak, .codeBlock:
            return true
        case .paragraph, .heading, .blockquote, .listItem, .rawMarkdown:
            return false
        }
    }

    public var supportsInlineFormatting: Bool {
        !isHeavyBlock && self != .rawMarkdown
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
