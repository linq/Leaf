import AppKit
import Foundation
import XCTest
@testable import Leaf
import LeafCore

@MainActor
final class UnusedAssetCleanupTests: XCTestCase {
    private var tempDirectory: URL!
    private var trashedTestURLs: [URL] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LeafUnusedAssetTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        trashedTestURLs = []
    }

    override func tearDownWithError() throws {
        WorkspaceCoordinator.shared.reset()
        for url in trashedTestURLs {
            try? FileManager.default.removeItem(at: url)
        }
        trashedTestURLs = []
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        try super.tearDownWithError()
    }

    @discardableResult
    private func writeText(_ content: String, to relativePath: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @discardableResult
    private func writeAsset(_ byteCount: Int, to relativePath: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = Data(repeating: 0xAB, count: byteCount)
        try data.write(to: url, options: .atomic)
        return url
    }

    func testDocumentDirectoryAuditProtectsSiblingAndUnsavedSessionReferencesAndSkipsHiddenAndSubdirectories() throws {
        let folder = tempDirectory.appendingPathComponent("SingleFolder", isDirectory: true)
        let docA = try writeText(
            """
            # Doc A

            ![Keep](assets/keep.png)
            <p><img src="./assets/html%20keep.png" width="200"></p>
            ![Remote](https://example.com/remote.png)
            """,
            to: "doc-a.md",
            in: folder
        )
        _ = try writeText(
            """
            # Doc B

            ![Shared][shared]

            [shared]: ./assets/shared-by-b.jpg
            """,
            to: "doc-b.md",
            in: folder
        )

        let keepURL = try writeAsset(120, to: "assets/keep.png", in: folder)
        let htmlKeepURL = try writeAsset(200, to: "assets/html keep.png", in: folder)
        let sharedURL = try writeAsset(300, to: "assets/shared-by-b.jpg", in: folder)
        let unsavedURL = try writeAsset(400, to: "assets/unsaved-shot.png", in: folder)
        let orphanOneURL = try writeAsset(512, to: "assets/orphan-one.png", in: folder)
        let orphanTwoURL = try writeAsset(1024, to: "assets/orphan-two.webp", in: folder)
        _ = try writeAsset(64, to: "assets/.DS_Store", in: folder)
        _ = try writeAsset(64, to: "assets/.hidden.png", in: folder)
        _ = try writeAsset(256, to: "assets/nested/sub-orphan.png", in: folder)

        // Simulate an open EditorSession for doc-a.md with an unsaved newly pasted image.
        let session = EditorSession(assetStore: FileSystemAssetStore(), documentURL: docA)
        session.load(markdown: try String(contentsOf: docA, encoding: .utf8), documentURL: docA)
        _ = session.insertImage(source: "assets/unsaved-shot.png", altText: "Unsaved")

        let report = UnusedAssetAuditService.audit(
            scope: .documentDirectory(documentURL: docA),
            openDocuments: [
                OpenDocumentAssetSnapshot(documentURL: docA, markdownText: session.sourceText)
            ]
        )

        XCTAssertEqual(report.scannedDocumentCount, 2)
        XCTAssertEqual(report.scannedAssetFolderCount, 1)
        XCTAssertEqual(report.unusedAssets.map(\.relativePath), [
            "assets/orphan-one.png",
            "assets/orphan-two.webp",
        ])
        XCTAssertEqual(report.unusedAssets.map(\.fileSizeBytes), [512, 1024])
        XCTAssertEqual(report.totalReclaimableBytes, 1536)

        // Move only the first orphan to macOS Trash and verify referenced + unchecked files stay intact.
        let firstOrphan = try XCTUnwrap(report.unusedAssets.first)
        let trashResult = UnusedAssetAuditService.trashAssets([firstOrphan])
        trashedTestURLs.append(contentsOf: trashResult.trashedDestinationURLs.values)

        XCTAssertEqual(trashResult.trashedCount, 1)
        XCTAssertEqual(trashResult.reclaimedBytes, 512)
        XCTAssertTrue(trashResult.failures.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanOneURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanTwoURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keepURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: htmlKeepURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sharedURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unsavedURL.path))
        if let trashedDest = trashResult.trashedDestinationURLs[firstOrphan.url] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: trashedDest.path))
        } else {
            XCTFail("Expected macOS Trash destination URL for trashed file")
        }
    }

    func testWorkspaceAuditScansMultipleAssetFoldersRespectsIgnoreRulesAndReportsPartialTrashFailures() throws {
        let workspace = tempDirectory.appendingPathComponent("MultiFolderWorkspace", isDirectory: true)
        _ = try writeText("Cargo.toml\n", to: "Cargo.toml", in: workspace)
        _ = try writeText("ignored-dir/\n", to: ".gitignore", in: workspace)

        let rootDoc = try writeText(
            """
            # Root
            ![RootKeep](assets/root-keep.png)
            """,
            to: "README.md",
            in: workspace
        )
        _ = try writeText(
            """
            # Guide
            ![GuideKeep](./assets/guide-keep.png)
            ![CrossRef](../assets/shared-from-guide.png)
            """,
            to: "guides/intro.md",
            in: workspace
        )

        // Root assets/
        _ = try writeAsset(100, to: "assets/root-keep.png", in: workspace)
        _ = try writeAsset(150, to: "assets/shared-from-guide.png", in: workspace)
        let rootOrphan = try writeAsset(250, to: "assets/root-orphan.png", in: workspace)

        // Nested guides/assets/
        _ = try writeAsset(120, to: "guides/assets/guide-keep.png", in: workspace)
        _ = try writeAsset(300, to: "guides/assets/unsaved-guide.png", in: workspace)
        let guideOrphan = try writeAsset(350, to: "guides/assets/guide-orphan.jpg", in: workspace)

        // Ignored / hidden / built-in ignored directories must NOT be audited!
        _ = try writeAsset(500, to: "node_modules/pkg/assets/dep-orphan.png", in: workspace)
        _ = try writeAsset(500, to: "target/assets/build-orphan.png", in: workspace)
        _ = try writeAsset(500, to: "ignored-dir/assets/gitignored-orphan.png", in: workspace)
        _ = try writeAsset(500, to: ".hidden-dir/assets/hidden-orphan.png", in: workspace)

        // Unsaved in-memory reference in guides/intro.md protects `guides/assets/unsaved-guide.png`.
        let guideDocURL = workspace.appendingPathComponent("guides/intro.md")
        let report = UnusedAssetAuditService.audit(
            scope: .workspace(rootURL: workspace),
            openDocuments: [
                OpenDocumentAssetSnapshot(
                    documentURL: guideDocURL,
                    markdownText: "![Unsaved](assets/unsaved-guide.png)\n"
                ),
                OpenDocumentAssetSnapshot(
                    documentURL: rootDoc,
                    markdownText: try String(contentsOf: rootDoc, encoding: .utf8)
                ),
            ]
        )

        XCTAssertEqual(report.scannedDocumentCount, 2)
        XCTAssertEqual(report.scannedAssetFolderCount, 2)
        XCTAssertEqual(report.unusedAssets.map(\.relativePath), [
            "assets/root-orphan.png",
            "guides/assets/guide-orphan.jpg",
        ])
        XCTAssertEqual(report.totalReclaimableBytes, 600)

        // Remove `guideOrphan` before trashing to verify partial failure reporting alongside real Trash move.
        try FileManager.default.removeItem(at: guideOrphan)
        let result = UnusedAssetAuditService.trashAssets(report.unusedAssets)
        trashedTestURLs.append(contentsOf: result.trashedDestinationURLs.values)

        XCTAssertEqual(result.trashedCount, 1)
        XCTAssertEqual(result.trashedAssets.map(\.relativePath), ["assets/root-orphan.png"])
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertEqual(result.failures[0].asset.relativePath, "guides/assets/guide-orphan.jpg")
        XCTAssertFalse(result.failures[0].errorDescription.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rootOrphan.path))
    }

    private func waitUntil(
        timeoutSeconds: TimeInterval = 3.0,
        pollMilliseconds: UInt64 = 20,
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

    private func findCheckUnusedAssetsMenuItem() throws -> NSMenuItem {
        let fileMenu = try XCTUnwrap(
            NSApplication.shared.mainMenu?.items.first(where: { $0.submenu?.title == "File" })?.submenu
        )
        return try XCTUnwrap(
            fileMenu.items.first(where: { $0.action == #selector(LeafWindowController.checkUnusedAssets(_:)) })
        )
    }

    func testMenuValidationDisablesUnsavedDocumentAndEmptyScanShowsConciseNotice() async throws {
        let menuItem = try findCheckUnusedAssetsMenuItem()

        // 1. Unsaved untitled document with no Workspace disables menu item and shows save prompt if invoked directly.
        let unsavedSession = EditorSession(assetStore: FileSystemAssetStore())
        let unsavedController = LeafWindowController(
            session: unsavedSession,
            documentURL: nil,
            onUserEdit: {}
        )
        defer { unsavedController.close() }
        unsavedController.unusedAssetCoordinator.suppressModalAlertsForTesting = true

        XCTAssertFalse(unsavedController.validateMenuItem(menuItem))
        unsavedController.checkUnusedAssets(menuItem)
        XCTAssertEqual(unsavedController.unusedAssetCoordinator.lastNotice?.title, "请先保存文档")
        XCTAssertNil(unsavedController.unusedAssetCoordinator.activeModel)

        // 2. Saved document whose assets are all referenced enables menu item and shows concise empty notice.
        let cleanFolder = tempDirectory.appendingPathComponent("AllReferenced", isDirectory: true)
        let docURL = try writeText("![Used](assets/used.png)\n", to: "note.md", in: cleanFolder)
        _ = try writeAsset(128, to: "assets/used.png", in: cleanFolder)

        let savedSession = EditorSession(assetStore: FileSystemAssetStore(), documentURL: docURL)
        savedSession.load(markdown: try String(contentsOf: docURL, encoding: .utf8), documentURL: docURL)
        let savedController = LeafWindowController(
            session: savedSession,
            documentURL: docURL,
            onUserEdit: {}
        )
        defer { savedController.close() }
        savedController.unusedAssetCoordinator.suppressModalAlertsForTesting = true

        XCTAssertTrue(savedController.validateMenuItem(menuItem))
        savedController.checkUnusedAssets(menuItem)

        let noticeArrived = await waitUntil {
            savedController.unusedAssetCoordinator.lastNotice != nil
        }
        XCTAssertTrue(noticeArrived)
        XCTAssertEqual(savedController.unusedAssetCoordinator.lastNotice?.title, "未发现未引用图片")
        XCTAssertNil(savedController.unusedAssetCoordinator.activeModel)
    }

    func testWindowControllerBackgroundAuditSheetSelectionScopeSwitchAndTrashConfirmation() async throws {
        let menuItem = try findCheckUnusedAssetsMenuItem()

        let workspace = tempDirectory.appendingPathComponent("SheetFlowWorkspace", isDirectory: true)
        let rootDoc = try writeText("![Keep](assets/keep.png)\n", to: "index.md", in: workspace)
        _ = try writeText("![SubKeep](assets/sub-keep.png)\n", to: "sub/child.md", in: workspace)

        let keepURL = try writeAsset(100, to: "assets/keep.png", in: workspace)
        let orphanRootA = try writeAsset(200, to: "assets/orphan-a.png", in: workspace)
        let orphanRootB = try writeAsset(300, to: "assets/orphan-b.png", in: workspace)
        _ = try writeAsset(100, to: "sub/assets/sub-keep.png", in: workspace)
        let orphanSub = try writeAsset(400, to: "sub/assets/sub-orphan.png", in: workspace)

        let session = EditorSession(assetStore: FileSystemAssetStore(), documentURL: rootDoc, workspaceURL: workspace)
        session.load(markdown: try String(contentsOf: rootDoc, encoding: .utf8), documentURL: rootDoc)

        let controller = LeafWindowController(
            session: session,
            documentURL: rootDoc,
            onUserEdit: {}
        )
        defer { controller.close() }
        controller.unusedAssetCoordinator.suppressModalAlertsForTesting = true
        controller.openWorkspace(url: workspace, revealSidebar: false, animated: false)

        // Menu item stays enabled in both Rendered Mode and Source Mode.
        XCTAssertTrue(controller.validateMenuItem(menuItem))
        controller.canvasHost.setEditorMode(.source, animated: false)
        XCTAssertTrue(controller.validateMenuItem(menuItem))
        controller.canvasHost.setEditorMode(.rendered, animated: false)

        // Trigger background audit via menu action.
        controller.checkUnusedAssets(menuItem)
        let sheetPresented = await waitUntil {
            controller.unusedAssetCoordinator.activeModel != nil
        }
        XCTAssertTrue(sheetPresented)

        let model = try XCTUnwrap(controller.unusedAssetCoordinator.activeModel)
        XCTAssertEqual(model.availableScopes.count, 2)
        XCTAssertEqual(model.report.unusedAssets.map(\.relativePath), [
            "assets/orphan-a.png",
            "assets/orphan-b.png",
            "sub/assets/sub-orphan.png",
        ])
        // All items are selected by default.
        XCTAssertTrue(model.isAllSelected)
        XCTAssertEqual(model.selectedCount, 3)

        // Switch scope inside the modal to Document Directory only.
        let docScope = AssetAuditScope.documentDirectory(
            documentURL: WorkspaceDirectoryScanner.canonicalURL(rootDoc)
        )
        model.requestScopeChange(docScope)
        let docScopeLoaded = await waitUntil {
            !model.isLoadingScope && model.report.scope == docScope
        }
        XCTAssertTrue(docScopeLoaded)
        XCTAssertEqual(model.report.unusedAssets.map(\.relativePath), [
            "assets/orphan-a.png",
            "assets/orphan-b.png",
        ])
        XCTAssertTrue(model.isAllSelected)

        // Uncheck `assets/orphan-b.png`, confirm moving only `assets/orphan-a.png` to Trash.
        let orphanBCandidate = try XCTUnwrap(model.report.unusedAssets.first { $0.relativePath == "assets/orphan-b.png" })
        model.toggleSelection(for: orphanBCandidate)
        XCTAssertEqual(model.selectedCount, 1)
        XCTAssertEqual(model.selectedAssets.map(\.relativePath), ["assets/orphan-a.png"])

        model.confirmTrashSelected()
        let trashFinished = await waitUntil {
            controller.unusedAssetCoordinator.lastTrashResult != nil
                && controller.unusedAssetCoordinator.activeModel == nil
        }
        XCTAssertTrue(trashFinished)

        let trashResult = try XCTUnwrap(controller.unusedAssetCoordinator.lastTrashResult)
        trashedTestURLs.append(contentsOf: trashResult.trashedDestinationURLs.values)
        XCTAssertEqual(trashResult.trashedCount, 1)
        XCTAssertTrue(trashResult.failures.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanRootA.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanRootB.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanSub.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keepURL.path))
        XCTAssertEqual(controller.unusedAssetCoordinator.lastNotice?.title, "已将 1 个未引用文件移入废纸篓")
    }

    func testReviewRegressionsSymlinkedAndNonUTF8DocumentsProtectAssetsAndOutsideDocCanSwitchToWorkspaceScope() async throws {
        // 1. Symlinked Markdown document and non-UTF-8 Markdown document both protect their referenced assets.
        let folder = tempDirectory.appendingPathComponent("SafetyRegressions", isDirectory: true)
        let externalTarget = try writeText(
            "# Symlinked\n\n![LinkKeep](assets/from-symlink.png)\n",
            to: "external-target.md",
            in: tempDirectory
        )
        let primaryDoc = try writeText("# Primary\n", to: "primary.md", in: folder)
        let symlinkDoc = folder.appendingPathComponent("linked.md")
        try FileManager.default.createSymbolicLink(at: symlinkDoc, withDestinationURL: externalTarget)

        // Write a non-UTF-8 Markdown document (invalid 0xFF byte alongside valid Markdown image syntax).
        var nonUTF8Data = Data([0xFF, 0xFE, 0x0A])
        nonUTF8Data.append(Data("![NonUTF8](assets/from-non-utf8.png)\n".utf8))
        let nonUTF8URL = folder.appendingPathComponent("legacy-encoding.md")
        try nonUTF8Data.write(to: nonUTF8URL, options: .atomic)

        _ = try writeAsset(100, to: "assets/from-symlink.png", in: folder)
        _ = try writeAsset(100, to: "assets/from-non-utf8.png", in: folder)
        _ = try writeAsset(150, to: "assets/true-orphan.png", in: folder)

        let dirReport = UnusedAssetAuditService.audit(scope: .documentDirectory(documentURL: primaryDoc))
        XCTAssertEqual(dirReport.unusedAssets.map(\.relativePath), ["assets/true-orphan.png"])
        XCTAssertTrue(dirReport.unreadableDocumentURLs.isEmpty)

        // 2. When a saved Document outside the open Workspace has 0 unused assets while the Workspace has orphans,
        //    checkUnusedAssets opens the cleanup sheet so the user can switch to Workspace scope.
        let outsideDir = tempDirectory.appendingPathComponent("OutsideCleanDoc", isDirectory: true)
        let outsideDoc = try writeText("![Used](assets/used.png)\n", to: "outside.md", in: outsideDir)
        _ = try writeAsset(80, to: "assets/used.png", in: outsideDir)

        let workspaceDir = tempDirectory.appendingPathComponent("OpenWorkspaceWithOrphan", isDirectory: true)
        _ = try writeText("# Root\n", to: "README.md", in: workspaceDir)
        _ = try writeAsset(220, to: "assets/ws-orphan.png", in: workspaceDir)

        let session = EditorSession(assetStore: FileSystemAssetStore(), documentURL: outsideDoc)
        session.load(markdown: try String(contentsOf: outsideDoc, encoding: .utf8), documentURL: outsideDoc)
        let controller = LeafWindowController(
            session: session,
            documentURL: outsideDoc,
            onUserEdit: {}
        )
        defer { controller.close() }
        controller.unusedAssetCoordinator.suppressModalAlertsForTesting = true
        controller.openWorkspace(url: workspaceDir, revealSidebar: false, animated: false)

        let menuItem = try findCheckUnusedAssetsMenuItem()
        controller.checkUnusedAssets(menuItem)

        let sheetOpened = await waitUntil {
            controller.unusedAssetCoordinator.activeModel != nil
        }
        XCTAssertTrue(sheetOpened, "Sheet must open when multiple scopes exist so user can switch to Workspace scope")

        let model = try XCTUnwrap(controller.unusedAssetCoordinator.activeModel)
        XCTAssertTrue(model.report.isEmpty)
        XCTAssertEqual(model.availableScopes.count, 2)

        let wsScope = AssetAuditScope.workspace(rootURL: WorkspaceDirectoryScanner.canonicalURL(workspaceDir))
        model.requestScopeChange(wsScope)
        let wsLoaded = await waitUntil {
            !model.isLoadingScope && model.report.scope == wsScope
        }
        XCTAssertTrue(wsLoaded)
        XCTAssertEqual(model.report.unusedAssets.map(\.relativePath), ["assets/ws-orphan.png"])
    }
}
