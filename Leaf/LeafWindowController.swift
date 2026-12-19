import AppKit
import LeafCore

final class LeafWindowController: NSWindowController, NSMenuItemValidation {
    let canvasHost: EditorCanvasHost

    init(
        session: EditorSession,
        onUserEdit: @escaping () -> Void,
        onReloadExternalDiskVersion: (() -> Void)? = nil,
        onKeepCurrentEdits: (() -> Void)? = nil
    ) {
        self.canvasHost = EditorCanvasHost(session: session, onUserEdit: onUserEdit)
        self.canvasHost.onReloadExternalDiskVersion = onReloadExternalDiskVersion
        self.canvasHost.onKeepCurrentEdits = onKeepCurrentEdits
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 880, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .visible
        window.toolbar = nil
        window.tabbingMode = .preferred
        window.minSize = NSSize(width: 480, height: 360)
        window.contentView = canvasHost
        window.initialFirstResponder = canvasHost.initialFocusView
        window.center()
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    @objc func toggleSourceMode(_ sender: Any?) {
        canvasHost.toggleSourceMode(sender)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        canvasHost.validateMenuItem(menuItem)
    }
}
