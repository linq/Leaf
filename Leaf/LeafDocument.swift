import AppKit
import LeafCore

enum LeafDocumentError: LocalizedError {
    case invalidUTF8

    var errorDescription: String? {
        switch self {
        case .invalidUTF8:
            return "The Markdown document could not be decoded as UTF-8 text."
        }
    }
}

enum ExternalChangeState: Equatable {
    case synced
    case conflict(diskMarkdown: String, diskModificationDate: Date?)
}

enum ExternalChangeCheckOutcome: Equatable {
    case noChange
    case reloadedSilently
    case conflictDetected
    case unreadable
}

/// Native macOS NSDocument seam backed by LeafCore's EditorSession.
/// Enables macOS in-place autosaving, system Versions support, and non-blocking
/// external disk change coordination (silent auto-reload when clean, top banner when dirty).
final class LeafDocument: NSDocument {
    let session: EditorSession

    private(set) var externalChangeState: ExternalChangeState = .synced
    var hasExternalChangeConflict: Bool {
        if case .conflict = externalChangeState {
            return true
        }
        return false
    }

    var isCleanUntitledPlaceholder: Bool {
        guard fileURL == nil, !isDocumentEdited, !session.hasDirtyBlocks, !session.hasFrontMatter, !session.isComposing else {
            return false
        }
        let blocks = session.blocks
        return blocks.count == 1 && blocks[0].kind == .paragraph && blocks[0].plainText.isEmpty
    }

    func closeIfStillPlaceholder() {
        guard isCleanUntitledPlaceholder, NSDocumentController.shared.documents.contains(self) else { return }
        close()
    }

    private var lastKnownDiskData: Data?
    private var isWritingToDisk: Bool = false
    private var isInsideWriteSafely: Bool = false
    private let documentWatcher = ExternalDocumentWatcher()
    private var pendingExternalCheckWorkItem: DispatchWorkItem?
    private var windowObservers: [NSObjectProtocol] = []

    nonisolated override class var autosavesInPlace: Bool { true }
    // Do not override `preservesVersions`: NSDocument's default implementation returns
    // `autosavesInPlace` (true) without a Swift @MainActor executor check, whereas AppKit's
    // header omits NS_SWIFT_NONISOLATED on `preservesVersions` even though AppKit queries it
    // on a background GCD queue during version preservation after saving.

    override var fileURL: URL? {
        didSet {
            let updatedURL = fileURL
            Task { @MainActor [weak self] in
                self?.updateExternalDocumentMonitoring(for: updatedURL)
                self?.syncWindowControllersDocumentURL(updatedURL)
            }
        }
    }

    override init() {
        self.session = EditorSession(assetStore: FileSystemAssetStore())
        super.init()
        self.hasUndoManager = false
    }

    override func updateChangeCount(_ change: NSDocument.ChangeType) {
        if change != .changeCleared {
            (NSDocumentController.shared as? LeafDocumentController)?.registerForEditing(self)
        }
        super.updateChangeCount(change)
    }

    override func showWindows() {
        LinkNavigationCoordinator.shared.beginNavigation(
            targetDocumentURL: fileURL.map(WorkspaceDirectoryScanner.canonicalURL)
        )
        // Finder and File > Open can bypass Leaf's drop handler. Avoid tabbing the
        // first file into an otherwise empty editor and keeping both canvases alive.
        let others = NSDocumentController.shared.documents.filter { $0 !== self }
        if fileURL != nil, windowControllers.count == 1,
           windowControllers.first?.window?.isVisible == false,
           others.count == 1, let blank = others.first as? LeafDocument,
           blank.windowControllers.count == 1, blank.session.workspaceURL == nil,
           blank.isCleanUntitledPlaceholder {
            blank.close()
        }
        super.showWindows()
    }

    override func makeWindowControllers() {
        let controller = LeafWindowController(
            session: session,
            documentURL: fileURL,
            onUserEdit: { [weak self] in
                self?.updateChangeCount(.changeDone)
            },
            onUndoRedoApplied: { [weak self] in
                self?.syncDocumentEditedStateAfterUndoRedo()
            },
            onReloadExternalDiskVersion: { [weak self] in
                self?.reloadExternalDiskVersion()
            },
            onKeepCurrentEdits: { [weak self] in
                self?.keepCurrentEditsAfterExternalConflict()
            }
        )
        addWindowController(controller)
        controller.restoreWorkspacePresentationIfApplicable(for: fileURL)
        if hasExternalChangeConflict {
            controller.canvasHost.setExternalChangeBannerVisible(true, animated: false)
        }
        observeWindowActivation(for: controller)
        updateExternalDocumentMonitoring()
    }

    override func read(from data: Data, ofType typeName: String) throws {
        guard let markdown = String(data: data, encoding: .utf8) else {
            throw LeafDocumentError.invalidUTF8
        }

        MainActor.assumeIsolated {
            recordDiskSnapshot(data: data, modificationDate: currentDiskModificationDate(for: fileURL))
            externalChangeState = .synced

            let leafControllers = windowControllers.compactMap { $0 as? LeafWindowController }
            if leafControllers.isEmpty {
                session.load(markdown: markdown, documentURL: fileURL)
            } else {
                applyExternalReload(markdown: markdown)
            }
            for controller in leafControllers {
                controller.canvasHost.setExternalChangeBannerVisible(false, animated: false)
            }
            updateExternalDocumentMonitoring()
        }
    }

    override func data(ofType typeName: String) throws -> Data {
        MainActor.assumeIsolated {
            Data(session.serializeMarkdown().utf8)
        }
    }

    override func writeSafely(
        to url: URL,
        ofType typeName: String,
        for saveOperation: NSDocument.SaveOperationType
    ) throws {
        try MainActor.assumeIsolated {
            isInsideWriteSafely = true
            isWritingToDisk = true
            defer {
                isWritingToDisk = false
                isInsideWriteSafely = false
            }

            try super.writeSafely(to: url, ofType: typeName, for: saveOperation)
            finalizeSave(to: url, for: saveOperation)
        }
    }

    override func write(
        to url: URL,
        ofType typeName: String,
        for saveOperation: NSDocument.SaveOperationType,
        originalContentsURL absoluteOriginalContentsURL: URL?
    ) throws {
        try MainActor.assumeIsolated {
            if isInsideWriteSafely {
                // During safe-save, `url` is a temporary staging path; `writeSafely` runs
                // post-save bookkeeping against the final destination URL once replace succeeds.
                try super.write(
                    to: url,
                    ofType: typeName,
                    for: saveOperation,
                    originalContentsURL: absoluteOriginalContentsURL
                )
                return
            }

            isWritingToDisk = true
            defer { isWritingToDisk = false }

            try super.write(
                to: url,
                ofType: typeName,
                for: saveOperation,
                originalContentsURL: absoluteOriginalContentsURL
            )
            finalizeSave(to: url, for: saveOperation)
        }
    }

    override func autosave(
        withImplicitCancellability autosavingIsImplicitlyCancellable: Bool,
        completionHandler: @escaping ((any Error)?) -> Void
    ) {
        // Never silently overwrite external disk modifications while a conflict banner is unresolved.
        if autosavingIsImplicitlyCancellable && hasExternalChangeConflict {
            completionHandler(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
            return
        }
        super.autosave(
            withImplicitCancellability: autosavingIsImplicitlyCancellable,
            completionHandler: completionHandler
        )
    }

    override func close() {
        teardownExternalDocumentMonitoring()
        super.close()
    }

    // MARK: - NSFilePresenter External Change Coordination

    nonisolated override func presentedItemDidChange() {
        Task { @MainActor [weak self] in
            self?.scheduleExternalChangeCheck()
        }
    }

    nonisolated override func presentedItemDidMove(to newURL: URL) {
        super.presentedItemDidMove(to: newURL)
        Task { @MainActor [weak self] in
            self?.updateExternalDocumentMonitoring(for: newURL)
        }
    }

    // MARK: - External Document Change Detection & Resolution

    /// Checks the Document on disk for external changes.
    /// - Clean Document: silently reloads while preserving viewport scroll and selection.
    /// - Dirty Document: keeps user edits intact and displays a non-blocking top banner.
    @discardableResult
    func checkForExternalDocumentChange() -> ExternalChangeCheckOutcome {
        guard !isWritingToDisk, let url = fileURL else {
            return .noChange
        }

        guard let snapshot = readDiskSnapshot(at: url),
              let diskMarkdown = String(data: snapshot.data, encoding: .utf8) else {
            return .unreadable
        }

        // Ignore duplicate notifications / metadata-only touches when content bytes are unchanged.
        if let knownData = lastKnownDiskData, snapshot.data == knownData {
            recordDiskSnapshot(data: snapshot.data, modificationDate: snapshot.modificationDate)
            return .noChange
        }

        let currentSerialized = session.serializeMarkdown()
        if diskMarkdown == currentSerialized {
            recordDiskSnapshot(data: snapshot.data, modificationDate: snapshot.modificationDate)
            externalChangeState = .synced
            updateConflictBannerVisibility(visible: false, animated: true)
            return .noChange
        }

        let hasUnsavedEdits = hasUnautosavedChanges || session.hasDirtyBlocks
        if !hasUnsavedEdits {
            recordDiskSnapshot(data: snapshot.data, modificationDate: snapshot.modificationDate)
            externalChangeState = .synced
            updateConflictBannerVisibility(visible: false, animated: false)
            applyExternalReload(markdown: diskMarkdown)
            return .reloadedSilently
        } else {
            externalChangeState = .conflict(
                diskMarkdown: diskMarkdown,
                diskModificationDate: snapshot.modificationDate
            )
            updateConflictBannerVisibility(visible: true, animated: true)
            return .conflictDetected
        }
    }

    /// User action: "加载磁盘版本" — discards unsaved edits and loads the latest version on disk.
    func reloadExternalDiskVersion() {
        let diskMarkdown: String
        let diskData: Data
        let diskMtime: Date?

        if let url = fileURL,
           let snapshot = readDiskSnapshot(at: url),
           let latestText = String(data: snapshot.data, encoding: .utf8) {
            diskMarkdown = latestText
            diskData = snapshot.data
            diskMtime = snapshot.modificationDate
        } else if case .conflict(let cachedMarkdown, let cachedMtime) = externalChangeState {
            diskMarkdown = cachedMarkdown
            diskData = Data(cachedMarkdown.utf8)
            diskMtime = cachedMtime
        } else {
            return
        }

        recordDiskSnapshot(data: diskData, modificationDate: diskMtime)
        externalChangeState = .synced
        updateConflictBannerVisibility(visible: false, animated: true)
        applyExternalReload(markdown: diskMarkdown)
        updateChangeCount(.changeCleared)
    }

    /// User action: "保留当前编辑" — dismisses the conflict banner and keeps local edits so the user
    /// can save them cleanly, while still alerting if another newer external change occurs later.
    func keepCurrentEditsAfterExternalConflict() {
        if let url = fileURL, let snapshot = readDiskSnapshot(at: url) {
            recordDiskSnapshot(data: snapshot.data, modificationDate: snapshot.modificationDate)
        } else if case .conflict(let cachedMarkdown, let cachedMtime) = externalChangeState {
            recordDiskSnapshot(data: Data(cachedMarkdown.utf8), modificationDate: cachedMtime)
        }

        externalChangeState = .synced
        updateConflictBannerVisibility(visible: false, animated: true)
        if !hasUnautosavedChanges {
            updateChangeCount(.changeDone)
        }
    }

    // MARK: - Internal Helpers

    private func syncDocumentEditedStateAfterUndoRedo() {
        if session.hasDirtyBlocks {
            updateChangeCount(.changeDone)
        } else {
            updateChangeCount(.changeCleared)
        }
    }

    private func syncWindowControllersDocumentURL(_ url: URL?) {
        for controller in windowControllers {
            if let leafController = controller as? LeafWindowController {
                leafController.updateActiveDocumentURL(url)
            }
        }
    }

    private func finalizeSave(to finalURL: URL, for saveOperation: NSDocument.SaveOperationType) {
        switch saveOperation {
        case .saveOperation, .saveAsOperation, .autosaveInPlaceOperation:
            session.markSaved(documentURL: finalURL)
            recordDiskSnapshot(
                data: Data(session.serializeMarkdown().utf8),
                modificationDate: currentDiskModificationDate(for: finalURL)
            )
            externalChangeState = .synced
            updateConflictBannerVisibility(visible: false, animated: true)
            updateExternalDocumentMonitoring(for: finalURL)
        default:
            break
        }
    }

    private func recordDiskSnapshot(data: Data, modificationDate: Date?) {
        lastKnownDiskData = data
        if let modificationDate {
            fileModificationDate = modificationDate
        }
    }

    private func applyExternalReload(markdown: String) {
        let leafControllers = windowControllers.compactMap { $0 as? LeafWindowController }
        guard let primary = leafControllers.first else {
            session.load(markdown: markdown, documentURL: fileURL)
            return
        }

        primary.canvasHost.reloadPreservingViewportAndSelection(from: markdown, documentURL: fileURL)
        for secondary in leafControllers.dropFirst() {
            if session.mode == .source {
                secondary.canvasHost.sourceEditorView.loadSourceText(
                    session.sourceText,
                    preservingScrollAndSelection: true
                )
            } else {
                secondary.canvasHost.reloadFromSession(
                    caretPosition: nil,
                    animated: false,
                    suppressImplicitAnimation: true
                )
            }
        }
    }

    private func updateConflictBannerVisibility(visible: Bool, animated: Bool) {
        for controller in windowControllers {
            if let leafController = controller as? LeafWindowController {
                leafController.canvasHost.setExternalChangeBannerVisible(visible, animated: animated)
            }
        }
    }

    private func scheduleExternalChangeCheck() {
        pendingExternalCheckWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.checkForExternalDocumentChange()
        }
        pendingExternalCheckWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: workItem)
    }

    private func updateExternalDocumentMonitoring(for explicitURL: URL? = nil) {
        let targetURL = explicitURL ?? fileURL
        guard let directoryURL = targetURL?.deletingLastPathComponent() else {
            documentWatcher.stop()
            return
        }
        documentWatcher.watch(directoryURL: directoryURL) { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleExternalChangeCheck()
            }
        }
    }

    private func observeWindowActivation(for controller: LeafWindowController) {
        guard let window = controller.window else { return }
        let token = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkForExternalDocumentChange()
            }
        }
        windowObservers.append(token)
    }

    private func teardownExternalDocumentMonitoring() {
        pendingExternalCheckWorkItem?.cancel()
        pendingExternalCheckWorkItem = nil
        documentWatcher.stop()
        for token in windowObservers {
            NotificationCenter.default.removeObserver(token)
        }
        windowObservers.removeAll()
    }

    private func readDiskSnapshot(at url: URL) -> (data: Data, modificationDate: Date?)? {
        var coordinationError: NSError?
        var result: (Data, Date?)?

        let coordinator = NSFileCoordinator(filePresenter: self)
        coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { readURL in
            guard let data = try? Data(contentsOf: readURL) else { return }
            let mtime = currentDiskModificationDate(for: readURL)
            result = (data, mtime)
        }
        if let result {
            return result
        }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (data, currentDiskModificationDate(for: url))
    }

    private func currentDiskModificationDate(for url: URL?) -> Date? {
        guard let url else { return nil }
        return (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
}

/// AppKit prewarms the save panel and its XPC services in addDocument, even
/// for a blank window. Keep clean documents discoverable via the public list
/// while leaving opening, file coordination and window creation to AppKit.
/// Once editing begins the panel cost is shared, so use normal registration
/// for the remainder of this process, including subsequent documents.
final class LeafDocumentController: NSDocumentController {
    private var pending: [LeafDocument] = []
    private var defersRegistration = true

    override var documents: [NSDocument] {
        pending.isEmpty ? super.documents : super.documents + pending
    }

    override func openDocument(
        withContentsOf url: URL,
        display displayDocument: Bool,
        completionHandler: @escaping (NSDocument?, Bool, (any Error)?) -> Void
    ) {
        if displayDocument {
            let canonical = WorkspaceDirectoryScanner.canonicalURL(url)
            LinkNavigationCoordinator.shared.beginNavigation(targetDocumentURL: canonical)
        }
        super.openDocument(
            withContentsOf: url,
            display: displayDocument,
            completionHandler: completionHandler
        )
    }

    override func openUntitledDocumentAndDisplay(_ displayDocument: Bool) throws -> NSDocument {
        if displayDocument {
            LinkNavigationCoordinator.shared.invalidateNavigation()
        }
        return try super.openUntitledDocumentAndDisplay(displayDocument)
    }

    override func addDocument(_ document: NSDocument) {
        if defersRegistration, let leaf = document as? LeafDocument, !leaf.isDocumentEdited {
            guard !pending.contains(leaf) else { return }
            pending.append(leaf)
            if leaf.fileURL != nil {
                noteNewRecentDocument(leaf)
            }
        } else {
            super.addDocument(document)
        }
    }

    override func removeDocument(_ document: NSDocument) {
        if let index = pending.firstIndex(where: { $0 === document }) {
            pending.remove(at: index)
        } else {
            super.removeDocument(document)
        }
    }

    func registerForEditing(_ document: LeafDocument) {
        guard pending.contains(document) else { return }
        defersRegistration = false
        let toRegister = pending
        pending.removeAll()
        for leaf in toRegister {
            super.addDocument(leaf)
        }
    }
}
