import Foundation

extension ClipboardHTMLConverter {
    internal struct ExtractedFormula: Equatable, Sendable {
        let text: String
        let isDisplay: Bool
    }

    private static let texAnnotationEncodings: Set<String> = [
        "application/x-tex",
        "application/x-latex",
        "text/x-tex",
        "text/x-latex",
        "text/tex",
        "text/latex",
        "tex",
        "latex"
    ]

    private static let texAttributeNames: [String] = [
        "data-tex",
        "data-latex",
        "data-katex",
        "data-formula",
        "data-original-latex",
        "data-math-tex",
        "data-formula-tex"
    ]

    private static let proseBlockTags: Set<String> = [
        "p", "h1", "h2", "h3", "h4", "h5", "h6",
        "ul", "ol", "li", "table", "blockquote", "pre", "hr"
    ]

    internal static func isFormulaElement(_ el: HTMLElement) -> Bool {
        extractFormula(from: el) != nil
    }

    /// Recognizes a single formula container (KaTeX, MathJax, MediaWiki math, standalone `<math>`,
    /// or `data-tex`/`data-latex` wrapper) and returns ONE deduplicated editable representation.
    ///
    /// Deduplication is strictly scoped to a single formula container so intentionally repeated
    /// sibling formulas written by the author are never merged.
    internal static func extractFormula(from el: HTMLElement) -> ExtractedFormula? {
        guard let container = detectFormulaContainer(el) else {
            return nil
        }

        // Priority 1: Trusted TeX annotation or explicit TeX data attribute.
        if let rawTeX = extractTrustedTeX(from: el) {
            let formatted = normalizeTeXDelimiters(rawTeX, isDisplay: container.isDisplay)
            if !formatted.isEmpty {
                return ExtractedFormula(text: formatted, isDisplay: container.isDisplay)
            }
        }

        // Priority 2: Structured MathML conversion preserving superscripts, subscripts,
        // fractions, and grouping without fabricating operators.
        let mathEl = el.name == "math" ? el : findFirstElement(named: "math", in: el.children)
        if let mathEl, let readable = renderMathML(mathEl) {
            return ExtractedFormula(text: readable, isDisplay: container.isDisplay)
        }

        // Priority 3: Unreliable or absent MathML -> retain a single visible text copy
        // without duplicating hidden/assistive layers or inventing operators.
        if let visible = extractSingleVisibleText(from: el) {
            return ExtractedFormula(text: visible, isDisplay: container.isDisplay)
        }

        return nil
    }

    // MARK: - Container Detection

    internal struct FormulaContainerInfo {
        let isDisplay: Bool
    }

    internal static func detectFormulaContainer(_ el: HTMLElement) -> FormulaContainerInfo? {
        let classes = classTokens(of: el)

        if el.name == "math" {
            let isDisplay = el.attributes["display"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "block"
            return FormulaContainerInfo(isDisplay: isDisplay)
        }

        if el.name == "mjx-container" {
            let displayAttr = el.attributes["display"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isDisplay = displayAttr == "true"
                || displayAttr == "block"
                || classes.contains("mjx-display")
                || classes.contains("math-display")
                || cssProperty("display", in: el.attributes["style"]) == "block"
            return FormulaContainerInfo(isDisplay: isDisplay)
        }

        if classes.contains("katex-display") {
            return FormulaContainerInfo(isDisplay: true)
        }

        if classes.contains("katex") {
            let isDisplay = hasDisplayMathDescendant(el)
            return FormulaContainerInfo(isDisplay: isDisplay)
        }

        if classes.contains("mwe-math-element") {
            let isDisplay = el.name == "div"
                || classes.contains("mwe-math-element-block")
                || hasDisplayMathDescendant(el)
            return FormulaContainerInfo(isDisplay: isDisplay)
        }

        // Explicit TeX data attribute on a non-prose container element.
        if hasDirectTeXAttribute(el), !containsProseBlock(in: el.children) {
            let isDisplay = isDisplayFormulaContainer(el, classes: classes)
            return FormulaContainerInfo(isDisplay: isDisplay)
        }

        // Generic math wrapper classes (only when wrapping math content and not prose blocks).
        let genericMathClasses: Set<String> = [
            "math-display", "math-block", "math-inline", "math-tex",
            "ds-markdown-math", "mathjax", "mjx-chtml", "mjx-svg"
        ]
        if !classes.isDisjoint(with: genericMathClasses),
           !containsProseBlock(in: el.children),
           (findFirstElement(named: "math", in: el.children) != nil
            || hasDescendantWithClass(in: el.children, matching: ["katex", "katex-html", "mjx-math", "mjx-assistive-mml"])
            || extractTrustedTeX(from: el) != nil) {
            let isDisplay = isDisplayFormulaContainer(el, classes: classes)
            return FormulaContainerInfo(isDisplay: isDisplay)
        }

        return nil
    }

    private static func isDisplayFormulaContainer(_ el: HTMLElement, classes: Set<String>) -> Bool {
        if classes.contains("katex-display")
            || classes.contains("math-display")
            || classes.contains("math-block")
            || classes.contains("mjx-display") {
            return true
        }
        if classes.contains("math-inline") {
            return false
        }
        if el.name == "div" {
            return true
        }
        if cssProperty("display", in: el.attributes["style"]) == "block" {
            return true
        }
        return hasDisplayMathDescendant(el)
    }

    private static func hasDisplayMathDescendant(_ el: HTMLElement) -> Bool {
        guard let mathEl = findFirstElement(named: "math", in: el.children) else { return false }
        return mathEl.attributes["display"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "block"
    }

    // MARK: - Trusted TeX Extraction & Delimiter Normalization

    internal static func extractTrustedTeX(from el: HTMLElement) -> String? {
        if let directAttr = directTeXAttribute(of: el) {
            return directAttr
        }
        if let annotationText = findTeXAnnotationText(in: el.children) {
            return annotationText
        }
        // Check direct math/katex descendants for TeX data attributes.
        for child in el.children {
            guard case .element(let childEl) = child else { continue }
            if let nested = extractTrustedTeX(from: childEl) {
                return nested
            }
        }
        return nil
    }

    private static func hasDirectTeXAttribute(_ el: HTMLElement) -> Bool {
        directTeXAttribute(of: el) != nil
    }

    private static func directTeXAttribute(of el: HTMLElement) -> String? {
        for key in texAttributeNames {
            if let raw = el.attributes[key] {
                let cleaned = cleanTeXSource(raw)
                if !cleaned.isEmpty {
                    return cleaned
                }
            }
        }
        let classes = classTokens(of: el)
        if el.name == "math" || el.name == "mjx-container" || classes.contains(where: { $0.contains("math") || $0.contains("katex") || $0.contains("formula") }) {
            if let raw = el.attributes["data-math"] {
                let cleaned = cleanTeXSource(raw)
                if !cleaned.isEmpty {
                    return cleaned
                }
            }
        }
        return nil
    }

    private static func findTeXAnnotationText(in nodes: [HTMLNode]) -> String? {
        for node in nodes {
            guard case .element(let el) = node else { continue }
            if el.name == "annotation" {
                let encoding = el.attributes["encoding"]?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased() ?? ""
                if texAnnotationEncodings.contains(encoding) {
                    let raw = collectRawText(from: el.children)
                    let cleaned = cleanTeXSource(raw)
                    if !cleaned.isEmpty {
                        return cleaned
                    }
                }
            }
            if let nested = findTeXAnnotationText(in: el.children) {
                return nested
            }
        }
        return nil
    }

    private static func cleanTeXSource(_ raw: String) -> String {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized
    }

    internal static func normalizeTeXDelimiters(_ rawTeX: String, isDisplay: Bool) -> String {
        let trimmed = rawTeX.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        if hasMatchingOuterDelimiters(trimmed) {
            return trimmed
        }

        return isDisplay ? "$$\(trimmed)$$" : "$\(trimmed)$"
    }

    private static func hasMatchingOuterDelimiters(_ tex: String) -> Bool {
        if tex.hasPrefix("$$") && tex.hasSuffix("$$") && tex.count > 4 {
            let inner = String(tex.dropFirst(2).dropLast(2))
            if !containsUnescaped(substring: "$$", in: inner) {
                return true
            }
        }
        if tex.hasPrefix("$") && !tex.hasPrefix("$$")
            && tex.hasSuffix("$") && !tex.hasSuffix("$$")
            && tex.count > 2 {
            let inner = String(tex.dropFirst().dropLast())
            if !containsUnescaped(substring: "$", in: inner) {
                return true
            }
        }
        if tex.hasPrefix("\\(") && tex.hasSuffix("\\)") && tex.count > 4 {
            let inner = String(tex.dropFirst(2).dropLast(2))
            if !containsUnescaped(substring: "\\)", in: inner) {
                return true
            }
        }
        if tex.hasPrefix("\\[") && tex.hasSuffix("\\]") && tex.count > 4 {
            let inner = String(tex.dropFirst(2).dropLast(2))
            if !containsUnescaped(substring: "\\]", in: inner) {
                return true
            }
        }
        return false
    }

    private static func containsUnescaped(substring: String, in text: String) -> Bool {
        let target = Array(substring)
        let chars = Array(text)
        guard !target.isEmpty, chars.count >= target.count else { return false }
        var i = 0
        while i <= chars.count - target.count {
            if chars[i] == "\\" && target[0] != "\\" {
                i += 2
                continue
            }
            var matched = true
            for j in 0..<target.count where chars[i + j] != target[j] {
                matched = false
                break
            }
            if matched {
                return true
            }
            i += 1
        }
        return false
    }

    // MARK: - MathML Readable Conversion

    private static let binaryOrRelationalOperators: Set<String> = [
        "=", "+", "-", "−", "×", "÷", "*", "·", "⋅",
        "<", ">", "≤", "≥", "≠", "≈", "±", "∓",
        "→", "←", "↔", "⇒", "⇔", "∈", "∉", "⊂", "⊆", "∪", "∩"
    ]

    private static let unarySignOperators: Set<String> = ["+", "-", "−", "±", "∓"]
    private static let openingDelimiters: Set<String> = ["(", "[", "{", "⟨"]
    private static let closingDelimiters: Set<String> = [")", "]", "}", "⟩"]
    private static let punctuationOperators: Set<String> = [",", ";"]
    private static let bigLimitOperators: Set<String> = ["∑", "∏", "∫", "∬", "∭", "∮", "⋃", "⋂", "lim", "max", "min", "sup", "inf"]

    internal static func renderMathML(_ mathEl: HTMLElement) -> String? {
        guard let rendered = renderMathNode(.element(mathEl)) else {
            return nil
        }
        let cleaned = collapseInlineWhitespace(rendered)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func renderMathNode(_ node: HTMLNode) -> String? {
        switch node {
        case .text(let s):
            return s.trimmingCharacters(in: .whitespacesAndNewlines)

        case .element(let el):
            switch el.name {
            case "merror":
                // Unreliable MathML error node: signal caller to fall back to visible text.
                return nil

            case "mphantom", "annotation", "annotation-xml":
                return ""

            case "mspace":
                return " "

            case "mi", "mn", "mo":
                return collectRawText(from: el.children)
                    .trimmingCharacters(in: .whitespacesAndNewlines)

            case "mtext":
                return collapseInlineWhitespace(collectRawText(from: el.children))

            case "semantics":
                // Render only the first presentation element; ignore annotations.
                for child in el.children {
                    if case .element(let childEl) = child,
                       childEl.name != "annotation" && childEl.name != "annotation-xml" {
                        return renderMathNode(.element(childEl))
                    }
                }
                return nil

            case "math", "mrow", "mstyle", "mpadded", "menclose":
                return renderMathSequence(el.children)

            case "msup":
                let parts = significantElementChildren(of: el)
                guard parts.count >= 2,
                      let rawBase = renderMathNode(.element(parts[0])),
                      let rawSup = renderMathNode(.element(parts[1])) else {
                    return nil
                }
                let base = formatScriptBase(rawBase, element: parts[0])
                let sup = formatScriptOperand(rawSup, element: parts[1])
                guard !base.isEmpty, !sup.isEmpty else { return nil }
                return "\(base)^\(sup)"

            case "msub":
                let parts = significantElementChildren(of: el)
                guard parts.count >= 2,
                      let rawBase = renderMathNode(.element(parts[0])),
                      let rawSub = renderMathNode(.element(parts[1])) else {
                    return nil
                }
                let base = formatScriptBase(rawBase, element: parts[0])
                let sub = formatScriptOperand(rawSub, element: parts[1])
                guard !base.isEmpty, !sub.isEmpty else { return nil }
                return "\(base)_\(sub)"

            case "msubsup":
                let parts = significantElementChildren(of: el)
                guard parts.count >= 3,
                      let rawBase = renderMathNode(.element(parts[0])),
                      let rawSub = renderMathNode(.element(parts[1])),
                      let rawSup = renderMathNode(.element(parts[2])) else {
                    return nil
                }
                let base = formatScriptBase(rawBase, element: parts[0])
                let sub = formatScriptOperand(rawSub, element: parts[1])
                let sup = formatScriptOperand(rawSup, element: parts[2])
                guard !base.isEmpty, !sub.isEmpty, !sup.isEmpty else { return nil }
                return "\(base)_\(sub)^\(sup)"

            case "mfrac":
                if let thickness = el.attributes["linethickness"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                   thickness == "0" || thickness == "0px" || thickness == "0em" || thickness == "0pt" {
                    return nil
                }
                let parts = significantElementChildren(of: el)
                guard parts.count >= 2,
                      let rawNum = renderMathNode(.element(parts[0])),
                      let rawDen = renderMathNode(.element(parts[1])) else {
                    return nil
                }
                let numSimple = isSimpleMathAtom(rawNum, element: parts[0])
                let denSimple = isSimpleMathAtom(rawDen, element: parts[1])
                if numSimple && denSimple {
                    return "\(rawNum)/\(rawDen)"
                }
                let num = formatFractionOperand(rawNum, element: parts[0])
                let den = formatFractionOperand(rawDen, element: parts[1])
                return "\(num) / \(den)"

            case "msqrt":
                guard let inner = renderMathSequence(el.children), !inner.isEmpty else {
                    return nil
                }
                let parts = significantElementChildren(of: el)
                if parts.count == 1 && isSimpleMathAtom(inner, element: parts[0]) {
                    return "√\(inner)"
                }
                return isWrappedInBalancedParens(inner) ? "√\(inner)" : "√(\(inner))"

            case "mroot":
                let parts = significantElementChildren(of: el)
                guard parts.count >= 2,
                      let base = renderMathNode(.element(parts[0])),
                      let index = renderMathNode(.element(parts[1])),
                      !base.isEmpty, !index.isEmpty else {
                    return nil
                }
                return "root(\(index), \(base))"

            case "munder":
                let parts = significantElementChildren(of: el)
                guard parts.count >= 2,
                      let base = renderMathNode(.element(parts[0])),
                      let under = renderMathNode(.element(parts[1])) else {
                    return nil
                }
                if bigLimitOperators.contains(base) {
                    return "\(base)_\(formatScriptOperand(under, element: parts[1]))"
                }
                return base

            case "mover":
                let parts = significantElementChildren(of: el)
                guard parts.count >= 2,
                      let base = renderMathNode(.element(parts[0])),
                      let over = renderMathNode(.element(parts[1])) else {
                    return nil
                }
                if bigLimitOperators.contains(base) {
                    return "\(base)^\(formatScriptOperand(over, element: parts[1]))"
                }
                return base

            case "munderover":
                let parts = significantElementChildren(of: el)
                guard parts.count >= 3,
                      let base = renderMathNode(.element(parts[0])),
                      let under = renderMathNode(.element(parts[1])),
                      let over = renderMathNode(.element(parts[2])) else {
                    return nil
                }
                if bigLimitOperators.contains(base) {
                    let sub = formatScriptOperand(under, element: parts[1])
                    let sup = formatScriptOperand(over, element: parts[2])
                    return "\(base)_\(sub)^\(sup)"
                }
                return base

            case "mfenced":
                let open = el.attributes["open"] ?? "("
                let close = el.attributes["close"] ?? ")"
                let separators = el.attributes["separators"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ","
                let sep = separators.isEmpty ? ", " : "\(separators.first!) "
                let parts = significantElementChildren(of: el)
                var renderedParts: [String] = []
                for part in parts {
                    guard let rendered = renderMathNode(.element(part)) else { return nil }
                    if !rendered.isEmpty {
                        renderedParts.append(rendered)
                    }
                }
                return "\(open)\(renderedParts.joined(separator: sep))\(close)"

            default:
                return renderMathSequence(el.children)
            }
        }
    }

    private static func renderMathSequence(_ nodes: [HTMLNode]) -> String? {
        enum TokenKind {
            case atom
            case binaryOp
            case unaryOp
            case openDelim
            case closeDelim
            case punctuation
            case space
        }

        var output = ""
        var prevKind: TokenKind? = nil

        for node in nodes {
            guard let raw = renderMathNode(node) else {
                return nil
            }
            if raw.isEmpty {
                continue
            }
            if raw == " " {
                if !output.isEmpty && !output.hasSuffix(" ") {
                    output += " "
                    prevKind = .space
                }
                continue
            }

            let isOperatorElement: Bool = {
                if case .element(let el) = node { return el.name == "mo" }
                return false
            }()

            let kind: TokenKind
            if isOperatorElement {
                if openingDelimiters.contains(raw) {
                    kind = .openDelim
                } else if closingDelimiters.contains(raw) {
                    kind = .closeDelim
                } else if punctuationOperators.contains(raw) {
                    kind = .punctuation
                } else if unarySignOperators.contains(raw) && (prevKind == nil || prevKind == .openDelim || prevKind == .binaryOp || prevKind == .punctuation) {
                    kind = .unaryOp
                } else if binaryOrRelationalOperators.contains(raw) {
                    kind = .binaryOp
                } else {
                    kind = .atom
                }
            } else if let first = raw.first, closingDelimiters.contains(String(first)) {
                // E.g. KaTeX `<msup><mo>)</mo><mi>n</mi></msup>` rendered as `)^n`
                kind = .closeDelim
            } else {
                kind = .atom
            }

            switch kind {
            case .binaryOp:
                if !output.isEmpty && !output.hasSuffix(" ") {
                    output += " "
                }
                output += raw
                output += " "
            case .unaryOp:
                output += raw
            case .openDelim:
                output += raw
            case .closeDelim:
                while output.hasSuffix(" ") {
                    output.removeLast()
                }
                output += raw
            case .punctuation:
                while output.hasSuffix(" ") {
                    output.removeLast()
                }
                output += raw
                output += " "
            case .atom:
                output += raw
            case .space:
                break
            }

            prevKind = kind
        }

        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func significantElementChildren(of el: HTMLElement) -> [HTMLElement] {
        el.children.compactMap { node in
            if case .element(let child) = node {
                return child
            }
            return nil
        }
    }

    private static func isSimpleMathAtom(_ rendered: String, element: HTMLElement) -> Bool {
        let trimmed = rendered.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if element.name == "mrow" || element.name == "mstyle" || element.name == "mpadded" {
            let children = significantElementChildren(of: element)
            if children.count == 1 {
                return isSimpleMathAtom(trimmed, element: children[0])
            }
            return false
        }
        guard element.name == "mi" || element.name == "mn" || element.name == "mtext" else {
            return false
        }
        return !trimmed.contains(where: { ch in
            ch.isWhitespace || binaryOrRelationalOperators.contains(String(ch))
        })
    }

    private static func formatScriptBase(_ rendered: String, element: HTMLElement) -> String {
        let trimmed = rendered.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        // KaTeX places `<msup>` directly on the closing delimiter `)` after `(1 + r`.
        if closingDelimiters.contains(trimmed) {
            return trimmed
        }
        if isSimpleMathAtom(trimmed, element: element) || isWrappedInBalancedParens(trimmed) {
            return trimmed
        }
        if trimmed.contains(where: { $0.isWhitespace || binaryOrRelationalOperators.contains(String($0)) }) {
            return "(\(trimmed))"
        }
        return trimmed
    }

    private static func formatScriptOperand(_ rendered: String, element: HTMLElement) -> String {
        let trimmed = rendered.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if isSimpleMathAtom(trimmed, element: element) || isWrappedInBalancedParens(trimmed) {
            return trimmed
        }
        return "(\(trimmed))"
    }

    private static func formatFractionOperand(_ rendered: String, element: HTMLElement) -> String {
        let trimmed = rendered.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if isSimpleMathAtom(trimmed, element: element) || isWrappedInBalancedParens(trimmed) {
            return trimmed
        }
        return "(\(trimmed))"
    }

    private static func isWrappedInBalancedParens(_ text: String) -> Bool {
        let chars = Array(text)
        guard chars.count >= 2 else { return false }
        let open = chars[0]
        let close = chars[chars.count - 1]
        let expectedClose: Character
        switch open {
        case "(": expectedClose = ")"
        case "[": expectedClose = "]"
        case "{": expectedClose = "}"
        default: return false
        }
        guard close == expectedClose else { return false }

        var depth = 0
        for i in chars.indices {
            if chars[i] == open {
                depth += 1
            } else if chars[i] == close {
                depth -= 1
                if depth == 0 && i < chars.count - 1 {
                    return false
                }
            }
        }
        return depth == 0
    }

    // MARK: - Single Visible Text Fallback

    private static let hiddenAssistiveMathClasses: Set<String> = [
        "katex-mathml",
        "mjx-assistive-mml",
        "mwe-math-mathml-inline",
        "mwe-math-mathml-display"
    ]

    private static let preferredVisibleMathClasses: Set<String> = [
        "katex-html",
        "mjx-math",
        "mjx-chtml",
        "rendered"
    ]

    internal static func extractSingleVisibleText(from el: HTMLElement) -> String? {
        if let visibleLayer = findFirstVisibleLayer(in: el.children) {
            let text = collapseInlineWhitespace(collectVisibleText(from: visibleLayer.children))
            if !text.isEmpty {
                return text
            }
        }
        let fallback = collapseInlineWhitespace(collectVisibleText(from: el.children))
        return fallback.isEmpty ? nil : fallback
    }

    private static func findFirstVisibleLayer(in nodes: [HTMLNode]) -> HTMLElement? {
        for node in nodes {
            guard case .element(let el) = node else { continue }
            let classes = classTokens(of: el)
            if el.name == "mjx-math" || !classes.isDisjoint(with: preferredVisibleMathClasses) {
                return el
            }
            if let nested = findFirstVisibleLayer(in: el.children) {
                return nested
            }
        }
        return nil
    }

    private static func collectVisibleText(from nodes: [HTMLNode]) -> String {
        var out = ""
        for node in nodes {
            switch node {
            case .text(let s):
                out += s
            case .element(let el):
                if el.name == "math" || el.name == "annotation" || el.name == "annotation-xml" || el.name == "mjx-assistive-mml" {
                    continue
                }
                if !classTokens(of: el).isDisjoint(with: hiddenAssistiveMathClasses) {
                    continue
                }
                if el.name == "img" {
                    if let alt = el.attributes["alt"], !alt.isEmpty {
                        out += alt
                    }
                    continue
                }
                out += collectVisibleText(from: el.children)
            }
        }
        return out
    }

    private static func collapseInlineWhitespace(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        var prevSpace = false
        for ch in raw {
            if ch.isWhitespace || ch == "\u{00A0}" {
                if !out.isEmpty && !prevSpace {
                    out.append(" ")
                    prevSpace = true
                }
            } else {
                out.append(ch)
                prevSpace = false
            }
        }
        while out.last == " " {
            out.removeLast()
        }
        return out
    }

    // MARK: - DOM & Entity Utilities

    internal static func classTokens(of el: HTMLElement) -> Set<String> {
        guard let classAttr = el.attributes["class"], !classAttr.isEmpty else {
            return []
        }
        return Set(classAttr.split(whereSeparator: \.isWhitespace).map { $0.lowercased() })
    }

    internal static func containsProseBlock(in nodes: [HTMLNode]) -> Bool {
        for node in nodes {
            guard case .element(let el) = node else { continue }
            if proseBlockTags.contains(el.name) {
                return true
            }
            if containsProseBlock(in: el.children) {
                return true
            }
        }
        return false
    }

    internal static func findFirstElement(named name: String, in nodes: [HTMLNode]) -> HTMLElement? {
        for node in nodes {
            guard case .element(let el) = node else { continue }
            if el.name == name {
                return el
            }
            if let found = findFirstElement(named: name, in: el.children) {
                return found
            }
        }
        return nil
    }

    internal static func hasDescendantWithClass(in nodes: [HTMLNode], matching targets: Set<String>) -> Bool {
        for node in nodes {
            guard case .element(let el) = node else { continue }
            if !classTokens(of: el).isDisjoint(with: targets) {
                return true
            }
            if hasDescendantWithClass(in: el.children, matching: targets) {
                return true
            }
        }
        return false
    }

    internal static func collectRawText(from nodes: [HTMLNode]) -> String {
        var out = ""
        for node in nodes {
            switch node {
            case .text(let s):
                out += s
            case .element(let el):
                out += collectRawText(from: el.children)
            }
        }
        return out
    }

    internal static func decodeMathEntity(_ entity: String) -> String? {
        switch entity {
        case "minus": return "−"
        case "plusmn": return "±"
        case "le": return "≤"
        case "ge": return "≥"
        case "ne": return "≠"
        case "approx", "asymp": return "≈"
        case "infin": return "∞"
        case "sum": return "∑"
        case "prod": return "∏"
        case "int": return "∫"
        case "radic": return "√"
        case "pi": return "π"
        case "alpha": return "α"
        case "beta": return "β"
        case "gamma": return "γ"
        case "delta": return "δ"
        case "theta": return "θ"
        case "lambda": return "λ"
        case "mu": return "μ"
        case "sigma": return "σ"
        case "omega": return "ω"
        case "Delta": return "Δ"
        case "Sigma": return "Σ"
        case "Omega": return "Ω"
        case "rarr": return "→"
        case "larr": return "←"
        case "harr": return "↔"
        case "rArr": return "⇒"
        case "sdot", "cdot": return "·"
        case "isin": return "∈"
        case "forall": return "∀"
        case "exist": return "∃"
        case "ApplyFunction", "InvisibleTimes", "InvisibleComma": return ""
        default: return nil
        }
    }
}
