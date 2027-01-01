import Foundation

/// Detects standalone code-editor clipboard payloads (explicit standalone `<pre>` blocks or
/// monospace + `white-space: pre` multi-line editor wrappers) without relying on application names.
///
/// Enforces strict guards so color-only or monospace-only styling, explicit Markdown markers,
/// clear Markdown heading+list documents, inconsistent dual-format scopes, and mixed rich HTML
/// continue through normal Markdown / HTML routing.
internal struct ClipboardCodeEditorDetector: Sendable {
    struct DetectedSnippet: Equatable, Sendable {
        let language: String
        let code: String
    }

    private typealias HTMLNode = ClipboardHTMLConverter.HTMLNode
    private typealias HTMLElement = ClipboardHTMLConverter.HTMLElement

    /// Tags that indicate rich document semantics rather than a plain code-editor line wrapper.
    private static let richDocumentTags: Set<String> = [
        "h1", "h2", "h3", "h4", "h5", "h6",
        "ul", "ol", "li",
        "table", "thead", "tbody", "tfoot", "tr", "th", "td",
        "blockquote", "hr", "img", "a", "pre"
    ]

    private static let metadataOnlyTags: Set<String> = [
        "meta", "link", "base"
    ]

    private static let markdownLanguageNames: Set<String> = [
        "markdown", "md", "gfm", "mdx", "mkd", "mdown"
    ]

    private static let monospaceFontTokens: [String] = [
        "monospace",
        "ui-monospace",
        "menlo",
        "monaco",
        "consolas",
        "courier",
        "sf mono",
        "sfmono",
        "fira code",
        "firacode",
        "jetbrains mono",
        "jetbrainsmono",
        "source code pro",
        "cascadia",
        "ubuntu mono",
        "roboto mono",
        "dejavu sans mono",
        "liberation mono",
        "hack",
        "inconsolata",
        "pt mono",
        "iosevka",
        "andale mono",
        "lucida console",
        "droid sans mono",
        "ibm plex mono",
        "geist mono",
        "geistmono",
        "maple mono",
        "dank mono",
        "victor mono",
        "meslo",
        "operator mono",
        "berkeley mono",
        "monaspace",
        "sarasa mono",
        "anonymous pro"
    ]

    private static let preformattedWhitespaceValues: Set<String> = [
        "pre",
        "pre-wrap",
        "break-spaces"
    ]

    /// Detects whether `html` (and optional `plainText`) represents a single standalone code snippet.
    func detectStandaloneCode(plainText: String?, html: String) -> DetectedSnippet? {
        let converter = ClipboardHTMLConverter()
        let tokens = converter.tokenize(html)
        let rootNodes = converter.buildTree(tokens)

        // Path 1: Explicit standalone `<pre>` preformatted code block.
        if let preMatch = findStandalonePreElement(in: rootNodes) {
            return resolveStandalonePre(preMatch, plainText: plainText)
        }

        // Path 2: Code-editor monospace + `white-space: pre` multi-line wrapper.
        return detectEditorLineWrapper(in: rootNodes, plainText: plainText)
    }

    // MARK: - Path 1: Standalone `<pre>`

    private struct PreMatch {
        let element: HTMLElement
        let inheritedLanguage: String?
    }

    private func findStandalonePreElement(in nodes: [HTMLNode]) -> PreMatch? {
        var currentNodes = nodes
        var inheritedLanguage: String?

        while true {
            let meaningful = meaningfulNodes(in: currentNodes)
            guard meaningful.count == 1, case .element(let el) = meaningful[0] else {
                return nil
            }
            if inheritedLanguage == nil {
                inheritedLanguage = detectDeclaredLanguage(from: el.attributes)
            }
            if el.name == "pre" {
                return PreMatch(element: el, inheritedLanguage: inheritedLanguage)
            }
            if el.name == "html" || el.name == "body" || el.name == "div" || el.name == "section" || el.name == "article" {
                currentNodes = el.children
                continue
            }
            return nil
        }
    }

    private func resolveStandalonePre(_ match: PreMatch, plainText: String?) -> DetectedSnippet? {
        let pre = match.element
        var language = detectDeclaredLanguage(from: pre.attributes)
            ?? directCodeChildLanguage(in: pre)
            ?? match.inheritedLanguage
            ?? ""

        // Do not emit invalid info-string characters.
        if !isSafeCodeLanguage(language) {
            language = ""
        }

        let htmlCode = extractPreCodeText(from: pre)
        let normalizedPlain = plainText.map(normalizeCodeLineEndingsStrippingSingleTrailingNewline)

        if let normalizedPlain, !normalizedPlain.isEmpty {
            if isContentConsistent(plainCode: normalizedPlain, htmlCode: htmlCode) {
                return DetectedSnippet(language: language, code: normalizedPlain)
            }
            // If HTML is empty but plainText exists, fall through to normal converter.
            if htmlCode.isEmpty {
                return nil
            }
            // E.g. Leaf internal copy has Markdown fences around plainText while HTML is `<pre><code>...`.
            return DetectedSnippet(language: language, code: htmlCode)
        }

        guard !htmlCode.isEmpty else { return nil }
        return DetectedSnippet(language: language, code: htmlCode)
    }

    private func directCodeChildLanguage(in pre: HTMLElement) -> String? {
        for child in pre.children {
            if case .element(let el) = child, el.name == "code",
               let lang = detectDeclaredLanguage(from: el.attributes) {
                return lang
            }
        }
        return nil
    }

    private func extractPreCodeText(from pre: HTMLElement) -> String {
        // Support `<pre>` containing line `<div>`s as well as standard text/`<br>`/`<span>`/`<code>`.
        let meaningful = meaningfulNodes(in: pre.children)
        let hasLineDivChildren = meaningful.contains { node in
            if case .element(let el) = node {
                return el.name == "div" || el.name == "p"
            }
            return false
        }

        var raw: String
        if hasLineDivChildren {
            raw = extractLinesFromContainerChildren(pre.children)
        } else {
            var buffer = ""
            collectRawInlineText(from: pre.children, into: &buffer)
            raw = normalizeLineEndings(buffer)
            if raw.hasPrefix("\n") {
                raw.removeFirst()
            }
            if raw.hasSuffix("\n") {
                raw.removeLast()
            }
        }
        return raw
    }

    // MARK: - Path 2: Code-Editor Line Wrapper (`font-family: monospace` + `white-space: pre`)

    private struct StyleContext {
        var hasMonospace: Bool = false
        var hasPreWhitespace: Bool = false
        var declaredLanguage: String? = nil

        mutating func merge(from element: HTMLElement) {
            if element.name == "code" || element.name == "tt" || element.name == "kbd" || element.name == "samp" {
                hasMonospace = true
            }
            if let style = element.attributes["style"] {
                if ClipboardCodeEditorDetector.hasMonospaceFont(in: style) {
                    hasMonospace = true
                }
                if ClipboardCodeEditorDetector.hasPreformattedWhitespace(in: style) {
                    hasPreWhitespace = true
                }
            }
            if declaredLanguage == nil {
                declaredLanguage = ClipboardCodeEditorDetector.detectDeclaredLanguage(from: element.attributes)
            }
        }
    }

    private func detectEditorLineWrapper(in rootNodes: [HTMLNode], plainText: String?) -> DetectedSnippet? {
        guard !containsRichDocumentElement(in: rootNodes) else { return nil }

        // Unwrap document shells (`html`, `body`) and single transparent wrapper containers
        // while accumulating inherited monospace / white-space / language attributes.
        var styleContext = StyleContext()
        var currentNodes = rootNodes
        var containerElement: HTMLElement?

        while true {
            let meaningful = meaningfulNodes(in: currentNodes)
            guard !meaningful.isEmpty else { return nil }

            if meaningful.count == 1, case .element(let el) = meaningful[0] {
                styleContext.merge(from: el)
                if el.name == "html" || el.name == "body" {
                    containerElement = el
                    currentNodes = el.children
                    continue
                }
                if el.name == "div" || el.name == "section" || el.name == "article" || el.name == "code" {
                    // Stop unwrapping once this element directly holds multiple children (the lines)
                    // or inline text/br content.
                    let childMeaningful = meaningfulNodes(in: el.children)
                    if childMeaningful.count == 1,
                       case .element(let singleChild) = childMeaningful[0],
                       (singleChild.name == "div" || singleChild.name == "code"),
                       !containsOnlyInlineContent(singleChild) {
                        containerElement = el
                        currentNodes = el.children
                        continue
                    }
                    containerElement = el
                    currentNodes = el.children
                    break
                }
                return nil
            }
            break
        }

        // Check if styles are declared on every line child element instead of the outer wrapper.
        let effectiveStyle = resolveEffectiveStyle(base: styleContext, children: currentNodes)

        // Explicit Markdown marking always stays Markdown.
        if let declared = effectiveStyle.declaredLanguage,
           Self.markdownLanguageNames.contains(declared.lowercased()) {
            return nil
        }

        // Require BOTH monospace font AND explicit whitespace preservation (`white-space: pre` / `pre-wrap`).
        guard effectiveStyle.hasMonospace && effectiveStyle.hasPreWhitespace else {
            return nil
        }

        // Require valid multi-line code structure from the HTML container.
        let htmlCode = extractLinesFromContainerChildren(currentNodes)
        let htmlLines = htmlCode.split(separator: "\n", omittingEmptySubsequences: false)
        guard htmlLines.count >= 2 else { return nil }
        guard !coreComparisonLines(from: htmlCode).isEmpty else { return nil }

        // Require consistent content scope when dual-format plainText is present; prefer plainText
        // to preserve original indentation, blank lines, and tabs.
        let chosenCode: String
        if let plainText, !plainText.isEmpty {
            let normalizedPlain = normalizeCodeLineEndingsStrippingSingleTrailingNewline(plainText)
            guard isContentConsistent(plainCode: normalizedPlain, htmlCode: htmlCode) else {
                return nil
            }
            chosenCode = normalizedPlain
        } else {
            chosenCode = htmlCode
        }

        let declaredLanguage: String
        if let declared = effectiveStyle.declaredLanguage, isSafeCodeLanguage(declared) {
            declaredLanguage = declared
        } else {
            declaredLanguage = ""
        }

        // When no reliable non-Markdown language was explicitly declared, protect clear Markdown
        // heading+list documents from turning into code blocks. Single `#` comments in code do NOT
        // trigger this guard.
        if declaredLanguage.isEmpty && looksLikeMarkdownDocument(chosenCode) {
            return nil
        }

        _ = containerElement
        return DetectedSnippet(language: declaredLanguage, code: chosenCode)
    }

    private func resolveEffectiveStyle(base: StyleContext, children: [HTMLNode]) -> StyleContext {
        var resolved = base
        if resolved.hasMonospace && resolved.hasPreWhitespace {
            return resolved
        }

        let lineElements: [HTMLElement] = children.compactMap { node in
            guard case .element(let el) = node else { return nil }
            if el.name == "div" || el.name == "p" || el.name == "span" {
                return el
            }
            return nil
        }
        guard !lineElements.isEmpty else { return resolved }

        if !resolved.hasMonospace {
            resolved.hasMonospace = lineElements.allSatisfy { el in
                if let style = el.attributes["style"], Self.hasMonospaceFont(in: style) {
                    return true
                }
                return el.name == "code" || el.name == "tt"
            }
        }
        if !resolved.hasPreWhitespace {
            resolved.hasPreWhitespace = lineElements.allSatisfy { el in
                if let style = el.attributes["style"], Self.hasPreformattedWhitespace(in: style) {
                    return true
                }
                return false
            }
        }
        return resolved
    }

    private func containsRichDocumentElement(in nodes: [HTMLNode]) -> Bool {
        for node in nodes {
            guard case .element(let el) = node else { continue }
            if Self.richDocumentTags.contains(el.name) {
                return true
            }
            if containsRichDocumentElement(in: el.children) {
                return true
            }
        }
        return false
    }

    private func containsOnlyInlineContent(_ element: HTMLElement) -> Bool {
        for child in element.children {
            if case .element(let el) = child {
                if el.name == "div" || el.name == "p" || el.name == "section" || el.name == "article" {
                    return false
                }
            }
        }
        return true
    }

    // MARK: - Line Extraction (HTML-Only Fidelity)

    private func extractLinesFromContainerChildren(_ nodes: [HTMLNode]) -> String {
        let hasLineBlocks = nodes.contains { node in
            if case .element(let el) = node {
                return el.name == "div" || el.name == "p"
            }
            return false
        }

        if hasLineBlocks {
            var lines: [String] = []
            for node in nodes {
                switch node {
                case .text(let raw):
                    // Ignore inter-tag pretty-printing whitespace between block line elements.
                    if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        continue
                    }
                    let normalized = normalizeLineEndings(raw.replacingOccurrences(of: "\u{00A0}", with: " "))
                    lines.append(contentsOf: normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init))

                case .element(let el):
                    if Self.metadataOnlyTags.contains(el.name) {
                        continue
                    }
                    if el.name == "br" {
                        lines.append("")
                    } else if el.name == "div" || el.name == "p" {
                        lines.append(contentsOf: extractLinesFromSingleLineElement(el))
                    } else {
                        var inlineBuf = ""
                        collectRawInlineText(from: [.element(el)], into: &inlineBuf)
                        let normalized = normalizeLineEndings(inlineBuf)
                        lines.append(contentsOf: normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
                    }
                }
            }

            // A single trailing empty entry corresponds to the trailing `<br>` / final newline
            // emitted by code editors (e.g. VS Code `<div>...</div><br></div>`).
            if lines.count >= 2 && lines.last == "" {
                lines.removeLast()
            }
            return lines.joined(separator: "\n")
        }

        // Inline-only container with `<br>` or raw `\n` inside `white-space: pre`.
        var buffer = ""
        collectRawInlineText(from: nodes, into: &buffer)
        return normalizeCodeLineEndingsStrippingSingleTrailingNewline(buffer)
    }

    private func extractLinesFromSingleLineElement(_ element: HTMLElement) -> [String] {
        // Empty `<div></div>` or `<div><br></div>` represents a single blank line.
        if isSingleBlankLineElement(element) {
            return [""]
        }

        var buffer = ""
        collectRawInlineText(from: element.children, into: &buffer)
        var normalized = normalizeLineEndings(buffer)
        // A trailing `<br>` inside a non-empty line div (`<div>code<br></div>`) terminates that line.
        if normalized.hasSuffix("\n") && hasTrailingBRElement(in: element.children) {
            normalized.removeLast()
        }
        return normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    private func isSingleBlankLineElement(_ element: HTMLElement) -> Bool {
        var sawBR = false
        for child in element.children {
            switch child {
            case .text(let str):
                // Preserve intentional spaces/indentation like `<div><span>    </span></div>`;
                // only treat empty text or pure newline formatting as blank.
                if !str.isEmpty {
                    return false
                }
            case .element(let el):
                if el.name == "br" {
                    if sawBR { return false }
                    sawBR = true
                } else if el.name == "span" || el.name == "font" {
                    if !isEmptyInlineElement(el) {
                        return false
                    }
                } else {
                    return false
                }
            }
        }
        return true
    }

    private func isEmptyInlineElement(_ element: HTMLElement) -> Bool {
        for child in element.children {
            switch child {
            case .text(let str):
                if !str.isEmpty { return false }
            case .element(let el):
                if el.name == "br" { return false }
                if !isEmptyInlineElement(el) { return false }
            }
        }
        return true
    }

    private func hasTrailingBRElement(in nodes: [HTMLNode]) -> Bool {
        for node in nodes.reversed() {
            switch node {
            case .text(let str):
                if str.isEmpty { continue }
                return false
            case .element(let el):
                return el.name == "br"
            }
        }
        return false
    }

    private func collectRawInlineText(from nodes: [HTMLNode], into output: inout String) {
        for node in nodes {
            switch node {
            case .text(let str):
                output += str.replacingOccurrences(of: "\u{00A0}", with: " ")
            case .element(let el):
                if Self.metadataOnlyTags.contains(el.name) {
                    continue
                }
                if el.name == "br" {
                    output += "\n"
                } else {
                    collectRawInlineText(from: el.children, into: &output)
                }
            }
        }
    }

    // MARK: - Content Consistency & Normalization

    private func normalizeLineEndings(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private func normalizeCodeLineEndingsStrippingSingleTrailingNewline(_ text: String) -> String {
        var normalized = normalizeLineEndings(text)
        if normalized.hasSuffix("\n") {
            normalized.removeLast()
        }
        return normalized
    }

    private func isContentConsistent(plainCode: String, htmlCode: String) -> Bool {
        let plainCore = coreComparisonLines(from: plainCode)
        let htmlCore = coreComparisonLines(from: htmlCode)
        guard !plainCore.isEmpty, plainCore.count == htmlCore.count else {
            return false
        }
        return plainCore == htmlCore
    }

    /// Normalizes each non-blank line by trimming outer horizontal whitespace and collapsing
    /// internal space/tab runs so tab-expanded HTML matches tab-indented plainText while still
    /// rejecting any missing/extra text or mismatched scope.
    private func coreComparisonLines(from text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).compactMap { rawLine in
            let collapsed = collapseHorizontalWhitespace(String(rawLine))
            return collapsed.isEmpty ? nil : collapsed
        }
    }

    private func collapseHorizontalWhitespace(_ line: String) -> String {
        var result = ""
        result.reserveCapacity(line.count)
        var inWhitespace = false
        for ch in line {
            if ch == " " || ch == "\t" || ch == "\u{00A0}" {
                if !result.isEmpty {
                    inWhitespace = true
                }
            } else {
                if inWhitespace {
                    result.append(" ")
                    inWhitespace = false
                }
                result.append(ch)
            }
        }
        return result
    }

    // MARK: - Markdown vs Code Guard

    /// Returns `true` only when unlabelled text exhibits unmistakable Markdown document structure
    /// (such as ATX heading + list structure, without programming-language statements).
    /// Single-line `#` comments in source code MUST return `false`.
    private func looksLikeMarkdownDocument(_ text: String) -> Bool {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var hasATXHeading = false
        var hasListItem = false
        var hasBlockquote = false
        var hasMarkdownLink = false
        var hasStrongEmphasis = false

        for line in lines {
            let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            if trimmed.isEmpty { continue }

            if isMarkdownATXHeadingLine(line) {
                hasATXHeading = true
                continue
            }

            let isList = isMarkdownListItemLine(line)
            let isQuote = isMarkdownBlockquoteLine(line)
            if isList {
                hasListItem = true
            }
            if isQuote {
                hasBlockquote = true
            }
            if containsMarkdownLink(trimmed) {
                hasMarkdownLink = true
            }
            if containsMarkdownStrongEmphasis(trimmed) {
                hasStrongEmphasis = true
            }

            // Strong source-code statement signals on non-list/non-quote lines immediately
            // disqualify Markdown routing.
            if !isList && !isQuote && looksLikeCodeStatementLine(trimmed) {
                return false
            }
        }

        // Heading + list is the primary unambiguous Markdown structure (e.g. `# Release Notes\n\n- **Fast**`).
        if hasATXHeading && (hasListItem || hasBlockquote) {
            return true
        }
        // Heading + explicit Markdown link or strong emphasis prose (with zero code statements).
        if hasATXHeading && (hasMarkdownLink || hasStrongEmphasis) {
            return true
        }
        return false
    }

    private func isMarkdownATXHeadingLine(_ line: String) -> Bool {
        // CommonMark ATX heading: up to 3 leading spaces, 1..6 `#`, then space/tab and non-empty text.
        var idx = line.startIndex
        var spaces = 0
        while idx < line.endIndex && line[idx] == " " && spaces < 3 {
            idx = line.index(after: idx)
            spaces += 1
        }
        var hashes = 0
        while idx < line.endIndex && line[idx] == "#" {
            idx = line.index(after: idx)
            hashes += 1
        }
        guard (1...6).contains(hashes), idx < line.endIndex, (line[idx] == " " || line[idx] == "\t") else {
            return false
        }
        let rest = line[idx...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        return !rest.isEmpty
    }

    private func isMarkdownListItemLine(_ line: String) -> Bool {
        var idx = line.startIndex
        var spaces = 0
        while idx < line.endIndex && line[idx] == " " && spaces < 3 {
            idx = line.index(after: idx)
            spaces += 1
        }
        guard idx < line.endIndex else { return false }

        let ch = line[idx]
        if ch == "-" || ch == "*" || ch == "+" {
            let next = line.index(after: idx)
            guard next < line.endIndex, (line[next] == " " || line[next] == "\t") else {
                return false
            }
            let rest = line[next...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            return !rest.isEmpty
        }

        if ch.isASCII && ch.isNumber {
            var cursor = idx
            while cursor < line.endIndex && line[cursor].isASCII && line[cursor].isNumber {
                cursor = line.index(after: cursor)
            }
            guard cursor < line.endIndex && (line[cursor] == "." || line[cursor] == ")") else {
                return false
            }
            let afterDelim = line.index(after: cursor)
            guard afterDelim < line.endIndex && (line[afterDelim] == " " || line[afterDelim] == "\t") else {
                return false
            }
            let rest = line[afterDelim...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            return !rest.isEmpty
        }

        return false
    }

    private func isMarkdownBlockquoteLine(_ line: String) -> Bool {
        var idx = line.startIndex
        var spaces = 0
        while idx < line.endIndex && line[idx] == " " && spaces < 3 {
            idx = line.index(after: idx)
            spaces += 1
        }
        guard idx < line.endIndex, line[idx] == ">" else { return false }
        let next = line.index(after: idx)
        guard next < line.endIndex, (line[next] == " " || line[next] == "\t") else { return false }
        return !line[next...].trimmingCharacters(in: CharacterSet(charactersIn: " \t")).isEmpty
    }

    private func containsMarkdownLink(_ line: String) -> Bool {
        guard let openBracket = line.firstIndex(of: "["),
              let mid = line[openBracket...].range(of: "]("),
              let closeParen = line[mid.upperBound...].firstIndex(of: ")") else {
            return false
        }
        let dest = String(line[mid.upperBound..<closeParen]).trimmingCharacters(in: .whitespaces)
        return dest.hasPrefix("http://") || dest.hasPrefix("https://") || dest.hasPrefix("mailto:") || dest.hasPrefix("./") || dest.hasPrefix("../")
    }

    private func containsMarkdownStrongEmphasis(_ line: String) -> Bool {
        guard let start = line.range(of: "**") else { return false }
        let afterStart = start.upperBound
        guard afterStart < line.endIndex, line[afterStart] != " ", line[afterStart] != "*" else {
            return false
        }
        guard let end = line[afterStart...].range(of: "**") else { return false }
        let inner = line[afterStart..<end.lowerBound]
        return !inner.isEmpty && !inner.hasSuffix(" ")
    }

    private func looksLikeCodeStatementLine(_ trimmed: String) -> Bool {
        if trimmed.hasPrefix("#!") || trimmed.hasPrefix("#include") || trimmed.hasPrefix("#define") || trimmed.hasPrefix("#pragma") {
            return true
        }
        let codePrefixes = [
            "import ", "from ", "def ", "class ", "return ", "return",
            "func ", "function ", "const ", "let ", "var ", "struct ", "enum ",
            "protocol ", "interface ", "package ", "export ", "public ", "private ",
            "async ", "await ", "try:", "except ", "finally:", "elif ", "while ",
            "for ", "switch ", "case "
        ]
        for prefix in codePrefixes {
            if prefix == "return" {
                if trimmed == "return" { return true }
            } else if trimmed.hasPrefix(prefix) {
                return true
            }
        }
        if trimmed.hasSuffix(";") || trimmed.hasSuffix("{") || trimmed == "}" || trimmed == "};" {
            return true
        }
        if trimmed.contains("->") || trimmed.contains("=>") || trimmed.contains("::") || trimmed.contains("==") || trimmed.contains("!=") {
            return true
        }
        // Simple assignment like `x = 1` or `self.dose = dose`
        if trimmed.contains(" = ") && !trimmed.hasPrefix("#") && !trimmed.hasPrefix("-") && !trimmed.hasPrefix("*") {
            return true
        }
        return false
    }

    // MARK: - CSS & Attribute Helpers

    private func meaningfulNodes(in nodes: [HTMLNode]) -> [HTMLNode] {
        nodes.filter { node in
            switch node {
            case .text(let str):
                return !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .element(let el):
                return !Self.metadataOnlyTags.contains(el.name)
            }
        }
    }

    private static func hasMonospaceFont(in styleAttr: String) -> Bool {
        guard let fontFamily = ClipboardHTMLConverter.cssProperty("font-family", in: styleAttr) else {
            return false
        }
        let cleaned = stripImportant(from: fontFamily)
        return monospaceFontTokens.contains { cleaned.contains($0) }
    }

    private static func hasPreformattedWhitespace(in styleAttr: String) -> Bool {
        guard let whiteSpace = ClipboardHTMLConverter.cssProperty("white-space", in: styleAttr) else {
            return false
        }
        let cleaned = stripImportant(from: whiteSpace)
        return preformattedWhitespaceValues.contains(cleaned)
    }

    private static func stripImportant(from cssValue: String) -> String {
        cssValue
            .replacingOccurrences(of: "!important", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func detectDeclaredLanguage(from attributes: [String: String]) -> String? {
        for key in ["data-lang", "data-language", "data-mode-id"] {
            if let value = attributes[key] {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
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

    private func detectDeclaredLanguage(from attributes: [String: String]) -> String? {
        Self.detectDeclaredLanguage(from: attributes)
    }

    private func isSafeCodeLanguage(_ language: String) -> Bool {
        guard !language.isEmpty else { return true }
        return !language.contains("`") && !language.contains("\n") && !language.contains("\r")
    }
}
