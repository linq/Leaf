import Foundation

/// Mixed web / AI-chat code container recognition, toolbar language extraction,
/// and control-chrome stripping for `ClipboardHTMLConverter`.
///
/// Only collapses a container when:
/// 1. It is a scoped container element (`div`, `section`, `figure`, `aside`, `details`)
///    containing exactly one `<pre>` code body and no prose/semantic block siblings.
/// 2. The container or its toolbar carries structural code-container / toolbar cues.
/// 3. Every non-empty sibling outside the single `<pre>` body is confirmed as either
///    a recognized code language label or toolbar chrome / interactive control.
///
/// When explicit language metadata exists on `<code>` or `<pre>`, it always takes
/// precedence over a toolbar label; when no reliable language identifier exists,
/// the code block keeps an empty (`""`) language.
extension ClipboardHTMLConverter {
    /// Block container tags eligible to represent a single self-contained code widget.
    /// Document-level containers (`html`, `body`, `main`, `article`) are excluded so
    /// adjacent top-level prose and code blocks are never merged.
    internal static let codeContainerCandidateTags: Set<String> = [
        "div", "section", "figure", "aside", "details"
    ]

    /// Semantic content tags that immediately disqualify a container from collapsing
    /// into a single code block (protecting adjacent prose, headings, lists, tables, etc.).
    internal static let codeContainerDisqualifyingTags: Set<String> = [
        "p", "h1", "h2", "h3", "h4", "h5", "h6",
        "ul", "ol", "li", "blockquote", "table", "hr", "img",
        "strong", "em", "del", "s", "strike"
    ]

    /// Canonical lowercase language identifiers recognized when appearing as a code
    /// container toolbar label. Keys are lowercased trimmed display labels.
    internal static let recognizedToolbarLanguages: [String: String] = [
        "python": "python", "python3": "python", "py": "python", "python 3": "python",
        "swift": "swift",
        "javascript": "javascript", "js": "javascript", "mjs": "javascript", "cjs": "javascript",
        "typescript": "typescript", "ts": "typescript",
        "jsx": "jsx", "tsx": "tsx",
        "rust": "rust", "rs": "rust",
        "go": "go", "golang": "go",
        "c": "c",
        "c++": "cpp", "cpp": "cpp", "cc": "cpp", "cxx": "cpp",
        "c#": "csharp", "csharp": "csharp", "cs": "csharp",
        "java": "java",
        "kotlin": "kotlin", "kt": "kotlin",
        "objective-c": "objc", "objc": "objc", "obj-c": "objc",
        "ruby": "ruby", "rb": "ruby",
        "php": "php",
        "bash": "bash", "sh": "sh", "shell": "shell", "zsh": "zsh", "fish": "fish",
        "powershell": "powershell", "ps1": "powershell", "pwsh": "powershell",
        "batch": "bat", "bat": "bat", "cmd": "cmd",
        "sql": "sql", "mysql": "sql", "postgresql": "sql", "postgres": "sql", "sqlite": "sql", "plsql": "sql", "tsql": "sql",
        "html": "html", "htm": "html",
        "xml": "xml",
        "css": "css", "scss": "scss", "sass": "sass", "less": "less",
        "json": "json", "jsonc": "jsonc", "json5": "json5",
        "yaml": "yaml", "yml": "yaml",
        "toml": "toml",
        "ini": "ini",
        "markdown": "markdown", "md": "markdown",
        "mermaid": "mermaid",
        "dockerfile": "dockerfile", "docker": "dockerfile",
        "makefile": "makefile", "make": "makefile", "cmake": "cmake",
        "diff": "diff", "patch": "patch",
        "graphql": "graphql", "gql": "graphql",
        "protobuf": "protobuf", "proto": "protobuf",
        "latex": "latex", "tex": "tex",
        "r": "r",
        "matlab": "matlab",
        "scala": "scala",
        "dart": "dart",
        "elixir": "elixir", "ex": "elixir",
        "erlang": "erlang",
        "haskell": "haskell", "hs": "haskell",
        "lua": "lua",
        "perl": "perl", "pl": "perl",
        "zig": "zig",
        "nim": "nim",
        "ocaml": "ocaml",
        "clojure": "clojure", "clj": "clojure",
        "groovy": "groovy",
        "solidity": "solidity", "sol": "solidity",
        "julia": "julia",
        "fortran": "fortran",
        "f#": "fsharp", "fsharp": "fsharp",
        "vb": "vb", "vba": "vba",
        "vue": "vue", "svelte": "svelte",
        "nginx": "nginx",
        "http": "http",
        "hcl": "hcl", "terraform": "terraform", "tf": "terraform",
        "nix": "nix",
        "prisma": "prisma",
        "glsl": "glsl", "wgsl": "wgsl", "hlsl": "hlsl", "cuda": "cuda",
        "asm": "asm", "assembly": "asm",
        "wasm": "wasm", "wat": "wat",
        "awk": "awk", "sed": "sed", "jq": "jq",
        "csv": "csv", "tsv": "tsv",
        "regex": "regex", "regexp": "regex",
        "env": "env", "dotenv": "dotenv"
    ]

    /// Generic non-language header chrome labels that may appear inside a confirmed
    /// code toolbar (stripped as chrome while leaving code language empty).
    internal static let genericCodeHeaderLabels: Set<String> = [
        "code", "source", "snippet", "plain text", "plaintext", "text",
        "代码", "源码", "纯文本"
    ]

    /// Exact toolbar control action labels recognized inside confirmed code toolbars.
    internal static let toolbarControlLabels: Set<String> = [
        "copy", "copy code", "copy snippet", "copy to clipboard", "copied", "copied!",
        "run", "run code", "execute",
        "preview", "edit", "download", "download code",
        "raw", "view raw", "wrap", "word wrap", "toggle wrap", "unwrap",
        "expand", "collapse", "fold", "unfold",
        "fullscreen", "full screen", "share", "reset", "clear", "save",
        "复制", "复制代码", "已复制", "已复制!", "已复制！",
        "运行", "运行代码", "执行",
        "预览", "编辑", "下载", "下载代码",
        "展开", "收起", "折叠", "全屏",
        "换行", "自动换行", "源码", "查看源码", "分享", "保存", "重置"
    ]

    /// Explicit `language-*` / `lang-*` values that explicitly mean "no language".
    internal static let nonSpecificCodeLanguages: Set<String> = [
        "none", "nohighlight", "no-highlight", "plain", "plaintext", "text", "txt"
    ]

    internal static let controlRoles: Set<String> = [
        "button", "menuitem", "tab", "switch", "tooltip", "toolbar",
        "checkbox", "radio", "presentation", "none"
    ]

    internal static let hiddenControlClassKeywords: [String] = [
        "icon", "copy", "copied", "btn", "button", "action", "toolbar",
        "control", "tooltip", "gutter", "line-number", "linenumber",
        "anchor", "sr-only", "visually-hidden", "screen-reader"
    ]

    internal static func isMathContainerElement(_ el: HTMLElement) -> Bool {
        if el.name == "math" || el.name == "mjx-container" || el.name == "annotation" {
            return true
        }
        if let classAttr = el.attributes["class"]?.lowercased() {
            if classAttr.contains("katex") || classAttr.contains("mathjax") || classAttr.contains("mjx") {
                return true
            }
        }
        return false
    }

    internal static func isHiddenControlElement(
        name: String,
        attributes: [String: String],
        insideMathSubtree: Bool
    ) -> Bool {
        // 1. HTML `hidden` boolean attribute
        if attributes["hidden"] != nil {
            return true
        }

        // 2. Inline CSS `display: none` or `visibility: hidden` / `collapse`
        if let style = attributes["style"] {
            if cssProperty("display", in: style) == "none" {
                return true
            }
            if let visibility = cssProperty("visibility", in: style),
               visibility == "hidden" || visibility == "collapse" {
                return true
            }
        }

        // 3. `aria-hidden="true"` controls / decorative chrome (never dropping KaTeX/MathJax math layers)
        if attributes["aria-hidden"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true" {
            if insideMathSubtree {
                return false
            }
            let lowerClass = attributes["class"]?.lowercased() ?? ""
            if lowerClass.contains("katex") || lowerClass.contains("mathjax") || lowerClass.contains("mjx") {
                return false
            }
            if name == "a" || name == "i" || name == "button" || name == "input" {
                return true
            }
            if let role = attributes["role"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               controlRoles.contains(role) || role == "img" {
                return true
            }
            if attributes["tabindex"] != nil {
                return true
            }
            for (key, _) in attributes {
                if (key.hasPrefix("on") && key.count > 2)
                    || key == "data-action"
                    || key == "data-copy"
                    || key.hasPrefix("data-clipboard") {
                    return true
                }
            }
            for kw in hiddenControlClassKeywords where lowerClass.contains(kw) {
                return true
            }
        }

        return false
    }

    internal static let codeContainerClassKeywords: [String] = [
        "code-block", "codeblock", "code_block", "code-container", "code-wrapper",
        "code-box", "code-card", "code-snippet", "code-frame", "code-panel",
        "highlight", "prism", "hljs", "shiki", "syntax", "fence", "code-editor",
        "language-", "lang-"
    ]

    internal static let toolbarClassKeywords: [String] = [
        "banner", "toolbar", "header", "code-head", "code-top", "actions",
        "controls", "copy", "copied", "btn", "button", "lang", "language",
        "badge", "justify-between", "items-center"
    ]

    internal static func normalizeToolbarText(_ raw: String) -> String {
        let trimmed = raw
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        // Strip leading/trailing purely decorative UI symbols (e.g. "✓ Copied", "▶ Run", "📋 Copy").
        let decorativeSymbols = CharacterSet(charactersIn: "✓✔✕✖✗✘▶▸►›•·|/:—–-📋📄⬇⬆↗⤢")
            .union(.whitespacesAndNewlines)
        let stripped = trimmed.trimmingCharacters(in: decorativeSymbols)
        // Collapse internal whitespace
        let collapsed = stripped
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .lowercased()
        return collapsed
    }

    internal static func recognizedLanguage(fromToolbarText raw: String) -> String? {
        let normalized = normalizeToolbarText(raw)
        guard !normalized.isEmpty else { return nil }
        return recognizedToolbarLanguages[normalized]
    }

    internal static func hasCodeContainerCue(_ el: HTMLElement) -> Bool {
        if el.attributes["data-lang"] != nil || el.attributes["data-language"] != nil {
            return true
        }
        if let classAttr = el.attributes["class"]?.lowercased() {
            for kw in codeContainerClassKeywords where classAttr.contains(kw) {
                return true
            }
        }
        if let idAttr = el.attributes["id"]?.lowercased() {
            for kw in codeContainerClassKeywords where idAttr.contains(kw) {
                return true
            }
        }
        if let style = el.attributes["style"] {
            if cssProperty("border-radius", in: style) != nil,
               (cssProperty("background", in: style) != nil || cssProperty("background-color", in: style) != nil) {
                return true
            }
        }
        return el.hadDroppedControlChild
    }

    internal static func hasToolbarCue(_ el: HTMLElement) -> Bool {
        if el.name == "header" || el.name == "footer" {
            return true
        }
        if el.hadDroppedControlChild {
            return true
        }
        if isInteractiveControlElement(el) {
            return true
        }
        if let classAttr = el.attributes["class"]?.lowercased() {
            for kw in toolbarClassKeywords where classAttr.contains(kw) {
                return true
            }
        }
        if let style = el.attributes["style"] {
            if let display = cssProperty("display", in: style),
               display == "flex" || display == "inline-flex" || display == "grid" {
                return true
            }
            if let position = cssProperty("position", in: style),
               position == "sticky" || position == "absolute" {
                return true
            }
            if cssProperty("justify-content", in: style) == "space-between" {
                return true
            }
        }
        return false
    }

    internal static func isInteractiveControlElement(_ el: HTMLElement) -> Bool {
        if let role = el.attributes["role"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           controlRoles.contains(role) {
            return true
        }
        if el.attributes["aria-hidden"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true" {
            return true
        }
        if el.attributes["tabindex"] != nil {
            return true
        }
        for (key, _) in el.attributes {
            if key.hasPrefix("on") && key.count > 2 {
                return true
            }
            if key == "data-action" || key == "data-copy" || key.hasPrefix("data-clipboard") {
                return true
            }
        }
        if el.name == "button" || el.name == "input" {
            return true
        }
        if let classAttr = el.attributes["class"]?.lowercased() {
            let tokens = classAttr.split(whereSeparator: { $0.isWhitespace })
            for token in tokens {
                if token == "btn" || token == "button" || token == "copy" || token == "copied"
                    || token.contains("copy-btn") || token.contains("copy-button")
                    || token.contains("copy_btn") || token.contains("copy_button")
                    || token.contains("action-btn") || token.contains("toolbar-btn")
                    || token.contains("code-action") || token.contains("copy-code") {
                    return true
                }
            }
        }
        return false
    }
}

extension ClipboardHTMLConverter.BlockBuilder {
    /// Attempts to recognize `container` as a single self-contained web/AI code block
    /// widget (e.g. DeepSeek, ChatGPT, Claude, VitePress, Docusaurus, Prism/Shiki).
    /// Returns `nil` whenever `container` contains multiple `<pre>` elements, prose/semantic
    /// siblings, or any non-empty sibling text that cannot be confirmed as a language label
    /// or toolbar control.
    internal func extractCodeContainer(
        from container: ClipboardHTMLConverter.HTMLElement
    ) -> (language: String, code: String)? {
        guard ClipboardHTMLConverter.codeContainerCandidateTags.contains(container.name) else {
            return nil
        }

        // 1. Collect all `<pre>` descendants and immediately reject disqualifying semantic tags
        //    outside `<pre>`.
        var preElements: [ClipboardHTMLConverter.HTMLElement] = []
        var hasDisqualifyingNode = false
        var hasStructuralCue = ClipboardHTMLConverter.hasCodeContainerCue(container)

        func scan(_ nodes: [ClipboardHTMLConverter.HTMLNode]) {
            for node in nodes {
                guard case .element(let el) = node else { continue }
                if el.name == "pre" {
                    preElements.append(el)
                    continue
                }
                if ClipboardHTMLConverter.codeContainerDisqualifyingTags.contains(el.name) {
                    hasDisqualifyingNode = true
                    return
                }
                if el.name == "a",
                   let href = el.attributes["href"],
                   let safe = ClipboardHTMLConverter.sanitizeURL(href),
                   (safe.lowercased().hasPrefix("http://")
                    || safe.lowercased().hasPrefix("https://")
                    || safe.lowercased().hasPrefix("mailto:")),
                   !ClipboardHTMLConverter.isInteractiveControlElement(el) {
                    hasDisqualifyingNode = true
                    return
                }
                if ClipboardHTMLConverter.hasCodeContainerCue(el) || ClipboardHTMLConverter.hasToolbarCue(el) {
                    hasStructuralCue = true
                }
                scan(el.children)
                if hasDisqualifyingNode { return }
            }
        }

        scan(container.children)
        guard !hasDisqualifyingNode, preElements.count == 1 else {
            return nil
        }
        let preElement = preElements[0]

        // Extract code body and any explicit language from `<pre>` / `<code>`.
        let extractedPre = extractCodeBlockFromPre(preElement)
        if !extractedPre.language.isEmpty {
            hasStructuralCue = true
        }

        // 2. Inspect every sibling subtree outside `<pre>` and confirm it is exclusively
        //    recognized language label / toolbar controls.
        var detectedToolbarLanguages: [String] = []
        var sawUnconfirmedContent = false
        var sawAnySiblingContent = false

        func inspectSiblings(
            _ nodes: [ClipboardHTMLConverter.HTMLNode],
            insideConfirmedToolbar: Bool,
            insideInteractiveControl: Bool
        ) {
            for node in nodes {
                switch node {
                case .text(let raw):
                    let trimmed = raw
                        .replacingOccurrences(of: "\u{00A0}", with: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    sawAnySiblingContent = true

                    if insideInteractiveControl {
                        // Text inside a confirmed interactive control (e.g. role="button", copy-btn)
                        // is control chrome as long as it is short and not a prose sentence.
                        if trimmed.count <= 32 && !trimmed.contains("\n") {
                            continue
                        }
                        sawUnconfirmedContent = true
                        return
                    }

                    let normalized = ClipboardHTMLConverter.normalizeToolbarText(trimmed)
                    if normalized.isEmpty {
                        // Pure decorative symbol / separator inside toolbar
                        if insideConfirmedToolbar {
                            continue
                        }
                        sawUnconfirmedContent = true
                        return
                    }

                    if let lang = ClipboardHTMLConverter.recognizedLanguage(fromToolbarText: trimmed) {
                        if insideConfirmedToolbar || hasStructuralCue {
                            detectedToolbarLanguages.append(lang)
                            continue
                        }
                        sawUnconfirmedContent = true
                        return
                    }

                    if ClipboardHTMLConverter.toolbarControlLabels.contains(normalized) {
                        if insideConfirmedToolbar || hasStructuralCue {
                            continue
                        }
                        sawUnconfirmedContent = true
                        return
                    }

                    if ClipboardHTMLConverter.genericCodeHeaderLabels.contains(normalized) {
                        if insideConfirmedToolbar {
                            continue
                        }
                        sawUnconfirmedContent = true
                        return
                    }

                    sawUnconfirmedContent = true
                    return

                case .element(let el):
                    if el === preElement {
                        continue
                    }
                    if containsReference(el, target: preElement) {
                        // Ancestor wrapper around `<pre>` (may hold sibling toolbar beside `<pre>`)
                        let childToolbar = insideConfirmedToolbar || ClipboardHTMLConverter.hasToolbarCue(el)
                        inspectSiblings(
                            el.children,
                            insideConfirmedToolbar: childToolbar,
                            insideInteractiveControl: insideInteractiveControl
                        )
                        if sawUnconfirmedContent { return }
                        continue
                    }

                    let isControl = insideInteractiveControl || ClipboardHTMLConverter.isInteractiveControlElement(el)
                    let isToolbar = insideConfirmedToolbar || ClipboardHTMLConverter.hasToolbarCue(el)
                    if isControl || isToolbar {
                        hasStructuralCue = true
                    }
                    inspectSiblings(
                        el.children,
                        insideConfirmedToolbar: isToolbar,
                        insideInteractiveControl: isControl
                    )
                    if sawUnconfirmedContent { return }
                }
            }
        }

        inspectSiblings(
            container.children,
            insideConfirmedToolbar: false,
            insideInteractiveControl: false
        )

        guard !sawUnconfirmedContent else {
            return nil
        }

        // Must have either a confirmed toolbar/code-container cue or no sibling content at all.
        if sawAnySiblingContent && !hasStructuralCue {
            return nil
        }

        // If toolbar contains multiple distinct conflicting language labels (and no explicit
        // language on `<pre>`/`<code>`), treat as ambiguous rather than guessing.
        let uniqueToolbarLanguages = Set(detectedToolbarLanguages)
        if uniqueToolbarLanguages.count > 1 && extractedPre.language.isEmpty {
            return nil
        }

        // Language precedence:
        // 1. Explicit language on `<code>` / `<pre>`
        // 2. Recognized toolbar language label inside this container
        // 3. Explicit language attribute on the container itself (`data-lang` / `data-language` / `language-*`)
        // 4. Empty string (`""`, no language)
        let resolvedLanguage: String
        if !extractedPre.language.isEmpty {
            resolvedLanguage = extractedPre.language
        } else if let toolbarLang = detectedToolbarLanguages.first, uniqueToolbarLanguages.count == 1 {
            resolvedLanguage = toolbarLang
        } else if let containerLang = detectExplicitCodeLanguage(from: container.attributes) {
            resolvedLanguage = containerLang
        } else {
            resolvedLanguage = ""
        }

        return (resolvedLanguage, extractedPre.code)
    }

    /// Extracts `(language, code)` from a `<pre>` element, handling both standard `<pre><code>`
    /// and AI chat `<pre>` wrappers that embed a toolbar sibling alongside a `<code>` body
    /// (e.g. ChatGPT's `<pre><div><div class="toolbar">python</div><div><code>...</code></div></div></pre>`).
    internal func extractCodeBlockFromPre(
        _ preElement: ClipboardHTMLConverter.HTMLElement
    ) -> (language: String, code: String) {
        // Check whether `<pre>` itself wraps a toolbar + single `<code>` block inside nested divs.
        if let wrapped = extractToolbarAndCodeInsidePre(preElement) {
            return wrapped
        }
        return extractStandardCodeBlock(from: preElement)
    }

    private func extractStandardCodeBlock(
        from preElement: ClipboardHTMLConverter.HTMLElement
    ) -> (language: String, code: String) {
        let codeElement = findSingleCodeDescendant(in: preElement.children)
        let explicitLanguage =
            codeElement.flatMap { detectExplicitCodeLanguage(from: $0.attributes) }
            ?? detectExplicitCodeLanguage(from: preElement.attributes)
            ?? ""

        var raw = ""
        collectRawCodeTextPreservingLineDivs(from: preElement.children, into: &raw)
        raw = normalizeExtractedCode(raw)
        return (explicitLanguage, raw)
    }

    private func extractToolbarAndCodeInsidePre(
        _ preElement: ClipboardHTMLConverter.HTMLElement
    ) -> (language: String, code: String)? {
        guard let codeElement = findSingleCodeDescendant(in: preElement.children) else {
            return nil
        }

        // Only consider toolbar stripping inside `<pre>` when `<pre>` contains block-level
        // wrapper elements (like `<div>` or `<header>`) alongside `<code>`.
        let hasBlockWrapper = preElement.children.contains { node in
            if case .element(let el) = node {
                return el.name == "div" || el.name == "header" || el.name == "section"
            }
            return false
        }
        guard hasBlockWrapper else { return nil }

        var detectedToolbarLanguages: [String] = []
        var sawUnconfirmedContent = false
        var sawAnySiblingContent = false
        var hasToolbarCue = preElement.hadDroppedControlChild

        func inspectPreSiblings(
            _ nodes: [ClipboardHTMLConverter.HTMLNode],
            insideToolbar: Bool,
            insideControl: Bool
        ) {
            for node in nodes {
                switch node {
                case .text(let raw):
                    let trimmed = raw
                        .replacingOccurrences(of: "\u{00A0}", with: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    sawAnySiblingContent = true

                    if insideControl {
                        if trimmed.count <= 32 && !trimmed.contains("\n") { continue }
                        sawUnconfirmedContent = true
                        return
                    }
                    let normalized = ClipboardHTMLConverter.normalizeToolbarText(trimmed)
                    if normalized.isEmpty && insideToolbar { continue }
                    if let lang = ClipboardHTMLConverter.recognizedLanguage(fromToolbarText: trimmed) {
                        detectedToolbarLanguages.append(lang)
                        continue
                    }
                    if ClipboardHTMLConverter.toolbarControlLabels.contains(normalized) {
                        continue
                    }
                    if ClipboardHTMLConverter.genericCodeHeaderLabels.contains(normalized) && insideToolbar {
                        continue
                    }
                    sawUnconfirmedContent = true
                    return

                case .element(let el):
                    if el === codeElement {
                        continue
                    }
                    if containsReference(el, target: codeElement) {
                        let nextToolbar = insideToolbar || ClipboardHTMLConverter.hasToolbarCue(el)
                        if nextToolbar { hasToolbarCue = true }
                        inspectPreSiblings(
                            el.children,
                            insideToolbar: nextToolbar,
                            insideControl: insideControl
                        )
                        if sawUnconfirmedContent { return }
                        continue
                    }
                    let nextControl = insideControl || ClipboardHTMLConverter.isInteractiveControlElement(el)
                    let nextToolbar = insideToolbar || ClipboardHTMLConverter.hasToolbarCue(el)
                    if nextControl || nextToolbar { hasToolbarCue = true }
                    inspectPreSiblings(
                        el.children,
                        insideToolbar: nextToolbar,
                        insideControl: nextControl
                    )
                    if sawUnconfirmedContent { return }
                }
            }
        }

        inspectPreSiblings(preElement.children, insideToolbar: false, insideControl: false)
        guard !sawUnconfirmedContent, sawAnySiblingContent || hasToolbarCue else {
            return nil
        }

        let explicitLanguage =
            detectExplicitCodeLanguage(from: codeElement.attributes)
            ?? detectExplicitCodeLanguage(from: preElement.attributes)
            ?? ""

        let uniqueToolbarLanguages = Set(detectedToolbarLanguages)
        let resolvedLanguage: String
        if !explicitLanguage.isEmpty {
            resolvedLanguage = explicitLanguage
        } else if let toolbarLang = detectedToolbarLanguages.first, uniqueToolbarLanguages.count == 1 {
            resolvedLanguage = toolbarLang
        } else {
            resolvedLanguage = ""
        }

        var raw = ""
        collectRawCodeTextPreservingLineDivs(from: codeElement.children, into: &raw)
        raw = normalizeExtractedCode(raw)
        return (resolvedLanguage, raw)
    }

    internal func detectExplicitCodeLanguage(from attributes: [String: String]) -> String? {
        guard let detected = detectCodeLanguage(from: attributes) else { return nil }
        if ClipboardHTMLConverter.nonSpecificCodeLanguages.contains(detected.lowercased()) {
            return nil
        }
        return detected
    }

    private func findSingleCodeDescendant(
        in nodes: [ClipboardHTMLConverter.HTMLNode]
    ) -> ClipboardHTMLConverter.HTMLElement? {
        var found: ClipboardHTMLConverter.HTMLElement?
        var count = 0
        func walk(_ list: [ClipboardHTMLConverter.HTMLNode]) {
            for node in list {
                guard case .element(let el) = node else { continue }
                if el.name == "code" {
                    count += 1
                    if found == nil { found = el }
                } else {
                    walk(el.children)
                }
            }
        }
        walk(nodes)
        return count == 1 ? found : nil
    }

    private func containsReference(
        _ element: ClipboardHTMLConverter.HTMLElement,
        target: ClipboardHTMLConverter.HTMLElement
    ) -> Bool {
        if element === target { return true }
        for child in element.children {
            if case .element(let el) = child, containsReference(el, target: target) {
                return true
            }
        }
        return false
    }

    private func collectRawCodeTextPreservingLineDivs(
        from nodes: [ClipboardHTMLConverter.HTMLNode],
        into output: inout String
    ) {
        let blockLineElements = nodes.filter { node in
            if case .element(let el) = node, (el.name == "div" || el.name == "p") {
                return true
            }
            return false
        }
        let hasMultipleLineDivs = blockLineElements.count >= 2

        var emittedBlockLine = false
        for node in nodes {
            switch node {
            case .text(let str):
                output += str.replacingOccurrences(of: "\u{00A0}", with: " ")
            case .element(let el):
                if el.name == "br" {
                    output += "\n"
                } else if hasMultipleLineDivs && (el.name == "div" || el.name == "p") {
                    if emittedBlockLine && !output.hasSuffix("\n") {
                        output += "\n"
                    }
                    collectRawCodeTextPreservingLineDivs(from: el.children, into: &output)
                    emittedBlockLine = true
                } else {
                    collectRawCodeTextPreservingLineDivs(from: el.children, into: &output)
                }
            }
        }
    }

    private func normalizeExtractedCode(_ raw: String) -> String {
        var result = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if result.hasPrefix("\n") {
            result.removeFirst()
        }
        if result.hasSuffix("\n") {
            result.removeLast()
        }
        return result
    }
}
