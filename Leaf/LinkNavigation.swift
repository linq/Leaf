import Foundation

/// Resolved local Markdown navigation target carrying the file URL, optional single-decoded
/// heading fragment (for heading anchor positioning), and the raw destination text for diagnostics.
struct LocalMarkdownLinkTarget: Equatable, Sendable {
    let url: URL
    let fragment: String?
    let rawDestination: String
}

/// Classified navigation target parsed from a raw Markdown link destination.
enum LinkNavigationTarget: Equatable, Sendable {
    /// A fragment targeting the current document (e.g. `#intro` or lone `#`).
    /// `fragment` is decoded once and is `nil` when empty (lone `#`).
    case currentDocument(fragment: String?)

    /// A local Markdown Document on disk, with an optional single-decoded heading fragment.
    case localMarkdown(LocalMarkdownLinkTarget)

    /// A relative local Markdown path that cannot be resolved because the source Document is untitled.
    case requiresSavedDocument(rawDestination: String)

    /// A local Markdown target whose path or `file:` URL syntax is invalid.
    case invalidLocalMarkdown(rawDestination: String)

    /// An external URL (`https://`, `mailto:`, bare domain like `leaf.app`) or non-Markdown local attachment.
    case external(URL)

    var resolvedURL: URL? {
        switch self {
        case .localMarkdown(let target):
            return target.url
        case .external(let url):
            return url
        case .currentDocument, .requiresSavedDocument, .invalidLocalMarkdown:
            return nil
        }
    }

    var isNavigable: Bool {
        switch self {
        case .currentDocument:
            // Current-document heading anchor navigation is implemented in ticket #02.
            return false
        case .localMarkdown, .requiresSavedDocument, .invalidLocalMarkdown, .external:
            return true
        }
    }

    static func resolve(from raw: String, relativeTo documentURL: URL? = nil) -> LinkNavigationTarget? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. Explicit URL scheme (RFC 3986): `https://guide.md` stays external; `file:` checks Markdown extension.
        if let (scheme, remainder) = extractExplicitScheme(from: trimmed) {
            if scheme == "file" {
                return resolveExplicitFileScheme(remainder: remainder, rawDestination: trimmed)
            }
            guard !trimmed.contains(where: \.isWhitespace),
                  let url = URL(string: trimmed) else {
                return nil
            }
            return .external(url)
        }

        // 2. Fragment-only destination targets the current Document (never treated as web or missing file).
        if trimmed.hasPrefix("#") {
            let decoded = singlePercentDecode(String(trimmed.dropFirst()))
            return .currentDocument(fragment: decoded.isEmpty ? nil : decoded)
        }

        // 3. Split on the first unescaped `#`, then single-decode path and fragment separately.
        let (rawPathPart, rawFragmentPart) = splitRawPathAndFragment(trimmed)
        let decodedPath = singlePercentDecode(rawPathPart)
        let decodedFragment = decodeFragment(rawFragmentPart)

        // 4. Local Markdown filenames and paths always take precedence over bare-domain fallback.
        if isMarkdownPath(decodedPath) {
            if decodedPath.contains("\0") || decodedPath.hasSuffix("/") {
                return .invalidLocalMarkdown(rawDestination: trimmed)
            }
            if decodedPath.hasPrefix("/") {
                return .localMarkdown(LocalMarkdownLinkTarget(
                    url: URL(fileURLWithPath: decodedPath).standardizedFileURL,
                    fragment: decodedFragment,
                    rawDestination: trimmed
                ))
            }
            if let baseDir = documentURL?.deletingLastPathComponent() {
                return .localMarkdown(LocalMarkdownLinkTarget(
                    url: URL(fileURLWithPath: decodedPath, relativeTo: baseDir).standardizedFileURL,
                    fragment: decodedFragment,
                    rawDestination: trimmed
                ))
            }
            return .requiresSavedDocument(rawDestination: trimmed)
        }

        // 5. Non-Markdown destinations preserve existing whitespace and attachment semantics.
        guard !trimmed.contains(where: \.isWhitespace) else {
            return nil
        }

        if decodedPath.hasPrefix("/") {
            return .external(URL(fileURLWithPath: decodedPath).standardizedFileURL)
        }
        if decodedPath.hasPrefix("./") || decodedPath.hasPrefix("../") {
            guard let baseDir = documentURL?.deletingLastPathComponent() else { return nil }
            return .external(URL(fileURLWithPath: decodedPath, relativeTo: baseDir).standardizedFileURL)
        }

        // 6. Bare domains like `leaf.app` or `docs.example.com/guide` preserve existing web behavior.
        let hostPart = trimmed
            .split(whereSeparator: { $0 == "/" || $0 == "?" || $0 == "#" })
            .first
            .map(String.init) ?? ""
        let looksLikeDomain = hostPart.contains(".")
            && !hostPart.hasPrefix(".")
            && !hostPart.hasSuffix(".")
            && hostPart.split(separator: ".").allSatisfy { label in
                !label.isEmpty && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            }
        if looksLikeDomain, let url = URL(string: "https://\(trimmed)") {
            return .external(url)
        }

        // 7. Fallback for sibling local non-Markdown attachments when the Document has a URL.
        if let baseDir = documentURL?.deletingLastPathComponent() {
            return .external(URL(fileURLWithPath: decodedPath, relativeTo: baseDir).standardizedFileURL)
        }
        return nil
    }

    private static func resolveExplicitFileScheme(
        remainder: Substring,
        rawDestination: String
    ) -> LinkNavigationTarget? {
        let (rawPathAndAuthority, rawFragmentPart) = splitRawPathAndFragment(String(remainder))
        let decodedFragment = decodeFragment(rawFragmentPart)

        let rawPath: String
        if rawPathAndAuthority.hasPrefix("///") {
            rawPath = String(rawPathAndAuthority.dropFirst(2))
        } else if rawPathAndAuthority.lowercased().hasPrefix("//localhost/") {
            rawPath = String(rawPathAndAuthority.dropFirst("//localhost".count))
        } else if rawPathAndAuthority.hasPrefix("/"), !rawPathAndAuthority.hasPrefix("//") {
            rawPath = rawPathAndAuthority
        } else {
            let decodedAuthorityPath = singlePercentDecode(rawPathAndAuthority)
            if decodedAuthorityPath.isEmpty || decodedAuthorityPath == "//" || isMarkdownPath(decodedAuthorityPath) {
                return .invalidLocalMarkdown(rawDestination: rawDestination)
            }
            guard !rawDestination.contains(where: \.isWhitespace),
                  let url = URL(string: rawDestination) else {
                return nil
            }
            return .external(url)
        }

        let decodedPath = singlePercentDecode(rawPath)
        if decodedPath.isEmpty || decodedPath == "/" || decodedPath.contains("\0") || decodedPath.hasSuffix("/") {
            return .invalidLocalMarkdown(rawDestination: rawDestination)
        }

        let fileURL = URL(fileURLWithPath: decodedPath).standardizedFileURL
        if isMarkdownPath(decodedPath) {
            return .localMarkdown(LocalMarkdownLinkTarget(
                url: fileURL,
                fragment: decodedFragment,
                rawDestination: rawDestination
            ))
        }
        return .external(fileURL)
    }

    private static func extractExplicitScheme(from input: String) -> (scheme: String, remainder: Substring)? {
        for index in input.indices {
            let ch = input[index]
            if ch == ":" {
                guard index > input.startIndex else { return nil }
                let candidate = input[..<index]
                guard isValidScheme(candidate) else { return nil }
                return (String(candidate).lowercased(), input[input.index(after: index)...])
            }
            if ch == "/" || ch == "?" || ch == "#" {
                return nil
            }
        }
        return nil
    }

    private static func isValidScheme(_ candidate: Substring) -> Bool {
        guard let first = candidate.unicodeScalars.first,
              (first >= "A" && first <= "Z") || (first >= "a" && first <= "z") else {
            return false
        }
        return candidate.unicodeScalars.dropFirst().allSatisfy { scalar in
            (scalar >= "A" && scalar <= "Z")
                || (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "+"
                || scalar == "-"
                || scalar == "."
        }
    }

    private static func splitRawPathAndFragment(_ input: String) -> (path: String, fragment: String?) {
        guard let hashIndex = input.firstIndex(of: "#") else {
            return (input, nil)
        }
        let path = String(input[..<hashIndex])
        let fragment = String(input[input.index(after: hashIndex)...])
        return (path, fragment)
    }

    private static func decodeFragment(_ rawFragment: String?) -> String? {
        guard let rawFragment else { return nil }
        let decoded = singlePercentDecode(rawFragment)
        return decoded.isEmpty ? nil : decoded
    }

    private static func isMarkdownPath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        let normalized = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard !normalized.isEmpty else { return false }
        return WorkspaceDirectoryScanner.isMarkdownDocument(URL(fileURLWithPath: normalized))
    }

    /// Performs a single pass of percent-decoding over UTF-8 bytes so `%2520` becomes `%20`
    /// (never double-decoded) and stray literal `%` characters remain intact.
    static func singlePercentDecode(_ input: String) -> String {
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

/// User-facing failure reasons when navigating a Markdown link inside Leaf.
enum LinkNavigationError: LocalizedError, Equatable, Sendable {
    case requiresSavedDocument(destination: String)
    case invalidPath(destination: String)
    case documentNotFound(url: URL)
    case permissionDenied(url: URL)
    case unreadableDocument(url: URL, underlyingDescription: String)

    var title: String {
        switch self {
        case .requiresSavedDocument:
            return "请先保存当前文档"
        case .invalidPath:
            return "无效的文档路径"
        case .documentNotFound:
            return "找不到目标文档"
        case .permissionDenied:
            return "无权读取目标文档"
        case .unreadableDocument:
            return "无法打开目标文档"
        }
    }

    var message: String {
        switch self {
        case .requiresSavedDocument(let destination):
            return "当前文档尚未保存，无法解析相对路径“\(destination)”。请先保存文档后再打开。"
        case .invalidPath(let destination):
            return "“\(destination)”不是有效的本地 Markdown 文档路径。"
        case .documentNotFound(let url):
            return "找不到文档“\(url.lastPathComponent)”（\(url.path)）。"
        case .permissionDenied(let url):
            return "没有权限读取“\(url.lastPathComponent)”（\(url.path)）。"
        case .unreadableDocument(let url, let underlyingDescription):
            return "无法打开“\(url.lastPathComponent)”：\(underlyingDescription)"
        }
    }

    var errorDescription: String? { message }
}
