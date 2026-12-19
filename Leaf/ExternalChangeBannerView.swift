import AppKit

/// Compact non-blocking top banner shown when the Document on disk was modified externally
/// while the current window has unsaved edits.
final class ExternalChangeBannerView: NSView {
    static let bannerHeight: CGFloat = 40

    let iconView = NSImageView()
    let messageLabel = NSTextField(labelWithString: "文件已在外部修改，与当前未保存编辑冲突")
    let reloadButton = NSButton(title: "加载磁盘版本", target: nil, action: nil)
    let keepButton = NSButton(title: "保留当前编辑", target: nil, action: nil)

    private let bottomHairline = NSView()
    private var themePalette: LeafThemePalette = LeafTheme.palette(for: .system)

    var onReloadDiskVersion: (() -> Void)?
    var onKeepCurrentEdits: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setupSubviews()
        applyAppearanceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func applyAppearance(palette: LeafThemePalette) {
        themePalette = palette
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.applyAppearanceColors()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.applyAppearanceColors()
        }
    }

    private func applyAppearanceColors() {
        layer?.backgroundColor = themePalette.bannerBackground.cgColor
        bottomHairline.layer?.backgroundColor = themePalette.border.cgColor
        iconView.contentTintColor = themePalette.secondaryText
        messageLabel.textColor = themePalette.primaryText
    }

    private func setupSubviews() {
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
        iconView.contentTintColor = .secondaryLabelColor
        addSubview(iconView)

        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        messageLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        messageLabel.textColor = .labelColor
        messageLabel.lineBreakMode = .byTruncatingTail
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(messageLabel)

        reloadButton.translatesAutoresizingMaskIntoConstraints = false
        reloadButton.bezelStyle = .rounded
        reloadButton.controlSize = .small
        reloadButton.target = self
        reloadButton.action = #selector(reloadClicked)
        addSubview(reloadButton)

        keepButton.translatesAutoresizingMaskIntoConstraints = false
        keepButton.bezelStyle = .rounded
        keepButton.controlSize = .small
        keepButton.target = self
        keepButton.action = #selector(keepClicked)
        addSubview(keepButton)

        bottomHairline.translatesAutoresizingMaskIntoConstraints = false
        bottomHairline.wantsLayer = true
        addSubview(bottomHairline)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.bannerHeight),

            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),

            messageLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            messageLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            messageLabel.trailingAnchor.constraint(lessThanOrEqualTo: reloadButton.leadingAnchor, constant: -12),

            keepButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            keepButton.centerYAnchor.constraint(equalTo: centerYAnchor),

            reloadButton.trailingAnchor.constraint(equalTo: keepButton.leadingAnchor, constant: -8),
            reloadButton.centerYAnchor.constraint(equalTo: centerYAnchor),

            bottomHairline.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomHairline.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomHairline.bottomAnchor.constraint(equalTo: bottomAnchor),
            bottomHairline.heightAnchor.constraint(equalToConstant: 1)
        ])
    }

    @objc private func reloadClicked() {
        onReloadDiskVersion?()
    }

    @objc private func keepClicked() {
        onKeepCurrentEdits?()
    }
}
