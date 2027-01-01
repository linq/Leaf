import Foundation

/// Curated, restrained built-in theme presets tailored for macOS 26.
public enum ThemePreset: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    /// Fixed light appearance using Leaf's crisp light palette.
    case light
    /// Fixed dark appearance inspired by Catppuccin Macchiato with a lavender accent.
    case midnight
    /// Follows macOS Light and Dark appearance, switching automatically between Light and Midnight.
    case system

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .light: return "浅色"
        case .midnight: return "深邃暗色"
        case .system: return "自动"
        }
    }

    /// Whether this preset locks the window appearance to Light Aqua regardless of system mode.
    public var forcesLightAppearance: Bool {
        self == .light
    }

    /// Whether this preset locks the window appearance to Dark Aqua regardless of system mode.
    public var forcesDarkAppearance: Bool {
        self == .midnight
    }
}

/// Body font family choices available in Leaf preferences.
public enum BodyFontFamily: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case system
    case serif
    case rounded
    case monospace

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system: return "系统无衬线"
        case .serif: return "衬线"
        case .rounded: return "圆体"
        case .monospace: return "等宽"
        }
    }
}

/// Pure, Codable, Sendable value model for Leaf's persisted theme, typography, and motion preferences.
public struct EditorPreferences: Equatable, Hashable, Codable, Sendable {
    public static let fontSizeRange: ClosedRange<Double> = 13.0...24.0
    public static let lineHeightRange: ClosedRange<Double> = 1.20...2.00
    public static let maxReadingWidthRange: ClosedRange<Double> = 560.0...1040.0

    public static let `default` = EditorPreferences()

    public var themePreset: ThemePreset
    public var bodyFontFamily: BodyFontFamily
    public var fontSize: Double {
        didSet { fontSize = Self.clampFontSize(fontSize) }
    }
    public var lineHeightMultiple: Double {
        didSet { lineHeightMultiple = Self.clampLineHeight(lineHeightMultiple) }
    }
    public var maxReadingWidth: Double {
        didSet { maxReadingWidth = Self.clampMaxReadingWidth(maxReadingWidth) }
    }
    public var smoothCaretEnabled: Bool
    public var typewriterModeEnabled: Bool
    public var paragraphFocusEnabled: Bool

    public init(
        themePreset: ThemePreset = .system,
        bodyFontFamily: BodyFontFamily = .system,
        fontSize: Double = 16.0,
        lineHeightMultiple: Double = 1.45,
        maxReadingWidth: Double = 800.0,
        smoothCaretEnabled: Bool = true,
        typewriterModeEnabled: Bool = false,
        paragraphFocusEnabled: Bool = false
    ) {
        self.themePreset = themePreset
        self.bodyFontFamily = bodyFontFamily
        self.fontSize = Self.clampFontSize(fontSize)
        self.lineHeightMultiple = Self.clampLineHeight(lineHeightMultiple)
        self.maxReadingWidth = Self.clampMaxReadingWidth(maxReadingWidth)
        self.smoothCaretEnabled = smoothCaretEnabled
        self.typewriterModeEnabled = typewriterModeEnabled
        self.paragraphFocusEnabled = paragraphFocusEnabled
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawThemePreset = try container.decodeIfPresent(String.self, forKey: .themePreset)
        let themePreset = rawThemePreset.flatMap(ThemePreset.init(rawValue:)) ?? .system
        let bodyFontFamily = try container.decodeIfPresent(BodyFontFamily.self, forKey: .bodyFontFamily) ?? .system
        let fontSize = try container.decodeIfPresent(Double.self, forKey: .fontSize) ?? 16.0
        let lineHeightMultiple = try container.decodeIfPresent(Double.self, forKey: .lineHeightMultiple) ?? 1.45
        let maxReadingWidth = try container.decodeIfPresent(Double.self, forKey: .maxReadingWidth) ?? 800.0
        let smoothCaretEnabled = try container.decodeIfPresent(Bool.self, forKey: .smoothCaretEnabled) ?? true
        let typewriterModeEnabled = try container.decodeIfPresent(Bool.self, forKey: .typewriterModeEnabled) ?? false
        let paragraphFocusEnabled = try container.decodeIfPresent(Bool.self, forKey: .paragraphFocusEnabled) ?? false

        self.init(
            themePreset: themePreset,
            bodyFontFamily: bodyFontFamily,
            fontSize: fontSize,
            lineHeightMultiple: lineHeightMultiple,
            maxReadingWidth: maxReadingWidth,
            smoothCaretEnabled: smoothCaretEnabled,
            typewriterModeEnabled: typewriterModeEnabled,
            paragraphFocusEnabled: paragraphFocusEnabled
        )
    }

    // MARK: - Proportional Typography Metrics

    public var fontScale: Double {
        fontSize / 16.0
    }

    public func headingFontSize(level: Int) -> Double {
        let baseSize: Double
        switch level {
        case 1: baseSize = 36.0
        case 2: baseSize = 28.0
        case 3: baseSize = 24.0
        case 4: baseSize = 20.0
        case 5: baseSize = 16.0
        default: baseSize = 16.0
        }
        return (baseSize * fontScale * 2.0).rounded() / 2.0
    }

    public var headingLineHeightMultiple: Double {
        let scaled = 1.12 + (lineHeightMultiple - 1.45) * 0.45
        return max(1.05, min(1.45, (scaled * 100.0).rounded() / 100.0))
    }

    public var codeBlockFontSize: Double {
        max(11.5, ((13.5 * fontScale) * 2.0).rounded() / 2.0)
    }

    public var codeBlockLineHeight: Double {
        max(19.0, (codeBlockFontSize * 1.60).rounded())
    }

    public var sourceModeFontSize: Double {
        max(12.0, ((14.0 * fontScale) * 2.0).rounded() / 2.0)
    }

    public var sourceModeLineHeight: Double {
        max(18.0, (sourceModeFontSize * 1.57).rounded())
    }

    public var tableHeaderFontSize: Double {
        max(12.0, ((16.0 * fontScale) * 2.0).rounded() / 2.0)
    }

    public var tableBodyFontSize: Double {
        max(12.0, ((16.0 * fontScale) * 2.0).rounded() / 2.0)
    }

    // MARK: - Clamping

    public static func clampFontSize(_ value: Double) -> Double {
        guard value.isFinite else { return 16.0 }
        return min(fontSizeRange.upperBound, max(fontSizeRange.lowerBound, value))
    }

    public static func clampLineHeight(_ value: Double) -> Double {
        guard value.isFinite else { return 1.45 }
        let clamped = min(lineHeightRange.upperBound, max(lineHeightRange.lowerBound, value))
        return (clamped * 100.0).rounded() / 100.0
    }

    public static func clampMaxReadingWidth(_ value: Double) -> Double {
        guard value.isFinite else { return 800.0 }
        return min(maxReadingWidthRange.upperBound, max(maxReadingWidthRange.lowerBound, value.rounded()))
    }
}
