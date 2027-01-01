import AppKit
import CoreServices
import Foundation
import Observation

/// A filtered file-system node inside a Leaf Workspace (either a folder containing Markdown
/// Documents or a single local Markdown Document).
struct WorkspaceNode: Identifiable, Equatable, Hashable, Sendable {
    enum Kind: Equatable, Hashable, Sendable {
        case folder(children: [WorkspaceNode])
        case document
    }

    let url: URL
    let name: String
    let kind: Kind

    var id: URL { url }

    var isFolder: Bool {
        if case .folder = kind { return true }
        return false
    }

    var children: [WorkspaceNode] {
        if case .folder(let children) = kind { return children }
        return []
    }
}

/// Scans a local folder into a sorted, Markdown-only tree while skipping hidden entries,
/// symlink directory cycles, and directories that contain no Markdown Documents (such as `./assets/`).
enum WorkspaceDirectoryScanner {
    static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mkdn", "mdwn"]

    static func canonicalURL(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    static func isMarkdownDocument(_ url: URL) -> Bool {
        markdownExtensions.contains(url.pathExtension.lowercased())
    }

    static func isExistingMarkdownFile(_ url: URL) -> Bool {
        guard url.isFileURL, isMarkdownDocument(url) else { return false }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return false
        }
        return !isDir.boolValue
    }

    static func contains(documentURL: URL, in workspaceURL: URL) -> Bool {
        let docPath = canonicalURL(documentURL).path
        var rootPath = canonicalURL(workspaceURL).path
        if !rootPath.hasSuffix("/") {
            rootPath += "/"
        }
        return docPath.hasPrefix(rootPath)
    }

    static func scan(rootURL: URL) -> [WorkspaceNode] {
        let canonicalRoot = canonicalURL(rootURL)
        var visitedDirectories: Set<String> = [canonicalRoot.path]
        return scanDirectory(
            canonicalRoot,
            relativeSegments: [],
            parentContext: nil,
            inheritedIgnoredRuleOrder: nil,
            visitedDirectories: &visitedDirectories
        )
    }

    private static func scanDirectory(
        _ directoryURL: URL,
        relativeSegments: [String],
        parentContext: WorkspaceScanIgnoreContext?,
        inheritedIgnoredRuleOrder: Int?,
        visitedDirectories: inout Set<String>
    ) -> [WorkspaceNode] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }

        let context: WorkspaceScanIgnoreContext
        if let parentContext {
            context = parentContext.entering(
                directoryURL: directoryURL,
                relativeSegments: relativeSegments,
                entries: entries,
                inheritedIgnoredRuleOrder: inheritedIgnoredRuleOrder
            )
        } else {
            context = WorkspaceScanIgnoreContext.root(at: directoryURL, entries: entries)
        }

        var folders: [WorkspaceNode] = []
        var documents: [WorkspaceNode] = []

        for entryURL in entries {
            let values = try? entryURL.resourceValues(forKeys: Set(keys))
            let isDirectory = values?.isDirectory ?? false
            let isSymlink = values?.isSymbolicLink ?? false
            let entryName = entryURL.lastPathComponent
            let entrySegments = relativeSegments + [entryName]

            if isDirectory {
                guard !isSymlink else { continue }
                let decision = context.evaluateDirectory(name: entryName, relativeSegments: entrySegments)
                let childInheritedIgnoreOrder: Int?
                switch decision {
                case .prune:
                    continue
                case .included:
                    childInheritedIgnoreOrder = nil
                case .descendWithInheritedIgnore(let ruleOrder):
                    childInheritedIgnoreOrder = ruleOrder
                }

                let canonical = canonicalURL(entryURL)
                guard visitedDirectories.insert(canonical.path).inserted else { continue }
                let children = scanDirectory(
                    canonical,
                    relativeSegments: entrySegments,
                    parentContext: context,
                    inheritedIgnoredRuleOrder: childInheritedIgnoreOrder,
                    visitedDirectories: &visitedDirectories
                )
                guard !children.isEmpty else { continue }
                folders.append(
                    WorkspaceNode(
                        url: canonical,
                        name: canonical.lastPathComponent,
                        kind: .folder(children: children)
                    )
                )
            } else if isMarkdownDocument(entryURL) {
                if context.isFileIgnored(relativeSegments: entrySegments) {
                    continue
                }
                let canonical = canonicalURL(entryURL)
                documents.append(
                    WorkspaceNode(
                        url: canonical,
                        name: canonical.lastPathComponent,
                        kind: .document
                    )
                )
            }
        }

        folders.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        documents.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return folders + documents
    }
}

enum MarkdownFileDrop {
    static func extractMarkdownFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        guard let objects = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] else {
            return []
        }
        var seen: Set<String> = []
        var result: [URL] = []
        for url in objects where WorkspaceDirectoryScanner.isExistingMarkdownFile(url) {
            let canonical = WorkspaceDirectoryScanner.canonicalURL(url)
            if seen.insert(canonical.path).inserted {
                result.append(canonical)
            }
        }
        return result
    }

    static func containsMarkdownFile(_ pasteboard: NSPasteboard) -> Bool {
        !extractMarkdownFileURLs(from: pasteboard).isEmpty
    }
}

/// Recursively watches a Workspace directory tree via macOS FSEvents so Markdown document and
/// folder additions, deletions, and renames at any depth trigger an off-main-thread refresh.
final class WorkspaceDirectoryWatcher: @unchecked Sendable {
    private final class CallbackBox: @unchecked Sendable {
        let rootPath: String
        let realRootPath: String
        let handler: @Sendable () -> Void
        private let ignoreEvaluator: WorkspacePathIgnoreEvaluator

        init(rootPath: String, handler: @escaping @Sendable () -> Void) {
            self.rootPath = rootPath
            self.realRootPath = Self.resolveRealPath(rootPath)
            self.handler = handler
            self.ignoreEvaluator = WorkspacePathIgnoreEvaluator(
                rootURL: URL(fileURLWithPath: self.realRootPath, isDirectory: true)
            )
        }

        private static func resolveRealPath(_ path: String) -> String {
            if let resolved = realpath(path, nil) {
                defer { free(resolved) }
                return String(cString: resolved)
            }
            return path
        }

        private func relativePath(for rawPath: String) -> String? {
            for candidateRoot in [realRootPath, rootPath] {
                if rawPath == candidateRoot {
                    return ""
                }
                if candidateRoot == "/", rawPath.hasPrefix("/") {
                    return String(rawPath.dropFirst())
                }
                let prefix = candidateRoot.hasSuffix("/") ? candidateRoot : candidateRoot + "/"
                if rawPath.hasPrefix(prefix) {
                    return String(rawPath.dropFirst(prefix.count))
                }
            }
            return nil
        }

        func shouldTriggerRefresh(for paths: [String], flags: UnsafePointer<FSEventStreamEventFlags>) -> Bool {
            let rescanFlags = FSEventStreamEventFlags(
                kFSEventStreamEventFlagMustScanSubDirs
                    | kFSEventStreamEventFlagRootChanged
                    | kFSEventStreamEventFlagMount
                    | kFSEventStreamEventFlagUnmount
            )
            let dirFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)
            let fileFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile)
            let dirStructuralChangeFlags = FSEventStreamEventFlags(
                kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemRemoved
            )

            var shouldRefresh = false
            var invalidatedCache = false

            for (idx, rawPath) in paths.enumerated() {
                let eventFlag = flags[idx]
                if (eventFlag & rescanFlags) != 0 {
                    ignoreEvaluator.invalidateCache()
                    return true
                }
                if (eventFlag & FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)) != 0 {
                    continue
                }

                guard let relativePath = relativePath(for: rawPath), !relativePath.isEmpty else {
                    // Events outside the watched root or metadata updates on the root directory
                    // itself do not require a rescan unless `rescanFlags` above was set.
                    continue
                }

                let components = relativePath.split(separator: "/").map(String.init)
                guard !components.isEmpty else { continue }

                // `.gitignore` and `.git/info/exclude` changes invalidate cached ignore rules
                // and trigger an immediate Workspace refresh.
                if ignoreEvaluator.isRelevantIgnoreRuleFile(relativeComponents: components) {
                    ignoreEvaluator.invalidateCache()
                    invalidatedCache = true
                    shouldRefresh = true
                    continue
                }

                // Project marker additions/removals inside non-pruned directories invalidate
                // build-directory gating even when the marker itself matches `.gitignore`.
                if ignoreEvaluator.isRelevantProjectMarker(relativeComponents: components) {
                    ignoreEvaluator.invalidateCache()
                    invalidatedCache = true
                    shouldRefresh = true
                    continue
                }

                // If a previous event in this batch already triggered a refresh and invalidated
                // the cache, remaining events cannot change the outcome.
                if shouldRefresh && invalidatedCache {
                    continue
                }

                // Ignore events inside hidden subdirectories (e.g. `.git/`, `.DS_Store`).
                if components.contains(where: { $0.hasPrefix(".") }) {
                    continue
                }

                let hasDirFlag = (eventFlag & dirFlag) != 0
                let hasFileFlag = (eventFlag & fileFlag) != 0
                let resolvedIsDirectory: Bool? = {
                    if hasDirFlag != hasFileFlag {
                        return hasDirFlag
                    }
                    var isDirObj: ObjCBool = false
                    if FileManager.default.fileExists(atPath: rawPath, isDirectory: &isDirObj) {
                        return isDirObj.boolValue
                    }
                    return nil
                }()

                let isDirStructuralEvent = (eventFlag & dirStructuralChangeFlags) != 0

                if let isDir = resolvedIsDirectory {
                    if isDir {
                        let decision = ignoreEvaluator.evaluateDirectory(relativeComponents: components)
                        if decision == .included || (decision != .prune && isDirStructuralEvent) {
                            shouldRefresh = true
                        }
                    } else if !ignoreEvaluator.isFileIgnored(relativeComponents: components),
                              WorkspaceDirectoryScanner.isMarkdownDocument(URL(fileURLWithPath: rawPath)) {
                        shouldRefresh = true
                    }
                    continue
                }

                // Deleted item with ambiguous flags: evaluate both directory and file possibilities.
                let dirDecision = ignoreEvaluator.evaluateDirectory(relativeComponents: components)
                let fileIgnored = ignoreEvaluator.isFileIgnored(relativeComponents: components)
                let dirTriggers = dirDecision == .included || (dirDecision != .prune && isDirStructuralEvent)
                if !dirTriggers && fileIgnored {
                    continue
                }
                if hasDirFlag && dirTriggers {
                    shouldRefresh = true
                    continue
                }
                if !fileIgnored && WorkspaceDirectoryScanner.isMarkdownDocument(URL(fileURLWithPath: rawPath)) {
                    shouldRefresh = true
                    continue
                }
                if !hasDirFlag && !hasFileFlag {
                    // Conservative fallback when item type flags are completely absent.
                    shouldRefresh = true
                }
            }
            return shouldRefresh
        }
    }

    private let queue: DispatchQueue
    private let stateLock = NSLock()
    private var stream: FSEventStreamRef?
    private var watchedPath: String?

    init(queue: DispatchQueue = DispatchQueue(label: "app.leaf.workspace-directory-watcher", qos: .utility)) {
        self.queue = queue
    }

    func watch(rootURL: URL?, onChange: @escaping @Sendable () -> Void) {
        let targetPath = rootURL.map { WorkspaceDirectoryScanner.canonicalURL($0).path }
        // Include changes made during the initial scan, even if the utility queue
        // doesn't start the stream until after the scan has finished.
        let since = FSEventsGetCurrentEventId()
        queue.async { [weak self] in
            guard let self else { return }
            let existing = self.readState()
            if existing.watchedPath == targetPath && existing.stream != nil {
                return
            }
            self.stopOnQueue()
            guard let targetPath else { return }

            let box = CallbackBox(rootPath: targetPath, handler: onChange)
            let unmanaged = Unmanaged.passRetained(box)

            var context = FSEventStreamContext(
                version: 0,
                info: unmanaged.toOpaque(),
                retain: { info in
                    guard let info else { return nil }
                    _ = Unmanaged<CallbackBox>.fromOpaque(info).retain()
                    return info
                },
                release: { info in
                    guard let info else { return }
                    Unmanaged<CallbackBox>.fromOpaque(info).release()
                },
                copyDescription: nil
            )

            let pathsToWatch = [targetPath] as CFArray
            let flags = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagUseCFTypes
                    | kFSEventStreamCreateFlagFileEvents
                    | kFSEventStreamCreateFlagNoDefer
            )

            let callback: FSEventStreamCallback = { _, clientCallBackInfo, numEvents, eventPaths, eventFlags, _ in
                guard let info = clientCallBackInfo, numEvents > 0 else { return }
                let callbackBox = Unmanaged<CallbackBox>.fromOpaque(info).takeUnretainedValue()
                let cfArray = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
                let count = min(numEvents, CFArrayGetCount(cfArray))
                var paths: [String] = []
                paths.reserveCapacity(count)
                for idx in 0..<count {
                    if let rawPtr = CFArrayGetValueAtIndex(cfArray, idx) {
                        let cfStr = Unmanaged<CFString>.fromOpaque(rawPtr).takeUnretainedValue()
                        paths.append(cfStr as String)
                    }
                }
                if callbackBox.shouldTriggerRefresh(for: paths, flags: eventFlags) {
                    callbackBox.handler()
                }
            }

            guard let newStream = FSEventStreamCreate(
                kCFAllocatorDefault,
                callback,
                &context,
                pathsToWatch,
                since,
                0.08,
                flags
            ) else {
                unmanaged.release()
                return
            }

            // FSEventStreamCreate retained `box` via context.retain; balance our initial passRetained.
            unmanaged.release()

            FSEventStreamSetDispatchQueue(newStream, self.queue)
            if FSEventStreamStart(newStream) {
                self.writeState(stream: newStream, watchedPath: targetPath)
            } else {
                FSEventStreamInvalidate(newStream)
                FSEventStreamRelease(newStream)
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopOnQueue()
        }
    }

    private func stopOnQueue() {
        let activeStream = takeStream()
        if let activeStream {
            FSEventStreamStop(activeStream)
            FSEventStreamInvalidate(activeStream)
            FSEventStreamRelease(activeStream)
        }
    }

    private func readState() -> (stream: FSEventStreamRef?, watchedPath: String?) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (stream, watchedPath)
    }

    private func writeState(stream: FSEventStreamRef?, watchedPath: String?) {
        stateLock.lock()
        defer { stateLock.unlock() }
        self.stream = stream
        self.watchedPath = watchedPath
    }

    private func takeStream() -> FSEventStreamRef? {
        stateLock.lock()
        defer { stateLock.unlock() }
        let active = stream
        stream = nil
        watchedPath = nil
        return active
    }

    deinit {
        if let activeStream = takeStream() {
            queue.async {
                FSEventStreamStop(activeStream)
                FSEventStreamInvalidate(activeStream)
                FSEventStreamRelease(activeStream)
            }
        }
    }
}

/// Observable store for a Workspace's filtered Markdown directory tree, expanded folder state,
/// and live filesystem monitoring.
@MainActor
@Observable
final class WorkspaceTreeStore {
    private(set) var rootURL: URL?
    private(set) var nodes: [WorkspaceNode] = []
    var expandedFolderURLs: Set<URL> = []

    @ObservationIgnored
    private let watcher = WorkspaceDirectoryWatcher()
    @ObservationIgnored
    private var pendingRefreshTask: Task<Void, Never>?
    @ObservationIgnored
    private var scanGeneration: UInt64 = 0

    init(rootURL: URL? = nil) {
        if let rootURL {
            setRootURL(rootURL)
        }
    }

    deinit {
        pendingRefreshTask?.cancel()
        watcher.stop()
    }

    var workspaceName: String {
        rootURL?.lastPathComponent ?? ""
    }

    func setRootURL(_ url: URL?, preserveExpandedFolders: Set<URL>? = nil) {
        let canonical = url.map { WorkspaceDirectoryScanner.canonicalURL($0) }
        if rootURL != canonical {
            rootURL = canonical
            expandedFolderURLs = Set((preserveExpandedFolders ?? []).map { WorkspaceDirectoryScanner.canonicalURL($0) })
        } else if let preserveExpandedFolders {
            expandedFolderURLs = Set(preserveExpandedFolders.map { WorkspaceDirectoryScanner.canonicalURL($0) })
        }

        if let canonical {
            watcher.watch(rootURL: canonical) { [weak self] in
                Task { @MainActor [weak self] in
                    self?.scheduleRefresh()
                }
            }
        } else {
            stopWatching()
        }
        refreshNow()
    }

    func stopWatching() {
        pendingRefreshTask?.cancel()
        pendingRefreshTask = nil
        watcher.stop()
    }

    func refreshNow() {
        scanGeneration &+= 1
        guard let rootURL else {
            nodes = []
            expandedFolderURLs = []
            return
        }
        let scanned = WorkspaceDirectoryScanner.scan(rootURL: rootURL)
        applyScannedNodes(scanned)
    }

    func toggleFolderExpanded(_ folderURL: URL) {
        let canonical = WorkspaceDirectoryScanner.canonicalURL(folderURL)
        if expandedFolderURLs.contains(canonical) {
            expandedFolderURLs.remove(canonical)
        } else {
            expandedFolderURLs.insert(canonical)
        }
    }

    func isFolderExpanded(_ folderURL: URL) -> Bool {
        expandedFolderURLs.contains(WorkspaceDirectoryScanner.canonicalURL(folderURL))
    }

    func expandAncestors(of documentURL: URL) {
        guard let rootURL else { return }
        let canonicalRoot = WorkspaceDirectoryScanner.canonicalURL(rootURL)
        let canonicalDoc = WorkspaceDirectoryScanner.canonicalURL(documentURL)
        guard WorkspaceDirectoryScanner.contains(documentURL: canonicalDoc, in: canonicalRoot) else {
            return
        }
        let validFolders = collectFolderURLs(in: nodes)
        var current = canonicalDoc.deletingLastPathComponent()
        while current.path.count > canonicalRoot.path.count {
            if validFolders.contains(current) {
                expandedFolderURLs.insert(current)
            }
            let parent = current.deletingLastPathComponent()
            if parent == current { break }
            current = parent
        }
    }

    private func scheduleRefresh() {
        pendingRefreshTask?.cancel()
        guard let targetRoot = rootURL else { return }
        scanGeneration &+= 1
        let expectedGeneration = scanGeneration

        pendingRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            let scanned = await Task.detached(priority: .utility) {
                WorkspaceDirectoryScanner.scan(rootURL: targetRoot)
            }.value
            guard !Task.isCancelled, let self, self.scanGeneration == expectedGeneration else { return }
            self.applyScannedNodes(scanned)
        }
    }

    private func applyScannedNodes(_ scanned: [WorkspaceNode]) {
        let validFolders = collectFolderURLs(in: scanned)
        expandedFolderURLs = expandedFolderURLs.intersection(validFolders)
        if nodes != scanned {
            nodes = scanned
        }
    }

    private func collectFolderURLs(in nodes: [WorkspaceNode]) -> Set<URL> {
        var result: Set<URL> = []
        for node in nodes {
            if case .folder(let children) = node.kind {
                result.insert(node.url)
                result.formUnion(collectFolderURLs(in: children))
            }
        }
        return result
    }
}

/// Snapshot of Workspace + sidebar UI state carried across Documents opened within the same Workspace.
struct WorkspacePresentationState: Equatable, Sendable {
    var rootURL: URL
    var isSidebarVisible: Bool
    var activeTab: SidebarTab
    var expandedFolderURLs: Set<URL>
}

/// Shared coordinator that propagates active Workspace presentation state when opening Documents
/// within the same Workspace.
@MainActor
final class WorkspaceCoordinator {
    static let shared = WorkspaceCoordinator()

    var activePresentation: WorkspacePresentationState?

    var activeWorkspaceURL: URL? {
        activePresentation?.rootURL
    }

    func reset() {
        activePresentation = nil
    }
}
