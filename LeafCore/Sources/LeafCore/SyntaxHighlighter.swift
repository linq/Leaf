import Foundation

public enum SyntaxLanguage: String, CaseIterable, Equatable, Hashable, Sendable {
    case plainText = ""
    case swift
    case python
    case javascript
    case typescript
    case rust
    case go
    case c
    case cpp
    case json
    case yaml
    case shell
    case sql
    case html
    case css
    case markdown
    case mermaid

    /// Returns `true` when a fenced code block info string selects Mermaid (case-insensitive `mermaid`).
    public static func isMermaidIdentifier(_ infoString: String) -> Bool {
        let token = infoString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .first
            .map { String($0).lowercased() } ?? ""
        return token == "mermaid"
    }

    public static func resolve(_ infoString: String) -> SyntaxLanguage {
        let token = infoString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .first
            .map { String($0).lowercased() } ?? ""

        switch token {
        case "":
            return .plainText
        case "swift":
            return .swift
        case "py", "python", "python3":
            return .python
        case "js", "javascript", "jsx", "mjs", "cjs":
            return .javascript
        case "ts", "typescript", "tsx":
            return .typescript
        case "rs", "rust":
            return .rust
        case "go", "golang":
            return .go
        case "c", "h":
            return .c
        case "cpp", "c++", "cc", "cxx", "hpp", "hh", "hxx":
            return .cpp
        case "json", "jsonc":
            return .json
        case "yaml", "yml":
            return .yaml
        case "sh", "bash", "zsh", "shell", "fish":
            return .shell
        case "sql", "sqlite", "postgres", "postgresql", "mysql":
            return .sql
        case "html", "htm", "xml", "svg":
            return .html
        case "css", "scss", "less":
            return .css
        case "md", "markdown":
            return .markdown
        case "mermaid":
            return .mermaid
        default:
            return .plainText
        }
    }

    public var displayName: String {
        switch self {
        case .plainText: return "Plain Text"
        case .swift: return "Swift"
        case .python: return "Python"
        case .javascript: return "JavaScript"
        case .typescript: return "TypeScript"
        case .rust: return "Rust"
        case .go: return "Go"
        case .c: return "C"
        case .cpp: return "C++"
        case .json: return "JSON"
        case .yaml: return "YAML"
        case .shell: return "Shell"
        case .sql: return "SQL"
        case .html: return "HTML"
        case .css: return "CSS"
        case .markdown: return "Markdown"
        case .mermaid: return "Mermaid"
        }
    }

    public var canonicalIdentifier: String {
        rawValue
    }
}

public enum SyntaxTokenKind: Equatable, Hashable, Sendable {
    case keyword
    case type
    case string
    case number
    case comment
    case attribute
    case property
}

public struct SyntaxHighlightSpan: Equatable, Hashable, Sendable {
    public let utf16Range: Range<Int>
    public let kind: SyntaxTokenKind

    public init(utf16Range: Range<Int>, kind: SyntaxTokenKind) {
        self.utf16Range = utf16Range
        self.kind = kind
    }
}

/// Fast single-pass UTF-16 lexical scanner for fenced code blocks and Source Mode.
public enum SyntaxHighlighter {
    public static func highlight(code: String, language: String) -> [SyntaxHighlightSpan] {
        highlight(code: code, language: SyntaxLanguage.resolve(language))
    }

    public static func highlight(code: String, language: SyntaxLanguage) -> [SyntaxHighlightSpan] {
        guard !code.isEmpty else { return [] }
        let units = Array(code.utf16)
        switch language {
        case .plainText:
            return []
        case .json:
            return scanJSON(units)
        case .yaml:
            return scanYAML(units)
        case .html:
            return scanHTML(units)
        case .css:
            return scanCSS(units)
        case .markdown:
            return scanMarkdown(units)
        case .mermaid:
            return scanMermaid(units)
        case .swift:
            return scanCode(units, profile: .swift)
        case .python:
            return scanCode(units, profile: .python)
        case .javascript:
            return scanCode(units, profile: .javascript)
        case .typescript:
            return scanCode(units, profile: .typescript)
        case .rust:
            return scanCode(units, profile: .rust)
        case .go:
            return scanCode(units, profile: .go)
        case .c:
            return scanCode(units, profile: .c)
        case .cpp:
            return scanCode(units, profile: .cpp)
        case .shell:
            return scanCode(units, profile: .shell)
        case .sql:
            return scanCode(units, profile: .sql)
        }
    }

    // MARK: - Code Profile Scanner

    private struct CodeProfile {
        let keywords: Set<String>
        let types: Set<String>
        let caseInsensitiveKeywords: Bool
        let slashSlashComment: Bool
        let hashComment: Bool
        let dashDashComment: Bool
        let blockComment: Bool
        let nestedBlockComment: Bool
        let singleQuotedStrings: Bool
        let backtickStrings: Bool
        let tripleQuotes: Bool
        let atAttributes: Bool
        let rustAttributes: Bool
        let cPreprocessor: Bool
        let highlightPascalCaseTypes: Bool

        static let swift = CodeProfile(
            keywords: [
                "actor", "as", "associatedtype", "async", "await", "break", "case", "catch",
                "class", "consume", "continue", "default", "defer", "deinit", "do", "else",
                "enum", "extension", "fallthrough", "false", "fileprivate", "final", "for",
                "func", "guard", "if", "import", "in", "indirect", "infix", "init", "inout",
                "internal", "is", "isolated", "lazy", "let", "mutating", "nil", "nonisolated",
                "nonmutating", "open", "operator", "override", "package", "postfix", "prefix",
                "private", "protocol", "public", "repeat", "rethrows", "return", "self", "Self",
                "some", "static", "struct", "subscript", "super", "switch", "throw", "throws",
                "true", "try", "typealias", "var", "weak", "where", "while", "any"
            ],
            types: [
                "Any", "AnyObject", "Array", "Bool", "Character", "Data", "Date", "Dictionary",
                "Double", "Float", "Int", "Int8", "Int16", "Int32", "Int64", "Optional", "Range",
                "Result", "Set", "String", "Substring", "UInt", "UInt8", "UInt16", "UInt32",
                "UInt64", "URL", "UUID", "Void"
            ],
            caseInsensitiveKeywords: false,
            slashSlashComment: true,
            hashComment: false,
            dashDashComment: false,
            blockComment: true,
            nestedBlockComment: true,
            singleQuotedStrings: false,
            backtickStrings: false,
            tripleQuotes: true,
            atAttributes: true,
            rustAttributes: false,
            cPreprocessor: false,
            highlightPascalCaseTypes: true
        )

        static let python = CodeProfile(
            keywords: [
                "and", "as", "assert", "async", "await", "break", "case", "class", "continue",
                "def", "del", "elif", "else", "except", "False", "finally", "for", "from",
                "global", "if", "import", "in", "is", "lambda", "match", "None", "nonlocal",
                "not", "or", "pass", "raise", "return", "True", "try", "while", "with", "yield"
            ],
            types: [
                "bool", "bytes", "dict", "float", "frozenset", "int", "list", "object",
                "set", "str", "tuple", "type", "Any", "Optional", "Union", "Sequence", "Mapping"
            ],
            caseInsensitiveKeywords: false,
            slashSlashComment: false,
            hashComment: true,
            dashDashComment: false,
            blockComment: false,
            nestedBlockComment: false,
            singleQuotedStrings: true,
            backtickStrings: false,
            tripleQuotes: true,
            atAttributes: true,
            rustAttributes: false,
            cPreprocessor: false,
            highlightPascalCaseTypes: false
        )

        static let javascript = CodeProfile(
            keywords: [
                "async", "await", "break", "case", "catch", "class", "const", "continue",
                "debugger", "default", "delete", "do", "else", "export", "extends", "false",
                "finally", "for", "from", "function", "if", "import", "in", "instanceof",
                "let", "new", "null", "of", "return", "static", "super", "switch", "this",
                "throw", "true", "try", "typeof", "undefined", "var", "void", "while", "with", "yield"
            ],
            types: [
                "Array", "BigInt", "Boolean", "Date", "Error", "Function", "Map", "Number",
                "Object", "Promise", "RegExp", "Set", "String", "Symbol", "WeakMap", "WeakSet"
            ],
            caseInsensitiveKeywords: false,
            slashSlashComment: true,
            hashComment: false,
            dashDashComment: false,
            blockComment: true,
            nestedBlockComment: false,
            singleQuotedStrings: true,
            backtickStrings: true,
            tripleQuotes: false,
            atAttributes: true,
            rustAttributes: false,
            cPreprocessor: false,
            highlightPascalCaseTypes: false
        )

        static let typescript = CodeProfile(
            keywords: javascript.keywords.union([
                "abstract", "as", "asserts", "declare", "enum", "implements", "infer",
                "interface", "is", "keyof", "module", "namespace", "override", "private",
                "protected", "public", "readonly", "satisfies", "type"
            ]),
            types: javascript.types.union([
                "any", "boolean", "never", "number", "object", "Record", "Partial",
                "Required", "Pick", "Omit", "Readonly", "string", "unknown"
            ]),
            caseInsensitiveKeywords: false,
            slashSlashComment: true,
            hashComment: false,
            dashDashComment: false,
            blockComment: true,
            nestedBlockComment: false,
            singleQuotedStrings: true,
            backtickStrings: true,
            tripleQuotes: false,
            atAttributes: true,
            rustAttributes: false,
            cPreprocessor: false,
            highlightPascalCaseTypes: true
        )

        static let rust = CodeProfile(
            keywords: [
                "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else",
                "enum", "extern", "false", "fn", "for", "if", "impl", "in", "let", "loop",
                "match", "mod", "move", "mut", "pub", "ref", "return", "self", "Self",
                "static", "struct", "super", "trait", "true", "type", "unsafe", "use", "where", "while"
            ],
            types: [
                "bool", "char", "f32", "f64", "i8", "i16", "i32", "i64", "i128", "isize",
                "str", "u8", "u16", "u32", "u64", "u128", "usize", "Option", "Result",
                "String", "Vec", "Box", "Rc", "Arc", "HashMap", "HashSet"
            ],
            caseInsensitiveKeywords: false,
            slashSlashComment: true,
            hashComment: false,
            dashDashComment: false,
            blockComment: true,
            nestedBlockComment: true,
            singleQuotedStrings: false,
            backtickStrings: false,
            tripleQuotes: false,
            atAttributes: false,
            rustAttributes: true,
            cPreprocessor: false,
            highlightPascalCaseTypes: true
        )

        static let go = CodeProfile(
            keywords: [
                "break", "case", "chan", "const", "continue", "default", "defer", "else",
                "fallthrough", "false", "for", "func", "go", "goto", "if", "import", "interface",
                "iota", "map", "nil", "package", "range", "return", "select", "struct",
                "switch", "true", "type", "var"
            ],
            types: [
                "any", "bool", "byte", "comparable", "complex64", "complex128", "error",
                "float32", "float64", "int", "int8", "int16", "int32", "int64", "rune",
                "string", "uint", "uint8", "uint16", "uint32", "uint64", "uintptr"
            ],
            caseInsensitiveKeywords: false,
            slashSlashComment: true,
            hashComment: false,
            dashDashComment: false,
            blockComment: true,
            nestedBlockComment: false,
            singleQuotedStrings: true,
            backtickStrings: true,
            tripleQuotes: false,
            atAttributes: false,
            rustAttributes: false,
            cPreprocessor: false,
            highlightPascalCaseTypes: false
        )

        static let c = CodeProfile(
            keywords: [
                "auto", "break", "case", "const", "continue", "default", "do", "else", "enum",
                "extern", "false", "for", "goto", "if", "inline", "NULL", "register", "restrict",
                "return", "sizeof", "static", "struct", "switch", "true", "typedef", "union",
                "volatile", "while"
            ],
            types: [
                "bool", "char", "double", "float", "int", "int8_t", "int16_t", "int32_t",
                "int64_t", "long", "ptrdiff_t", "short", "signed", "size_t", "ssize_t",
                "uint8_t", "uint16_t", "uint32_t", "uint64_t", "unsigned", "void", "FILE"
            ],
            caseInsensitiveKeywords: false,
            slashSlashComment: true,
            hashComment: false,
            dashDashComment: false,
            blockComment: true,
            nestedBlockComment: false,
            singleQuotedStrings: true,
            backtickStrings: false,
            tripleQuotes: false,
            atAttributes: false,
            rustAttributes: false,
            cPreprocessor: true,
            highlightPascalCaseTypes: false
        )

        static let cpp = CodeProfile(
            keywords: c.keywords.union([
                "alignas", "alignof", "and", "bool", "catch", "class", "co_await", "co_return",
                "co_yield", "concept", "consteval", "constexpr", "constinit", "decltype", "delete",
                "explicit", "export", "final", "friend", "mutable", "namespace", "new", "noexcept",
                "nullptr", "operator", "override", "private", "protected", "public", "requires",
                "static_assert", "static_cast", "dynamic_cast", "reinterpret_cast", "const_cast",
                "template", "this", "throw", "try", "typename", "using", "virtual"
            ]),
            types: c.types.union([
                "string", "string_view", "vector", "map", "unordered_map", "set", "optional",
                "variant", "span", "unique_ptr", "shared_ptr", "weak_ptr", "pair", "tuple"
            ]),
            caseInsensitiveKeywords: false,
            slashSlashComment: true,
            hashComment: false,
            dashDashComment: false,
            blockComment: true,
            nestedBlockComment: false,
            singleQuotedStrings: true,
            backtickStrings: false,
            tripleQuotes: false,
            atAttributes: false,
            rustAttributes: false,
            cPreprocessor: true,
            highlightPascalCaseTypes: true
        )

        static let shell = CodeProfile(
            keywords: [
                "case", "do", "done", "elif", "else", "esac", "export", "fi", "for", "function",
                "if", "in", "local", "readonly", "return", "select", "set", "shift", "source",
                "then", "unset", "until", "while", "echo", "exit", "cd", "pwd", "test"
            ],
            types: [],
            caseInsensitiveKeywords: false,
            slashSlashComment: false,
            hashComment: true,
            dashDashComment: false,
            blockComment: false,
            nestedBlockComment: false,
            singleQuotedStrings: true,
            backtickStrings: true,
            tripleQuotes: false,
            atAttributes: false,
            rustAttributes: false,
            cPreprocessor: false,
            highlightPascalCaseTypes: false
        )

        static let sql = CodeProfile(
            keywords: [
                "ADD", "ALL", "ALTER", "AND", "AS", "ASC", "BETWEEN", "BY", "CASE", "CHECK",
                "COLUMN", "COMMIT", "CONSTRAINT", "CREATE", "CROSS", "DEFAULT", "DELETE", "DESC",
                "DISTINCT", "DROP", "ELSE", "END", "EXISTS", "FALSE", "FOREIGN", "FROM", "FULL",
                "GROUP", "HAVING", "IN", "INDEX", "INNER", "INSERT", "INTO", "IS", "JOIN", "KEY",
                "LEFT", "LIKE", "LIMIT", "NOT", "NULL", "OFFSET", "ON", "OR", "ORDER", "OUTER",
                "PRIMARY", "REFERENCES", "RETURNING", "RIGHT", "ROLLBACK", "SELECT", "SET",
                "TABLE", "THEN", "TRANSACTION", "TRUE", "UNION", "UNIQUE", "UPDATE", "VALUES",
                "VIEW", "WHEN", "WHERE", "WITH"
            ],
            types: [
                "BIGINT", "BLOB", "BOOLEAN", "CHAR", "DATE", "DECIMAL", "DOUBLE", "FLOAT",
                "INT", "INTEGER", "JSON", "JSONB", "NUMERIC", "REAL", "SERIAL", "SMALLINT",
                "TEXT", "TIME", "TIMESTAMP", "UUID", "VARCHAR"
            ],
            caseInsensitiveKeywords: true,
            slashSlashComment: false,
            hashComment: false,
            dashDashComment: true,
            blockComment: true,
            nestedBlockComment: false,
            singleQuotedStrings: true,
            backtickStrings: false,
            tripleQuotes: false,
            atAttributes: false,
            rustAttributes: false,
            cPreprocessor: false,
            highlightPascalCaseTypes: false
        )
    }

    private static func scanCode(_ u: [UInt16], profile: CodeProfile) -> [SyntaxHighlightSpan] {
        var spans: [SyntaxHighlightSpan] = []
        var i = 0
        let n = u.count
        var expectDeclaredIdent = false
        var expectParamList = false
        var inParamList = false
        var paramParenDepth = 0
        var expectParamName = false
        var declaredIdentifiers: Set<String> = []
        let declarationKeywords: Set<String> = ["function", "class", "var", "let", "const", "def", "func", "struct", "enum", "protocol"]

        while i < n {
            let c = u[i]

            if isWhitespace(c) {
                i += 1
                continue
            }

            // Track parameter lists after `function foo(...)` or `function(...)`
            if expectParamList && c == ascii("(") {
                expectParamList = false
                inParamList = true
                paramParenDepth = 1
                expectParamName = true
                expectDeclaredIdent = false
                i += 1
                continue
            }
            if inParamList {
                if c == ascii("(") {
                    paramParenDepth += 1
                    expectParamName = false
                    i += 1
                    continue
                } else if c == ascii(")") {
                    paramParenDepth -= 1
                    if paramParenDepth <= 0 {
                        inParamList = false
                        expectParamName = false
                    }
                    i += 1
                    continue
                } else if c == ascii(",") && paramParenDepth == 1 {
                    expectParamName = true
                    i += 1
                    continue
                } else if c == ascii("=") || c == ascii(":") {
                    expectParamName = false
                    i += 1
                    continue
                }
            }

            // Line comments: //, #, --
            if profile.slashSlashComment && c == ascii("/") && i + 1 < n && u[i + 1] == ascii("/") {
                let end = scanToLineEnd(u, from: i + 2)
                spans.append(SyntaxHighlightSpan(utf16Range: i..<end, kind: .comment))
                i = end
                continue
            }
            if profile.hashComment && c == ascii("#") {
                let end = scanToLineEnd(u, from: i + 1)
                spans.append(SyntaxHighlightSpan(utf16Range: i..<end, kind: .comment))
                i = end
                continue
            }
            if profile.dashDashComment && c == ascii("-") && i + 1 < n && u[i + 1] == ascii("-") {
                let end = scanToLineEnd(u, from: i + 2)
                spans.append(SyntaxHighlightSpan(utf16Range: i..<end, kind: .comment))
                i = end
                continue
            }

            // Block comments: /* ... */
            if profile.blockComment && c == ascii("/") && i + 1 < n && u[i + 1] == ascii("*") {
                let end = scanBlockComment(u, from: i, nested: profile.nestedBlockComment)
                spans.append(SyntaxHighlightSpan(utf16Range: i..<end, kind: .comment))
                i = end
                continue
            }

            // Rust attributes: #[...] or #![...]
            if profile.rustAttributes && c == ascii("#") {
                let bracketIdx: Int?
                if i + 1 < n && u[i + 1] == ascii("[") {
                    bracketIdx = i + 1
                } else if i + 2 < n && u[i + 1] == ascii("!") && u[i + 2] == ascii("[") {
                    bracketIdx = i + 2
                } else {
                    bracketIdx = nil
                }
                if let bIdx = bracketIdx {
                    var j = bIdx + 1
                    var depth = 1
                    while j < n && depth > 0 {
                        if u[j] == ascii("[") { depth += 1 }
                        else if u[j] == ascii("]") { depth -= 1 }
                        j += 1
                    }
                    spans.append(SyntaxHighlightSpan(utf16Range: i..<j, kind: .attribute))
                    i = j
                    continue
                }
            }

            // C/C++ preprocessor directives at line start: #include, #define, etc.
            if profile.cPreprocessor && c == ascii("#") && isAtLineLeadingPosition(u, index: i) {
                var j = i + 1
                while j < n && isSpaceOrTab(u[j]) { j += 1 }
                while j < n && isIdentContinue(u[j]) { j += 1 }
                if j > i + 1 {
                    spans.append(SyntaxHighlightSpan(utf16Range: i..<j, kind: .attribute))
                    i = j
                    continue
                }
            }

            // @Attributes / Decorators
            if profile.atAttributes && c == ascii("@") && i + 1 < n && isIdentStart(u[i + 1]) {
                var j = i + 2
                while j < n && isIdentContinue(u[j]) { j += 1 }
                spans.append(SyntaxHighlightSpan(utf16Range: i..<j, kind: .attribute))
                i = j
                continue
            }

            // Triple-quoted strings
            if profile.tripleQuotes && (c == ascii("\"") || (profile.singleQuotedStrings && c == ascii("'"))) &&
                i + 2 < n && u[i + 1] == c && u[i + 2] == c {
                let end = scanTripleQuotedString(u, from: i, quote: c)
                spans.append(SyntaxHighlightSpan(utf16Range: i..<end, kind: .string))
                expectDeclaredIdent = false
                expectParamList = false
                i = end
                continue
            }

            // Strings: "...", '...', `...`
            if c == ascii("\"") || (profile.singleQuotedStrings && c == ascii("'")) || (profile.backtickStrings && c == ascii("`")) {
                let allowMultiline = (c == ascii("`"))
                let end = scanQuotedString(u, from: i, quote: c, allowMultiline: allowMultiline)
                spans.append(SyntaxHighlightSpan(utf16Range: i..<end, kind: .string))
                expectDeclaredIdent = false
                expectParamList = false
                i = end
                continue
            }

            // Numbers
            if isDigit(c) {
                let end = scanNumber(u, from: i)
                spans.append(SyntaxHighlightSpan(utf16Range: i..<end, kind: .number))
                expectDeclaredIdent = false
                expectParamList = false
                i = end
                continue
            }

            // Identifiers / keywords / types / declared symbols
            if isIdentStart(c) {
                var j = i + 1
                while j < n && isIdentContinue(u[j]) { j += 1 }
                let word = asciiWord(u, start: i, end: j)
                let lookup = profile.caseInsensitiveKeywords ? word.uppercased() : word
                let precededByDot = i > 0 && u[i - 1] == ascii(".")
                if profile.keywords.contains(lookup) {
                    spans.append(SyntaxHighlightSpan(utf16Range: i..<j, kind: .keyword))
                    expectDeclaredIdent = declarationKeywords.contains(word)
                    expectParamList = (word == "function" || word == "def" || word == "func")
                } else if expectDeclaredIdent {
                    spans.append(SyntaxHighlightSpan(utf16Range: i..<j, kind: .type))
                    declaredIdentifiers.insert(word)
                    expectDeclaredIdent = false
                } else if inParamList && expectParamName && paramParenDepth == 1 {
                    spans.append(SyntaxHighlightSpan(utf16Range: i..<j, kind: .type))
                    declaredIdentifiers.insert(word)
                    expectParamName = false
                } else if profile.types.contains(lookup) {
                    spans.append(SyntaxHighlightSpan(utf16Range: i..<j, kind: .type))
                    expectParamList = false
                } else if profile.highlightPascalCaseTypes && isPascalCase(u, start: i, end: j) {
                    spans.append(SyntaxHighlightSpan(utf16Range: i..<j, kind: .type))
                    expectParamList = false
                } else if !precededByDot && declaredIdentifiers.contains(word) {
                    spans.append(SyntaxHighlightSpan(utf16Range: i..<j, kind: .property))
                    expectParamList = false
                } else {
                    expectParamList = false
                }
                i = j
                continue
            }

            if c != ascii("*") {
                expectDeclaredIdent = false
                expectParamList = false
            }
            i += 1
        }

        return spans
    }

    // MARK: - JSON Scanner

    private static func scanJSON(_ u: [UInt16]) -> [SyntaxHighlightSpan] {
        var spans: [SyntaxHighlightSpan] = []
        var i = 0
        let n = u.count

        while i < n {
            let c = u[i]
            if c == ascii("/") && i + 1 < n && u[i + 1] == ascii("/") {
                let end = scanToLineEnd(u, from: i + 2)
                spans.append(SyntaxHighlightSpan(utf16Range: i..<end, kind: .comment))
                i = end
                continue
            }
            if c == ascii("/") && i + 1 < n && u[i + 1] == ascii("*") {
                let end = scanBlockComment(u, from: i, nested: false)
                spans.append(SyntaxHighlightSpan(utf16Range: i..<end, kind: .comment))
                i = end
                continue
            }
            if c == ascii("\"") {
                let end = scanQuotedString(u, from: i, quote: c, allowMultiline: false)
                var k = end
                while k < n && isWhitespace(u[k]) { k += 1 }
                let kind: SyntaxTokenKind = (k < n && u[k] == ascii(":")) ? .property : .string
                spans.append(SyntaxHighlightSpan(utf16Range: i..<end, kind: kind))
                i = end
                continue
            }
            if isDigit(c) || (c == ascii("-") && i + 1 < n && isDigit(u[i + 1])) {
                let start = i
                if c == ascii("-") { i += 1 }
                let end = scanNumber(u, from: i)
                spans.append(SyntaxHighlightSpan(utf16Range: start..<end, kind: .number))
                i = end
                continue
            }
            if isIdentStart(c) {
                var j = i + 1
                while j < n && isIdentContinue(u[j]) { j += 1 }
                let word = asciiWord(u, start: i, end: j)
                if word == "true" || word == "false" || word == "null" {
                    spans.append(SyntaxHighlightSpan(utf16Range: i..<j, kind: .keyword))
                }
                i = j
                continue
            }
            i += 1
        }
        return spans
    }

    // MARK: - YAML Scanner

    private static func scanYAML(_ u: [UInt16]) -> [SyntaxHighlightSpan] {
        var spans: [SyntaxHighlightSpan] = []
        var i = 0
        let n = u.count

        while i < n {
            let lineEnd = scanToLineEnd(u, from: i)
            var j = i
            while j < lineEnd && isSpaceOrTab(u[j]) { j += 1 }

            if j < lineEnd && u[j] == ascii("#") {
                spans.append(SyntaxHighlightSpan(utf16Range: j..<lineEnd, kind: .comment))
                i = skipLineBreak(u, at: lineEnd)
                continue
            }

            // Skip optional list dash `- `
            if j + 1 < lineEnd && u[j] == ascii("-") && isSpaceOrTab(u[j + 1]) {
                j += 2
                while j < lineEnd && isSpaceOrTab(u[j]) { j += 1 }
            }

            // Detect key before `:`
            let keyStart = j
            var colonIdx: Int?
            var k = j
            while k < lineEnd {
                if u[k] == ascii("#") && k > j && isSpaceOrTab(u[k - 1]) {
                    break
                }
                if u[k] == ascii(":") && (k + 1 == lineEnd || isSpaceOrTab(u[k + 1])) {
                    colonIdx = k
                    break
                }
                if u[k] == ascii("\"") || u[k] == ascii("'") {
                    break
                }
                k += 1
            }

            if let colon = colonIdx, colon > keyStart {
                var trimmedEnd = colon
                while trimmedEnd > keyStart && isSpaceOrTab(u[trimmedEnd - 1]) {
                    trimmedEnd -= 1
                }
                if trimmedEnd > keyStart {
                    spans.append(SyntaxHighlightSpan(utf16Range: keyStart..<trimmedEnd, kind: .property))
                }
                j = colon + 1
            }

            // Scan remainder of line for strings, comments, numbers, keywords
            while j < lineEnd {
                let c = u[j]
                if c == ascii("#") && (j == i || isSpaceOrTab(u[j - 1])) {
                    spans.append(SyntaxHighlightSpan(utf16Range: j..<lineEnd, kind: .comment))
                    break
                }
                if c == ascii("\"") || c == ascii("'") {
                    let end = min(lineEnd, scanQuotedString(u, from: j, quote: c, allowMultiline: false))
                    spans.append(SyntaxHighlightSpan(utf16Range: j..<end, kind: .string))
                    j = end
                    continue
                }
                if isDigit(c) || (c == ascii("-") && j + 1 < lineEnd && isDigit(u[j + 1])) {
                    let start = j
                    if c == ascii("-") { j += 1 }
                    let end = min(lineEnd, scanNumber(u, from: j))
                    spans.append(SyntaxHighlightSpan(utf16Range: start..<end, kind: .number))
                    j = end
                    continue
                }
                if isIdentStart(c) {
                    var wEnd = j + 1
                    while wEnd < lineEnd && isIdentContinue(u[wEnd]) { wEnd += 1 }
                    let word = asciiWord(u, start: j, end: wEnd).lowercased()
                    if word == "true" || word == "false" || word == "null" || word == "yes" || word == "no" {
                        spans.append(SyntaxHighlightSpan(utf16Range: j..<wEnd, kind: .keyword))
                    }
                    j = wEnd
                    continue
                }
                j += 1
            }

            i = skipLineBreak(u, at: lineEnd)
        }
        return spans
    }

    // MARK: - HTML Scanner

    private static func scanHTML(_ u: [UInt16]) -> [SyntaxHighlightSpan] {
        var spans: [SyntaxHighlightSpan] = []
        var i = 0
        let n = u.count

        while i < n {
            if u[i] == ascii("<") {
                // Comment <!-- ... -->
                if i + 3 < n && u[i + 1] == ascii("!") && u[i + 2] == ascii("-") && u[i + 3] == ascii("-") {
                    var j = i + 4
                    while j + 2 < n {
                        if u[j] == ascii("-") && u[j + 1] == ascii("-") && u[j + 2] == ascii(">") {
                            j += 3
                            break
                        }
                        j += 1
                    }
                    if j + 2 >= n && !(j >= 3 && u[j - 1] == ascii(">") && u[j - 2] == ascii("-") && u[j - 3] == ascii("-")) {
                        j = n
                    }
                    spans.append(SyntaxHighlightSpan(utf16Range: i..<j, kind: .comment))
                    i = j
                    continue
                }

                // Tag opening: <tag ...> or </tag>
                var j = i + 1
                if j < n && (u[j] == ascii("/") || u[j] == ascii("!")) {
                    j += 1
                }
                let tagStart = j
                while j < n && (isIdentContinue(u[j]) || u[j] == ascii("-") || u[j] == ascii(":")) {
                    j += 1
                }
                if j > tagStart {
                    spans.append(SyntaxHighlightSpan(utf16Range: tagStart..<j, kind: .keyword))
                }

                // Attributes inside tag until '>'
                while j < n && u[j] != ascii(">") {
                    let ch = u[j]
                    if ch == ascii("\"") || ch == ascii("'") {
                        let end = scanQuotedString(u, from: j, quote: ch, allowMultiline: true)
                        spans.append(SyntaxHighlightSpan(utf16Range: j..<end, kind: .string))
                        j = end
                        continue
                    }
                    if isIdentStart(ch) {
                        let attrStart = j
                        j += 1
                        while j < n && (isIdentContinue(u[j]) || u[j] == ascii("-") || u[j] == ascii(":")) {
                            j += 1
                        }
                        spans.append(SyntaxHighlightSpan(utf16Range: attrStart..<j, kind: .attribute))
                        continue
                    }
                    j += 1
                }
                i = min(n, j + 1)
                continue
            }
            i += 1
        }
        return spans
    }

    // MARK: - CSS Scanner

    private static func scanCSS(_ u: [UInt16]) -> [SyntaxHighlightSpan] {
        var spans: [SyntaxHighlightSpan] = []
        var i = 0
        let n = u.count
        var braceDepth = 0

        while i < n {
            let c = u[i]
            if c == ascii("/") && i + 1 < n && u[i + 1] == ascii("*") {
                let end = scanBlockComment(u, from: i, nested: false)
                spans.append(SyntaxHighlightSpan(utf16Range: i..<end, kind: .comment))
                i = end
                continue
            }
            if c == ascii("{") {
                braceDepth += 1
                i += 1
                continue
            }
            if c == ascii("}") {
                braceDepth = max(0, braceDepth - 1)
                i += 1
                continue
            }
            if c == ascii("@") && i + 1 < n && isIdentStart(u[i + 1]) {
                var j = i + 2
                while j < n && (isIdentContinue(u[j]) || u[j] == ascii("-")) { j += 1 }
                spans.append(SyntaxHighlightSpan(utf16Range: i..<j, kind: .keyword))
                i = j
                continue
            }
            if c == ascii("\"") || c == ascii("'") {
                let end = scanQuotedString(u, from: i, quote: c, allowMultiline: false)
                spans.append(SyntaxHighlightSpan(utf16Range: i..<end, kind: .string))
                i = end
                continue
            }
            if c == ascii("#") && braceDepth > 0 && i + 1 < n && isHexDigit(u[i + 1]) {
                var j = i + 1
                while j < n && isHexDigit(u[j]) { j += 1 }
                spans.append(SyntaxHighlightSpan(utf16Range: i..<j, kind: .number))
                i = j
                continue
            }
            if isDigit(c) {
                let end = scanNumber(u, from: i)
                spans.append(SyntaxHighlightSpan(utf16Range: i..<end, kind: .number))
                i = end
                continue
            }
            if braceDepth > 0 && (isIdentStart(c) || c == ascii("-")) {
                var j = i + 1
                while j < n && (isIdentContinue(u[j]) || u[j] == ascii("-")) { j += 1 }
                var k = j
                while k < n && isSpaceOrTab(u[k]) { k += 1 }
                if k < n && u[k] == ascii(":") {
                    spans.append(SyntaxHighlightSpan(utf16Range: i..<j, kind: .property))
                }
                i = j
                continue
            }
            i += 1
        }
        return spans
    }

    // MARK: - Markdown Scanner

    private static func scanMarkdown(_ u: [UInt16]) -> [SyntaxHighlightSpan] {
        var spans: [SyntaxHighlightSpan] = []
        var i = 0
        let n = u.count
        var activeFenceChar: UInt16?
        var activeFenceLength = 0

        while i < n {
            let lineEnd = scanToLineEnd(u, from: i)
            var j = i
            while j < lineEnd && isSpaceOrTab(u[j]) { j += 1 }

            // Fenced code block open/close (` ``` ` or `~~~`)
            if j < lineEnd && (u[j] == ascii("`") || u[j] == ascii("~")) {
                let ch = u[j]
                var k = j
                while k < lineEnd && u[k] == ch { k += 1 }
                let runLen = k - j
                if runLen >= 3 {
                    if let fenceChar = activeFenceChar {
                        if ch == fenceChar && runLen >= activeFenceLength {
                            var trailing = k
                            while trailing < lineEnd && isSpaceOrTab(u[trailing]) { trailing += 1 }
                            if trailing == lineEnd {
                                spans.append(SyntaxHighlightSpan(utf16Range: j..<lineEnd, kind: .comment))
                                activeFenceChar = nil
                                activeFenceLength = 0
                                i = skipLineBreak(u, at: lineEnd)
                                continue
                            }
                        }
                    } else {
                        spans.append(SyntaxHighlightSpan(utf16Range: j..<lineEnd, kind: .comment))
                        activeFenceChar = ch
                        activeFenceLength = runLen
                        i = skipLineBreak(u, at: lineEnd)
                        continue
                    }
                }
            }

            if activeFenceChar != nil {
                i = skipLineBreak(u, at: lineEnd)
                continue
            }

            // ATX Heading (`# ` through `###### `)
            if j < lineEnd && u[j] == ascii("#") {
                var h = j
                while h < lineEnd && u[h] == ascii("#") && h - j < 6 { h += 1 }
                if h < lineEnd && u[h] == ascii(" ") {
                    spans.append(SyntaxHighlightSpan(utf16Range: j..<lineEnd, kind: .keyword))
                    i = skipLineBreak(u, at: lineEnd)
                    continue
                }
            }

            // Thematic break (`---`, `***`, `___`)
            if isMarkdownThematicBreak(u, from: j, to: lineEnd) {
                spans.append(SyntaxHighlightSpan(utf16Range: j..<lineEnd, kind: .comment))
                i = skipLineBreak(u, at: lineEnd)
                continue
            }

            // Blockquote (`>...`)
            if j < lineEnd && u[j] == ascii(">") {
                spans.append(SyntaxHighlightSpan(utf16Range: j..<lineEnd, kind: .comment))
                i = skipLineBreak(u, at: lineEnd)
                continue
            }

            // List item / task item prefix (`- `, `* `, `+ `, `1. `, `- [ ] `, `- [x] `)
            if let markerEnd = scanMarkdownListMarker(u, from: j, to: lineEnd) {
                spans.append(SyntaxHighlightSpan(utf16Range: j..<markerEnd, kind: .property))
                j = markerEnd
            }

            // Inline constructs on this line: `code`, **bold**, *italic*, ~~strike~~, ![alt](url), [text](url)
            while j < lineEnd {
                let c = u[j]

                // Inline code: `...`
                if c == ascii("`") {
                    var k = j + 1
                    while k < lineEnd && u[k] != ascii("`") { k += 1 }
                    if k < lineEnd && k > j + 1 {
                        spans.append(SyntaxHighlightSpan(utf16Range: j..<(k + 1), kind: .string))
                        j = k + 1
                        continue
                    }
                }

                // Bold: **...**
                if j + 1 < lineEnd && c == ascii("*") && u[j + 1] == ascii("*") {
                    var k = j + 2
                    while k + 1 < lineEnd && !(u[k] == ascii("*") && u[k + 1] == ascii("*")) {
                        k += 1
                    }
                    if k + 1 < lineEnd && k > j + 2 {
                        spans.append(SyntaxHighlightSpan(utf16Range: j..<(k + 2), kind: .attribute))
                        j = k + 2
                        continue
                    }
                }

                // Italic: *...*
                if c == ascii("*") && (j + 1 < lineEnd && u[j + 1] != ascii("*") && !isSpaceOrTab(u[j + 1])) {
                    var k = j + 1
                    while k < lineEnd && u[k] != ascii("*") { k += 1 }
                    if k < lineEnd && k > j + 1 && !isSpaceOrTab(u[k - 1]) {
                        spans.append(SyntaxHighlightSpan(utf16Range: j..<(k + 1), kind: .attribute))
                        j = k + 1
                        continue
                    }
                }

                // Strikethrough: ~~...~~
                if j + 1 < lineEnd && c == ascii("~") && u[j + 1] == ascii("~") {
                    var k = j + 2
                    while k + 1 < lineEnd && !(u[k] == ascii("~") && u[k + 1] == ascii("~")) {
                        k += 1
                    }
                    if k + 1 < lineEnd && k > j + 2 {
                        spans.append(SyntaxHighlightSpan(utf16Range: j..<(k + 2), kind: .comment))
                        j = k + 2
                        continue
                    }
                }

                // Link / Image: [text](url) or ![alt](url)
                if c == ascii("[") || (c == ascii("!") && j + 1 < lineEnd && u[j + 1] == ascii("[")) {
                    let bracketStart = c == ascii("!") ? j + 1 : j
                    var closeBracket = bracketStart + 1
                    while closeBracket < lineEnd && u[closeBracket] != ascii("]") {
                        if u[closeBracket] == ascii("\\") && closeBracket + 1 < lineEnd {
                            closeBracket += 2
                            continue
                        }
                        closeBracket += 1
                    }
                    if closeBracket + 1 < lineEnd && u[closeBracket] == ascii("]") && u[closeBracket + 1] == ascii("(") {
                        var closeParen = closeBracket + 2
                        while closeParen < lineEnd && u[closeParen] != ascii(")") {
                            closeParen += 1
                        }
                        if closeParen < lineEnd {
                            spans.append(SyntaxHighlightSpan(utf16Range: j..<(closeBracket + 1), kind: .type))
                            spans.append(SyntaxHighlightSpan(utf16Range: (closeBracket + 1)..<(closeParen + 1), kind: .number))
                            j = closeParen + 1
                            continue
                        }
                    }
                }

                j += 1
            }

            i = skipLineBreak(u, at: lineEnd)
        }
        return spans
    }

    private static func isMarkdownThematicBreak(_ u: [UInt16], from start: Int, to end: Int) -> Bool {
        guard start < end else { return false }
        let ch = u[start]
        guard ch == ascii("-") || ch == ascii("*") || ch == ascii("_") else { return false }
        var count = 0
        var k = start
        while k < end {
            if u[k] == ch {
                count += 1
            } else if !isSpaceOrTab(u[k]) {
                return false
            }
            k += 1
        }
        return count >= 3
    }

    private static func scanMarkdownListMarker(_ u: [UInt16], from start: Int, to end: Int) -> Int? {
        guard start < end else { return nil }
        var markerEnd: Int?
        let c = u[start]
        if (c == ascii("-") || c == ascii("*") || c == ascii("+")) && start + 1 < end && isSpaceOrTab(u[start + 1]) {
            markerEnd = start + 2
        } else if isDigit(c) {
            var k = start
            while k < end && isDigit(u[k]) { k += 1 }
            if k + 1 < end && (u[k] == ascii(".") || u[k] == ascii(")")) && isSpaceOrTab(u[k + 1]) {
                markerEnd = k + 2
            }
        }
        guard var pos = markerEnd else { return nil }
        // Optional GFM task marker `[ ] ` / `[x] ` / `[X] `
        if pos + 3 < end &&
            u[pos] == ascii("[") &&
            (u[pos + 1] == ascii(" ") || u[pos + 1] == ascii("x") || u[pos + 1] == ascii("X")) &&
            u[pos + 2] == ascii("]") &&
            isSpaceOrTab(u[pos + 3]) {
            pos += 4
        }
        return pos
    }

    // MARK: - Low-level UTF-16 Helpers

    @inline(__always)
    private static func ascii(_ scalar: UnicodeScalar) -> UInt16 {
        UInt16(scalar.value)
    }

    @inline(__always)
    private static func isSpaceOrTab(_ c: UInt16) -> Bool {
        c == 0x20 || c == 0x09
    }

    @inline(__always)
    private static func isWhitespace(_ c: UInt16) -> Bool {
        c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D
    }

    @inline(__always)
    private static func isDigit(_ c: UInt16) -> Bool {
        c >= 0x30 && c <= 0x39
    }

    @inline(__always)
    private static func isHexDigit(_ c: UInt16) -> Bool {
        isDigit(c) || (c >= 0x41 && c <= 0x46) || (c >= 0x61 && c <= 0x66)
    }

    @inline(__always)
    private static func isIdentStart(_ c: UInt16) -> Bool {
        (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F
    }

    @inline(__always)
    private static func isIdentContinue(_ c: UInt16) -> Bool {
        isIdentStart(c) || isDigit(c)
    }

    private static func isPascalCase(_ u: [UInt16], start: Int, end: Int) -> Bool {
        guard end - start >= 2 else { return false }
        let first = u[start]
        guard first >= 0x41 && first <= 0x5A else { return false }
        for idx in (start + 1)..<end {
            let ch = u[idx]
            if ch >= 0x61 && ch <= 0x7A {
                return true
            }
        }
        return false
    }

    private static func isAtLineLeadingPosition(_ u: [UInt16], index: Int) -> Bool {
        var k = index - 1
        while k >= 0 {
            let ch = u[k]
            if ch == 0x0A || ch == 0x0D { return true }
            if !isSpaceOrTab(ch) { return false }
            k -= 1
        }
        return true
    }

    private static func asciiWord(_ u: [UInt16], start: Int, end: Int) -> String {
        String(decoding: u[start..<end], as: UTF16.self)
    }

    private static func scanToLineEnd(_ u: [UInt16], from start: Int) -> Int {
        var j = start
        while j < u.count && u[j] != 0x0A && u[j] != 0x0D {
            j += 1
        }
        return j
    }

    private static func skipLineBreak(_ u: [UInt16], at index: Int) -> Int {
        guard index < u.count else { return index }
        if u[index] == 0x0D && index + 1 < u.count && u[index + 1] == 0x0A {
            return index + 2
        }
        return index + 1
    }

    private static func scanBlockComment(_ u: [UInt16], from start: Int, nested: Bool) -> Int {
        var j = start + 2
        var depth = 1
        while j < u.count && depth > 0 {
            if nested && u[j] == ascii("/") && j + 1 < u.count && u[j + 1] == ascii("*") {
                depth += 1
                j += 2
                continue
            }
            if u[j] == ascii("*") && j + 1 < u.count && u[j + 1] == ascii("/") {
                depth -= 1
                j += 2
                continue
            }
            j += 1
        }
        return j
    }

    private static func scanQuotedString(_ u: [UInt16], from start: Int, quote: UInt16, allowMultiline: Bool) -> Int {
        var j = start + 1
        while j < u.count {
            let ch = u[j]
            if ch == ascii("\\") && j + 1 < u.count {
                j += 2
                continue
            }
            if ch == quote {
                return j + 1
            }
            if !allowMultiline && (ch == 0x0A || ch == 0x0D) {
                return j
            }
            j += 1
        }
        return j
    }

    private static func scanTripleQuotedString(_ u: [UInt16], from start: Int, quote: UInt16) -> Int {
        var j = start + 3
        while j < u.count {
            if u[j] == ascii("\\") && j + 1 < u.count {
                j += 2
                continue
            }
            if j + 2 < u.count && u[j] == quote && u[j + 1] == quote && u[j + 2] == quote {
                return j + 3
            }
            j += 1
        }
        return j
    }

    private static func scanNumber(_ u: [UInt16], from start: Int) -> Int {
        var j = start
        let n = u.count
        if j + 1 < n && u[j] == ascii("0") && (u[j + 1] == ascii("x") || u[j + 1] == ascii("X")) {
            j += 2
            while j < n && (isHexDigit(u[j]) || u[j] == ascii("_")) { j += 1 }
            return j
        }
        if j + 1 < n && u[j] == ascii("0") && (u[j + 1] == ascii("b") || u[j + 1] == ascii("B") || u[j + 1] == ascii("o") || u[j + 1] == ascii("O")) {
            j += 2
            while j < n && (isDigit(u[j]) || u[j] == ascii("_")) { j += 1 }
            return j
        }
        while j < n && (isDigit(u[j]) || u[j] == ascii("_")) { j += 1 }
        if j + 1 < n && u[j] == ascii(".") && isDigit(u[j + 1]) {
            j += 1
            while j < n && (isDigit(u[j]) || u[j] == ascii("_")) { j += 1 }
        }
        if j < n && (u[j] == ascii("e") || u[j] == ascii("E")) {
            var k = j + 1
            if k < n && (u[k] == ascii("+") || u[k] == ascii("-")) { k += 1 }
            if k < n && isDigit(u[k]) {
                j = k
                while j < n && (isDigit(u[j]) || u[j] == ascii("_")) { j += 1 }
            }
        }
        return j
    }

    // MARK: - Mermaid Scanner

    private static let mermaidKeywords: Set<String> = [
        "flowchart", "graph", "sequencediagram", "classdiagram", "statediagram",
        "statediagram-v2", "erdiagram", "gantt", "pie", "gitgraph", "mindmap",
        "timeline", "journey", "quadrantchart", "sankey-beta", "xychart-beta",
        "architecture-beta", "block-beta", "packet-beta", "kanban", "c4context",
        "c4container", "c4component", "c4dynamic", "c4deployment", "requirementdiagram",
        "subgraph", "end", "participant", "actor", "activate", "deactivate",
        "note", "loop", "alt", "else", "opt", "par", "and", "critical", "break",
        "rect", "autonumber", "box", "create", "destroy", "class", "classdef",
        "style", "linkstyle", "click", "direction", "section", "title", "state",
        "commit", "branch", "checkout", "merge", "cherry-pick", "dateformat",
        "axisformat", "excludes", "includes", "todaymarker", "x-axis", "y-axis",
        "bar", "line", "as", "of", "over", "left", "right", "lr", "rl", "td", "tb", "bt"
    ]

    private static func scanMermaid(_ u: [UInt16]) -> [SyntaxHighlightSpan] {
        var spans: [SyntaxHighlightSpan] = []
        var i = 0
        let n = u.count

        while i < n {
            let c = u[i]

            if isWhitespace(c) {
                i += 1
                continue
            }

            // Directive `%%{ ... }%%` or line comment `%% ...`
            if c == ascii("%") && i + 1 < n && u[i + 1] == ascii("%") {
                if i + 2 < n && u[i + 2] == ascii("{") {
                    var j = i + 3
                    while j + 2 < n {
                        if u[j] == ascii("}") && u[j + 1] == ascii("%") && u[j + 2] == ascii("%") {
                            j += 3
                            break
                        }
                        j += 1
                    }
                    if j + 2 >= n && !(j >= 3 && u[j - 3] == ascii("}") && u[j - 2] == ascii("%") && u[j - 1] == ascii("%")) {
                        j = scanToLineEnd(u, from: i + 2)
                    }
                    spans.append(SyntaxHighlightSpan(utf16Range: i..<j, kind: .attribute))
                    i = j
                    continue
                }
                let end = scanToLineEnd(u, from: i + 2)
                spans.append(SyntaxHighlightSpan(utf16Range: i..<end, kind: .comment))
                i = end
                continue
            }

            // Double-quoted strings
            if c == ascii("\"") {
                let end = scanQuotedString(u, from: i, quote: c, allowMultiline: false)
                spans.append(SyntaxHighlightSpan(utf16Range: i..<end, kind: .string))
                i = end
                continue
            }

            // Numbers (only standalone, not inside identifiers)
            if isDigit(c) && (i == 0 || !isIdentContinue(u[i - 1])) {
                let end = scanNumber(u, from: i)
                spans.append(SyntaxHighlightSpan(utf16Range: i..<end, kind: .number))
                i = end
                continue
            }

            // Keywords (allowing hyphens like `stateDiagram-v2`, `x-axis`, `xychart-beta`)
            if isIdentStart(c) {
                var j = i + 1
                while j < n && (isIdentContinue(u[j]) || u[j] == ascii("-")) {
                    // Stop before arrow operators like `-->`, `---`, `-.-`
                    if u[j] == ascii("-") && j + 1 < n && (u[j + 1] == ascii("-") || u[j + 1] == ascii(">") || u[j + 1] == ascii(".")) {
                        break
                    }
                    j += 1
                }
                while j > i && u[j - 1] == ascii("-") {
                    j -= 1
                }
                let word = asciiWord(u, start: i, end: j).lowercased()
                if mermaidKeywords.contains(word) {
                    spans.append(SyntaxHighlightSpan(utf16Range: i..<j, kind: .keyword))
                }
                i = max(i + 1, j)
                continue
            }

            i += 1
        }

        return spans
    }
}
