import Foundation

/// Pure-Swift HTML parser and v1 CommonMark + GFM whitelist sanitizer for clipboard paste.
/// Strips scripts, styles, SVGs, iframes, comments, inline CSS styling, and unsafe URL schemes.
internal struct ClipboardHTMLConverter: Sendable {
    struct ConversionResult: Sendable {
        let blocks: [StoredBlock]
        let hasSemanticFormatting: Bool
        let plainText: String
    }

    internal enum HTMLToken {
        case startTag(name: String, attributes: [String: String], selfClosing: Bool)
        case endTag(name: String)
        case text(String)
    }

    internal enum HTMLNode {
        case text(String)
        case element(HTMLElement)
    }

    internal final class HTMLElement {
        let name: String
        let attributes: [String: String]
        var children: [HTMLNode] = []
        var isDroppedSubtree: Bool = false
        var hadDroppedControlChild: Bool = false

        init(name: String, attributes: [String: String]) {
            self.name = name
            self.attributes = attributes
        }
    }

    internal struct InlineContext: Equatable {
        var style: InlineStyle = []
        var linkDestination: String? = nil
    }

    internal static let voidTags: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input",
        "link", "meta", "param", "source", "track", "wbr"
    ]

    /// True HTML raw-text elements whose body cannot contain nested same-name elements
    /// and may contain literal `<` operators (e.g. JS `a < b`).
    internal static let rawDropTags: Set<String> = [
        "script", "style", "title", "textarea"
    ]

    /// Elements whose entire DOM subtree is dropped by the stack-based tree builder
    /// (preserving exact nesting depth for nested `<svg>`, `<template>`, etc.).
    internal static let droppedSubtreeTags: Set<String> = rawDropTags.union([
        "head", "noscript", "template", "svg", "iframe", "object", "embed",
        "canvas", "audio", "video", "select", "option", "button"
    ])

    internal static let blockContainerTags: Set<String> = [
        "html", "body", "main", "article", "section", "div", "header", "footer",
        "figure", "figcaption", "nav", "aside", "details", "summary", "dl", "dt", "dd", "form"
    ]

    internal static let blockElementTags: Set<String> = blockContainerTags.union([
        "p", "h1", "h2", "h3", "h4", "h5", "h6",
        "blockquote", "ul", "ol", "li", "hr", "pre", "table"
    ])

    func convert(_ html: String) -> ConversionResult {
        let tokens = tokenize(html)
        let rootNodes = buildTree(tokens)
        let semantic = containsSemanticFormatting(in: rootNodes)

        var builder = BlockBuilder()
        builder.processBlockNodes(rootNodes, inlineContext: InlineContext(), quoteDepth: 0)
        builder.flushPendingInline(quoteDepth: 0)

        var plain = extractPlainText(from: rootNodes)
        if builder.blocks.isEmpty && plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            plain = ""
        }
        return ConversionResult(
            blocks: builder.blocks,
            hasSemanticFormatting: semantic,
            plainText: plain
        )
    }

    // MARK: - Tokenizer

    internal func tokenize(_ html: String) -> [HTMLToken] {
        var tokens: [HTMLToken] = []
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
                i += 4
                while i + 2 < count {
                    if chars[i] == "-" && chars[i + 1] == "-" && chars[i + 2] == ">" {
                        i += 3
                        break
                    }
                    i += 1
                }
                if i + 2 >= count && !(i >= 3 && chars[i - 1] == ">" && chars[i - 2] == "-" && chars[i - 3] == "-") {
                    i = count
                }
                continue
            }

            // Declaration / DOCTYPE / Processing Instruction: <! ... > or <? ... >
            if i + 1 < count && (chars[i + 1] == "!" || chars[i + 1] == "?") {
                flushText()
                i += 2
                while i < count && chars[i] != ">" {
                    i += 1
                }
                if i < count { i += 1 }
                continue
            }

            // End tag: </tagName ... >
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

            // Start tag: <tagName ... >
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

                    // Parse attribute name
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
                            while cursor < count && !isHTMLWhitespace(chars[cursor]) && chars[cursor] != ">" {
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

                if Self.rawDropTags.contains(tagName) {
                    if !selfClosing && !Self.voidTags.contains(tagName) {
                        i = skipRawElement(chars: chars, from: i, closingTagName: tagName)
                    }
                    continue
                }

                let isSelfClosing = selfClosing || Self.voidTags.contains(tagName)
                tokens.append(.startTag(name: tagName, attributes: attributes, selfClosing: isSelfClosing))
                continue
            }

            // Literal '<' not starting a tag
            textBuffer.append(chars[i])
            i += 1
        }

        flushText()
        return tokens
    }

    private func skipRawElement(chars: [Character], from start: Int, closingTagName: String) -> Int {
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

    // MARK: - Resilient DOM Tree Builder

    internal func buildTree(_ tokens: [HTMLToken]) -> [HTMLNode] {
        let root = HTMLElement(name: "#root", attributes: [:])
        var stack: [HTMLElement] = [root]

        func currentParent() -> HTMLElement {
            stack[stack.count - 1]
        }

        func popIfTop(in names: Set<String>) {
            while stack.count > 1 && names.contains(currentParent().name) {
                stack.removeLast()
            }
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
                if !currentParent().isDroppedSubtree {
                    currentParent().children.append(.text(str))
                }

            case .startTag(let name, let attributes, let selfClosing):
                // Auto-close common implicitly closed HTML elements
                if Self.blockElementTags.contains(name) && name != "li" {
                    closeUpTo(tag: "p", stopAt: ["li", "td", "th", "blockquote", "div"])
                }
                if name == "li" {
                    closeUpTo(tag: "li", stopAt: ["ul", "ol"])
                } else if name == "td" || name == "th" {
                    popIfTop(in: ["p"])
                    closeUpTo(tag: "td", stopAt: ["tr", "table"])
                    closeUpTo(tag: "th", stopAt: ["tr", "table"])
                } else if name == "tr" {
                    closeUpTo(tag: "tr", stopAt: ["thead", "tbody", "tfoot", "table"])
                } else if name == "tbody" || name == "tfoot" || name == "thead" {
                    closeUpTo(tag: "thead", stopAt: ["table"])
                    closeUpTo(tag: "tbody", stopAt: ["table"])
                    closeUpTo(tag: "tfoot", stopAt: ["table"])
                }

                let element = HTMLElement(name: name, attributes: attributes)
                let insideDropped = currentParent().isDroppedSubtree
                let insideMath = stack.contains(where: { Self.isMathContainerElement($0) })
                let isHiddenControl = Self.isHiddenControlElement(
                    name: name,
                    attributes: attributes,
                    insideMathSubtree: insideMath
                )
                let isDroppedHere = Self.droppedSubtreeTags.contains(name) || isHiddenControl
                element.isDroppedSubtree = insideDropped || isDroppedHere
                if !insideDropped && isDroppedHere {
                    if name == "button" || name == "svg" || isHiddenControl {
                        currentParent().hadDroppedControlChild = true
                    }
                }
                if !insideDropped && !isDroppedHere {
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

    // MARK: - Semantic Formatting Detection

    internal func containsSemanticFormatting(in nodes: [HTMLNode]) -> Bool {
        for node in nodes {
            guard case .element(let el) = node else { continue }
            switch el.name {
            case "h1", "h2", "h3", "h4", "h5", "h6",
                 "blockquote", "ul", "ol", "li", "hr",
                 "pre", "table", "tr", "th", "td":
                return true
            case "img":
                if let src = el.attributes["src"], Self.sanitizeURL(src) != nil {
                    return true
                }
            default:
                if Self.isFormulaElement(el) {
                    return true
                }
                if Self.applyInlineElement(el, to: InlineContext()) != InlineContext() {
                    return true
                }
            }
            if containsSemanticFormatting(in: el.children) {
                return true
            }
        }
        return false
    }

    // MARK: - Block & Inline Conversion

    internal struct BlockBuilder {
        var blocks: [StoredBlock] = []
        var pendingRuns: [InlineRun] = []

        mutating func processBlockNodes(
            _ nodes: [HTMLNode],
            inlineContext: InlineContext,
            quoteDepth: Int
        ) {
            for node in nodes {
                switch node {
                case .text(let raw):
                    appendInlineText(raw, context: inlineContext, preserveWhitespace: false, to: &pendingRuns)

                case .element(let el):
                    processElementInBlockMode(el, inlineContext: inlineContext, quoteDepth: quoteDepth)
                }
            }
        }

        mutating func flushPendingInline(quoteDepth: Int) {
            let trimmed = trimInlineRuns(pendingRuns)
            pendingRuns = []
            guard !trimmed.isEmpty else { return }
            let kind: BlockKind = quoteDepth > 0 ? .blockquote(depth: min(6, quoteDepth)) : .paragraph
            appendBlock(kind: kind, runs: trimmed)
        }

        internal mutating func processElementInBlockMode(
            _ el: HTMLElement,
            inlineContext: InlineContext,
            quoteDepth: Int
        ) {
            if let formula = ClipboardHTMLConverter.extractFormula(from: el) {
                if formula.isDisplay {
                    flushPendingInline(quoteDepth: quoteDepth)
                    appendBlock(
                        kind: quoteDepth > 0 ? .blockquote(depth: min(6, quoteDepth)) : .paragraph,
                        runs: [InlineRun(text: formula.text, style: inlineContext.style, linkDestination: inlineContext.linkDestination)]
                    )
                } else {
                    appendInlineText(formula.text, context: inlineContext, preserveWhitespace: false, to: &pendingRuns)
                }
                return
            }

            switch el.name {
            case "h1", "h2", "h3", "h4", "h5", "h6":
                flushPendingInline(quoteDepth: quoteDepth)
                let level = Int(el.name.dropFirst()) ?? 1
                var runs: [InlineRun] = []
                collectInlineRuns(from: el.children, context: inlineContext, into: &runs)
                let trimmed = trimInlineRuns(runs)
                if !trimmed.isEmpty {
                    appendBlock(kind: .heading(level: max(1, min(6, level))), runs: trimmed)
                }

            case "p":
                flushPendingInline(quoteDepth: quoteDepth)
                if let imageEl = soleImageElement(in: el.children) {
                    emitImageIfSafe(imageEl)
                    return
                }
                emitParagraphLines(from: el.children, inlineContext: inlineContext, quoteDepth: quoteDepth)

            case "blockquote":
                flushPendingInline(quoteDepth: quoteDepth)
                processBlockNodes(el.children, inlineContext: inlineContext, quoteDepth: min(6, quoteDepth + 1))
                flushPendingInline(quoteDepth: min(6, quoteDepth + 1))

            case "ul":
                flushPendingInline(quoteDepth: quoteDepth)
                processList(el, isOrdered: false, startNumber: 1, depth: 0, inlineContext: inlineContext)

            case "ol":
                flushPendingInline(quoteDepth: quoteDepth)
                let start = el.attributes["start"].flatMap(Int.init) ?? 1
                processList(el, isOrdered: true, startNumber: max(0, start), depth: 0, inlineContext: inlineContext)

            case "hr":
                flushPendingInline(quoteDepth: quoteDepth)
                appendBlock(kind: .thematicBreak, runs: [InlineRun(text: "")])

            case "pre":
                flushPendingInline(quoteDepth: quoteDepth)
                let (language, code) = extractCodeBlockFromPre(el)
                appendBlock(kind: .codeBlock(language: language), runs: [InlineRun(text: code)])

            case "table":
                flushPendingInline(quoteDepth: quoteDepth)
                if let tableData = extractTableData(from: el) {
                    appendBlock(kind: .table(tableData), runs: [InlineRun(text: "")])
                }

            case "img":
                if pendingRuns.allSatisfy({ $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                    pendingRuns = []
                    emitImageIfSafe(el)
                } else {
                    flushPendingInline(quoteDepth: quoteDepth)
                    emitImageIfSafe(el)
                }

            case "br":
                flushPendingInline(quoteDepth: quoteDepth)

            default:
                let updatedContext = ClipboardHTMLConverter.applyInlineElement(el, to: inlineContext)
                if ClipboardHTMLConverter.blockContainerTags.contains(el.name) || containsBlockDescendant(el.children) {
                    flushPendingInline(quoteDepth: quoteDepth)
                    if let imageEl = soleImageElement(in: el.children) {
                        emitImageIfSafe(imageEl)
                        return
                    }
                    if let codeContainer = extractCodeContainer(from: el) {
                        appendBlock(
                            kind: .codeBlock(language: codeContainer.language),
                            runs: [InlineRun(text: codeContainer.code)]
                        )
                        return
                    }
                    processBlockNodes(el.children, inlineContext: updatedContext, quoteDepth: quoteDepth)
                    flushPendingInline(quoteDepth: quoteDepth)
                } else {
                    collectInlineRuns(from: [.element(el)], context: inlineContext, into: &pendingRuns)
                }
            }
        }

        internal mutating func emitParagraphLines(
            from nodes: [HTMLNode],
            inlineContext: InlineContext,
            quoteDepth: Int
        ) {
            if containsBlockDescendant(nodes) {
                processBlockNodes(nodes, inlineContext: inlineContext, quoteDepth: quoteDepth)
                flushPendingInline(quoteDepth: quoteDepth)
                return
            }

            var lineRuns: [InlineRun] = []
            func flushLine() {
                let trimmed = trimInlineRuns(lineRuns)
                lineRuns = []
                guard !trimmed.isEmpty else { return }
                let kind: BlockKind = quoteDepth > 0 ? .blockquote(depth: min(6, quoteDepth)) : .paragraph
                appendBlock(kind: kind, runs: trimmed)
            }

            for node in nodes {
                if case .element(let el) = node, el.name == "br" {
                    flushLine()
                    continue
                }
                if case .element(let el) = node,
                   let formula = ClipboardHTMLConverter.extractFormula(from: el),
                   formula.isDisplay {
                    flushLine()
                    let kind: BlockKind = quoteDepth > 0 ? .blockquote(depth: min(6, quoteDepth)) : .paragraph
                    appendBlock(
                        kind: kind,
                        runs: [InlineRun(text: formula.text, style: inlineContext.style, linkDestination: inlineContext.linkDestination)]
                    )
                    continue
                }
                collectInlineRuns(from: [node], context: inlineContext, into: &lineRuns)
            }
            flushLine()
        }

        internal mutating func processList(
            _ listElement: HTMLElement,
            isOrdered: Bool,
            startNumber: Int,
            depth: Int,
            inlineContext: InlineContext
        ) {
            let clampedDepth = max(0, min(6, depth))
            var currentNumber = startNumber

            for child in listElement.children {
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

                var itemNodes = el.children
                let taskCheckbox = extractLeadingTaskCheckbox(from: &itemNodes)
                let itemKind: ListItemKind
                if let checked = taskCheckbox {
                    itemKind = .task(checked: checked)
                } else if isOrdered {
                    itemKind = .ordered(number: currentNumber)
                    currentNumber += 1
                } else {
                    itemKind = .unordered
                }

                // Separate direct inline/paragraph content of this <li> from nested <ul>/<ol>.
                var inlineNodes: [HTMLNode] = []
                var nestedLists: [HTMLElement] = []
                for node in itemNodes {
                    if case .element(let sub) = node, (sub.name == "ul" || sub.name == "ol") {
                        nestedLists.append(sub)
                    } else if case .element(let sub) = node, sub.name == "p" {
                        if !inlineNodes.isEmpty {
                            inlineNodes.append(.text(" "))
                        }
                        inlineNodes.append(contentsOf: sub.children)
                    } else {
                        inlineNodes.append(node)
                    }
                }

                var runs: [InlineRun] = []
                collectInlineRuns(from: inlineNodes, context: inlineContext, into: &runs)
                let trimmed = trimInlineRuns(runs)
                if !trimmed.isEmpty || taskCheckbox != nil || !nestedLists.isEmpty {
                    appendBlock(
                        kind: .listItem(kind: itemKind, depth: clampedDepth),
                        runs: trimmed.isEmpty ? [InlineRun(text: "")] : trimmed
                    )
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

        internal func extractLeadingTaskCheckbox(from nodes: inout [HTMLNode]) -> Bool? {
            var index = 0
            while index < nodes.count {
                switch nodes[index] {
                case .text(let s):
                    if s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        index += 1
                        continue
                    }
                    return nil
                case .element(let el):
                    if el.name == "input",
                       el.attributes["type"]?.lowercased() == "checkbox" {
                        let isChecked: Bool
                        if let val = el.attributes["checked"] {
                            isChecked = val.lowercased() != "false"
                        } else {
                            isChecked = false
                        }
                        nodes.remove(at: index)
                        return isChecked
                    }
                    if el.name == "p" || el.name == "label" || el.name == "span" {
                        var inner = el.children
                        if let found = extractLeadingTaskCheckbox(from: &inner) {
                            el.children = inner
                            return found
                        }
                    }
                    return nil
                }
            }
            return nil
        }

        internal func extractCodeBlock(from preElement: HTMLElement) -> (language: String, code: String) {
            var language = detectCodeLanguage(from: preElement.attributes) ?? ""
            if language.isEmpty {
                for child in preElement.children {
                    if case .element(let el) = child, el.name == "code",
                       let detected = detectCodeLanguage(from: el.attributes) {
                        language = detected
                        break
                    }
                }
            }

            var raw = ""
            collectRawCodeText(from: preElement.children, into: &raw)
            raw = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            if raw.hasPrefix("\n") {
                raw.removeFirst()
            }
            if raw.hasSuffix("\n") {
                raw.removeLast()
            }
            return (language, raw)
        }

        internal func detectCodeLanguage(from attributes: [String: String]) -> String? {
            if let dataLang = attributes["data-lang"] ?? attributes["data-language"] {
                let trimmed = dataLang.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
            if let classAttr = attributes["class"] {
                for token in classAttr.split(whereSeparator: { $0.isWhitespace }) {
                    let lower = token.lowercased()
                    if lower.hasPrefix("language-") {
                        let lang = String(token.dropFirst("language-".count))
                        if !lang.isEmpty { return lang }
                    } else if lower.hasPrefix("lang-") {
                        let lang = String(token.dropFirst("lang-".count))
                        if !lang.isEmpty { return lang }
                    }
                }
            }
            return nil
        }

        internal func collectRawCodeText(from nodes: [HTMLNode], into output: inout String) {
            for node in nodes {
                switch node {
                case .text(let str):
                    output += str.replacingOccurrences(of: "\u{00A0}", with: " ")
                case .element(let el):
                    if el.name == "br" {
                        output += "\n"
                    } else {
                        collectRawCodeText(from: el.children, into: &output)
                    }
                }
            }
        }

        internal func extractTableData(from tableElement: HTMLElement) -> TableData? {
            var rowElements: [HTMLElement] = []
            collectTableRows(from: tableElement.children, into: &rowElements)

            var parsedRows: [[(cell: TableCell, alignment: TableColumnAlignment?)]] = []
            for rowEl in rowElements {
                var cells: [(TableCell, TableColumnAlignment?)] = []
                for child in rowEl.children {
                    guard case .element(let cellEl) = child,
                          cellEl.name == "th" || cellEl.name == "td" else {
                        continue
                    }
                    var runs: [InlineRun] = []
                    collectInlineRuns(from: cellEl.children, context: InlineContext(), into: &runs)
                    let trimmed = trimInlineRuns(runs)
                    let cell = TableCell(runs: trimmed.isEmpty ? [InlineRun(text: "")] : trimmed)
                    let alignment = detectCellAlignment(from: cellEl.attributes)
                    cells.append((cell, alignment))
                }
                if !cells.isEmpty {
                    parsedRows.append(cells)
                }
            }

            guard !parsedRows.isEmpty else { return nil }
            let colCount = parsedRows.map(\.count).max() ?? 1
            var alignments = Array(repeating: TableColumnAlignment.left, count: colCount)
            for col in 0..<colCount {
                for row in parsedRows {
                    if col < row.count, let align = row[col].alignment {
                        alignments[col] = align
                        break
                    }
                }
            }

            var headers = parsedRows[0].map(\.cell)
            while headers.count < colCount {
                headers.append(TableCell())
            }
            let bodyRows = parsedRows.dropFirst().map { $0.map(\.cell) }
            return TableData(alignments: alignments, headers: headers, rows: bodyRows)
        }

        internal func collectTableRows(from nodes: [HTMLNode], into rows: inout [HTMLElement]) {
            for node in nodes {
                guard case .element(let el) = node else { continue }
                switch el.name {
                case "tr":
                    rows.append(el)
                case "thead", "tbody", "tfoot":
                    collectTableRows(from: el.children, into: &rows)
                default:
                    break
                }
            }
        }

        internal func detectCellAlignment(from attributes: [String: String]) -> TableColumnAlignment? {
            if let align = attributes["align"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                switch align {
                case "center": return .center
                case "right": return .right
                case "left": return .left
                default: break
                }
            }
            if let style = attributes["style"] {
                if let textAlign = ClipboardHTMLConverter.cssProperty("text-align", in: style) {
                    switch textAlign {
                    case "center": return .center
                    case "right", "end": return .right
                    case "left", "start": return .left
                    default: break
                    }
                }
            }
            return nil
        }

        internal mutating func emitImageIfSafe(_ imageEl: HTMLElement) {
            guard let rawSrc = imageEl.attributes["src"],
                  let safeSrc = ClipboardHTMLConverter.sanitizeURL(rawSrc) else {
                return
            }
            let alt = imageEl.attributes["alt"] ?? ""
            let title = imageEl.attributes["title"].flatMap { $0.isEmpty ? nil : $0 }
            appendBlock(
                kind: .image(ImageData(source: safeSrc, altText: alt, title: title, scale: 1.0)),
                runs: [InlineRun(text: "")]
            )
        }

        internal func soleImageElement(in nodes: [HTMLNode]) -> HTMLElement? {
            var found: HTMLElement?
            for node in nodes {
                switch node {
                case .text(let str):
                    if !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return nil
                    }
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

        internal func containsBlockDescendant(_ nodes: [HTMLNode]) -> Bool {
            for node in nodes {
                guard case .element(let el) = node else { continue }
                if ClipboardHTMLConverter.blockElementTags.contains(el.name) {
                    return true
                }
                if containsBlockDescendant(el.children) {
                    return true
                }
            }
            return false
        }

        internal func collectInlineRuns(
            from nodes: [HTMLNode],
            context: InlineContext,
            into runs: inout [InlineRun]
        ) {
            for node in nodes {
                switch node {
                case .text(let raw):
                    appendInlineText(
                        raw,
                        context: context,
                        preserveWhitespace: context.style.contains(.code),
                        to: &runs
                    )

                case .element(let el):
                    if let formula = ClipboardHTMLConverter.extractFormula(from: el) {
                        appendInlineText(formula.text, context: context, preserveWhitespace: false, to: &runs)
                        continue
                    }
                    if el.name == "br" {
                        appendSingleSpace(context: context, to: &runs)
                        continue
                    }
                    if el.name == "img" {
                        // Inline image mixed with text falls back to its alt text if present.
                        if let alt = el.attributes["alt"], !alt.isEmpty {
                            appendInlineText(alt, context: context, preserveWhitespace: false, to: &runs)
                        }
                        continue
                    }
                    let nextContext = ClipboardHTMLConverter.applyInlineElement(el, to: context)
                    collectInlineRuns(
                        from: el.children,
                        context: nextContext,
                        into: &runs
                    )
                }
            }
        }

        internal func appendInlineText(
            _ raw: String,
            context: InlineContext,
            preserveWhitespace: Bool,
            to runs: inout [InlineRun]
        ) {
            guard !raw.isEmpty else { return }
            let collapsed: String
            if preserveWhitespace {
                collapsed = raw
                    .replacingOccurrences(of: "\r\n", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                    .replacingOccurrences(of: "\u{00A0}", with: " ")
            } else {
                var out = ""
                out.reserveCapacity(raw.count)
                var prevWasSpace = runs.last?.text.last == " "
                for ch in raw {
                    if ch == "\u{00A0}" {
                        out.append(" ")
                        prevWasSpace = true
                    } else if ch == " " || ch == "\t" || ch == "\n" || ch == "\r" || ch == "\u{000C}" {
                        if !prevWasSpace {
                            out.append(" ")
                            prevWasSpace = true
                        }
                    } else {
                        out.append(ch)
                        prevWasSpace = false
                    }
                }
                collapsed = out
            }

            guard !collapsed.isEmpty else { return }
            runs.appendMerged(
                InlineRun(
                    text: collapsed,
                    style: context.style,
                    linkDestination: context.linkDestination
                )
            )
        }

        internal func appendSingleSpace(context: InlineContext, to runs: inout [InlineRun]) {
            if runs.last?.text.last != " " && !runs.isEmpty {
                runs.appendMerged(InlineRun(text: " ", style: context.style, linkDestination: context.linkDestination))
            }
        }

        internal func trimInlineRuns(_ input: [InlineRun]) -> [InlineRun] {
            var runs = input
            while !runs.isEmpty {
                let trimmedStart = runs[0].text.drop(while: { $0 == " " })
                if trimmedStart.isEmpty {
                    runs.removeFirst()
                } else {
                    runs[0].text = String(trimmedStart)
                    break
                }
            }
            while !runs.isEmpty {
                let lastIdx = runs.count - 1
                var text = runs[lastIdx].text
                while text.last == " " {
                    text.removeLast()
                }
                if text.isEmpty {
                    runs.removeLast()
                } else {
                    runs[lastIdx].text = text
                    break
                }
            }
            return runs
        }

        internal mutating func appendBlock(kind: BlockKind, runs: [InlineRun]) {
            blocks.append(
                StoredBlock(
                    block: Block(
                        id: BlockID(),
                        kind: kind,
                        runs: runs.isEmpty ? [InlineRun(text: "")] : runs,
                        isDirty: true
                    ),
                    rawMarkdown: nil,
                    separatorBefore: nil
                )
            )
        }
    }

    internal static func applyInlineElement(_ el: HTMLElement, to base: InlineContext) -> InlineContext {
        var ctx = base
        switch el.name {
        case "strong":
            ctx.style.insert(.bold)
        case "b":
            if !hasNormalFontWeight(el.attributes["style"]) {
                ctx.style.insert(.bold)
            }
        case "em":
            ctx.style.insert(.italic)
        case "i":
            if !hasNormalFontStyle(el.attributes["style"]) {
                ctx.style.insert(.italic)
            }
        case "del", "s", "strike":
            ctx.style.insert(.strikethrough)
        case "code", "kbd", "samp", "tt":
            ctx.style.insert(.code)
        case "a":
            if let href = el.attributes["href"],
               let safeHref = sanitizeURL(href) {
                ctx.linkDestination = safeHref
            }
        case "span", "font":
            ctx.style.formUnion(cssInlineStyle(from: el.attributes["style"]))
        default:
            break
        }
        return ctx
    }

    // MARK: - Plain Text Extraction (for HTML-only paste into Code Blocks)

    internal func extractPlainText(from nodes: [HTMLNode]) -> String {
        var output = ""
        func walk(_ nodes: [HTMLNode]) {
            for node in nodes {
                switch node {
                case .text(let str):
                    output += str.replacingOccurrences(of: "\u{00A0}", with: " ")
                case .element(let el):
                    if el.name == "br" {
                        output += "\n"
                    } else {
                        let isBlock = Self.blockElementTags.contains(el.name)
                        if isBlock && !output.isEmpty && !output.hasSuffix("\n") {
                            output += "\n"
                        }
                        walk(el.children)
                        if isBlock && !output.isEmpty && !output.hasSuffix("\n") {
                            output += "\n"
                        }
                    }
                }
            }
        }
        walk(nodes)
        output = output.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if output.hasSuffix("\n") {
            output.removeLast()
        }
        return output
    }

    // MARK: - URL & CSS Sanitization Helpers

    internal static func sanitizeURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Strip ASCII control characters & spaces when checking scheme to defeat obfuscated `java\tscript:`.
        let compact = trimmed.unicodeScalars.filter { $0.value > 0x20 }.map(Character.init)
        let compactStr = String(compact).lowercased()

        if let colonIndex = compactStr.firstIndex(of: ":") {
            let prefix = String(compactStr[..<colonIndex])
            // If there's a slash, question mark, or hash before the colon, it's a relative path (e.g. `dir/a:b.png`).
            if !prefix.contains("/") && !prefix.contains("?") && !prefix.contains("#") {
                switch prefix {
                case "http", "https", "mailto":
                    return trimmed
                default:
                    return nil
                }
            }
        }
        return trimmed
    }

    internal static func cssProperty(_ propertyName: String, in styleAttr: String?) -> String? {
        guard let styleAttr, !styleAttr.isEmpty else { return nil }
        let target = propertyName.lowercased()
        for declaration in styleAttr.split(separator: ";") {
            guard let colon = declaration.firstIndex(of: ":") else { continue }
            let key = declaration[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if key == target {
                var value = declaration[declaration.index(after: colon)...]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                if value.hasSuffix("!important") {
                    value = String(value.dropLast("!important".count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                return value
            }
        }
        return nil
    }

    internal static func hasNormalFontWeight(_ styleAttr: String?) -> Bool {
        guard let weight = cssProperty("font-weight", in: styleAttr) else { return false }
        if weight == "normal" || weight == "lighter" {
            return true
        }
        if let numeric = Int(weight), numeric <= 400 {
            return true
        }
        return false
    }

    internal static func hasNormalFontStyle(_ styleAttr: String?) -> Bool {
        cssProperty("font-style", in: styleAttr) == "normal"
    }

    internal static func cssInlineStyle(from styleAttr: String?) -> InlineStyle {
        guard let styleAttr, !styleAttr.isEmpty else { return [] }
        var style: InlineStyle = []
        if let weight = cssProperty("font-weight", in: styleAttr) {
            if weight == "bold" || weight == "bolder" {
                style.insert(.bold)
            } else if let numeric = Int(weight), numeric >= 600 {
                style.insert(.bold)
            }
        }
        if let fontStyle = cssProperty("font-style", in: styleAttr),
           fontStyle == "italic" || fontStyle == "oblique" {
            style.insert(.italic)
        }
        if let decoration = cssProperty("text-decoration", in: styleAttr) ?? cssProperty("text-decoration-line", in: styleAttr),
           decoration.contains("line-through") {
            style.insert(.strikethrough)
        }
        return style
    }

    // MARK: - Entity Decoding & Character Helpers

    internal func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let chars = Array(text)
        let count = chars.count
        var result = ""
        result.reserveCapacity(count)
        var i = 0

        while i < count {
            if chars[i] == "&" {
                var end = i + 1
                let maxEnd = min(count, i + 16)
                while end < maxEnd && chars[end] != ";" && chars[end] != "&" && !isHTMLWhitespace(chars[end]) {
                    end += 1
                }
                if end < maxEnd && chars[end] == ";", end > i + 1 {
                    let entity = String(chars[(i + 1)..<end])
                    if let decoded = decodeSingleEntity(entity) {
                        result += decoded
                        i = end + 1
                        continue
                    }
                }
            }
            result.append(chars[i])
            i += 1
        }
        return result
    }

    internal func decodeSingleEntity(_ entity: String) -> String? {
        if entity.hasPrefix("#") {
            let body = entity.dropFirst()
            let scalarValue: UInt32?
            if body.hasPrefix("x") || body.hasPrefix("X") {
                scalarValue = UInt32(body.dropFirst(), radix: 16)
            } else {
                scalarValue = UInt32(body, radix: 10)
            }
            if let value = scalarValue, let scalar = UnicodeScalar(value) {
                return String(scalar)
            }
            return nil
        }

        switch entity {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return "\u{00A0}"
        case "mdash": return "—"
        case "ndash": return "–"
        case "hellip": return "…"
        case "lsquo": return "‘"
        case "rsquo": return "’"
        case "ldquo": return "“"
        case "rdquo": return "”"
        case "bull": return "•"
        case "middot": return "·"
        case "copy": return "©"
        case "reg": return "®"
        case "trade": return "™"
        case "times": return "×"
        case "divide": return "÷"
        default: return Self.decodeMathEntity(entity)
        }
    }

    private func isTagNameStart(_ ch: Character) -> Bool {
        ch.isASCII && ch.isLetter
    }

    private func isTagNameChar(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == ":")
    }

    private func isHTMLWhitespace(_ ch: Character) -> Bool {
        ch == " " || ch == "\t" || ch == "\n" || ch == "\r" || ch == "\u{000C}"
    }
}
