import Foundation

/// A parsed `.gitignore` or `.git/info/exclude` rule scoped to a directory relative to the Workspace root.
struct GitIgnoreRule: Sendable, Equatable {
    let baseDirSegments: [String]
    let patternSegments: [String]
    let isNegated: Bool
    let isDirectoryOnly: Bool
    let isAnchored: Bool
    let order: Int

    func matches(pathSegments: [String], isDirectory: Bool) -> Bool {
        if isDirectoryOnly && !isDirectory {
            return false
        }
        guard pathSegments.count > baseDirSegments.count,
              pathSegments.starts(with: baseDirSegments) else {
            return false
        }
        let relativeSegments = Array(pathSegments[baseDirSegments.count...])
        if !isAnchored {
            guard let pattern = patternSegments.first, let leaf = relativeSegments.last else {
                return false
            }
            return WorkspaceIgnoreMatcher.matchSegment(pattern: pattern, text: leaf)
        }
        return WorkspaceIgnoreMatcher.matchPathSegments(patternSegments, against: relativeSegments)
    }

    /// Returns true if this rule could possibly match any strict descendant of `directorySegments`.
    /// Used to decide whether an ignored directory can be pruned without reading its contents.
    func canMatchDescendant(of directorySegments: [String]) -> Bool {
        guard directorySegments.starts(with: baseDirSegments) else {
            return false
        }
        if !isAnchored {
            return true
        }
        let relDir = Array(directorySegments[baseDirSegments.count...])
        return WorkspaceIgnoreMatcher.canPatternMatchDescendant(patternSegments, of: relDir)
    }
}

/// Immutable ignore evaluation state for a directory inside a Workspace.
/// Shared by both top-down scanning (`WorkspaceDirectoryScanner`) and path-based FSEvents filtering
/// (`WorkspacePathIgnoreEvaluator`).
struct WorkspaceScanIgnoreContext: Sendable {
    enum DirectoryDecision: Equatable {
        case included
        case descendWithInheritedIgnore(ruleOrder: Int)
        case prune
    }

    let rules: [GitIgnoreRule]
    let nextOrder: Int
    let hasProjectMarkerInAncestors: Bool
    let inheritedIgnoredRuleOrder: Int?

    static func root(at rootURL: URL, entries: [URL]) -> WorkspaceScanIgnoreContext {
        let parsed = WorkspaceIgnoreMatcher.loadRootRules(at: rootURL)
        let hasMarker = entries.contains { WorkspaceIgnoreMatcher.isProjectMarkerName($0.lastPathComponent) }
        return WorkspaceScanIgnoreContext(
            rules: parsed,
            nextOrder: parsed.count,
            hasProjectMarkerInAncestors: hasMarker,
            inheritedIgnoredRuleOrder: nil
        )
    }

    func entering(
        directoryURL: URL,
        relativeSegments: [String],
        entries: [URL],
        inheritedIgnoredRuleOrder: Int?
    ) -> WorkspaceScanIgnoreContext {
        var combinedRules = rules
        var order = nextOrder

        let localRules = WorkspaceIgnoreMatcher.loadDirectoryGitIgnoreRules(
            at: directoryURL,
            baseDirSegments: relativeSegments,
            startingOrder: order
        )
        if !localRules.isEmpty {
            combinedRules.append(contentsOf: localRules)
            order += localRules.count
        }

        let hasMarker = hasProjectMarkerInAncestors
            || entries.contains { WorkspaceIgnoreMatcher.isProjectMarkerName($0.lastPathComponent) }
        return WorkspaceScanIgnoreContext(
            rules: combinedRules,
            nextOrder: order,
            hasProjectMarkerInAncestors: hasMarker,
            inheritedIgnoredRuleOrder: inheritedIgnoredRuleOrder
        )
    }

    func evaluateDirectory(name: String, relativeSegments: [String]) -> DirectoryDecision {
        if WorkspaceIgnoreMatcher.isBuiltInIgnoredDirectory(
            name: name,
            hasProjectMarkerInAncestors: hasProjectMarkerInAncestors
        ) {
            return .prune
        }

        var ignoredOrder = inheritedIgnoredRuleOrder
        let minOrder = inheritedIgnoredRuleOrder ?? -1
        for rule in rules where rule.order > minOrder {
            if rule.matches(pathSegments: relativeSegments, isDirectory: true) {
                ignoredOrder = rule.isNegated ? nil : rule.order
            }
        }

        guard let activeIgnoreOrder = ignoredOrder else {
            return .included
        }

        let hasPotentialNegation = rules.contains { rule in
            rule.isNegated
                && rule.order > activeIgnoreOrder
                && rule.canMatchDescendant(of: relativeSegments)
        }
        return hasPotentialNegation
            ? .descendWithInheritedIgnore(ruleOrder: activeIgnoreOrder)
            : .prune
    }

    func isFileIgnored(relativeSegments: [String]) -> Bool {
        var ignored = inheritedIgnoredRuleOrder != nil
        let minOrder = inheritedIgnoredRuleOrder ?? -1
        for rule in rules where rule.order > minOrder {
            if rule.matches(pathSegments: relativeSegments, isDirectory: false) {
                ignored = !rule.isNegated
            }
        }
        return ignored
    }
}

/// Stateful, lazily cached ignore evaluator for path-based FSEvents filtering.
/// Not thread-safe on its own; intended to run on a single serial watcher queue.
final class WorkspacePathIgnoreEvaluator {
    private enum AncestorState {
        case pruned
        case active(WorkspaceScanIgnoreContext)
    }

    private let rootURL: URL
    private var rulesCache: [[String]: [GitIgnoreRule]] = [:]
    private var directProjectMarkerCache: [[String]: Bool] = [:]

    init(rootURL: URL) {
        self.rootURL = rootURL
    }

    func invalidateCache() {
        rulesCache.removeAll()
        directProjectMarkerCache.removeAll()
    }

    /// Returns true if `relativeComponents` refers to `.git/info/exclude` or a `.gitignore`
    /// inside a non-ignored directory of the Workspace.
    func isRelevantIgnoreRuleFile(relativeComponents: [String]) -> Bool {
        if relativeComponents == [".git", "info", "exclude"] {
            return true
        }
        guard relativeComponents.last == ".gitignore" else {
            return false
        }
        let parent = Array(relativeComponents.dropLast())
        if parent.isEmpty {
            return true
        }
        if parent.contains(where: { $0.hasPrefix(".") }) {
            return false
        }
        switch evaluateAncestors(for: parent) {
        case .pruned:
            return false
        case .active:
            return true
        }
    }

    /// Returns true if a project marker file/bundle at `relativeComponents` sits inside a non-pruned
    /// directory (even if the marker itself is matched by `.gitignore`), so marker caches stay in sync.
    func isRelevantProjectMarker(relativeComponents: [String]) -> Bool {
        guard let leaf = relativeComponents.last,
              WorkspaceIgnoreMatcher.isProjectMarkerName(leaf),
              !relativeComponents.contains(where: { $0.hasPrefix(".") }) else {
            return false
        }
        let parent = Array(relativeComponents.dropLast())
        if case .pruned = evaluateAncestors(for: parent) {
            return false
        }
        return true
    }

    /// Evaluates a directory path for FSEvents filtering.
    /// Returns `.prune` if any ancestor or the directory itself is hidden/ignored without possible `!`
    /// negation descendants, `.descendWithInheritedIgnore` if the directory is ignored yet could hold
    /// `!`-negated visible documents, or `.included` if not ignored.
    func evaluateDirectory(relativeComponents: [String]) -> WorkspaceScanIgnoreContext.DirectoryDecision {
        guard let leaf = relativeComponents.last else { return .included }
        if relativeComponents.contains(where: { $0.hasPrefix(".") }) {
            return .prune
        }
        let parent = Array(relativeComponents.dropLast())
        switch evaluateAncestors(for: parent) {
        case .pruned:
            return .prune
        case .active(let context):
            return context.evaluateDirectory(name: leaf, relativeSegments: relativeComponents)
        }
    }

    /// Returns true if a file path should be ignored by hidden, built-in, or `.gitignore` rules.
    func isFileIgnored(relativeComponents: [String]) -> Bool {
        guard !relativeComponents.isEmpty else { return false }
        if relativeComponents.contains(where: { $0.hasPrefix(".") }) {
            return true
        }
        let parent = Array(relativeComponents.dropLast())
        switch evaluateAncestors(for: parent) {
        case .pruned:
            return true
        case .active(let context):
            return context.isFileIgnored(relativeSegments: relativeComponents)
        }
    }

    private func evaluateAncestors(for parentSegments: [String]) -> AncestorState {
        let rootRules = reindexedRules(for: [], startingOrder: 0)
        var context = WorkspaceScanIgnoreContext(
            rules: rootRules,
            nextOrder: rootRules.count,
            hasProjectMarkerInAncestors: hasDirectProjectMarker(for: []),
            inheritedIgnoredRuleOrder: nil
        )

        for index in 0..<parentSegments.count {
            let name = parentSegments[index]
            if name.hasPrefix(".") {
                return .pruned
            }
            let prefix = Array(parentSegments[0...index])
            let decision = context.evaluateDirectory(name: name, relativeSegments: prefix)
            let nextInheritedIgnoreOrder: Int?
            switch decision {
            case .prune:
                return .pruned
            case .included:
                nextInheritedIgnoreOrder = nil
            case .descendWithInheritedIgnore(let ruleOrder):
                nextInheritedIgnoreOrder = ruleOrder
            }

            var combinedRules = context.rules
            var nextOrder = context.nextOrder
            let localRules = reindexedRules(for: prefix, startingOrder: nextOrder)
            if !localRules.isEmpty {
                combinedRules.append(contentsOf: localRules)
                nextOrder += localRules.count
            }
            let hasMarker = context.hasProjectMarkerInAncestors || hasDirectProjectMarker(for: prefix)
            context = WorkspaceScanIgnoreContext(
                rules: combinedRules,
                nextOrder: nextOrder,
                hasProjectMarkerInAncestors: hasMarker,
                inheritedIgnoredRuleOrder: nextInheritedIgnoreOrder
            )
        }

        return .active(context)
    }

    private func directoryURL(for relativeSegments: [String]) -> URL {
        var url = rootURL
        for segment in relativeSegments {
            url.appendPathComponent(segment, isDirectory: true)
        }
        return url
    }

    private func reindexedRules(for relativeSegments: [String], startingOrder: Int) -> [GitIgnoreRule] {
        let baseRules: [GitIgnoreRule]
        if let cached = rulesCache[relativeSegments] {
            baseRules = cached
        } else {
            let dirURL = directoryURL(for: relativeSegments)
            if relativeSegments.isEmpty {
                baseRules = WorkspaceIgnoreMatcher.loadRootRules(at: dirURL)
            } else {
                baseRules = WorkspaceIgnoreMatcher.loadDirectoryGitIgnoreRules(
                    at: dirURL,
                    baseDirSegments: relativeSegments,
                    startingOrder: 0
                )
            }
            rulesCache[relativeSegments] = baseRules
        }
        guard startingOrder != 0, !baseRules.isEmpty else {
            return baseRules
        }
        return baseRules.map { rule in
            GitIgnoreRule(
                baseDirSegments: rule.baseDirSegments,
                patternSegments: rule.patternSegments,
                isNegated: rule.isNegated,
                isDirectoryOnly: rule.isDirectoryOnly,
                isAnchored: rule.isAnchored,
                order: rule.order + startingOrder
            )
        }
    }

    private func hasDirectProjectMarker(for relativeSegments: [String]) -> Bool {
        if let cached = directProjectMarkerCache[relativeSegments] {
            return cached
        }
        let dirURL = directoryURL(for: relativeSegments)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dirURL.path)) ?? []
        let hasMarker = names.contains { WorkspaceIgnoreMatcher.isProjectMarkerName($0) }
        directProjectMarkerCache[relativeSegments] = hasMarker
        return hasMarker
    }
}

/// Foundation-only ignore rules for Workspace directory scanning and FSEvents filtering.
enum WorkspaceIgnoreMatcher {
    /// Non-hidden dependency and cache directories skipped unconditionally in every Workspace.
    static let alwaysIgnoredDirectoryNames: Set<String> = [
        "node_modules",
        "Pods",
        "Carthage",
        "__pycache__",
        "DerivedData",
    ]

    /// Generic build/output/vendor directories skipped when the directory's parent or an ancestor
    /// within the Workspace contains a recognizable project marker file.
    static let projectBuildDirectoryNames: Set<String> = [
        "target",
        "build",
        "dist",
        "out",
        "vendor",
        "venv",
    ]

    /// Common project/build manifest filenames indicating a code repository or subproject.
    static let projectMarkerFileNames: Set<String> = [
        "Package.swift",
        "Cargo.toml",
        "package.json",
        "pyproject.toml",
        "setup.py",
        "requirements.txt",
        "go.mod",
        "Makefile",
        "CMakeLists.txt",
        "pom.xml",
        "build.gradle",
        "build.gradle.kts",
        "Podfile",
        "Gemfile",
        "composer.json",
    ]

    static let projectMarkerExtensions: Set<String> = [
        "xcodeproj",
        "xcworkspace",
    ]

    static func isProjectMarkerName(_ name: String) -> Bool {
        if projectMarkerFileNames.contains(name) {
            return true
        }
        let ext = (name as NSString).pathExtension.lowercased()
        return !ext.isEmpty && projectMarkerExtensions.contains(ext)
    }

    static func isBuiltInIgnoredDirectory(name: String, hasProjectMarkerInAncestors: Bool) -> Bool {
        if alwaysIgnoredDirectoryNames.contains(name) {
            return true
        }
        if hasProjectMarkerInAncestors && projectBuildDirectoryNames.contains(name) {
            return true
        }
        return false
    }

    static func loadRootRules(at rootURL: URL) -> [GitIgnoreRule] {
        var rules: [GitIgnoreRule] = []
        var order = 0

        let excludeURL = rootURL
            .appendingPathComponent(".git", isDirectory: true)
            .appendingPathComponent("info", isDirectory: true)
            .appendingPathComponent("exclude", isDirectory: false)
        if let excludeContent = try? String(contentsOf: excludeURL, encoding: .utf8) {
            let parsed = parseGitIgnore(
                contents: excludeContent,
                baseDirSegments: [],
                startingOrder: order
            )
            rules.append(contentsOf: parsed)
            order += parsed.count
        }

        let rootRules = loadDirectoryGitIgnoreRules(
            at: rootURL,
            baseDirSegments: [],
            startingOrder: order
        )
        rules.append(contentsOf: rootRules)
        return rules
    }

    static func loadDirectoryGitIgnoreRules(
        at directoryURL: URL,
        baseDirSegments: [String],
        startingOrder: Int
    ) -> [GitIgnoreRule] {
        let gitIgnoreURL = directoryURL.appendingPathComponent(".gitignore", isDirectory: false)
        guard let gitIgnoreContent = try? String(contentsOf: gitIgnoreURL, encoding: .utf8) else {
            return []
        }
        return parseGitIgnore(
            contents: gitIgnoreContent,
            baseDirSegments: baseDirSegments,
            startingOrder: startingOrder
        )
    }

    static func parseGitIgnore(
        contents: String,
        baseDirSegments: [String],
        startingOrder: Int = 0
    ) -> [GitIgnoreRule] {
        let normalized = contents
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        var result: [GitIgnoreRule] = []
        var nextOrder = startingOrder

        for rawLine in lines {
            var chars = Array(rawLine)

            // Strip unescaped trailing spaces.
            var end = chars.count
            while end > 0 && chars[end - 1] == " " {
                var backslashes = 0
                var cursor = end - 2
                while cursor >= 0 && chars[cursor] == "\\" {
                    backslashes += 1
                    cursor -= 1
                }
                if backslashes.isMultiple(of: 2) {
                    end -= 1
                } else {
                    break
                }
            }
            if end < chars.count {
                chars.removeLast(chars.count - end)
            }

            if chars.isEmpty {
                continue
            }
            // Comment line (unescaped leading `#`).
            if chars[0] == "#" {
                continue
            }

            var isNegated = false
            if chars[0] == "!" {
                isNegated = true
                chars.removeFirst()
                if chars.isEmpty {
                    continue
                }
            }

            var isDirectoryOnly = false
            if chars.last == "/" {
                isDirectoryOnly = true
                chars.removeLast()
                if chars.isEmpty {
                    continue
                }
            }

            let isAnchored = chars.contains("/")
            if chars.first == "/" {
                chars.removeFirst()
                if chars.isEmpty {
                    continue
                }
            }

            let pattern = String(chars)
            let segments = pattern.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard !segments.isEmpty else { continue }

            result.append(
                GitIgnoreRule(
                    baseDirSegments: baseDirSegments,
                    patternSegments: segments,
                    isNegated: isNegated,
                    isDirectoryOnly: isDirectoryOnly,
                    isAnchored: isAnchored,
                    order: nextOrder
                )
            )
            nextOrder += 1
        }
        return result
    }

    static func matchPathSegments(_ pattern: [String], against path: [String]) -> Bool {
        let pCount = pattern.count
        let sCount = path.count
        var dp = Array(repeating: Array(repeating: false, count: sCount + 1), count: pCount + 1)
        dp[pCount][sCount] = true

        for p in stride(from: pCount - 1, through: 0, by: -1) {
            let patSeg = pattern[p]
            if patSeg == "**" {
                if p == pCount - 1 {
                    // Trailing `/**` matches one or more path segments inside the directory.
                    for s in 0..<sCount {
                        dp[p][s] = true
                    }
                } else {
                    // Leading `**/` or middle `/**/` matches zero or more path segments.
                    for s in stride(from: sCount, through: 0, by: -1) {
                        dp[p][s] = dp[p + 1][s] || (s < sCount && dp[p][s + 1])
                    }
                }
            } else {
                for s in stride(from: sCount - 1, through: 0, by: -1) {
                    if dp[p + 1][s + 1] && matchSegment(pattern: patSeg, text: path[s]) {
                        dp[p][s] = true
                    }
                }
            }
        }
        return dp[0][0]
    }

    static func canPatternMatchDescendant(_ pattern: [String], of directorySegments: [String]) -> Bool {
        let pCount = pattern.count
        let dCount = directorySegments.count
        var dp = Array(repeating: Array(repeating: false, count: dCount + 1), count: pCount + 1)

        // Once all of `directorySegments` is matched, any remaining pattern segment can match a descendant suffix.
        for p in 0..<pCount {
            dp[p][dCount] = true
        }

        for p in stride(from: pCount - 1, through: 0, by: -1) {
            let patSeg = pattern[p]
            if patSeg == "**" {
                // `**` can consume any remaining directory prefix plus descendant segments.
                for d in 0..<dCount {
                    dp[p][d] = true
                }
            } else {
                for d in stride(from: dCount - 1, through: 0, by: -1) {
                    if dp[p + 1][d + 1] && matchSegment(pattern: patSeg, text: directorySegments[d]) {
                        dp[p][d] = true
                    }
                }
            }
        }
        return dp[0][0]
    }

    private enum GlobToken {
        case literal(Character)
        case anySingle
        case anySequence
        case charClass(negated: Bool, ranges: [(Character, Character)], singles: Set<Character>)

        func matches(_ ch: Character) -> Bool {
            switch self {
            case .literal(let expected):
                return ch == expected
            case .anySingle:
                return true
            case .anySequence:
                return true
            case .charClass(let negated, let ranges, let singles):
                let matched = singles.contains(ch)
                    || ranges.contains(where: { ch >= $0.0 && ch <= $0.1 })
                return negated ? !matched : matched
            }
        }
    }

    private static func tokenizeSegment(_ pattern: String) -> [GlobToken] {
        let chars = Array(pattern)
        var tokens: [GlobToken] = []
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            switch ch {
            case "\\":
                if i + 1 < chars.count {
                    tokens.append(.literal(chars[i + 1]))
                    i += 2
                } else {
                    tokens.append(.literal("\\"))
                    i += 1
                }
            case "*":
                if case .anySequence = tokens.last {
                    // Collapse consecutive `*` within a single path segment.
                } else {
                    tokens.append(.anySequence)
                }
                i += 1
            case "?":
                tokens.append(.anySingle)
                i += 1
            case "[":
                if let (token, nextIndex) = parseCharacterClass(chars, from: i) {
                    tokens.append(token)
                    i = nextIndex
                } else {
                    tokens.append(.literal("["))
                    i += 1
                }
            default:
                tokens.append(.literal(ch))
                i += 1
            }
        }
        return tokens
    }

    private static func parseCharacterClass(_ chars: [Character], from start: Int) -> (GlobToken, Int)? {
        var i = start + 1
        guard i < chars.count else { return nil }

        var negated = false
        if chars[i] == "!" || chars[i] == "^" {
            negated = true
            i += 1
        }

        func consumeChar() -> Character {
            if chars[i] == "\\" && i + 1 < chars.count {
                let escaped = chars[i + 1]
                i += 2
                return escaped
            }
            let literal = chars[i]
            i += 1
            return literal
        }

        var ranges: [(Character, Character)] = []
        var singles: Set<Character> = []
        var isFirstItem = true

        while i < chars.count {
            if chars[i] == "]" && !isFirstItem {
                return (.charClass(negated: negated, ranges: ranges, singles: singles), i + 1)
            }
            isFirstItem = false

            let itemChar = consumeChar()
            if i + 1 < chars.count && chars[i] == "-" && chars[i + 1] != "]" {
                i += 1 // consume `-`
                let endChar = consumeChar()
                if itemChar <= endChar {
                    ranges.append((itemChar, endChar))
                }
            } else {
                singles.insert(itemChar)
            }
        }
        return nil
    }

    static func matchSegment(pattern: String, text: String) -> Bool {
        let tokens = tokenizeSegment(pattern)
        let chars = Array(text)
        let tCount = tokens.count
        let cCount = chars.count

        var dp = Array(repeating: Array(repeating: false, count: cCount + 1), count: tCount + 1)
        dp[tCount][cCount] = true

        for t in stride(from: tCount - 1, through: 0, by: -1) {
            if case .anySequence = tokens[t] {
                for c in stride(from: cCount, through: 0, by: -1) {
                    dp[t][c] = dp[t + 1][c] || (c < cCount && dp[t][c + 1])
                }
            } else {
                for c in stride(from: cCount - 1, through: 0, by: -1) {
                    if dp[t + 1][c + 1] && tokens[t].matches(chars[c]) {
                        dp[t][c] = true
                    }
                }
            }
        }
        return dp[0][0]
    }
}
