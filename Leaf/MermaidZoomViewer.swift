import AppKit
import CoreGraphics
import LeafCore

/// Native zoomable and pannable overlay viewer for inspecting large Mermaid diagrams.
@MainActor
final class MermaidZoomViewerController: NSWindowController, NSWindowDelegate {
    private let canvasView: MermaidZoomCanvasView
    private let toolbarPill = NSView()
    private let zoomOutButton = NSButton()
    private let zoomResetButton = NSButton(title: "100%", target: nil, action: nil)
    private let zoomInButton = NSButton()
    private let fitButton = NSButton()
    private let copyPNGButton = NSButton()
    private let closeButton = NSButton()

    private let palette: LeafThemePalette
    private let onCopyPNG: () -> Void
    private let onExportPNG: () -> Void
    private let onExportSVG: () -> Void
    var onClose: (() -> Void)?

    init(
        output: MermaidRenderOutput,
        palette: LeafThemePalette,
        parentWindow: NSWindow?,
        onCopyPNG: @escaping () -> Void,
        onExportPNG: @escaping () -> Void,
        onExportSVG: @escaping () -> Void
    ) {
        self.palette = palette
        self.onCopyPNG = onCopyPNG
        self.onExportPNG = onExportPNG
        self.onExportSVG = onExportSVG
        self.canvasView = MermaidZoomCanvasView(output: output, palette: palette)

        let screenFrame = parentWindow?.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let targetWidth = min(max(640, output.logicalSize.width + 120), screenFrame.width * 0.86)
        let targetHeight = min(max(460, output.logicalSize.height + 120), screenFrame.height * 0.86)
        let originX = screenFrame.midX - targetWidth / 2
        let originY = screenFrame.midY - targetHeight / 2

        let panel = MermaidZoomPanel(
            contentRect: NSRect(x: originX, y: originY, width: targetWidth, height: targetHeight),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = false
        panel.minSize = NSSize(width: 420, height: 320)
        panel.appearance = palette.forcedAppearance
        panel.backgroundColor = palette.canvasBackground
        panel.isReleasedWhenClosed = false

        super.init(window: panel)
        panel.delegate = self
        panel.onEscape = { [weak self] in
            self?.close()
        }
        setupUI(in: panel)
        canvasView.onZoomChanged = { [weak self] zoom in
            self?.updateZoomLabel(zoom)
        }
        canvasView.fitToViewport()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func present() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(canvasView)
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
    }

    private func setupUI(in window: NSWindow) {
        let root = NSView(frame: window.contentLayoutRect)
        root.wantsLayer = true
        root.autoresizingMask = [.width, .height]
        window.contentView = root

        canvasView.frame = root.bounds
        canvasView.autoresizingMask = [.width, .height]
        root.addSubview(canvasView)

        toolbarPill.wantsLayer = true
        toolbarPill.translatesAutoresizingMaskIntoConstraints = false
        toolbarPill.layer?.cornerRadius = 8
        toolbarPill.layer?.borderWidth = 1
        toolbarPill.layer?.backgroundColor = palette.elevatedSurfaceBackground.cgColor
        toolbarPill.layer?.borderColor = palette.border.cgColor
        root.addSubview(toolbarPill)

        configureIconButton(zoomOutButton, symbol: "minus", toolTip: "缩小 (-)", action: #selector(zoomOutClicked))
        configureIconButton(zoomInButton, symbol: "plus", toolTip: "放大 (+)", action: #selector(zoomInClicked))
        configureIconButton(fitButton, symbol: "arrow.up.left.and.arrow.down.right", toolTip: "适配窗口 (F)", action: #selector(fitClicked))
        configureIconButton(copyPNGButton, symbol: "doc.on.doc", toolTip: "复制为 PNG", action: #selector(copyPNGClicked))
        configureIconButton(closeButton, symbol: "xmark", toolTip: "关闭 (Esc)", action: #selector(closeClicked))

        zoomResetButton.bezelStyle = .recessed
        zoomResetButton.isBordered = false
        zoomResetButton.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        zoomResetButton.contentTintColor = palette.primaryText
        zoomResetButton.toolTip = "重置为 1:1 (0)"
        zoomResetButton.target = self
        zoomResetButton.action = #selector(resetOneToOneClicked)

        let exportButton = NSButton()
        configureIconButton(exportButton, symbol: "square.and.arrow.up", toolTip: "导出 PNG / SVG", action: #selector(exportMenuClicked(_:)))

        let stack = NSStackView(views: [
            zoomOutButton,
            zoomResetButton,
            zoomInButton,
            makeSeparator(),
            fitButton,
            copyPNGButton,
            exportButton,
            makeSeparator(),
            closeButton
        ])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        toolbarPill.addSubview(stack)

        NSLayoutConstraint.activate([
            toolbarPill.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            toolbarPill.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: toolbarPill.topAnchor),
            stack.bottomAnchor.constraint(equalTo: toolbarPill.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: toolbarPill.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: toolbarPill.trailingAnchor),
            zoomResetButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
    }

    private func configureIconButton(_ button: NSButton, symbol: String, toolTip: String, action: Selector) {
        button.bezelStyle = .recessed
        button.isBordered = false
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: toolTip)
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        button.contentTintColor = palette.primaryText
        button.toolTip = toolTip
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 24),
            button.heightAnchor.constraint(equalToConstant: 24)
        ])
    }

    private func makeSeparator() -> NSView {
        let sep = NSView()
        sep.wantsLayer = true
        sep.layer?.backgroundColor = palette.subtleBorder.cgColor
        sep.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            sep.widthAnchor.constraint(equalToConstant: 1),
            sep.heightAnchor.constraint(equalToConstant: 14)
        ])
        return sep
    }

    private func updateZoomLabel(_ zoom: CGFloat) {
        zoomResetButton.title = "\(Int((zoom * 100).rounded()))%"
    }

    @objc private func zoomOutClicked() { canvasView.zoom(byFactor: 0.8) }
    @objc private func zoomInClicked() { canvasView.zoom(byFactor: 1.25) }
    @objc private func resetOneToOneClicked() { canvasView.resetToActualSize() }
    @objc private func fitClicked() { canvasView.fitToViewport() }
    @objc private func copyPNGClicked() { onCopyPNG() }
    @objc private func closeClicked() { close() }

    @objc private func exportMenuClicked(_ sender: NSButton) {
        let menu = NSMenu()
        let pngItem = NSMenuItem(title: "导出为 PNG…", action: #selector(triggerExportPNG), keyEquivalent: "")
        pngItem.target = self
        menu.addItem(pngItem)
        let svgItem = NSMenuItem(title: "导出为 SVG…", action: #selector(triggerExportSVG), keyEquivalent: "")
        svgItem.target = self
        menu.addItem(svgItem)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func triggerExportPNG() { onExportPNG() }
    @objc private func triggerExportSVG() { onExportSVG() }
}

private final class MermaidZoomPanel: NSPanel {
    var onEscape: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onEscape?()
            return
        }
        super.keyDown(with: event)
    }
}

private final class MermaidZoomCanvasView: NSView {
    private let output: MermaidRenderOutput
    private let palette: LeafThemePalette

    private var zoomScale: CGFloat = 1.0
    private var panOffset: CGPoint = .zero
    private var lastDragPoint: NSPoint?

    private let minZoom: CGFloat = 0.2
    private let maxZoom: CGFloat = 6.0

    var onZoomChanged: ((CGFloat) -> Void)?

    override var acceptsFirstResponder: Bool { true }

    init(output: MermaidRenderOutput, palette: LeafThemePalette) {
        self.output = output
        self.palette = palette
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func fitToViewport() {
        let padding: CGFloat = 48
        let availW = max(120, bounds.width - padding * 2)
        let availH = max(120, bounds.height - padding * 2)
        let fit = min(1.0, min(availW / max(1, output.logicalSize.width), availH / max(1, output.logicalSize.height)))
        zoomScale = max(minZoom, min(maxZoom, fit))
        panOffset = .zero
        onZoomChanged?(zoomScale)
        needsDisplay = true
    }

    func resetToActualSize() {
        zoomScale = 1.0
        panOffset = .zero
        onZoomChanged?(zoomScale)
        needsDisplay = true
    }

    func zoom(byFactor factor: CGFloat, anchorInView: NSPoint? = nil) {
        let oldZoom = zoomScale
        let newZoom = max(minZoom, min(maxZoom, oldZoom * factor))
        guard abs(newZoom - oldZoom) > 0.001 else { return }
        if let anchor = anchorInView {
            let center = NSPoint(x: bounds.midX + panOffset.x, y: bounds.midY + panOffset.y)
            let dx = anchor.x - center.x
            let dy = anchor.y - center.y
            let ratio = newZoom / oldZoom
            panOffset.x -= dx * (ratio - 1)
            panOffset.y -= dy * (ratio - 1)
        }
        zoomScale = newZoom
        onZoomChanged?(zoomScale)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        ctx.setFillColor(palette.canvasBackground.cgColor)
        ctx.fill(bounds)

        let drawW = output.logicalSize.width * zoomScale
        let drawH = output.logicalSize.height * zoomScale
        let rect = CGRect(
            x: floor(bounds.midX - drawW / 2 + panOffset.x),
            y: floor(bounds.midY - drawH / 2 + panOffset.y),
            width: drawW,
            height: drawH
        )
        ctx.interpolationQuality = .high
        ctx.draw(output.image, in: rect)
    }

    override func magnify(with event: NSEvent) {
        let anchor = convert(event.locationInWindow, from: nil)
        zoom(byFactor: max(0.5, 1.0 + event.magnification), anchorInView: anchor)
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            let anchor = convert(event.locationInWindow, from: nil)
            let factor = 1.0 + max(-0.3, min(0.3, event.scrollingDeltaY * 0.01))
            zoom(byFactor: factor, anchorInView: anchor)
        } else {
            panOffset.x += event.scrollingDeltaX
            panOffset.y -= event.scrollingDeltaY
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.clickCount == 2 {
            if abs(zoomScale - 1.0) < 0.05 {
                fitToViewport()
            } else {
                resetToActualSize()
            }
            return
        }
        lastDragPoint = convert(event.locationInWindow, from: nil)
        NSCursor.closedHand.push()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let last = lastDragPoint else { return }
        let current = convert(event.locationInWindow, from: nil)
        panOffset.x += current.x - last.x
        panOffset.y += current.y - last.y
        lastDragPoint = current
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if lastDragPoint != nil {
            lastDragPoint = nil
            NSCursor.pop()
        }
    }

    override func keyDown(with event: NSEvent) {
        guard let chars = event.charactersIgnoringModifiers?.lowercased() else {
            super.keyDown(with: event)
            return
        }
        switch chars {
        case "+", "=":
            zoom(byFactor: 1.25)
        case "-", "_":
            zoom(byFactor: 0.8)
        case "0":
            resetToActualSize()
        case "f":
            fitToViewport()
        default:
            super.keyDown(with: event)
        }
    }
}
