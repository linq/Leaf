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

/// A live heading entry paired with its unique document-order Markdown anchor.
public struct HeadingAnchor: Identifiable, Equatable, Hashable, Sendable {
    public let id: BlockID
    public var blockID: BlockID { id }
    /// 0-based index of this heading in `DocumentOutline.items`.
    public let outlineIndex: Int
    /// Heading level (1...6).
    public let level: Int
    /// Rendered plain-text heading title (without Markdown syntax markers).
    public let title: String
    /// 0-based visual nesting depth derived from the heading hierarchy.
    public let depth: Int
    /// Unique normalized anchor slug without leading `#` (e.g. `"概述-1"`).
    public let anchor: String

    /// Link destination fragment including leading `#` (e.g. `"#概述-1"`).
    public var fragment: String { "#\(anchor)" }

    public init(
        id: BlockID,
        outlineIndex: Int,
        level: Int,
        title: String,
        depth: Int = 0,
        anchor: String
    ) {
        self.id = id
        self.outlineIndex = outlineIndex
        self.level = level
        self.title = title
        self.depth = depth
        self.anchor = anchor
    }

    internal init(item: OutlineItem, outlineIndex: Int, anchor: String) {
        self.init(
            id: item.id,
            outlineIndex: outlineIndex,
            level: item.level,
            title: item.title,
            depth: item.depth,
            anchor: anchor
        )
    }

    /// Performs a single pass of percent-decoding over UTF-8 bytes so `%2520` becomes `%20`
    /// (never double-decoded) and stray literal `%` characters remain intact.
    public static func singlePercentDecode(_ input: String) -> String {
        let bytes = Array(input.utf8)
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)

        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x25,
               i + 2 < bytes.count,
               hexValue(bytes[i + 1]) != nil,
               hexValue(bytes[i + 2]) != nil {
                let runStart = i
                var decodedRun: [UInt8] = []
                while i + 2 < bytes.count,
                      bytes[i] == 0x25,
                      let hi = hexValue(bytes[i + 1]),
                      let lo = hexValue(bytes[i + 2]) {
                    decodedRun.append((hi << 4) | lo)
                    i += 3
                }
                if String(bytes: decodedRun, encoding: .utf8) != nil {
                    output.append(contentsOf: decodedRun)
                } else {
                    output.append(contentsOf: bytes[runStart..<i])
                }
            } else {
                output.append(bytes[i])
                i += 1
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }
}

/// Resolved heading target returned when matching a decoded Markdown fragment against a live Outline.
public struct HeadingNavigationTarget: Equatable, Hashable, Sendable {
    public let blockID: BlockID
    /// 0-based index of this heading in `DocumentOutline.items`.
    public let outlineIndex: Int
    /// Heading level (1...6).
    public let level: Int
    /// Rendered plain-text heading title (without Markdown syntax markers).
    public let title: String
    /// Generated unique anchor slug without leading `#`, or `nil` when matched on a punctuation-only title.
    public let anchor: String?
    /// Live UTF-16 character offset in `sourceText` when resolved in Source Mode.
    public let sourceUTF16Offset: Int?

    public init(
        blockID: BlockID,
        outlineIndex: Int,
        level: Int,
        title: String,
        anchor: String?,
        sourceUTF16Offset: Int? = nil
    ) {
        self.blockID = blockID
        self.outlineIndex = outlineIndex
        self.level = level
        self.title = title
        self.anchor = anchor
        self.sourceUTF16Offset = sourceUTF16Offset
    }

    internal init(
        item: OutlineItem,
        outlineIndex: Int,
        anchor: String?,
        sourceUTF16Offset: Int?
    ) {
        self.init(
            blockID: item.id,
            outlineIndex: outlineIndex,
            level: item.level,
            title: item.title,
            anchor: anchor,
            sourceUTF16Offset: sourceUTF16Offset
        )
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

    /// Computes document-order heading anchors from visible titles, skipping headings whose
    /// normalized anchor is empty and disambiguating collisions with `-1`, `-2`, ... suffixes.
    public var headingAnchors: [HeadingAnchor] {
        var result: [HeadingAnchor] = []
        result.reserveCapacity(items.count)
        var usedAnchors: Set<String> = []
        usedAnchors.reserveCapacity(items.count)
        var nextSuffixByBase: [String: Int] = [:]
        nextSuffixByBase.reserveCapacity(items.count)

        for (outlineIndex, item) in items.enumerated() {
            let base = Self.normalizedHeadingAnchorBase(for: item.title)
            guard !base.isEmpty else { continue }

            let unique: String
            if !usedAnchors.contains(base) {
                unique = base
                if nextSuffixByBase[base] == nil {
                    nextSuffixByBase[base] = 1
                }
            } else {
                var suffix = nextSuffixByBase[base] ?? 1
                var candidate = "\(base)-\(suffix)"
                while usedAnchors.contains(candidate) {
                    suffix += 1
                    candidate = "\(base)-\(suffix)"
                }
                unique = candidate
                nextSuffixByBase[base] = suffix + 1
            }
            usedAnchors.insert(unique)

            result.append(
                HeadingAnchor(item: item, outlineIndex: outlineIndex, anchor: unique)
            )
        }
        return result
    }

    internal static func normalizedHeadingAnchorBase(for title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let normalized = trimmed.precomposedStringWithCanonicalMapping.lowercased()

        var scalars: [Unicode.Scalar] = []
        scalars.reserveCapacity(normalized.unicodeScalars.count)

        for scalar in normalized.unicodeScalars {
            if scalar.properties.isWhitespace {
                scalars.append("-")
                continue
            }
            if scalar == "-" || scalar == "_" {
                scalars.append(scalar)
                continue
            }
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber,
                 .nonspacingMark, .spacingMark, .enclosingMark:
                scalars.append(scalar)
            default:
                break
            }
        }
        return String(String.UnicodeScalarView(scalars))
    }

    internal func resolveHeading(
        forFragment fragment: String
    ) -> (item: OutlineItem, outlineIndex: Int, anchor: String?)? {
        let canonicalFragment = fragment.precomposedStringWithCanonicalMapping
        guard !canonicalFragment.isEmpty else { return nil }

        let anchors = headingAnchors
        if let exact = anchors.first(where: { $0.anchor == canonicalFragment }) {
            return (items[exact.outlineIndex], exact.outlineIndex, exact.anchor)
        }

        let loweredFragment = canonicalFragment.lowercased()
        for (index, item) in items.enumerated() where !item.title.isEmpty {
            if item.title.precomposedStringWithCanonicalMapping.lowercased() == loweredFragment {
                let matchedAnchor = anchors.first(where: { $0.outlineIndex == index })?.anchor
                return (item, index, matchedAnchor)
            }
        }
        return nil
    }

    /// Returns document-order heading anchors filtered by whether the visible title or generated
    /// anchor contains `query` (case-insensitive, Unicode canonical equivalence).
    /// Returns all heading anchors when `query` is empty or whitespace-only.
    public func headingAnchorCandidates(matching query: String = "") -> [HeadingAnchor] {
        let anchors = headingAnchors
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else { return anchors }

        let needle = trimmedQuery.precomposedStringWithCanonicalMapping.lowercased()
        return anchors.filter { candidate in
            candidate.anchor.contains(needle)
                || candidate.title.precomposedStringWithCanonicalMapping.lowercased().contains(needle)
        }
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

    /// Live document-order heading anchors derived from `outline`, skipping empty-anchor headings.
    public var headingAnchors: [HeadingAnchor] {
        outline.headingAnchors
    }

    /// Extracts the fragment query when `destination` targets a current-document heading fragment
    /// (starts with `#` after optional leading whitespace). Returns `nil` for empty text,
    /// cross-document paths (e.g. `guide.md#intro`), and external URLs.
    public static func currentDocumentFragmentQuery(from destination: String) -> String? {
        let leadingTrimmed = destination.drop(while: \.isWhitespace)
        guard leadingTrimmed.first == "#" else { return nil }
        return String(leadingTrimmed.dropFirst())
    }

    /// Returns live document-order heading candidates when `destination` begins with a
    /// current-document fragment `#`, filtered by the query after `#`.
    /// Returns `nil` when `destination` does not target a current-document fragment.
    public func headingLinkCandidates(forDestination destination: String) -> [HeadingAnchor]? {
        guard let query = Self.currentDocumentFragmentQuery(from: destination) else {
            return nil
        }
        return outline.headingAnchorCandidates(matching: query)
    }

    /// Resolves a single-decoded heading fragment (without leading `#`) against the live `outline`.
    /// First matches exact generated anchors, then falls back to case-insensitive full visible title
    /// matching (first match in document order). Never performs fuzzy matching.
    public func resolveHeading(forFragment fragment: String) -> HeadingNavigationTarget? {
        let liveOutline = outline
        guard let resolved = liveOutline.resolveHeading(forFragment: fragment) else {
            return nil
        }
        let sourceOffset = mode == .source
            ? sourceHeadingUTF16Offset(atOutlineIndex: resolved.outlineIndex)
            : nil
        return HeadingNavigationTarget(
            item: resolved.item,
            outlineIndex: resolved.outlineIndex,
            anchor: resolved.anchor,
            sourceUTF16Offset: sourceOffset
        )
    }

    /// Resolves a raw Markdown heading fragment (with or without a single leading `#`, optionally
    /// percent-encoded) by performing one pass of percent decoding and matching against the live `outline`.
    public func resolveHeading(forRawFragment rawFragment: String) -> HeadingNavigationTarget? {
        let stripped = rawFragment.hasPrefix("#") ? String(rawFragment.dropFirst()) : rawFragment
        let decoded = HeadingAnchor.singlePercentDecode(stripped)
        guard !decoded.isEmpty else { return nil }
        return resolveHeading(forFragment: decoded)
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
