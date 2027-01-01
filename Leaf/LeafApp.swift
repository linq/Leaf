import AppKit
import LeafCore

@main
final class LeafAppDelegate: NSObject, NSApplicationDelegate {
    private var preferencesWindowController: PreferencesWindowController?

    static func main() {
        let app = NSApplication.shared
        let delegate = LeafAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) {
            app.run()
        }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // AppKit uses the first controller created during launch as the shared instance.
        _ = LeafDocumentController()
        NSWindow.allowsAutomaticWindowTabbing = true
        installMainMenu()
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    @MainActor
    func application(_ application: NSApplication, open urls: [URL]) {
        var markdownURLs: [URL] = []
        var folderURLs: [URL] = []
        var seenPaths: Set<String> = []

        for url in urls where url.isFileURL {
            let canonical = WorkspaceDirectoryScanner.canonicalURL(url)
            guard seenPaths.insert(canonical.path).inserted else { continue }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: canonical.path, isDirectory: &isDir) else {
                continue
            }
            if isDir.boolValue {
                folderURLs.append(canonical)
            } else if WorkspaceDirectoryScanner.isMarkdownDocument(canonical) {
                markdownURLs.append(canonical)
            }
        }

        if let folderURL = folderURLs.first {
            if let existingController = NSApplication.shared.keyWindow?.windowController as? LeafWindowController {
                existingController.openWorkspace(url: folderURL, revealSidebar: true, animated: true)
            } else if let document = (try? NSDocumentController.shared.openUntitledDocumentAndDisplay(true)) as? LeafDocument,
                      let controller = document.windowControllers.first as? LeafWindowController {
                controller.openWorkspace(url: folderURL, revealSidebar: true, animated: true)
            }
        }

        guard !markdownURLs.isEmpty else { return }

        if let activeController = (NSApplication.shared.keyWindow?.windowController as? LeafWindowController)
            ?? (NSApplication.shared.mainWindow?.windowController as? LeafWindowController) {
            activeController.openDroppedMarkdownFiles(markdownURLs)
            return
        }

        let cleanPlaceholders = NSDocumentController.shared.documents.compactMap { doc -> LeafDocument? in
            guard let leafDoc = doc as? LeafDocument, leafDoc.isCleanUntitledPlaceholder else {
                return nil
            }
            return leafDoc
        }
        Task { @MainActor in
            var openedAny = false
            for fileURL in markdownURLs {
                if (try? await NSDocumentController.shared.openDocument(withContentsOf: fileURL, display: true)) != nil {
                    openedAny = true
                }
            }
            if openedAny {
                for placeholder in cleanPlaceholders where placeholder.session.workspaceURL == nil {
                    placeholder.closeIfStillPlaceholder()
                }
            }
        }
    }

    @MainActor
    @objc func openSettings(_ sender: Any?) {
        if preferencesWindowController == nil {
            preferencesWindowController = PreferencesWindowController(store: .shared)
        }
        preferencesWindowController?.present()
    }

    /// Fallback handler for File -> Open Workspace… when zero Document windows are currently open.
    @MainActor
    @objc func openWorkspace(_ sender: Any?) {
        LeafWindowController.presentWorkspaceOpenPanel(
            for: nil,
            initialDirectory: WorkspaceCoordinator.shared.activeWorkspaceURL
        ) { folderURL in
            if let existingController = NSApplication.shared.keyWindow?.windowController as? LeafWindowController {
                existingController.openWorkspace(url: folderURL, revealSidebar: true, animated: true)
                return
            }
            if let document = (try? NSDocumentController.shared.openUntitledDocumentAndDisplay(true)) as? LeafDocument,
               let controller = document.windowControllers.first as? LeafWindowController {
                controller.openWorkspace(url: folderURL, revealSidebar: true, animated: true)
            }
        }
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "Leaf")
        appMenu.addItem(withTitle: "About Leaf", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Settings…", action: #selector(LeafAppDelegate.openSettings(_:)), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Leaf", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Leaf", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // File menu (native NSDocument multi-window & tabs)
        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "New", action: #selector(NSDocumentController.newDocument(_:)), keyEquivalent: "n")
        fileMenu.addItem(withTitle: "Open…", action: #selector(NSDocumentController.openDocument(_:)), keyEquivalent: "o")
        let openWorkspace = fileMenu.addItem(
            withTitle: "Open Workspace…",
            action: #selector(LeafWindowController.openWorkspace(_:)),
            keyEquivalent: "O"
        )
        openWorkspace.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileMenu.addItem(withTitle: "Save…", action: #selector(NSDocument.save(_:)), keyEquivalent: "s")
        let duplicate = fileMenu.addItem(withTitle: "Duplicate", action: #selector(NSDocument.duplicate(_:)), keyEquivalent: "S")
        duplicate.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(withTitle: "Rename…", action: #selector(NSDocument.rename(_:)), keyEquivalent: "")
        fileMenu.addItem(withTitle: "Move To…", action: #selector(NSDocument.move(_:)), keyEquivalent: "")
        let revertMenuItem = NSMenuItem(title: "Revert To", action: nil, keyEquivalent: "")
        let revertSubmenu = NSMenu(title: "Revert To")
        revertSubmenu.addItem(withTitle: "Last Saved", action: #selector(NSDocument.revertToSaved(_:)), keyEquivalent: "")
        revertSubmenu.addItem(withTitle: "Browse All Versions…", action: #selector(NSDocument.browseVersions(_:)), keyEquivalent: "")
        revertMenuItem.submenu = revertSubmenu
        fileMenu.addItem(revertMenuItem)
        fileMenu.addItem(.separator())
        fileMenu.addItem(
            withTitle: "Check Unused Images…",
            action: #selector(LeafWindowController.checkUnusedAssets(_:)),
            keyEquivalent: ""
        )
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // Edit menu
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        let pastePlainItem = editMenu.addItem(
            withTitle: "Paste as Plain Text",
            action: #selector(NSTextView.pasteAsPlainText(_:)),
            keyEquivalent: "V"
        )
        pastePlainItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())

        // Find submenu
        let findMenuItem = NSMenuItem(title: "Find", action: nil, keyEquivalent: "")
        let findSubmenu = NSMenu(title: "Find")
        findSubmenu.addItem(
            withTitle: "Find…",
            action: #selector(EditorCanvasHost.showFindBar(_:)),
            keyEquivalent: "f"
        )
        let findAndReplaceItem = findSubmenu.addItem(
            withTitle: "Find and Replace…",
            action: #selector(EditorCanvasHost.showFindAndReplaceBar(_:)),
            keyEquivalent: "f"
        )
        findAndReplaceItem.keyEquivalentModifierMask = [.command, .option]
        findSubmenu.addItem(
            withTitle: "Find Next",
            action: #selector(EditorCanvasHost.findNext(_:)),
            keyEquivalent: "g"
        )
        let findPrevItem = findSubmenu.addItem(
            withTitle: "Find Previous",
            action: #selector(EditorCanvasHost.findPrevious(_:)),
            keyEquivalent: "G"
        )
        findPrevItem.keyEquivalentModifierMask = [.command, .shift]
        findMenuItem.submenu = findSubmenu
        editMenu.addItem(findMenuItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Edit Link…", action: #selector(FlowTextView.editLink(_:)), keyEquivalent: "k")
        let insertTableItem = editMenu.addItem(
            withTitle: "Insert Table",
            action: #selector(EditorCanvasHost.insertTable(_:)),
            keyEquivalent: "t"
        )
        insertTableItem.keyEquivalentModifierMask = [.command, .option]
        editMenu.addItem(
            withTitle: "Add Property",
            action: #selector(EditorCanvasHost.addFrontMatterProperty(_:)),
            keyEquivalent: ""
        )
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // View menu
        let viewMenuItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        let toggleSidebarItem = viewMenu.addItem(
            withTitle: "Show Sidebar",
            action: #selector(LeafWindowController.toggleSidebar(_:)),
            keyEquivalent: "s"
        )
        toggleSidebarItem.keyEquivalentModifierMask = [.command, .control]
        let showWorkspaceItem = viewMenu.addItem(
            withTitle: "Workspace Documents",
            action: #selector(LeafWindowController.showWorkspaceSidebar(_:)),
            keyEquivalent: "1"
        )
        showWorkspaceItem.keyEquivalentModifierMask = [.command, .control]
        let showOutlineItem = viewMenu.addItem(
            withTitle: "Document Outline",
            action: #selector(LeafWindowController.showOutlineSidebar(_:)),
            keyEquivalent: "2"
        )
        showOutlineItem.keyEquivalentModifierMask = [.command, .control]
        viewMenu.addItem(.separator())
        let typewriterItem = viewMenu.addItem(
            withTitle: "Typewriter Mode",
            action: #selector(EditorCanvasHost.toggleTypewriterMode(_:)),
            keyEquivalent: "t"
        )
        typewriterItem.keyEquivalentModifierMask = [.command, .control]
        let paragraphFocusItem = viewMenu.addItem(
            withTitle: "Paragraph Focus",
            action: #selector(EditorCanvasHost.toggleParagraphFocus(_:)),
            keyEquivalent: "F"
        )
        paragraphFocusItem.keyEquivalentModifierMask = [.command, .shift]
        viewMenu.addItem(.separator())
        viewMenu.addItem(
            withTitle: "Source Mode",
            action: #selector(EditorCanvasHost.toggleSourceMode(_:)),
            keyEquivalent: "/"
        )
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        // Window menu (native macOS window tabbing)
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Merge All Windows", action: #selector(NSWindow.mergeAllWindows(_:)), keyEquivalent: "")
        windowMenu.addItem(withTitle: "Show Previous Tab", action: #selector(NSWindow.selectPreviousTab(_:)), keyEquivalent: "")
        windowMenu.addItem(withTitle: "Show Next Tab", action: #selector(NSWindow.selectNextTab(_:)), keyEquivalent: "")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApplication.shared.mainMenu = mainMenu
        NSApplication.shared.windowsMenu = windowMenu
    }
}
