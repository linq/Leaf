import AppKit
import LeafCore
import SwiftUI

struct PreferencesView: View {
    @Bindable var store: AppearanceSettingsStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 20) {
            themeSection

            Divider()
                .opacity(0.45)

            typographySection

            Divider()
                .opacity(0.45)

            motionSection
        }
        .padding(.horizontal, 22)
        .padding(.top, 20)
        .padding(.bottom, 18)
        .frame(width: 448)
        .fixedSize(horizontal: true, vertical: true)
    }

    private var themeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("主题")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                ForEach(ThemePreset.allCases) { preset in
                    ThemePresetCard(
                        preset: preset,
                        isSelected: store.themePreset == preset,
                        colorScheme: colorScheme
                    ) {
                        store.themePreset = preset
                    }
                }
            }
        }
    }

    private var typographySection: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("排版")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                Text("正文字体")
                    .font(.system(size: 13))
                    .frame(width: 72, alignment: .leading)

                Picker("", selection: $store.bodyFontFamily) {
                    ForEach(BodyFontFamily.allCases) { family in
                        Text(family.displayName).tag(family)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            sliderRow(
                title: "字号",
                value: $store.fontSize,
                range: EditorPreferences.fontSizeRange,
                step: 1.0,
                valueLabel: "\(Int(store.fontSize.rounded())) pt"
            )

            sliderRow(
                title: "行高",
                value: $store.lineHeightMultiple,
                range: EditorPreferences.lineHeightRange,
                step: 0.05,
                valueLabel: String(format: "%.2f×", store.lineHeightMultiple)
            )

            sliderRow(
                title: "阅读宽度",
                value: $store.maxReadingWidth,
                range: EditorPreferences.maxReadingWidthRange,
                step: 20.0,
                valueLabel: "\(Int(store.maxReadingWidth.rounded())) pt"
            )
        }
    }

    private var motionSection: some View {
        HStack {
            Toggle("顺滑光标移动", isOn: $store.smoothCaretEnabled)
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.system(size: 13))

            Spacer()

            Button("恢复默认") {
                store.resetToDefaults()
            }
            .buttonStyle(.borderless)
            .font(.system(size: 12.5))
            .foregroundStyle(store.isDefault ? .tertiary : .secondary)
            .disabled(store.isDefault)
        }
    }

    private func sliderRow(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        valueLabel: String
    ) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 13))
                .frame(width: 72, alignment: .leading)

            Slider(value: value, in: range, step: step)

            Text(valueLabel)
                .font(.system(size: 12, weight: .regular).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 54, alignment: .trailing)
        }
    }
}

private struct ThemePresetCard: View {
    let preset: ThemePreset
    let isSelected: Bool
    let colorScheme: ColorScheme
    let action: () -> Void

    var body: some View {
        let swatch = ThemeSwatchPreview.preview(for: preset, colorScheme: colorScheme)
        Button(action: action) {
            VStack(spacing: 7) {
                Group {
                    if preset == .system {
                        let lightSwatch = ThemeSwatchPreview.preview(for: .light, colorScheme: .light)
                        let darkSwatch = ThemeSwatchPreview.preview(for: .midnight, colorScheme: .dark)
                        ZStack {
                            swatchPreview(lightSwatch)
                            swatchPreview(darkSwatch)
                                .mask {
                                    HStack(spacing: 0) {
                                        Color.clear
                                        Color.black
                                    }
                                }
                        }
                    } else {
                        swatchPreview(swatch)
                    }
                }
                .frame(height: 60)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(
                            isSelected ? swatch.accent : Color.primary.opacity(0.14),
                            lineWidth: isSelected ? 2 : 1
                        )
                )

                Text(preset.displayName)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? .primary : .secondary)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("leaf.preferences.theme.\(preset.rawValue)")
    }

    private func swatchPreview(_ swatch: ThemeSwatchPreview) -> some View {
        HStack(spacing: 0) {
            Rectangle()
                .fill(swatch.sidebar)
                .frame(width: 26)
                .overlay(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 4) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(swatch.accent.opacity(0.75))
                            .frame(width: 14, height: 3)
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(swatch.secondaryText.opacity(0.45))
                            .frame(width: 12, height: 2.5)
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(swatch.secondaryText.opacity(0.35))
                            .frame(width: 15, height: 2.5)
                    }
                    .padding(.top, 10)
                    .padding(.leading, 5)
                }

            Rectangle()
                .fill(swatch.canvas)
                .overlay(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 5) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(swatch.text.opacity(0.85))
                            .frame(width: 44, height: 4.5)
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(swatch.secondaryText.opacity(0.55))
                            .frame(width: 68, height: 3)
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(swatch.secondaryText.opacity(0.45))
                            .frame(width: 56, height: 3)
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(swatch.accent.opacity(0.75))
                            .frame(width: 28, height: 3)
                    }
                    .padding(.top, 10)
                    .padding(.leading, 9)
                }
        }
    }
}

/// Native macOS Settings window controller hosting the SwiftUI PreferencesView.
@MainActor
final class PreferencesWindowController: NSWindowController {
    let store: AppearanceSettingsStore
    private var settingsObserver: NotificationToken?

    init(store: AppearanceSettingsStore = .shared) {
        self.store = store
        let hostingController = NSHostingController(rootView: PreferencesView(store: store))
        let window = NSWindow(contentViewController: hostingController)
        window.title = "设置"
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        applyThemeAppearance()
        settingsObserver = store.observeChanges { [weak self] in
            self?.applyThemeAppearance()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func present() {
        applyThemeAppearance()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    private func applyThemeAppearance() {
        window?.appearance = store.palette.forcedAppearance
    }
}
