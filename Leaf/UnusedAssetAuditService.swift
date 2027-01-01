import AppKit
import Foundation
import LeafCore

enum AssetAuditScope: Equatable, Hashable, Sendable {
    /// Audits the `./assets/` Asset Folder adjacent to `documentURL` against all Markdown
    /// Documents in the same directory plus live in-memory open Document snapshots.
    case documentDirectory(documentURL: URL)
    /// Audits all non-ignored `./assets/` Asset Folders across `rootURL` against all non-ignored
    /// Markdown Documents in the Workspace plus live in-memory open Document snapshots.
    case workspace(rootURL: URL)

    var displayTitle: String {
        switch self {
        case .documentDirectory:
            return "当前文档目录"
        case .workspace:
            return "整个 Workspace"
        }
    }
}

struct OpenDocumentAssetSnapshot: Equatable, Sendable {
    let documentURL: URL
    let markdownText: String
}

struct UnusedAssetCandidate: Identifiable, Equatable, Hashable, Sendable {
    let url: URL
    /// Path relative to the audit root (Document directory in single-document scope,
    /// or Workspace root in Workspace scope).
    let relativePath: String
    let fileSizeBytes: Int64

    var id: URL { url }
    var fileName: String { url.lastPathComponent }
}

struct UnusedAssetAuditReport: Equatable, Sendable {
    let scope: AssetAuditScope
    let scannedDocumentCount: Int
    let scannedAssetFolderCount: Int
    let unusedAssets: [UnusedAssetCandidate]
    let unreadableDocumentURLs: [URL]

    init(
        scope: AssetAuditScope,
        scannedDocumentCount: Int,
        scannedAssetFolderCount: Int,
        unusedAssets: [UnusedAssetCandidate],
        unreadableDocumentURLs: [URL] = []
    ) {
        self.scope = scope
        self.scannedDocumentCount = scannedDocumentCount
        self.scannedAssetFolderCount = scannedAssetFolderCount
        self.unusedAssets = unusedAssets
        self.unreadableDocumentURLs = unreadableDocumentURLs
    }

    var totalReclaimableBytes: Int64 {
        unusedAssets.reduce(0) { $0 + $1.fileSizeBytes }
    }

    var isEmpty: Bool {
        unusedAssets.isEmpty
    }
}

struct AssetTrashFailure: Equatable, Sendable {
    let asset: UnusedAssetCandidate
    let errorDescription: String
}

struct AssetTrashResult: Equatable, Sendable {
    let trashedAssets: [UnusedAssetCandidate]
    let trashedDestinationURLs: [URL: URL]
    let failures: [AssetTrashFailure]

    var trashedCount: Int { trashedAssets.count }

    var reclaimedBytes: Int64 {
        trashedAssets.reduce(0) { $0 + $1.fileSizeBytes }
    }
}

/// High-level application service that audits `./assets/` Asset Folders for unreferenced files
/// and moves confirmed unused files safely to the macOS Trash.
enum UnusedAssetAuditService {
    private static let assetFolderName = "assets"

    static func formatByteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    /// Resolves the default audit scope for a window's active Document and Workspace.
    /// Returns `nil` when the Document is unsaved (no file URL) and no Workspace is open.
    static func resolveDefaultScope(documentURL: URL?, workspaceURL: URL?) -> AssetAuditScope? {
        let canonicalDoc = documentURL.map { WorkspaceDirectoryScanner.canonicalURL($0) }
        let canonicalWorkspace = workspaceURL.map { WorkspaceDirectoryScanner.canonicalURL($0) }

        if let canonicalWorkspace {
            if let canonicalDoc {
                if WorkspaceDirectoryScanner.contains(documentURL: canonicalDoc, in: canonicalWorkspace) {
                    return .workspace(rootURL: canonicalWorkspace)
                }
                return .documentDirectory(documentURL: canonicalDoc)
            }
            return .workspace(rootURL: canonicalWorkspace)
        }

        if let canonicalDoc {
            return .documentDirectory(documentURL: canonicalDoc)
        }
        return nil
    }

    /// Lists all valid audit scopes for the current window state, with the default scope first.
    static func availableScopes(documentURL: URL?, workspaceURL: URL?) -> [AssetAuditScope] {
        guard let primary = resolveDefaultScope(documentURL: documentURL, workspaceURL: workspaceURL) else {
            return []
        }
        var scopes: [AssetAuditScope] = [primary]
        let canonicalDoc = documentURL.map { WorkspaceDirectoryScanner.canonicalURL($0) }
        let canonicalWorkspace = workspaceURL.map { WorkspaceDirectoryScanner.canonicalURL($0) }

        if let canonicalDoc {
            let docScope = AssetAuditScope.documentDirectory(documentURL: canonicalDoc)
            if !scopes.contains(docScope) {
                scopes.append(docScope)
            }
        }
        if let canonicalWorkspace {
            let workspaceScope = AssetAuditScope.workspace(rootURL: canonicalWorkspace)
            if !scopes.contains(workspaceScope) {
                scopes.append(workspaceScope)
            }
        }
        return scopes
    }

    /// Captures live in-memory Markdown text for all currently open saved `LeafDocument`s
    /// (plus an optional standalone `EditorSession`), so unsaved image insertions are protected.
    @MainActor
    static func captureOpenDocumentSnapshots(
        additionalSession: EditorSession? = nil,
        additionalDocumentURL: URL? = nil
    ) -> [OpenDocumentAssetSnapshot] {
        var snapshots: [OpenDocumentAssetSnapshot] = []
        var seenPaths: Set<String> = []

        for document in NSDocumentController.shared.documents {
            guard let leafDoc = document as? LeafDocument,
                  let rawURL = leafDoc.fileURL ?? leafDoc.session.documentURL else {
                continue
            }
            let canonical = WorkspaceDirectoryScanner.canonicalURL(rawURL)
            guard seenPaths.insert(canonical.path).inserted else { continue }
            snapshots.append(
                OpenDocumentAssetSnapshot(
                    documentURL: canonical,
                    markdownText: leafDoc.session.sourceText
                )
            )
        }

        if let additionalSession,
           let rawURL = additionalDocumentURL ?? additionalSession.documentURL {
            let canonical = WorkspaceDirectoryScanner.canonicalURL(rawURL)
            if seenPaths.insert(canonical.path).inserted {
                snapshots.append(
                    OpenDocumentAssetSnapshot(
                        documentURL: canonical,
                        markdownText: additionalSession.sourceText
                    )
                )
            }
        }

        return snapshots
    }

    /// Scans the requested scope off-main-thread-safely and returns all ordinary files inside
    /// discovered `./assets/` Asset Folders that are not referenced by any scanned Markdown Document
    /// or live open Document snapshot.
    static func audit(
        scope: AssetAuditScope,
        openDocuments: [OpenDocumentAssetSnapshot] = []
    ) -> UnusedAssetAuditReport {
        switch scope {
        case .documentDirectory(let documentURL):
            return auditDocumentDirectory(documentURL: documentURL, openDocuments: openDocuments)
        case .workspace(let rootURL):
            return auditWorkspace(rootURL: rootURL, openDocuments: openDocuments)
        }
    }

    /// Moves all specified unused assets to the macOS system Trash via `FileManager.trashItem`.
    /// Never performs irreversible direct deletion (`removeItem`).
    static func trashAssets(_ assets: [UnusedAssetCandidate]) -> AssetTrashResult {
        var trashed: [UnusedAssetCandidate] = []
        var destinations: [URL: URL] = [:]
        var failures: [AssetTrashFailure] = []

        for asset in assets {
            do {
                var resultingURL: NSURL?
                try FileManager.default.trashItem(at: asset.url, resultingItemURL: &resultingURL)
                trashed.append(asset)
                if let destination = resultingURL as URL? {
                    destinations[asset.url] = destination
                }
            } catch {
                failures.append(
                    AssetTrashFailure(
                        asset: asset,
                        errorDescription: error.localizedDescription
                    )
                )
            }
        }

        return AssetTrashResult(
            trashedAssets: trashed,
            trashedDestinationURLs: destinations,
            failures: failures
        )
    }

    // MARK: - Private Audit Implementation

    private struct DiscoveredMarkdownDocument {
        let entryURL: URL
        let canonicalURL: URL
    }

    private struct ReferencedAssetSet {
        private var canonicalPaths: Set<String> = []
        private var resourceIdentifiers: Set<NSObject> = []

        mutating func recordReferences(in markdown: String, relativeTo baseDirectory: URL) {
            let relativePaths = MarkdownImageReferenceExtractor.extractLocalRelativePaths(from: markdown)
            for relativePath in relativePaths {
                let resolved = URL(fileURLWithPath: relativePath, relativeTo: baseDirectory)
                let canonical = WorkspaceDirectoryScanner.canonicalURL(resolved)
                canonicalPaths.insert(canonical.path)
                if let values = try? canonical.resourceValues(forKeys: [.fileResourceIdentifierKey]),
                   let identifier = values.fileResourceIdentifier as? NSObject {
                    resourceIdentifiers.insert(identifier)
                }
            }
        }

        func contains(canonicalURL: URL, resourceIdentifier: NSObject?) -> Bool {
            if canonicalPaths.contains(canonicalURL.path) {
                return true
            }
            if let resourceIdentifier, resourceIdentifiers.contains(resourceIdentifier) {
                return true
            }
            return false
        }
    }

    private static func auditDocumentDirectory(
        documentURL: URL,
        openDocuments: [OpenDocumentAssetSnapshot]
    ) -> UnusedAssetAuditReport {
        let canonicalDoc = WorkspaceDirectoryScanner.canonicalURL(documentURL)
        let baseDirectory = canonicalDoc.deletingLastPathComponent()

        var referenced = ReferencedAssetSet()
        var scannedDocumentPaths: Set<String> = []
        var unreadableDocumentURLs: [URL] = []

        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        if let entries = try? FileManager.default.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) {
            for entry in entries {
                guard let discovered = resolveMarkdownDocumentEntry(entry, keys: keys) else {
                    continue
                }
                guard let text = readMarkdownTextLossy(at: discovered.canonicalURL) else {
                    unreadableDocumentURLs.append(discovered.canonicalURL)
                    continue
                }
                scannedDocumentPaths.insert(discovered.canonicalURL.path)
                recordDocumentReferences(
                    text: text,
                    entryURL: discovered.entryURL,
                    canonicalURL: discovered.canonicalURL,
                    into: &referenced
                )
            }
        }

        for snapshot in openDocuments {
            let canonicalSnapshotDoc = WorkspaceDirectoryScanner.canonicalURL(snapshot.documentURL)
            let snapshotDir = canonicalSnapshotDoc.deletingLastPathComponent()
            if snapshotDir == baseDirectory {
                scannedDocumentPaths.insert(canonicalSnapshotDoc.path)
            }
            referenced.recordReferences(in: snapshot.markdownText, relativeTo: snapshotDir)
        }

        let assetsDir = baseDirectory.appendingPathComponent(assetFolderName, isDirectory: true)
        var assetFolders: [URL] = []
        if isRegularNonSymlinkDirectory(at: assetsDir) {
            assetFolders.append(WorkspaceDirectoryScanner.canonicalURL(assetsDir))
        }

        // If any sibling Markdown Document could not be read at all, avoid reporting false-positive
        // unused assets from its directory because references inside the unreadable Document are unknown.
        let safeAssetFolders = unreadableDocumentURLs.isEmpty ? assetFolders : []

        let unused = collectUnusedAssets(
            in: safeAssetFolders,
            baseRoot: baseDirectory,
            referenced: referenced
        )

        return UnusedAssetAuditReport(
            scope: .documentDirectory(documentURL: canonicalDoc),
            scannedDocumentCount: scannedDocumentPaths.count,
            scannedAssetFolderCount: assetFolders.count,
            unusedAssets: unused,
            unreadableDocumentURLs: unreadableDocumentURLs
        )
    }

    private static func auditWorkspace(
        rootURL: URL,
        openDocuments: [OpenDocumentAssetSnapshot]
    ) -> UnusedAssetAuditReport {
        let canonicalRoot = WorkspaceDirectoryScanner.canonicalURL(rootURL)
        var visitedDirectories: Set<String> = [canonicalRoot.path]
        var markdownDocuments: [DiscoveredMarkdownDocument] = []
        var assetFolders: [URL] = []

        walkWorkspace(
            directoryURL: canonicalRoot,
            relativeSegments: [],
            parentContext: nil,
            inheritedIgnoredRuleOrder: nil,
            visitedDirectories: &visitedDirectories,
            markdownDocuments: &markdownDocuments,
            assetFolders: &assetFolders
        )

        var referenced = ReferencedAssetSet()
        var scannedDocumentPaths: Set<String> = []
        var unreadableDocumentURLs: [URL] = []

        for discovered in markdownDocuments {
            guard let text = readMarkdownTextLossy(at: discovered.canonicalURL) else {
                unreadableDocumentURLs.append(discovered.canonicalURL)
                continue
            }
            scannedDocumentPaths.insert(discovered.canonicalURL.path)
            recordDocumentReferences(
                text: text,
                entryURL: discovered.entryURL,
                canonicalURL: discovered.canonicalURL,
                into: &referenced
            )
        }

        for snapshot in openDocuments {
            let canonicalSnapshotDoc = WorkspaceDirectoryScanner.canonicalURL(snapshot.documentURL)
            if WorkspaceDirectoryScanner.contains(documentURL: canonicalSnapshotDoc, in: canonicalRoot) {
                scannedDocumentPaths.insert(canonicalSnapshotDoc.path)
            }
            referenced.recordReferences(
                in: snapshot.markdownText,
                relativeTo: canonicalSnapshotDoc.deletingLastPathComponent()
            )
        }

        // If any Markdown Document in the Workspace could not be read at all, skip emitting
        // unreferenced candidates because cross-folder references inside the unreadable Document are unknown.
        let safeAssetFolders = unreadableDocumentURLs.isEmpty ? assetFolders : []

        let unused = collectUnusedAssets(
            in: safeAssetFolders,
            baseRoot: canonicalRoot,
            referenced: referenced
        )

        return UnusedAssetAuditReport(
            scope: .workspace(rootURL: canonicalRoot),
            scannedDocumentCount: scannedDocumentPaths.count,
            scannedAssetFolderCount: assetFolders.count,
            unusedAssets: unused,
            unreadableDocumentURLs: unreadableDocumentURLs
        )
    }

    private static func resolveMarkdownDocumentEntry(
        _ entryURL: URL,
        keys: [URLResourceKey]
    ) -> DiscoveredMarkdownDocument? {
        guard WorkspaceDirectoryScanner.isMarkdownDocument(entryURL) else {
            return nil
        }
        let values = try? entryURL.resourceValues(forKeys: Set(keys))
        if values?.isDirectory == true {
            return nil
        }
        let canonical = WorkspaceDirectoryScanner.canonicalURL(entryURL)
        var isTargetDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonical.path, isDirectory: &isTargetDirectory),
              !isTargetDirectory.boolValue else {
            return nil
        }
        return DiscoveredMarkdownDocument(entryURL: entryURL, canonicalURL: canonical)
    }

    private static func readMarkdownTextLossy(at documentURL: URL) -> String? {
        guard let data = try? Data(contentsOf: documentURL) else {
            return nil
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func recordDocumentReferences(
        text: String,
        entryURL: URL,
        canonicalURL: URL,
        into referenced: inout ReferencedAssetSet
    ) {
        let entryDir = WorkspaceDirectoryScanner.canonicalURL(entryURL.deletingLastPathComponent())
        let canonicalDir = canonicalURL.deletingLastPathComponent()
        referenced.recordReferences(in: text, relativeTo: entryDir)
        if canonicalDir != entryDir {
            referenced.recordReferences(in: text, relativeTo: canonicalDir)
        }
    }

    private static func walkWorkspace(
        directoryURL: URL,
        relativeSegments: [String],
        parentContext: WorkspaceScanIgnoreContext?,
        inheritedIgnoredRuleOrder: Int?,
        visitedDirectories: inout Set<String>,
        markdownDocuments: inout [DiscoveredMarkdownDocument],
        assetFolders: inout [URL]
    ) {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return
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

        for entryURL in entries {
            let values = try? entryURL.resourceValues(forKeys: Set(keys))
            let isDirectory = values?.isDirectory ?? false
            let isSymlink = values?.isSymbolicLink ?? false
            let entryName = entryURL.lastPathComponent
            if entryName.hasPrefix(".") {
                continue
            }
            let entrySegments = relativeSegments + [entryName]

            if isDirectory {
                guard !isSymlink else { continue }
                let decision = context.evaluateDirectory(name: entryName, relativeSegments: entrySegments)
                let canonical = WorkspaceDirectoryScanner.canonicalURL(entryURL)
                switch decision {
                case .prune:
                    continue
                case .included:
                    guard visitedDirectories.insert(canonical.path).inserted else { continue }
                    if entryName == assetFolderName {
                        assetFolders.append(canonical)
                        continue
                    }
                    walkWorkspace(
                        directoryURL: canonical,
                        relativeSegments: entrySegments,
                        parentContext: context,
                        inheritedIgnoredRuleOrder: nil,
                        visitedDirectories: &visitedDirectories,
                        markdownDocuments: &markdownDocuments,
                        assetFolders: &assetFolders
                    )
                case .descendWithInheritedIgnore(let ruleOrder):
                    guard visitedDirectories.insert(canonical.path).inserted else { continue }
                    walkWorkspace(
                        directoryURL: canonical,
                        relativeSegments: entrySegments,
                        parentContext: context,
                        inheritedIgnoredRuleOrder: ruleOrder,
                        visitedDirectories: &visitedDirectories,
                        markdownDocuments: &markdownDocuments,
                        assetFolders: &assetFolders
                    )
                }
            } else if let discovered = resolveMarkdownDocumentEntry(entryURL, keys: keys) {
                if context.isFileIgnored(relativeSegments: entrySegments) {
                    continue
                }
                markdownDocuments.append(discovered)
            }
        }
    }

    private static func isRegularNonSymlinkDirectory(at url: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let values = try? url.resourceValues(forKeys: keys) else {
            return false
        }
        return values.isDirectory == true && values.isSymbolicLink != true
    }

    private static func collectUnusedAssets(
        in assetFolders: [URL],
        baseRoot: URL,
        referenced: ReferencedAssetSet
    ) -> [UnusedAssetCandidate] {
        let resourceKeys: [URLResourceKey] = [
            .isRegularFileKey,
            .isDirectoryKey,
            .isSymbolicLinkKey,
            .isHiddenKey,
            .fileSizeKey,
            .fileResourceIdentifierKey,
        ]
        let canonicalBaseRoot = WorkspaceDirectoryScanner.canonicalURL(baseRoot)
        let rootPrefix = canonicalBaseRoot.path.hasSuffix("/")
            ? canonicalBaseRoot.path
            : canonicalBaseRoot.path + "/"

        var candidates: [UnusedAssetCandidate] = []
        var seenAssetPaths: Set<String> = []

        for folderURL in assetFolders {
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: folderURL,
                includingPropertiesForKeys: resourceKeys,
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for entry in entries {
                let name = entry.lastPathComponent
                if name.hasPrefix(".") {
                    continue
                }
                let values = try? entry.resourceValues(forKeys: Set(resourceKeys))
                guard values?.isRegularFile == true,
                      values?.isDirectory != true,
                      values?.isSymbolicLink != true,
                      values?.isHidden != true else {
                    continue
                }

                let canonical = WorkspaceDirectoryScanner.canonicalURL(entry)
                guard seenAssetPaths.insert(canonical.path).inserted else { continue }
                let resourceID = values?.fileResourceIdentifier as? NSObject

                if referenced.contains(canonicalURL: canonical, resourceIdentifier: resourceID) {
                    continue
                }

                let relativePath: String
                if canonical.path.hasPrefix(rootPrefix) {
                    relativePath = String(canonical.path.dropFirst(rootPrefix.count))
                } else {
                    relativePath = "\(assetFolderName)/\(name)"
                }

                let size = Int64(values?.fileSize ?? 0)
                candidates.append(
                    UnusedAssetCandidate(
                        url: canonical,
                        relativePath: relativePath,
                        fileSizeBytes: size
                    )
                )
            }
        }

        candidates.sort { lhs, rhs in
            lhs.relativePath.localizedStandardCompare(rhs.relativePath) == .orderedAscending
        }
        return candidates
    }
}
