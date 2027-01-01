import Foundation

public enum HTMLTextAlignment: Equatable, Hashable, Sendable {
    case left
    case center
    case right
}

public enum HTMLImageDimension: Equatable, Hashable, Sendable {
    case points(Double)
    /// Fractional percentage in `0...1` (e.g. `"20%"` -> `0.20`).
    case percentage(Double)

    public func resolvedPoints(relativeTo containerWidth: Double) -> Double {
        switch self {
        case .points(let pt):
            return pt
        case .percentage(let fraction):
            return max(1.0, containerWidth * fraction)
        }
    }
}

public struct HTMLImageElement: Equatable, Hashable, Sendable {
    public let source: String
    public let altText: String
    public let width: Double?
    public let height: Double?
    public let widthSpec: HTMLImageDimension?
    public let heightSpec: HTMLImageDimension?
    public let maxWidthSpec: HTMLImageDimension?
    public let maxHeightSpec: HTMLImageDimension?
    public let zoom: Double?
    public let alignment: HTMLTextAlignment
    public let linkDestination: String?

    public init(
        source: String,
        altText: String = "",
        width: Double? = nil,
        height: Double? = nil,
        widthSpec: HTMLImageDimension? = nil,
        heightSpec: HTMLImageDimension? = nil,
        maxWidthSpec: HTMLImageDimension? = nil,
        maxHeightSpec: HTMLImageDimension? = nil,
        zoom: Double? = nil,
        alignment: HTMLTextAlignment = .left,
        linkDestination: String? = nil
    ) {
        self.source = source
        self.altText = altText
        let resolvedWSpec = widthSpec ?? width.map { .points($0) }
        let resolvedHSpec = heightSpec ?? height.map { .points($0) }
        self.widthSpec = resolvedWSpec
        self.heightSpec = resolvedHSpec
        self.maxWidthSpec = maxWidthSpec
        self.maxHeightSpec = maxHeightSpec
        self.zoom = zoom
        if let width {
            self.width = width
        } else if case .points(let pt) = resolvedWSpec {
            self.width = pt
        } else {
            self.width = nil
        }
        if let height {
            self.height = height
        } else if case .points(let pt) = resolvedHSpec {
            self.height = pt
        } else {
            self.height = nil
        }
        self.alignment = alignment
        self.linkDestination = linkDestination
    }
}

public enum HTMLBlockElement: Equatable, Sendable {
    case image(HTMLImageElement)
    case heading(level: Int, runs: [InlineRun], alignment: HTMLTextAlignment)
    case paragraph(runs: [InlineRun], alignment: HTMLTextAlignment)
    case listItem(kind: ListItemKind, depth: Int, runs: [InlineRun])
    case thematicBreak
    case comment(String)
}

/// Pure-Swift HTML helper & parser for Markdown HTML blocks, HTML headers,
/// inline HTML links/formatting, and HTML comments.
public enum HTMLBlockParser {
    private enum Token {
        case startTag(name: String, attributes: [String: String], selfClosing: Bool)
        case endTag(name: String)
        case text(String)
        case comment(String)
    }

    private enum Node {
        case text(String)
        case comment(String)
        case element(Element)
    }

    private final class Element {
        let name: String
        let attributes: [String: String]
        var children: [Node] = []

        init(name: String, attributes: [String: String]) {
            self.name = name
            self.attributes = attributes
        }
    }

    private struct InlineContext: Equatable {
        var style: InlineStyle = []
        var linkDestination: String? = nil
    }

    private static let voidTags: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input",
        "link", "meta", "param", "source", "track", "wbr"
    ]

    private static let rawDropTags: Set<String> = [
        "script", "style", "title", "textarea"
    ]

    private static let droppedSubtreeTags: Set<String> = rawDropTags.union([
        "head", "noscript", "template", "svg", "iframe", "object", "embed",
        "canvas", "audio", "video", "select", "option", "button"
    ])

    private static let blockContainerTags: Set<String> = [
        "html", "body", "main", "article", "section", "div", "header", "footer",
        "figure", "figcaption", "nav", "aside", "details", "summary", "center", "blockquote"
    ]

    private static let blockElementTags: Set<String> = blockContainerTags.union([
        "p", "h1", "h2", "h3", "h4", "h5", "h6",
        "ul", "ol", "li", "hr", "pre", "table"
    ])

    // MARK: - Public API

    /// Returns `true` when `raw` consists exclusively of one or more HTML comments (`<!-- ... -->`)
    /// and surrounding whitespace.
    public static func isHTMLCommentOnly(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<!--"), trimmed.hasSuffix("-->") else {
            return false
        }
        var cursor = trimmed.startIndex
        var sawComment = false
        while cursor < trimmed.endIndex {
            while cursor < trimmed.endIndex, trimmed[cursor].isWhitespace {
                cursor = trimmed.index(after: cursor)
            }
            guard cursor < trimmed.endIndex else { break }
            guard trimmed[cursor...].hasPrefix("<!--") else {
                return false
            }
            let bodyStart = trimmed.index(cursor, offsetBy: 4)
            guard let closeRange = trimmed.range(of: "-->", range: bodyStart..<trimmed.endIndex) else {
                return false
            }
            sawComment = true
            cursor = closeRange.upperBound
        }
        return sawComment
    }

    /// Parses a single standalone opening HTML tag such as `<a href="https://example.com" target="_blank">`.
    public static func parseOpeningTag(
        _ raw: String
    ) -> (name: String, attributes: [String: String], selfClosing: Bool)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = tokenize(trimmed)
        guard tokens.count == 1,
              case .startTag(let name, let attributes, let selfClosing) = tokens[0] else {
            return nil
        }
        return (name, attributes, selfClosing)
    }

    /// Parses a single standalone closing HTML tag such as `</a>` and returns the lowercased tag name.
    public static func parseClosingTag(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = tokenize(trimmed)
        guard tokens.count == 1,
              case .endTag(let name) = tokens[0] else {
            return nil
        }
        return name
    }

    /// Sanitizes an HTML `href` or `src` value, allowing standard web URLs and relative local paths
    /// while rejecting executable schemes such as `javascript:` or `vbscript:`.
    public static func sanitizeURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.unicodeScalars
            .filter { !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0) }
            .map(Character.init)
        let compact = String(normalized).lowercased()

        if let colonIndex = compact.firstIndex(of: ":") {
            let prefix = compact[..<colonIndex]
            let hasPathSeparatorBeforeColon = prefix.contains("/") || prefix.contains("?") || prefix.contains("#")
            if !hasPathSeparatorBeforeColon {
                let allowedSchemes: Set<Substring> = ["http", "https", "mailto", "tel", "ftp"]
                guard allowedSchemes.contains(prefix) else {
                    return nil
                }
            }
        }
        return trimmed
    }

    /// Parses an HTML block into renderable native elements for `HTMLBlockView`.
    public static func parseElements(from html: String) -> [HTMLBlockElement] {
        let tokens = tokenize(html)
        let tree = buildTree(tokens)
        var builder = ElementBuilder()
        builder.processBlockNodes(tree, explicitAlignment: nil, inlineContext: InlineContext())
        builder.flushPending(explicitAlignment: nil)
        return builder.elements
    }

    /// Extracts raw `src` attribute values from `<img>` tags in an HTML fragment,
    /// ignoring HTML comments and raw drop tags (`<script>`, `<style>`, `<title>`, `<textarea>`).
    public static func extractImageSources(from html: String) -> [String] {
        let tokens = tokenize(html)
        var sources: [String] = []
        for token in tokens {
            guard case .startTag(let name, let attributes, _) = token,
                  name == "img",
                  let src = attributes["src"] else {
                continue
            }
            let trimmed = src.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                sources.append(trimmed)
            }
        }
        return sources
    }

    // MARK: - Tokenizer

    private static func tokenize(_ html: String) -> [Token] {
        var tokens: [Token] = []
        let chars = Array(html)
        let count = chars.count
        var i = 0
        var textBuffer = ""

        func flushText() {
            if !textBuffer.isEmpty {
                tokens.append(.text(decodeEntities(textBuffer)))
                textBuffer = ""
            }
        }

        while i < count {
            if chars[i] != "<" {
                textBuffer.append(chars[i])
                i += 1
                continue
            }

            // Comment: <!-- ... -->
            if i + 3 < count && chars[i + 1] == "!" && chars[i + 2] == "-" && chars[i + 3] == "-" {
                flushText()
                let start = i
                i += 4
                var foundEnd = false
                while i + 2 < count {
                    if chars[i] == "-" && chars[i + 1] == "-" && chars[i + 2] == ">" {
                        i += 3
                        foundEnd = true
                        break
                    }
                    i += 1
                }
                if !foundEnd {
                    i = count
                }
                tokens.append(.comment(String(chars[start..<i])))
                continue
            }

            // DOCTYPE / declaration / PI
            if i + 1 < count && (chars[i + 1] == "!" || chars[i + 1] == "?") {
                flushText()
                i += 2
                while i < count && chars[i] != ">" {
                    i += 1
                }
                if i < count { i += 1 }
                continue
            }

            // Closing tag
            if i + 1 < count && chars[i + 1] == "/" {
                let nameStart = i + 2
                var cursor = nameStart
                while cursor < count && isTagNameChar(chars[cursor]) {
                    cursor += 1
                }
                if cursor > nameStart {
                    flushText()
                    let tagName = String(chars[nameStart..<cursor]).lowercased()
                    while cursor < count && chars[cursor] != ">" {
                        cursor += 1
                    }
                    i = cursor < count ? cursor + 1 : count
                    tokens.append(.endTag(name: tagName))
                    continue
                }
            }

            // Opening tag
            let nameStart = i + 1
            if nameStart < count && isTagNameStart(chars[nameStart]) {
                var cursor = nameStart
                while cursor < count && isTagNameChar(chars[cursor]) {
                    cursor += 1
                }
                let tagName = String(chars[nameStart..<cursor]).lowercased()
                var attributes: [String: String] = [:]
                var selfClosing = false

                while cursor < count {
                    while cursor < count && isHTMLWhitespace(chars[cursor]) {
                        cursor += 1
                    }
                    if cursor >= count { break }
                    if chars[cursor] == ">" {
                        cursor += 1
                        break
                    }
                    if chars[cursor] == "/" {
                        if cursor + 1 < count && chars[cursor + 1] == ">" {
                            selfClosing = true
                            cursor += 2
                            break
                        }
                        cursor += 1
                        continue
                    }

                    let attrStart = cursor
                    while cursor < count
                        && !isHTMLWhitespace(chars[cursor])
                        && chars[cursor] != "="
                        && chars[cursor] != ">"
                        && chars[cursor] != "/" {
                        cursor += 1
                    }
                    let attrName = String(chars[attrStart..<cursor]).lowercased()
                    while cursor < count && isHTMLWhitespace(chars[cursor]) {
                        cursor += 1
                    }

                    var attrValue = ""
                    if cursor < count && chars[cursor] == "=" {
                        cursor += 1
                        while cursor < count && isHTMLWhitespace(chars[cursor]) {
                            cursor += 1
                        }
                        if cursor < count && (chars[cursor] == "\"" || chars[cursor] == "'") {
                            let quote = chars[cursor]
                            cursor += 1
                            let valStart = cursor
                            while cursor < count && chars[cursor] != quote {
                                cursor += 1
                            }
                            attrValue = decodeEntities(String(chars[valStart..<cursor]))
                            if cursor < count { cursor += 1 }
                        } else {
                            let valStart = cursor
                            while cursor < count
                                && !isHTMLWhitespace(chars[cursor])
                                && chars[cursor] != ">"
                                && !(chars[cursor] == "/" && cursor + 1 < count && chars[cursor + 1] == ">") {
                                cursor += 1
                            }
                            attrValue = decodeEntities(String(chars[valStart..<cursor]))
                        }
                    }

                    if !attrName.isEmpty && attributes[attrName] == nil {
                        attributes[attrName] = attrValue
                    }
                }

                flushText()
                i = cursor

                if rawDropTags.contains(tagName) {
                    if !selfClosing && !voidTags.contains(tagName) {
                        i = skipRawElement(chars: chars, from: i, closingTagName: tagName)
                    }
                    continue
                }

                let isSelfClosing = selfClosing || voidTags.contains(tagName)
                tokens.append(.startTag(name: tagName, attributes: attributes, selfClosing: isSelfClosing))
                continue
            }

            textBuffer.append(chars[i])
            i += 1
        }

        flushText()
        return tokens
    }

    private static func skipRawElement(chars: [Character], from start: Int, closingTagName: String) -> Int {
        let target = Array(closingTagName)
        let count = chars.count
        var i = start
        while i < count {
            if chars[i] == "<" && i + 2 + target.count <= count && chars[i + 1] == "/" {
                var matched = true
                for offset in 0..<target.count {
                    if String(chars[i + 2 + offset]).lowercased() != String(target[offset]) {
                        matched = false
                        break
                    }
                }
                if matched {
                    var cursor = i + 2 + target.count
                    while cursor < count && isHTMLWhitespace(chars[cursor]) {
                        cursor += 1
                    }
                    if cursor < count && chars[cursor] == ">" {
                        return cursor + 1
                    }
                }
            }
            i += 1
        }
        return count
    }

    // MARK: - Tree Builder

    private static func buildTree(_ tokens: [Token]) -> [Node] {
        let root = Element(name: "#root", attributes: [:])
        var stack: [Element] = [root]

        func currentParent() -> Element {
            stack[stack.count - 1]
        }

        func closeUpTo(tag: String, stopAt barriers: Set<String>) {
            var idx = stack.count - 1
            while idx > 0 {
                let name = stack[idx].name
                if name == tag {
                    stack.removeSubrange(idx..<stack.count)
                    return
                }
                if barriers.contains(name) {
                    return
                }
                idx -= 1
            }
        }

        for token in tokens {
            switch token {
            case .text(let str):
                if !stack.contains(where: { droppedSubtreeTags.contains($0.name) }) {
                    currentParent().children.append(.text(str))
                }

            case .comment(let str):
                if !stack.contains(where: { droppedSubtreeTags.contains($0.name) }) {
                    currentParent().children.append(.comment(str))
                }

            case .startTag(let name, let attributes, let selfClosing):
                if blockElementTags.contains(name) && name != "li" {
                    closeUpTo(tag: "p", stopAt: ["li", "blockquote", "div"])
                }
                if name == "li" {
                    closeUpTo(tag: "li", stopAt: ["ul", "ol"])
                }

                let element = Element(name: name, attributes: attributes)
                let insideDropped = stack.contains(where: { droppedSubtreeTags.contains($0.name) })
                if !insideDropped && !droppedSubtreeTags.contains(name) {
                    currentParent().children.append(.element(element))
                }
                if !selfClosing {
                    stack.append(element)
                }

            case .endTag(let name):
                if let matchIdx = stack.lastIndex(where: { $0.name == name }), matchIdx > 0 {
                    stack.removeSubrange(matchIdx..<stack.count)
                }
            }
        }

        return root.children
    }

    // MARK: - Element Builder

    private struct ElementBuilder {
        var elements: [HTMLBlockElement] = []
        var pendingRuns: [InlineRun] = []

        mutating func processBlockNodes(
            _ nodes: [Node],
            explicitAlignment: HTMLTextAlignment?,
            inlineContext: InlineContext
        ) {
            for node in nodes {
                switch node {
                case .text(let raw):
                    appendInlineText(raw, context: inlineContext, to: &pendingRuns)

                case .comment(let raw):
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    if pendingRuns.allSatisfy({ $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                        pendingRuns = []
                        elements.append(.comment(trimmed))
                    } else {
                        pendingRuns.appendMerged(InlineRun(text: trimmed, style: inlineContext.style.union(.htmlComment), linkDestination: inlineContext.linkDestination))
                    }

                case .element(let el):
                    processElement(el, inheritedAlignment: explicitAlignment, inlineContext: inlineContext)
                }
            }
        }

        mutating func flushPending(explicitAlignment: HTMLTextAlignment?) {
            let trimmed = trimInlineRuns(pendingRuns)
            pendingRuns = []
            guard !trimmed.isEmpty else { return }
            elements.append(.paragraph(runs: trimmed, alignment: explicitAlignment ?? .left))
        }

        private mutating func processElement(
            _ el: Element,
            inheritedAlignment: HTMLTextAlignment?,
            inlineContext: InlineContext
        ) {
            let resolvedAlignment = HTMLBlockParser.resolveAlignment(for: el, inherited: inheritedAlignment)

            switch el.name {
            case "h1", "h2", "h3", "h4", "h5", "h6":
                flushPending(explicitAlignment: inheritedAlignment)
                let level = Int(el.name.dropFirst()) ?? 1
                var runs: [InlineRun] = []
                collectInlineRuns(from: el.children, context: inlineContext, into: &runs)
                let trimmed = trimInlineRuns(runs)
                if !trimmed.isEmpty {
                    elements.append(.heading(level: max(1, min(6, level)), runs: trimmed, alignment: resolvedAlignment ?? .left))
                }

            case "p":
                flushPending(explicitAlignment: inheritedAlignment)
                emitParagraph(from: el.children, explicitAlignment: resolvedAlignment, inlineContext: inlineContext)

            case "img":
                flushPending(explicitAlignment: inheritedAlignment)
                emitImageIfSafe(el, alignment: resolvedAlignment ?? .center, linkDestination: inlineContext.linkDestination)

            case "hr":
                flushPending(explicitAlignment: inheritedAlignment)
                elements.append(.thematicBreak)

            case "ul":
                flushPending(explicitAlignment: inheritedAlignment)
                processList(el, isOrdered: false, startNumber: 1, depth: 0, inlineContext: inlineContext)

            case "ol":
                flushPending(explicitAlignment: inheritedAlignment)
                let start = el.attributes["start"].flatMap(Int.init) ?? 1
                processList(el, isOrdered: true, startNumber: max(0, start), depth: 0, inlineContext: inlineContext)

            case "br":
                flushPending(explicitAlignment: inheritedAlignment)

            case "a":
                let updated = HTMLBlockParser.applyInlineElement(el, to: inlineContext)
                if let img = soleImageElement(in: el.children) {
                    flushPending(explicitAlignment: inheritedAlignment)
                    emitImageIfSafe(img, alignment: resolvedAlignment ?? .center, linkDestination: updated.linkDestination)
                } else {
                    collectInlineRuns(from: el.children, context: updated, into: &pendingRuns)
                }

            default:
                let updated = HTMLBlockParser.applyInlineElement(el, to: inlineContext)
                if HTMLBlockParser.blockContainerTags.contains(el.name) || containsBlockDescendant(el.children) {
                    flushPending(explicitAlignment: inheritedAlignment)
                    processBlockNodes(el.children, explicitAlignment: resolvedAlignment, inlineContext: updated)
                    flushPending(explicitAlignment: resolvedAlignment)
                } else {
                    collectInlineRuns(from: [.element(el)], context: inlineContext, into: &pendingRuns)
                }
            }
        }

        private mutating func emitParagraph(
            from nodes: [Node],
            explicitAlignment: HTMLTextAlignment?,
            inlineContext: InlineContext
        ) {
            if containsBlockDescendant(nodes) {
                processBlockNodes(nodes, explicitAlignment: explicitAlignment, inlineContext: inlineContext)
                flushPending(explicitAlignment: explicitAlignment)
                return
            }

            // Support `<p><img .../><br/>caption</p>` or `<p align="center"><a ...><img .../></a></p>`
            // Images default to centered unless explicitly aligned left/right.
            var lineRuns: [InlineRun] = []
            func flushLine() {
                let trimmed = trimInlineRuns(lineRuns)
                lineRuns = []
                guard !trimmed.isEmpty else { return }
                elements.append(.paragraph(runs: trimmed, alignment: explicitAlignment ?? .left))
            }

            for node in nodes {
                switch node {
                case .element(let el) where el.name == "br":
                    flushLine()
                case .element(let el) where el.name == "img":
                    flushLine()
                    let imgAlign = HTMLBlockParser.resolveAlignment(for: el, inherited: explicitAlignment) ?? .center
                    emitImageIfSafe(el, alignment: imgAlign, linkDestination: inlineContext.linkDestination)
                case .element(let el) where el.name == "a":
                    let updated = HTMLBlockParser.applyInlineElement(el, to: inlineContext)
                    if let img = soleImageElement(in: el.children) {
                        flushLine()
                        let imgAlign = HTMLBlockParser.resolveAlignment(for: img, inherited: explicitAlignment) ?? .center
                        emitImageIfSafe(img, alignment: imgAlign, linkDestination: updated.linkDestination)
                    } else {
                        collectInlineRuns(from: el.children, context: updated, into: &lineRuns)
                    }
                default:
                    collectInlineRuns(from: [node], context: inlineContext, into: &lineRuns)
                }
            }
            flushLine()
        }

        private mutating func processList(
            _ listEl: Element,
            isOrdered: Bool,
            startNumber: Int,
            depth: Int,
            inlineContext: InlineContext
        ) {
            let clampedDepth = max(0, min(6, depth))
            var number = startNumber
            for child in listEl.children {
                guard case .element(let el) = child else { continue }
                if el.name == "ul" {
                    processList(el, isOrdered: false, startNumber: 1, depth: clampedDepth + 1, inlineContext: inlineContext)
                    continue
                }
                if el.name == "ol" {
                    let subStart = el.attributes["start"].flatMap(Int.init) ?? 1
                    processList(el, isOrdered: true, startNumber: max(0, subStart), depth: clampedDepth + 1, inlineContext: inlineContext)
                    continue
                }
                guard el.name == "li" else { continue }

                var inlineNodes: [Node] = []
                var nestedLists: [Element] = []
                for itemChild in el.children {
                    if case .element(let sub) = itemChild, sub.name == "ul" || sub.name == "ol" {
                        nestedLists.append(sub)
                    } else if case .element(let sub) = itemChild, sub.name == "p" {
                        if !inlineNodes.isEmpty { inlineNodes.append(.text(" ")) }
                        inlineNodes.append(contentsOf: sub.children)
                    } else {
                        inlineNodes.append(itemChild)
                    }
                }

                var runs: [InlineRun] = []
                collectInlineRuns(from: inlineNodes, context: inlineContext, into: &runs)
                let trimmed = trimInlineRuns(runs)
                let kind: ListItemKind = isOrdered ? .ordered(number: number) : .unordered
                if isOrdered { number += 1 }
                if !trimmed.isEmpty {
                    elements.append(.listItem(kind: kind, depth: clampedDepth, runs: trimmed))
                }
                for nested in nestedLists {
                    if nested.name == "ol" {
                        let subStart = nested.attributes["start"].flatMap(Int.init) ?? 1
                        processList(nested, isOrdered: true, startNumber: max(0, subStart), depth: clampedDepth + 1, inlineContext: inlineContext)
                    } else {
                        processList(nested, isOrdered: false, startNumber: 1, depth: clampedDepth + 1, inlineContext: inlineContext)
                    }
                }
            }
        }

        private mutating func emitImageIfSafe(
            _ el: Element,
            alignment: HTMLTextAlignment,
            linkDestination: String?
        ) {
            guard let rawSrc = el.attributes["src"],
                  let safeSrc = HTMLBlockParser.sanitizeURL(rawSrc) else {
                return
            }
            let alt = el.attributes["alt"] ?? ""
            let style = el.attributes["style"]
            let widthSpec = HTMLBlockParser.parseCSSDimension("width", in: style)
                ?? HTMLBlockParser.parseDimension(el.attributes["width"])
            let heightSpec = HTMLBlockParser.parseCSSDimension("height", in: style)
                ?? HTMLBlockParser.parseDimension(el.attributes["height"])
            let maxWidthSpec = HTMLBlockParser.parseCSSDimension("max-width", in: style)
            let maxHeightSpec = HTMLBlockParser.parseCSSDimension("max-height", in: style)
            let zoom = HTMLBlockParser.parseCSSZoom(in: style)
            elements.append(
                .image(
                    HTMLImageElement(
                        source: safeSrc,
                        altText: alt,
                        widthSpec: widthSpec,
                        heightSpec: heightSpec,
                        maxWidthSpec: maxWidthSpec,
                        maxHeightSpec: maxHeightSpec,
                        zoom: zoom,
                        alignment: alignment,
                        linkDestination: linkDestination
                    )
                )
            )
        }

        private func soleImageElement(in nodes: [Node]) -> Element? {
            var found: Element?
            for node in nodes {
                switch node {
                case .text(let s):
                    if !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
                case .comment:
                    continue
                case .element(let el):
                    if el.name == "img" {
                        if found != nil { return nil }
                        found = el
                    } else {
                        return nil
                    }
                }
            }
            return found
        }

        private func containsBlockDescendant(_ nodes: [Node]) -> Bool {
            for node in nodes {
                guard case .element(let el) = node else { continue }
                if HTMLBlockParser.blockElementTags.contains(el.name) {
                    return true
                }
                if containsBlockDescendant(el.children) {
                    return true
                }
            }
            return false
        }

        private func collectInlineRuns(
            from nodes: [Node],
            context: InlineContext,
            into runs: inout [InlineRun]
        ) {
            for node in nodes {
                switch node {
                case .text(let str):
                    appendInlineText(str, context: context, to: &runs)
                case .comment(let raw):
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        runs.appendMerged(InlineRun(text: trimmed, style: context.style.union(.htmlComment), linkDestination: context.linkDestination))
                    }
                case .element(let el):
                    if el.name == "br" {
                        appendInlineText(" ", context: context, to: &runs)
                        continue
                    }
                    if el.name == "img" {
                        if let alt = el.attributes["alt"], !alt.isEmpty {
                            appendInlineText(alt, context: context, to: &runs)
                        }
                        continue
                    }
                    let updated = HTMLBlockParser.applyInlineElement(el, to: context)
                    collectInlineRuns(from: el.children, context: updated, into: &runs)
                }
            }
        }

        private func appendInlineText(_ raw: String, context: InlineContext, to runs: inout [InlineRun]) {
            let collapsed = collapseWhitespace(raw)
            guard !collapsed.isEmpty else { return }
            if collapsed == " " {
                if runs.isEmpty { return }
                if let last = runs.last?.text.last, last == " " { return }
            }
            runs.appendMerged(InlineRun(text: collapsed, style: context.style, linkDestination: context.linkDestination))
        }

        private func collapseWhitespace(_ text: String) -> String {
            var result = ""
            result.reserveCapacity(text.count)
            var previousWasSpace = false
            for ch in text {
                if ch == "\u{00A0}" {
                    result.append(" ")
                    previousWasSpace = false
                } else if ch.isWhitespace {
                    if !previousWasSpace {
                        result.append(" ")
                        previousWasSpace = true
                    }
                } else {
                    result.append(ch)
                    previousWasSpace = false
                }
            }
            return result
        }

        private func trimInlineRuns(_ runs: [InlineRun]) -> [InlineRun] {
            var copy = runs
            while !copy.isEmpty {
                let trimmed = copy[0].text.drop(while: { $0 == " " })
                if trimmed.isEmpty {
                    copy.removeFirst()
                } else {
                    copy[0].text = String(trimmed)
                    break
                }
            }
            while !copy.isEmpty {
                let lastIdx = copy.count - 1
                var text = copy[lastIdx].text
                while text.last == " " {
                    text.removeLast()
                }
                if text.isEmpty {
                    copy.removeLast()
                } else {
                    copy[lastIdx].text = text
                    break
                }
            }
            return copy
        }
    }

    // MARK: - Attribute Helpers

    private static func resolveAlignment(for el: Element, inherited: HTMLTextAlignment?) -> HTMLTextAlignment? {
        if el.name == "center" {
            return .center
        }
        if let align = el.attributes["align"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            switch align {
            case "center": return .center
            case "right": return .right
            case "left": return .left
            default: break
            }
        }
        if let style = el.attributes["style"],
           let textAlign = cssProperty("text-align", in: style) {
            switch textAlign {
            case "center": return .center
            case "right", "end": return .right
            case "left", "start": return .left
            default: break
            }
        }
        return inherited
    }

    private static func applyInlineElement(_ el: Element, to base: InlineContext) -> InlineContext {
        var next = base
        switch el.name {
        case "strong", "b":
            next.style.insert(.bold)
        case "em", "i":
            next.style.insert(.italic)
        case "del", "s", "strike":
            next.style.insert(.strikethrough)
        case "code", "kbd", "tt", "samp":
            next.style.insert(.code)
        case "a":
            if let href = el.attributes["href"], let safe = sanitizeURL(href) {
                next.linkDestination = safe
            }
        default:
            break
        }
        if let style = el.attributes["style"] {
            if let weight = cssProperty("font-weight", in: style) {
                if weight == "bold" || weight == "bolder" || (Int(weight).map { $0 >= 600 } ?? false) {
                    next.style.insert(.bold)
                }
            }
            if let fontStyle = cssProperty("font-style", in: style),
               fontStyle == "italic" || fontStyle == "oblique" {
                next.style.insert(.italic)
            }
            if let decoration = cssProperty("text-decoration", in: style) ?? cssProperty("text-decoration-line", in: style),
               decoration.contains("line-through") {
                next.style.insert(.strikethrough)
            }
        }
        return next
    }

    private static func cssProperty(_ name: String, in style: String) -> String? {
        for declaration in style.split(separator: ";") {
            let parts = declaration.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if key == name {
                return parts[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
        }
        return nil
    }

    private static func parseDimension(_ raw: String?) -> HTMLImageDimension? {
        guard let raw else { return nil }
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasSuffix("!important") {
            trimmed = trimmed.dropLast("!important".count).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !trimmed.isEmpty, trimmed != "auto", trimmed != "none" else { return nil }
        if trimmed.hasSuffix("%") {
            let numeric = String(trimmed.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let pct = Double(numeric), pct.isFinite, pct > 0 else { return nil }
            return .percentage(min(1.0, pct / 100.0))
        }
        if trimmed.hasSuffix("px") {
            let numeric = String(trimmed.dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let value = Double(numeric), value.isFinite, value > 0 else { return nil }
            return .points(value)
        }
        if trimmed.hasSuffix("pt") {
            let numeric = String(trimmed.dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let value = Double(numeric), value.isFinite, value > 0 else { return nil }
            return .points(value * 4.0 / 3.0)
        }
        if trimmed.hasSuffix("rem") {
            let numeric = String(trimmed.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let value = Double(numeric), value.isFinite, value > 0 else { return nil }
            return .points(value * 16.0)
        }
        if trimmed.hasSuffix("em") {
            let numeric = String(trimmed.dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let value = Double(numeric), value.isFinite, value > 0 else { return nil }
            return .points(value * 16.0)
        }
        guard let value = Double(trimmed), value.isFinite, value > 0 else { return nil }
        return .points(value)
    }

    private static func parseCSSDimension(_ property: String, in style: String?) -> HTMLImageDimension? {
        guard let style, let raw = cssProperty(property, in: style) else { return nil }
        return parseDimension(raw)
    }

    private static func parseCSSZoom(in style: String?) -> Double? {
        guard let style, var raw = cssProperty("zoom", in: style) else { return nil }
        if raw.hasSuffix("!important") {
            raw = raw.dropLast("!important".count).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if raw.hasSuffix("%") {
            let numeric = String(raw.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let pct = Double(numeric), pct.isFinite, pct > 0 else { return nil }
            return pct / 100.0
        }
        guard let value = Double(raw), value.isFinite, value > 0 else { return nil }
        return value
    }

    private static func isHTMLWhitespace(_ ch: Character) -> Bool {
        ch == " " || ch == "\t" || ch == "\n" || ch == "\r" || ch == "\u{000C}"
    }

    private static func isTagNameStart(_ ch: Character) -> Bool {
        ch.isASCII && ch.isLetter
    }

    private static func isTagNameChar(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == ":")
    }

    private static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = ""
        result.reserveCapacity(text.count)
        let chars = Array(text)
        let count = chars.count
        var i = 0

        while i < count {
            if chars[i] == "&" {
                var semi = i + 1
                let limit = min(count, i + 12)
                while semi < limit && chars[semi] != ";" && chars[semi] != "&" && !chars[semi].isWhitespace {
                    semi += 1
                }
                if semi < limit && chars[semi] == ";" {
                    let entity = String(chars[(i + 1)..<semi])
                    if let decoded = decodeEntity(entity) {
                        result += decoded
                        i = semi + 1
                        continue
                    }
                }
            }
            result.append(chars[i])
            i += 1
        }
        return result
    }

    private static func decodeEntity(_ entity: String) -> String? {
        switch entity.lowercased() {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos", "#39", "#x27": return "'"
        case "nbsp": return "\u{00A0}"
        case "mdash": return "—"
        case "ndash": return "–"
        case "hellip": return "…"
        case "copy": return "©"
        case "middot": return "·"
        default:
            if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
                if let code = UInt32(entity.dropFirst(2), radix: 16), let scalar = UnicodeScalar(code) {
                    return String(scalar)
                }
            } else if entity.hasPrefix("#") {
                if let code = UInt32(entity.dropFirst(), radix: 10), let scalar = UnicodeScalar(code) {
                    return String(scalar)
                }
            }
            return nil
        }
    }
}
