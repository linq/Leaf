import AppKit
import Foundation
import XCTest
@testable import Leaf
import LeafCore

@MainActor
final class WorkspaceIgnoreAndWatcherTests: XCTestCase {
    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func increment() {
            lock.lock()
            value += 1
            lock.unlock()
        }

        func get() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private var tempDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LeafWorkspaceIgnoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        WorkspaceCoordinator.shared.reset()
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        try super.tearDownWithError()
    }

    private func writeFile(_ relativePath: String, in root: URL, content: String = "# Doc\n") throws -> URL {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func collectRelativePaths(in nodes: [WorkspaceNode], relativeTo root: URL) -> [String] {
        let canonicalRoot = WorkspaceDirectoryScanner.canonicalURL(root).path
        let prefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        var result: [String] = []
        for node in nodes {
            let path = node.url.path.hasPrefix(prefix)
                ? String(node.url.path.dropFirst(prefix.count))
                : node.url.path
            switch node.kind {
            case .document:
                result.append(path)
            case .folder(let children):
                result.append(contentsOf: collectRelativePaths(in: children, relativeTo: root))
            }
        }
        return result.sorted()
    }

    func testBuiltInDependencyAndProjectBuildDirectoriesAreFilteredWhilePlainNotesKeepBuildAndOut() throws {
        // 1. Plain notes Workspace: always-ignored dependency/cache dirs are skipped,
        //    but plain folders named `build/` and `out/` remain visible because no project marker exists.
        let notesWorkspace = tempDirectory.appendingPathComponent("PlainNotes", isDirectory: true)
        _ = try writeFile("README.md", in: notesWorkspace)
        _ = try writeFile("build/roadmap.md", in: notesWorkspace)
        _ = try writeFile("out/draft.md", in: notesWorkspace)
        _ = try writeFile("node_modules/pkg/README.md", in: notesWorkspace)
        _ = try writeFile("Pods/SomePod/README.md", in: notesWorkspace)
        _ = try writeFile("Carthage/Checkouts/Lib/README.md", in: notesWorkspace)
        _ = try writeFile("__pycache__/notes.md", in: notesWorkspace)
        _ = try writeFile("DerivedData/App/README.md", in: notesWorkspace)

        let notesStore = WorkspaceTreeStore(rootURL: notesWorkspace)
        defer { notesStore.stopWatching() }
        XCTAssertEqual(
            collectRelativePaths(in: notesStore.nodes, relativeTo: notesWorkspace),
            ["README.md", "build/roadmap.md", "out/draft.md"]
        )

        // 2. Code repository Workspace with project marker at root:
        //    generic build directories (`target`, `build`, `dist`, `out`, `vendor`, `venv`) are all skipped.
        let repoWorkspace = tempDirectory.appendingPathComponent("CodeRepo", isDirectory: true)
        _ = try writeFile("Cargo.toml", in: repoWorkspace, content: "[package]\nname = \"demo\"\n")
        _ = try writeFile("README.md", in: repoWorkspace)
        _ = try writeFile("docs/guide.md", in: repoWorkspace)
        _ = try writeFile("target/debug/doc.md", in: repoWorkspace)
        _ = try writeFile("build/output.md", in: repoWorkspace)
        _ = try writeFile("dist/release.md", in: repoWorkspace)
        _ = try writeFile("out/report.md", in: repoWorkspace)
        _ = try writeFile("vendor/thirdparty/README.md", in: repoWorkspace)
        _ = try writeFile("venv/lib/README.md", in: repoWorkspace)
        _ = try writeFile("nested/build/artifact.md", in: repoWorkspace)

        let repoStore = WorkspaceTreeStore(rootURL: repoWorkspace)
        defer { repoStore.stopWatching() }
        XCTAssertEqual(
            collectRelativePaths(in: repoStore.nodes, relativeTo: repoWorkspace),
            ["README.md", "docs/guide.md"]
        )

        // 3. Mixed Workspace: plain `notes/build/` stays visible while subproject `subapp/` with `package.json`
        //    filters its own `dist/` and `xcodeapp/` with `Demo.xcodeproj/` filters its `build/`.
        let mixedWorkspace = tempDirectory.appendingPathComponent("MixedWorkspace", isDirectory: true)
        _ = try writeFile("notes/build/journal.md", in: mixedWorkspace)
        _ = try writeFile("subapp/package.json", in: mixedWorkspace, content: "{}\n")
        _ = try writeFile("subapp/README.md", in: mixedWorkspace)
        _ = try writeFile("subapp/dist/bundle.md", in: mixedWorkspace)
        try FileManager.default.createDirectory(
            at: mixedWorkspace.appendingPathComponent("xcodeapp/Demo.xcodeproj", isDirectory: true),
            withIntermediateDirectories: true
        )
        _ = try writeFile("xcodeapp/README.md", in: mixedWorkspace)
        _ = try writeFile("xcodeapp/build/gen.md", in: mixedWorkspace)

        let mixedStore = WorkspaceTreeStore(rootURL: mixedWorkspace)
        defer { mixedStore.stopWatching() }
        XCTAssertEqual(
            collectRelativePaths(in: mixedStore.nodes, relativeTo: mixedWorkspace),
            ["notes/build/journal.md", "subapp/README.md", "xcodeapp/README.md"]
        )
    }

    func testGitIgnoreAndExcludeRulesSupportSyntaxLayeredPrecedenceNegationAndExpandedFolderCleanup() throws {
        let workspace = tempDirectory.appendingPathComponent("GitIgnoreWorkspace", isDirectory: true)

        // .git/info/exclude (lowest priority): excludes local.md and exclude-overridden.md
        _ = try writeFile(
            ".git/info/exclude",
            in: workspace,
            content: """
            local.md
            exclude-overridden.md
            """
        )

        // Root .gitignore
        _ = try writeFile(
            ".gitignore",
            in: workspace,
            content: """
            # Comment line should be ignored
            !exclude-overridden.md
            \\#literal-hash.md
            \\!literal-bang.md
            trailing-space.md   
            escaped-space\\ .md
            /anchored.md
            guides/*.md
            note?.md
            **/generated.md
            docs/**/draft.md
            tmp/**
            dir-only.md/
            *.draft.md
            wip/*
            !wip/keep.md
            ignored-dir/
            !ignored-dir/important.md
            pruned-dir/
            """
        )

        // Nested .gitignore inside `docs/` overrides root `*.draft.md` and adds local rule `secret.md`
        _ = try writeFile(
            "docs/.gitignore",
            in: workspace,
            content: """
            !release.draft.md
            secret.md
            """
        )

        // Files that SHOULD be excluded
        _ = try writeFile("local.md", in: workspace)
        _ = try writeFile("#literal-hash.md", in: workspace)
        _ = try writeFile("!literal-bang.md", in: workspace)
        _ = try writeFile("trailing-space.md", in: workspace)
        _ = try writeFile("escaped-space .md", in: workspace)
        _ = try writeFile("anchored.md", in: workspace)
        _ = try writeFile("guides/intro.md", in: workspace)
        _ = try writeFile("note1.md", in: workspace)
        _ = try writeFile("generated.md", in: workspace)
        _ = try writeFile("a/b/generated.md", in: workspace)
        _ = try writeFile("docs/draft.md", in: workspace)
        _ = try writeFile("docs/x/y/draft.md", in: workspace)
        _ = try writeFile("tmp/a.md", in: workspace)
        _ = try writeFile("tmp/sub/b.md", in: workspace)
        _ = try writeFile("dir-only.md/inside.md", in: workspace)
        _ = try writeFile("other/release.draft.md", in: workspace)
        _ = try writeFile("docs/secret.md", in: workspace)
        _ = try writeFile("wip/drop.md", in: workspace)
        _ = try writeFile("ignored-dir/other.md", in: workspace)
        _ = try writeFile("ignored-dir/sub/deep.md", in: workspace)
        _ = try writeFile("pruned-dir/.gitignore", in: workspace, content: "!skip.md\n")
        _ = try writeFile("pruned-dir/skip.md", in: workspace)
        _ = try writeFile("pruned-dir/deep/skip.md", in: workspace)

        // Files that SHOULD remain visible
        _ = try writeFile("README.md", in: workspace)
        _ = try writeFile("exclude-overridden.md", in: workspace)
        _ = try writeFile("nested/anchored.md", in: workspace)
        _ = try writeFile("guides/deep/nested.md", in: workspace)
        _ = try writeFile("other/guides/intro.md", in: workspace)
        _ = try writeFile("note10.md", in: workspace)
        _ = try writeFile("nested/dir-only.md", in: workspace) // file, NOT directory
        _ = try writeFile("docs/release.draft.md", in: workspace)
        _ = try writeFile("other/secret.md", in: workspace) // `docs/.gitignore` scoped to `docs/`
        _ = try writeFile("wip/keep.md", in: workspace)
        _ = try writeFile("ignored-dir/important.md", in: workspace)
        _ = try writeFile("archive/old.md", in: workspace)

        let store = WorkspaceTreeStore(rootURL: workspace)
        defer { store.stopWatching() }

        XCTAssertEqual(
            collectRelativePaths(in: store.nodes, relativeTo: workspace),
            [
                "README.md",
                "archive/old.md",
                "docs/release.draft.md",
                "exclude-overridden.md",
                "guides/deep/nested.md",
                "ignored-dir/important.md",
                "nested/anchored.md",
                "nested/dir-only.md",
                "note10.md",
                "other/guides/intro.md",
                "other/secret.md",
                "wip/keep.md",
            ]
        )

        // Folders with zero visible Markdown documents (tmp/, pruned-dir/, dir-only.md/, a/) must not appear.
        let topLevelFolderNames = store.nodes.filter(\.isFolder).map(\.name)
        XCTAssertFalse(topLevelFolderNames.contains("tmp"))
        XCTAssertFalse(topLevelFolderNames.contains("pruned-dir"))
        XCTAssertFalse(topLevelFolderNames.contains("dir-only.md"))
        XCTAssertFalse(topLevelFolderNames.contains("a"))

        // Expand `archive/`, then ignore `archive/old.md` via `.gitignore` and refresh:
        // `archive/` must disappear from `nodes` and be pruned from `expandedFolderURLs`.
        let archiveURL = WorkspaceDirectoryScanner.canonicalURL(
            workspace.appendingPathComponent("archive", isDirectory: true)
        )
        store.toggleFolderExpanded(archiveURL)
        XCTAssertTrue(store.isFolderExpanded(archiveURL))

        let existingGitIgnore = try String(
            contentsOf: workspace.appendingPathComponent(".gitignore"),
            encoding: .utf8
        )
        _ = try writeFile(".gitignore", in: workspace, content: existingGitIgnore + "\narchive/old.md\n")
        store.refreshNow()

        XCTAssertFalse(store.nodes.contains(where: { $0.name == "archive" }))
        XCTAssertFalse(store.expandedFolderURLs.contains(archiveURL))
    }

    private func waitUntil(
        timeoutSeconds: TimeInterval = 3.0,
        pollMilliseconds: UInt64 = 25,
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(pollMilliseconds))
        }
        return condition()
    }

    func testWatcherIgnoresBurstWritesInBuiltInAndGitIgnoredDirectoriesWhileTriggeringOnVisibleAndNegatedDocuments() async throws {
        let workspace = tempDirectory.appendingPathComponent("WatcherNoiseWorkspace", isDirectory: true)
        _ = try writeFile("Cargo.toml", in: workspace, content: "[package]\nname = \"demo\"\n")
        _ = try writeFile(
            ".gitignore",
            in: workspace,
            content: """
            generated/
            !generated/keep.md
            *.ignored.md
            """
        )
        _ = try writeFile("README.md", in: workspace)
        _ = try writeFile("docs/existing.md", in: workspace)

        // Allow initial fixture writes to flush through FSEvents before starting the watcher.
        try await Task.sleep(for: .milliseconds(200))

        let counter = AtomicCounter()
        let watcher = WorkspaceDirectoryWatcher()
        defer { watcher.stop() }
        watcher.watch(rootURL: workspace) {
            counter.increment()
        }
        try await Task.sleep(for: .milliseconds(150))

        // Burst writes into built-in ignored directories (`target/`, `node_modules/`),
        // `.gitignore`-ignored directories (`generated/`), ignored file patterns (`*.ignored.md`),
        // and hidden `.git/` must NOT trigger any watcher callbacks.
        for idx in 0..<30 {
            _ = try writeFile("target/debug/deps/crate-\(idx)/README.md", in: workspace, content: "# Build \(idx)\n")
            _ = try writeFile("node_modules/pkg-\(idx)/README.md", in: workspace, content: "# Pkg \(idx)\n")
        }
        _ = try writeFile("node_modules/pkg-0/.gitignore", in: workspace, content: "*.log\n")
        for idx in 0..<15 {
            _ = try writeFile("generated/doc-\(idx).md", in: workspace, content: "# Gen \(idx)\n")
            _ = try writeFile("generated/sub/nested-\(idx).md", in: workspace, content: "# Nested \(idx)\n")
            _ = try writeFile("docs/scratch-\(idx).ignored.md", in: workspace, content: "# Ignored \(idx)\n")
        }
        _ = try writeFile(".git/objects/ab/1234", in: workspace, content: "obj")

        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(
            counter.get(),
            0,
            "Burst writes inside ignored directories must not trigger Workspace refresh callbacks"
        )

        // Writing a `!`-negated Markdown document inside `generated/` MUST trigger refresh.
        _ = try writeFile("generated/keep.md", in: workspace, content: "# Kept\n")
        let negatedTriggered = await waitUntil(timeoutSeconds: 3.0) {
            counter.get() >= 1
        }
        XCTAssertTrue(negatedTriggered, "Negated Markdown document inside ignored directory should trigger refresh")

        // Writing a regular Markdown document in `docs/` MUST also trigger refresh.
        let countBeforeVisible = counter.get()
        _ = try writeFile("docs/new-guide.md", in: workspace, content: "# New Guide\n")
        let visibleTriggered = await waitUntil(timeoutSeconds: 3.0) {
            counter.get() > countBeforeVisible
        }
        XCTAssertTrue(visibleTriggered, "Visible Markdown document creation should trigger refresh")

        // Moving an ignored directory that contains a `!`-negated document MUST also trigger refresh.
        let countBeforeMove = counter.get()
        let generatedDir = workspace.appendingPathComponent("generated", isDirectory: true)
        let movedGeneratedDir = workspace.appendingPathComponent("generated-moved", isDirectory: true)
        try FileManager.default.moveItem(at: generatedDir, to: movedGeneratedDir)
        let moveTriggered = await waitUntil(timeoutSeconds: 3.0) {
            counter.get() > countBeforeMove
        }
        XCTAssertTrue(moveTriggered, "Moving an ignored directory containing a negated document should trigger refresh")
    }

    func testGitIgnoreAndExcludeEditsTriggerLiveWorkspaceRefreshAndReloadWatcherRules() async throws {
        let workspace = tempDirectory.appendingPathComponent("LiveGitIgnoreWorkspace", isDirectory: true)
        _ = try writeFile("README.md", in: workspace)
        _ = try writeFile("drafts/one.md", in: workspace)
        _ = try writeFile("docs/guide.md", in: workspace)
        _ = try writeFile("docs/temp.md", in: workspace)

        try await Task.sleep(for: .milliseconds(200))

        let store = WorkspaceTreeStore(rootURL: workspace)
        defer { store.stopWatching() }

        let draftsURL = WorkspaceDirectoryScanner.canonicalURL(
            workspace.appendingPathComponent("drafts", isDirectory: true)
        )
        store.toggleFolderExpanded(draftsURL)
        XCTAssertTrue(store.isFolderExpanded(draftsURL))
        XCTAssertEqual(
            collectRelativePaths(in: store.nodes, relativeTo: workspace),
            ["README.md", "docs/guide.md", "docs/temp.md", "drafts/one.md"]
        )

        try await Task.sleep(for: .milliseconds(150))

        // 1. Creating root `.gitignore` immediately hides `drafts/` and cleans `expandedFolderURLs`.
        let rootGitIgnoreURL = try writeFile(".gitignore", in: workspace, content: "drafts/\n")
        let rootRuleApplied = await waitUntil(timeoutSeconds: 3.0) {
            self.collectRelativePaths(in: store.nodes, relativeTo: workspace)
                == ["README.md", "docs/guide.md", "docs/temp.md"]
                && !store.isFolderExpanded(draftsURL)
        }
        XCTAssertTrue(rootRuleApplied, "Creating .gitignore should automatically refresh tree and clean expanded folders")

        // 2. Modifying root `.gitignore` in place immediately updates filtered nodes.
        try "drafts/\ndocs/temp.md\n".write(to: rootGitIgnoreURL, atomically: false, encoding: .utf8)
        let rootModifyApplied = await waitUntil(timeoutSeconds: 3.0) {
            self.collectRelativePaths(in: store.nodes, relativeTo: workspace)
                == ["README.md", "docs/guide.md"]
        }
        XCTAssertTrue(rootModifyApplied, "Modifying .gitignore in place should automatically refresh tree")

        // 3. Renaming root `.gitignore` away immediately restores ignored documents.
        let renamedGitIgnoreURL = workspace.appendingPathComponent(".gitignore.bak")
        try FileManager.default.moveItem(at: rootGitIgnoreURL, to: renamedGitIgnoreURL)
        let rootRenameAwayApplied = await waitUntil(timeoutSeconds: 3.0) {
            self.collectRelativePaths(in: store.nodes, relativeTo: workspace)
                == ["README.md", "docs/guide.md", "docs/temp.md", "drafts/one.md"]
        }
        XCTAssertTrue(rootRenameAwayApplied, "Renaming .gitignore away should automatically restore documents")

        // Renaming it back re-applies the ignore rules immediately.
        try FileManager.default.moveItem(at: renamedGitIgnoreURL, to: rootGitIgnoreURL)
        let rootRenameBackApplied = await waitUntil(timeoutSeconds: 3.0) {
            self.collectRelativePaths(in: store.nodes, relativeTo: workspace)
                == ["README.md", "docs/guide.md"]
        }
        XCTAssertTrue(rootRenameBackApplied, "Renaming a file back to .gitignore should automatically re-apply rules")

        // 4. Creating nested `docs/.gitignore` and deleting root `.gitignore` leaves nested rule active.
        _ = try writeFile("docs/.gitignore", in: workspace, content: "temp.md\n")
        try FileManager.default.removeItem(at: rootGitIgnoreURL)
        let rootDeleteWithNestedApplied = await waitUntil(timeoutSeconds: 3.0) {
            self.collectRelativePaths(in: store.nodes, relativeTo: workspace)
                == ["README.md", "docs/guide.md", "drafts/one.md"]
        }
        XCTAssertTrue(rootDeleteWithNestedApplied, "Deleting root .gitignore should restore drafts while keeping nested docs/.gitignore active")

        // 5. Writing `.git/info/exclude` immediately hides `drafts/one.md`.
        _ = try writeFile(".git/info/exclude", in: workspace, content: "drafts/\n")
        let excludeApplied = await waitUntil(timeoutSeconds: 3.0) {
            self.collectRelativePaths(in: store.nodes, relativeTo: workspace)
                == ["README.md", "docs/guide.md"]
        }
        XCTAssertTrue(excludeApplied, "Modifying .git/info/exclude should automatically refresh tree")

        // 6. After `.gitignore` is edited on a standalone watcher, subsequent writes to the newly
        //    ignored directory must be silenced without restarting the watcher.
        let reloadWorkspace = tempDirectory.appendingPathComponent("WatcherReloadWorkspace", isDirectory: true)
        _ = try writeFile("README.md", in: reloadWorkspace)
        try await Task.sleep(for: .milliseconds(200))

        let reloadCounter = AtomicCounter()
        let watcher = WorkspaceDirectoryWatcher()
        defer { watcher.stop() }
        watcher.watch(rootURL: reloadWorkspace) {
            reloadCounter.increment()
        }
        try await Task.sleep(for: .milliseconds(150))

        _ = try writeFile(".gitignore", in: reloadWorkspace, content: "scratch/\n")
        let gitIgnoreTriggered = await waitUntil(timeoutSeconds: 3.0) {
            reloadCounter.get() >= 1
        }
        XCTAssertTrue(gitIgnoreTriggered, "Creating .gitignore should trigger watcher callback")

        try await Task.sleep(for: .milliseconds(250))
        let countAfterRuleReload = reloadCounter.get()

        for idx in 0..<15 {
            _ = try writeFile("scratch/tmp-\(idx).md", in: reloadWorkspace, content: "# Scratch \(idx)\n")
        }
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(
            reloadCounter.get(),
            countAfterRuleReload,
            "Watcher must reload .gitignore rules and silence writes to newly ignored paths"
        )
    }

    func testExplicitlyOpeningEditingAndSavingDocumentInsideIgnoredDirectoryStillWorks() async throws {
        let workspace = tempDirectory.appendingPathComponent("ExplicitOpenIgnoredWorkspace", isDirectory: true)
        _ = try writeFile(".gitignore", in: workspace, content: "ignored/\n")
        _ = try writeFile("README.md", in: workspace, content: "# Workspace Root\n")
        let ignoredDocURL = try writeFile("ignored/secret.md", in: workspace, content: "# Ignored Note\n\nBody\n")

        let store = WorkspaceTreeStore(rootURL: workspace)
        defer { store.stopWatching() }
        XCTAssertEqual(
            collectRelativePaths(in: store.nodes, relativeTo: workspace),
            ["README.md"]
        )

        // Opening the ignored document explicitly via NSDocumentController still works end-to-end.
        let manager = NSDocumentController.shared
        let (openedDoc, _) = try await manager.openDocument(withContentsOf: ignoredDocURL, display: true)
        let leafDoc = try XCTUnwrap(openedDoc as? LeafDocument)
        defer { leafDoc.close() }

        let wc = try XCTUnwrap(leafDoc.windowControllers.first as? LeafWindowController)
        wc.openWorkspace(url: workspace, revealSidebar: false, animated: false)
        // Sidebar tree keeps `ignored/` filtered out and does not record it as an expanded folder.
        XCTAssertEqual(
            collectRelativePaths(in: wc.sidebarModel.workspaceStore.nodes, relativeTo: workspace),
            ["README.md"]
        )
        XCTAssertTrue(wc.sidebarModel.workspaceStore.expandedFolderURLs.isEmpty)

        // User can edit and save the ignored document normally.
        let flow = try XCTUnwrap(wc.canvasHost.flowTextViews.first)
        let endOffset = (flow.string as NSString).length
        flow.setSelectedRange(NSRange(location: endOffset, length: 0))
        flow.insertText(" updated", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await leafDoc.save(to: ignoredDocURL, ofType: "net.daringfireball.markdown", for: .saveOperation)

        let saved = try String(contentsOf: ignoredDocURL, encoding: .utf8)
        XCTAssertEqual(saved, "# Ignored Note\n\nBody updated\n")
    }
}
