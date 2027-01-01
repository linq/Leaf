import AppKit
import Foundation
import LeafCore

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
        case .currentDocument(let fragment):
            return fragment != nil
        case .localMarkdown, .requiresSavedDocument, .invalidLocalMarkdown, .external:
            return true
        }
    }

    static func resolve(from raw: String, relativeTo documentURL: URL? = nil) -> LinkNavigationTarget? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. Explicit URL scheme (RFC 3986): `https://guide.md` stays external; `file:` checks Markdown extension.
        if let (scheme, remainder) = LinkDestinationSyntax.extractExplicitScheme(from: trimmed) {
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
        let (rawAuthorityPathAndQuery, rawFragmentPart) = splitRawPathAndFragment(String(remainder))
        let rawAuthorityAndPath: String
        if let queryIndex = rawAuthorityPathAndQuery.firstIndex(of: "?") {
            rawAuthorityAndPath = String(rawAuthorityPathAndQuery[..<queryIndex])
        } else {
            rawAuthorityAndPath = rawAuthorityPathAndQuery
        }
        guard !rawAuthorityAndPath.isEmpty, rawAuthorityAndPath != "//" else {
            return nil
        }
        let decodedFragment = decodeFragment(rawFragmentPart)

        let rawPath: String?
        if rawAuthorityAndPath.hasPrefix("///") {
            rawPath = String(rawAuthorityAndPath.dropFirst(2))
        } else if rawAuthorityAndPath.lowercased().hasPrefix("//localhost/") {
            rawPath = String(rawAuthorityAndPath.dropFirst("//localhost".count))
        } else if rawAuthorityAndPath.hasPrefix("/"), !rawAuthorityAndPath.hasPrefix("//") {
            rawPath = rawAuthorityAndPath
        } else {
            rawPath = nil
        }

        if let rawPath {
            let decodedPath = singlePercentDecode(rawPath)
            if isMarkdownPath(decodedPath) {
                if decodedPath.contains("\0") || decodedPath.hasSuffix("/") {
                    return .invalidLocalMarkdown(rawDestination: rawDestination)
                }
                let fileURL = URL(fileURLWithPath: decodedPath).standardizedFileURL
                return .localMarkdown(LocalMarkdownLinkTarget(
                    url: fileURL,
                    fragment: decodedFragment,
                    rawDestination: rawDestination
                ))
            }
        } else {
            let decodedAuthorityPath = singlePercentDecode(rawAuthorityAndPath)
            if isMarkdownPath(decodedAuthorityPath) {
                return .invalidLocalMarkdown(rawDestination: rawDestination)
            }
        }

        guard !rawDestination.contains(where: \.isWhitespace) else {
            return nil
        }
        if rawDestination.contains("\\#") {
            let escapedPathPart = rawAuthorityPathAndQuery.replacingOccurrences(of: "#", with: "%23")
            let rebuilt: String
            if let rawFragmentPart {
                rebuilt = "file:\(escapedPathPart)#\(rawFragmentPart)"
            } else {
                rebuilt = "file:\(escapedPathPart)"
            }
            guard let url = URL(string: rebuilt) else { return nil }
            return .external(url)
        }
        guard let url = URL(string: rawDestination) else {
            return nil
        }
        return .external(url)
    }

    private static func splitRawPathAndFragment(_ input: String) -> (path: String, fragment: String?) {
        var path = ""
        path.reserveCapacity(input.count)
        var i = input.startIndex

        while i < input.endIndex {
            if input[i] == "\\" {
                var j = i
                var slashCount = 0
                while j < input.endIndex, input[j] == "\\" {
                    slashCount += 1
                    j = input.index(after: j)
                }
                if j < input.endIndex, input[j] == "#" {
                    path.append(contentsOf: repeatElement("\\", count: slashCount / 2))
                    if slashCount % 2 == 1 {
                        // Odd number of backslashes escapes `#` as a literal path character.
                        path.append("#")
                        i = input.index(after: j)
                    } else {
                        // Even number of backslashes leaves `#` unescaped as the fragment delimiter.
                        let fragment = String(input[input.index(after: j)...])
                        return (path, fragment)
                    }
                } else {
                    path.append(contentsOf: repeatElement("\\", count: slashCount))
                    i = j
                }
            } else if input[i] == "#" {
                let fragment = String(input[input.index(after: i)...])
                return (path, fragment)
            } else {
                path.append(input[i])
                i = input.index(after: i)
            }
        }
        return (path, nil)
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
        HeadingAnchor.singlePercentDecode(input)
    }
}

/// Identifies a single user-initiated navigation request across Leaf windows.
struct LinkNavigationToken: Equatable, Hashable, Sendable {
    let rawValue: UInt64
}

/// Tracks the latest user-initiated navigation across windows so delayed async
/// document-open completions cannot steal focus or jump away from a newer target.
@MainActor
final class LinkNavigationCoordinator {
    static let shared = LinkNavigationCoordinator()

    private struct PendingNavigation {
        let targetDocumentURL: URL?
        weak var sourceController: LeafWindowController?
        weak var initialSelectedTabWindow: NSWindow?
        let requiresLiveSourceController: Bool
        var tabGroupObservation: NSKeyValueObservation?
    }

    private(set) var latestToken = LinkNavigationToken(rawValue: 0)
    private var pendingNavigation: PendingNavigation?

    var activeTargetDocumentURL: URL? {
        pendingNavigation?.targetDocumentURL
    }

    @discardableResult
    func beginNavigation(
        targetDocumentURL: URL? = nil,
        sourceController: LeafWindowController? = nil
    ) -> LinkNavigationToken {
        pendingNavigation = nil
        latestToken = LinkNavigationToken(rawValue: latestToken.rawValue &+ 1)

        let initialSelectedTab = sourceController?.window?.tabGroup?.selectedWindow
        var observation: NSKeyValueObservation?
        if let sourceWindow = sourceController?.window,
           let tabGroup = sourceWindow.tabGroup {
            let expectedToken = latestToken
            observation = tabGroup.observe(\.selectedWindow, options: [.new]) { [weak self, weak sourceWindow, weak initialSelectedTab] _, change in
                let newlySelected = change.newValue ?? nil
                let handleChange: @MainActor () -> Void = { [weak self, weak sourceWindow, weak initialSelectedTab] in
                    guard let self,
                          self.latestToken == expectedToken,
                          let sourceWindow,
                          let newlySelected,
                          newlySelected !== sourceWindow,
                          newlySelected !== initialSelectedTab else {
                        return
                    }
                    self.invalidateNavigation()
                }
                if Thread.isMainThread {
                    MainActor.assumeIsolated(handleChange)
                } else {
                    Task { @MainActor in
                        handleChange()
                    }
                }
            }
        }

        pendingNavigation = PendingNavigation(
            targetDocumentURL: targetDocumentURL,
            sourceController: sourceController,
            initialSelectedTabWindow: initialSelectedTab,
            requiresLiveSourceController: sourceController != nil,
            tabGroupObservation: observation
        )

        return latestToken
    }

    func isCurrent(_ token: LinkNavigationToken) -> Bool {
        guard token == latestToken else { return false }
        if let pending = pendingNavigation, pending.requiresLiveSourceController {
            guard let source = pending.sourceController, !source.isTornDown else {
                invalidateNavigation()
                return false
            }
            if let sourceWindow = source.window,
               let selectedTab = sourceWindow.tabGroup?.selectedWindow,
               selectedTab !== sourceWindow,
               selectedTab !== pending.initialSelectedTabWindow {
                invalidateNavigation()
                return false
            }
        }
        return true
    }

    func completeNavigation(_ token: LinkNavigationToken) {
        guard token == latestToken else { return }
        pendingNavigation = nil
    }

    func invalidateNavigation() {
        pendingNavigation = nil
        latestToken = LinkNavigationToken(rawValue: latestToken.rawValue &+ 1)
    }

    func invalidateNavigations(from sourceController: LeafWindowController) {
        guard pendingNavigation?.sourceController === sourceController else { return }
        invalidateNavigation()
    }

    func handleDocumentWindowActivated(_ controller: LeafWindowController) {
        guard let pending = pendingNavigation,
              pending.requiresLiveSourceController,
              pending.sourceController !== controller else {
            return
        }
        invalidateNavigation()
    }
}

/// User-facing failure reasons when navigating a Markdown link inside Leaf.
enum LinkNavigationError: LocalizedError, Equatable, Sendable {
    case requiresSavedDocument(destination: String)
    case invalidPath(destination: String)
    case documentNotFound(url: URL)
    case permissionDenied(url: URL)
    case unreadableDocument(url: URL, underlyingDescription: String)
    case headingNotFound(fragment: String, documentURL: URL?)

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
        case .headingNotFound:
            return "找不到目标标题"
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
        case .headingNotFound(let fragment, let documentURL):
            if let documentURL {
                return "在“\(documentURL.lastPathComponent)”中找不到标题“#\(fragment)”。"
            }
            return "在当前文档中找不到标题“#\(fragment)”。"
        }
    }

    var errorDescription: String? { message }
}
