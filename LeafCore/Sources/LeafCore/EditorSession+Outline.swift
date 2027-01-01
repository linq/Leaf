import Foundation

/// A single heading entry in a Document's live Outline, in document order.
public struct OutlineItem: Identifiable, Equatable, Hashable, Sendable {
    public let id: BlockID
    public var blockID: BlockID { id }
    /// Heading level (1...6).
    public let level: Int
    /// Rendered plain-text heading title (without Markdown syntax markers).
    public let title: String
    /// 0-based visual nesting depth derived from the heading hierarchy (resilient to skipped levels).
    public let depth: Int
    /// Parent heading's BlockID, or `nil` for top-level entries.
    public let parentID: BlockID?

    public init(
        id: BlockID,
        level: Int,
        title: String,
        depth: Int = 0,
        parentID: BlockID? = nil
    ) {
        self.id = id
        self.level = level
        self.title = title
        self.depth = depth
        self.parentID = parentID
    }
}

/// Hierarchical node in a Document's Outline tree.
public struct OutlineNode: Identifiable, Equatable, Hashable, Sendable {
    public let id: BlockID
    public var blockID: BlockID { id }
    public let level: Int
    public let title: String
    public let depth: Int
    public let children: [OutlineNode]

    public init(
        id: BlockID,
        level: Int,
        title: String,
        depth: Int = 0,
        children: [OutlineNode] = []
    ) {
        self.id = id
        self.level = level
        self.title = title
        self.depth = depth
        self.children = children
    }
}

/// Live heading hierarchy derived from a Document's H1–H6 heading Blocks.
public struct DocumentOutline: Equatable, Sendable {
    /// Flat document-order list of headings with computed nesting depth and parent links.
    public let items: [OutlineItem]
    /// Nested heading tree mirroring parent-child heading levels.
    public let tree: [OutlineNode]

    public init(items: [OutlineItem], tree: [OutlineNode]) {
        self.items = items
        self.tree = tree
    }

    public static let empty = DocumentOutline(items: [], tree: [])

    public var isEmpty: Bool {
        items.isEmpty
    }

    /// Builds a `DocumentOutline` from an ordered sequence of Blocks.
    public static func build(from blocks: [Block]) -> DocumentOutline {
        var flatItems: [OutlineItem] = []

        // Stack holds indices into `flatItems` representing the current ancestor chain.
        var ancestorStack: [Int] = []
        var childrenByIndex: [Int: [Int]] = [:]
        var rootIndices: [Int] = []

        for block in blocks {
            guard case .heading(let rawLevel) = block.kind else { continue }
            let level = max(1, min(6, rawLevel))
            let title = block.plainText.trimmingCharacters(in: .whitespacesAndNewlines)

            while let topIndex = ancestorStack.last, flatItems[topIndex].level >= level {
                ancestorStack.removeLast()
            }

            let parentIndex = ancestorStack.last
            let depth = ancestorStack.count
            let parentID = parentIndex.map { flatItems[$0].id }

            let currentIndex = flatItems.count
            flatItems.append(
                OutlineItem(
                    id: block.id,
                    level: level,
                    title: title,
                    depth: depth,
                    parentID: parentID
                )
            )

            if let parentIndex {
                childrenByIndex[parentIndex, default: []].append(currentIndex)
            } else {
                rootIndices.append(currentIndex)
            }
            ancestorStack.append(currentIndex)
        }

        func makeNode(at index: Int) -> OutlineNode {
            let item = flatItems[index]
            let childNodes = (childrenByIndex[index] ?? []).map(makeNode(at:))
            return OutlineNode(
                id: item.id,
                level: item.level,
                title: item.title,
                depth: item.depth,
                children: childNodes
            )
        }

        let tree = rootIndices.map(makeNode(at:))
        return DocumentOutline(items: flatItems, tree: tree)
    }

    /// Resolves the active heading BlockID for a given vertical scroll position in the document canvas.
    /// Picks the last heading whose vertical offset is at or above `scrollY + activationMargin`,
    /// falling back to the first heading when scrolled above the first heading, and highlighting the
    /// final heading when scrolled all the way to the bottom (`isAtBottom == true`).
    public static func activeHeadingID(
        forScrollY scrollY: Double,
        headingOffsets: [(BlockID, Double)],
        activationMargin: Double = 48,
        isAtBottom: Bool = false
    ) -> BlockID? {
        guard let first = headingOffsets.first else { return nil }
        if isAtBottom {
            return headingOffsets.last?.0
        }
        let threshold = scrollY + activationMargin
        var active = first.0
        for (blockID, offsetY) in headingOffsets {
            if offsetY <= threshold {
                active = blockID
            } else {
                break
            }
        }
        return active
    }
}

extension EditorSession {
    /// Live Outline derived from the Document's H1–H6 heading Blocks.
    /// In Source Mode, caches parsed headings and stabilizes their BlockIDs across edits so
    /// sidebar identity and active-heading highlights never flicker or break between keystrokes.
    public var outline: DocumentOutline {
        if mode == .source {
            return resolvedSourceOutlineCache().outline
        }
        return DocumentOutline.build(from: storedBlocks.map(\.block))
    }

    /// Places a collapsed caret at the start of the target heading Block and returns the target position.
    /// Returns `nil` if `blockID` does not refer to a heading Block in the Document.
    @discardableResult
    public func navigateToOutlineItem(blockID: BlockID) -> DocumentPosition? {
        guard let index = blockIndex(for: blockID),
              case .heading = storedBlocks[index].block.kind else {
            return nil
        }
        let target = DocumentPosition(blockID: blockID, utf16Offset: 0)
        setSelection(.collapsed(at: target))
        return target
    }

    /// Returns the nearest heading BlockID at or preceding the given block (or current selection focus).
    public func activeOutlineHeadingID(for blockID: BlockID? = nil) -> BlockID? {
        let targetBlockID = blockID ?? activeTableCellSelection?.blockID ?? selection?.focus.blockID
        guard let targetBlockID, let startIndex = blockIndex(for: targetBlockID) else {
            return nil
        }
        var idx = startIndex
        while idx >= 0 {
            if case .heading = storedBlocks[idx].block.kind {
                return storedBlocks[idx].block.id
            }
            idx -= 1
        }
        return nil
    }

    /// Resolves the UTF-16 character offset in `sourceText` of the heading at `outlineIndex` (0-based).
    public func sourceHeadingUTF16Offset(atOutlineIndex outlineIndex: Int) -> Int? {
        guard outlineIndex >= 0 else { return nil }
        let cache = resolvedSourceOutlineCache()
        guard outlineIndex < cache.headingUTF16Offsets.count else { return nil }
        return cache.headingUTF16Offsets[outlineIndex]
    }

    /// Resolves the active Outline heading BlockID for a UTF-16 offset in Source Mode.
    public func activeSourceOutlineHeadingID(
        atUTF16Offset utf16Offset: Int,
        isAtBottom: Bool = false
    ) -> BlockID? {
        let cache = resolvedSourceOutlineCache()
        guard !cache.outline.items.isEmpty else { return nil }
        if isAtBottom {
            return cache.outline.items.last?.id
        }
        var active = cache.outline.items[0].id
        for (idx, item) in cache.outline.items.enumerated() {
            if cache.headingUTF16Offsets[idx] <= utf16Offset {
                active = item.id
            } else {
                break
            }
        }
        return active
    }

    private func resolvedSourceOutlineCache() -> SourceOutlineCache {
        let currentSource = sourceText
        if let cached = sourceOutlineCache, cached.source == currentSource {
            return cached
        }

        let previousItems: [OutlineItem]
        if let cached = sourceOutlineCache {
            previousItems = cached.outline.items
        } else {
            previousItems = DocumentOutline.build(from: storedBlocks.map(\.block)).items
        }

        let parsed = parser.parse(currentSource)
        var utf16Cursor = parsed.frontMatterPrefixUTF16Length
        var headingBlocks: [Block] = []
        var headingOffsets: [Int] = []

        for stored in parsed.blocks {
            if let sep = stored.separatorBefore {
                utf16Cursor += (sep as NSString).length
            }
            if case .heading = stored.block.kind {
                headingBlocks.append(stored.block)
                headingOffsets.append(utf16Cursor)
            }
            if let raw = stored.rawMarkdown {
                utf16Cursor += (raw as NSString).length
            }
        }

        // Reuse previous BlockIDs for headings at matching positions/titles so Source Mode
        // keystrokes keep stable SwiftUI identity and active-section pins.
        var usedPreviousIDs: Set<BlockID> = []
        var stabilizedBlocks: [Block] = []
        stabilizedBlocks.reserveCapacity(headingBlocks.count)

        for (index, block) in headingBlocks.enumerated() {
            let trimmedTitle = block.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            let reusedID: BlockID?
            if index < previousItems.count,
               !usedPreviousIDs.contains(previousItems[index].id),
               (previousItems[index].title == trimmedTitle || headingBlocks.count == previousItems.count) {
                reusedID = previousItems[index].id
            } else if let match = previousItems.first(where: {
                !usedPreviousIDs.contains($0.id) && $0.title == trimmedTitle
            }) {
                reusedID = match.id
            } else {
                reusedID = nil
            }

            if let reusedID {
                usedPreviousIDs.insert(reusedID)
                stabilizedBlocks.append(Block(id: reusedID, kind: block.kind, runs: block.runs, isDirty: block.isDirty))
            } else {
                stabilizedBlocks.append(block)
            }
        }

        let builtOutline = DocumentOutline.build(from: stabilizedBlocks)
        let entry = SourceOutlineCache(
            source: currentSource,
            outline: builtOutline,
            headingUTF16Offsets: headingOffsets
        )
        sourceOutlineCache = entry
        return entry
    }
}
