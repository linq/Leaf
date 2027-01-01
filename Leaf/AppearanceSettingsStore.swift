import AppKit
import Foundation
import LeafCore
import Observation

extension Notification.Name {
    static let leafAppearanceSettingsDidChange = Notification.Name("dev.leaf.appearanceSettingsDidChange")
}

/// RAII token that automatically unregisters a block-based NotificationCenter observer on deinit.
final class NotificationToken: @unchecked Sendable {
    private let center: NotificationCenter
    private let token: NSObjectProtocol

    init(
        center: NotificationCenter = .default,
        name: Notification.Name,
        object: Any? = nil,
        queue: OperationQueue? = .main,
        using block: @escaping @Sendable (Notification) -> Void
    ) {
        self.center = center
        self.token = center.addObserver(forName: name, object: object, queue: queue, using: block)
    }

    deinit {
        center.removeObserver(token)
    }
}

/// Persistent, observable appearance & typography store shared across Leaf windows and Preferences UI.
/// Supports injecting an isolated `UserDefaults` suite in tests.
@MainActor
@Observable
final class AppearanceSettingsStore {
    static let storageKey = "dev.leaf.editorPreferences.v1"
    static let shared = AppearanceSettingsStore()

    @ObservationIgnored
    private let userDefaults: UserDefaults
    @ObservationIgnored
    private var isRestoring = false

    var preferences: EditorPreferences {
        didSet {
            guard !isRestoring, preferences != oldValue else { return }
            persistAndNotify()
        }
    }

    var palette: LeafThemePalette {
        LeafTheme.palette(for: preferences.themePreset)
    }

    var isDefault: Bool {
        preferences == .default
    }

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        self.isRestoring = true
        self.preferences = Self.load(from: userDefaults)
        self.isRestoring = false
    }

    var themePreset: ThemePreset {
        get { preferences.themePreset }
        set { preferences.themePreset = newValue }
    }

    var bodyFontFamily: BodyFontFamily {
        get { preferences.bodyFontFamily }
        set { preferences.bodyFontFamily = newValue }
    }

    var fontSize: Double {
        get { preferences.fontSize }
        set { preferences.fontSize = newValue }
    }

    var lineHeightMultiple: Double {
        get { preferences.lineHeightMultiple }
        set { preferences.lineHeightMultiple = newValue }
    }

    var maxReadingWidth: Double {
        get { preferences.maxReadingWidth }
        set { preferences.maxReadingWidth = newValue }
    }

    var smoothCaretEnabled: Bool {
        get { preferences.smoothCaretEnabled }
        set { preferences.smoothCaretEnabled = newValue }
    }

    var typewriterModeEnabled: Bool {
        get { preferences.typewriterModeEnabled }
        set { preferences.typewriterModeEnabled = newValue }
    }

    var paragraphFocusEnabled: Bool {
        get { preferences.paragraphFocusEnabled }
        set { preferences.paragraphFocusEnabled = newValue }
    }

    func observeChanges(_ handler: @escaping @MainActor () -> Void) -> NotificationToken {
        NotificationToken(
            name: .leafAppearanceSettingsDidChange,
            object: self,
            queue: nil
        ) { _ in
            MainActor.assumeIsolated {
                handler()
            }
        }
    }

    func resetToDefaults() {
        preferences = .default
    }

    private func persistAndNotify() {
        if let data = try? JSONEncoder().encode(preferences) {
            userDefaults.set(data, forKey: Self.storageKey)
        }
        NotificationCenter.default.post(
            name: .leafAppearanceSettingsDidChange,
            object: self
        )
    }

    private static func load(from userDefaults: UserDefaults) -> EditorPreferences {
        guard let data = userDefaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(EditorPreferences.self, from: data) else {
            return .default
        }
        return decoded
    }
}
