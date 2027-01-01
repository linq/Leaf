import Foundation
import Testing
@testable import LeafCore

@Suite("Editor Preferences, Theme Presets, and Typography Tokens")
struct EditorPreferencesTests {
    @Test("default preferences match Leaf v1 baseline typography and adaptive system theme")
    func defaultPreferencesMatchBaseline() {
        let defaults = EditorPreferences.default

        #expect(defaults.themePreset == .system)
        #expect(defaults.bodyFontFamily == .system)
        #expect(defaults.fontSize == 16.0)
        #expect(defaults.lineHeightMultiple == 1.45)
        #expect(defaults.maxReadingWidth == 800.0)
        #expect(defaults.smoothCaretEnabled == true)
        #expect(defaults.typewriterModeEnabled == false)
        #expect(defaults.paragraphFocusEnabled == false)

        #expect(ThemePreset.allCases == [.light, .midnight, .system])
        #expect(ThemePreset.light.displayName == "浅色")
        #expect(ThemePreset.midnight.displayName == "深邃暗色")
        #expect(ThemePreset.system.displayName == "自动")
        #expect(BodyFontFamily.allCases == [.system, .serif, .rounded, .monospace])
        #expect(ThemePreset.light.forcesLightAppearance == true)
        #expect(ThemePreset.light.forcesDarkAppearance == false)
        #expect(ThemePreset.midnight.forcesLightAppearance == false)
        #expect(ThemePreset.midnight.forcesDarkAppearance == true)
        #expect(ThemePreset.system.forcesLightAppearance == false)
        #expect(ThemePreset.system.forcesDarkAppearance == false)
    }

    @Test("preferences clamp out-of-range font size, line height, and reading width and round-trip via JSON")
    func preferencesClampAndRoundTripJSON() throws {
        let tooSmall = EditorPreferences(
            themePreset: .light,
            bodyFontFamily: .serif,
            fontSize: 4.0,
            lineHeightMultiple: 0.5,
            maxReadingWidth: 200.0,
            smoothCaretEnabled: false
        )
        #expect(tooSmall.fontSize == EditorPreferences.fontSizeRange.lowerBound)
        #expect(tooSmall.lineHeightMultiple == EditorPreferences.lineHeightRange.lowerBound)
        #expect(tooSmall.maxReadingWidth == EditorPreferences.maxReadingWidthRange.lowerBound)
        #expect(tooSmall.smoothCaretEnabled == false)

        let tooLarge = EditorPreferences(
            themePreset: .midnight,
            bodyFontFamily: .monospace,
            fontSize: 99.0,
            lineHeightMultiple: 5.0,
            maxReadingWidth: 4000.0,
            smoothCaretEnabled: true
        )
        #expect(tooLarge.fontSize == EditorPreferences.fontSizeRange.upperBound)
        #expect(tooLarge.lineHeightMultiple == EditorPreferences.lineHeightRange.upperBound)
        #expect(tooLarge.maxReadingWidth == EditorPreferences.maxReadingWidthRange.upperBound)

        let encoded = try JSONEncoder().encode(tooSmall)
        let decoded = try JSONDecoder().decode(EditorPreferences.self, from: encoded)
        #expect(decoded == tooSmall)

        // Decoding corrupted/out-of-bounds values from disk also clamps safely.
        let rawJSON = """
        {
          "themePreset": "midnight",
          "bodyFontFamily": "rounded",
          "fontSize": 200,
          "lineHeightMultiple": 0.1,
          "maxReadingWidth": 100,
          "smoothCaretEnabled": true
        }
        """
        let decodedClamped = try JSONDecoder().decode(EditorPreferences.self, from: Data(rawJSON.utf8))
        #expect(decodedClamped.themePreset == .midnight)
        #expect(decodedClamped.bodyFontFamily == .rounded)
        #expect(decodedClamped.fontSize == EditorPreferences.fontSizeRange.upperBound)
        #expect(decodedClamped.lineHeightMultiple == EditorPreferences.lineHeightRange.lowerBound)
        #expect(decodedClamped.maxReadingWidth == EditorPreferences.maxReadingWidthRange.lowerBound)

        // Removed legacy presets (e.g. `warmPaper`) fall back cleanly to `.system` without losing other settings.
        let legacyJSON = """
        {
          "themePreset": "warmPaper",
          "bodyFontFamily": "serif",
          "fontSize": 18,
          "lineHeightMultiple": 1.6,
          "maxReadingWidth": 720,
          "smoothCaretEnabled": false
        }
        """
        let decodedLegacy = try JSONDecoder().decode(EditorPreferences.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.themePreset == .system)
        #expect(decodedLegacy.bodyFontFamily == .serif)
        #expect(decodedLegacy.fontSize == 18.0)
        #expect(decodedLegacy.lineHeightMultiple == 1.6)
        #expect(decodedLegacy.maxReadingWidth == 720.0)
        #expect(decodedLegacy.smoothCaretEnabled == false)
        #expect(decodedLegacy.typewriterModeEnabled == false)
        #expect(decodedLegacy.paragraphFocusEnabled == false)
    }

    @Test("writing mode preferences round-trip independently and remain backward compatible with legacy JSON")
    func writingModePreferencesRoundTripAndLegacyCompatibility() throws {
        let typewriterOnly = EditorPreferences(typewriterModeEnabled: true)
        #expect(typewriterOnly.typewriterModeEnabled == true)
        #expect(typewriterOnly.paragraphFocusEnabled == false)

        let focusOnly = EditorPreferences(paragraphFocusEnabled: true)
        #expect(focusOnly.typewriterModeEnabled == false)
        #expect(focusOnly.paragraphFocusEnabled == true)

        let both = EditorPreferences(typewriterModeEnabled: true, paragraphFocusEnabled: true)
        let encoded = try JSONEncoder().encode(both)
        let decoded = try JSONDecoder().decode(EditorPreferences.self, from: encoded)
        #expect(decoded == both)
        #expect(decoded.typewriterModeEnabled == true)
        #expect(decoded.paragraphFocusEnabled == true)

        // Legacy payload missing both writing-mode keys decodes cleanly to false.
        let minimalLegacyJSON = """
        {
          "themePreset": "light",
          "fontSize": 17
        }
        """
        let decodedMinimal = try JSONDecoder().decode(EditorPreferences.self, from: Data(minimalLegacyJSON.utf8))
        #expect(decodedMinimal.themePreset == .light)
        #expect(decodedMinimal.fontSize == 17.0)
        #expect(decodedMinimal.typewriterModeEnabled == false)
        #expect(decodedMinimal.paragraphFocusEnabled == false)
    }

    @Test("typography metrics scale headings, code, and tables proportionally from body font size")
    func typographyMetricsScaleProportionally() {
        let baseline = EditorPreferences.default
        #expect(baseline.headingFontSize(level: 1) == 36.0)
        #expect(baseline.headingFontSize(level: 2) == 28.0)
        #expect(baseline.headingFontSize(level: 3) == 24.0)
        #expect(baseline.headingFontSize(level: 4) == 20.0)
        #expect(baseline.headingFontSize(level: 5) == 16.0)
        #expect(baseline.headingFontSize(level: 6) == 16.0)
        #expect(baseline.codeBlockFontSize == 13.5)
        #expect(baseline.sourceModeFontSize == 14.0)
        #expect(baseline.tableHeaderFontSize == 16.0)
        #expect(baseline.tableBodyFontSize == 16.0)

        let larger = EditorPreferences(fontSize: 20.0, lineHeightMultiple: 1.70)
        #expect(larger.headingFontSize(level: 1) > baseline.headingFontSize(level: 1))
        #expect(larger.headingFontSize(level: 1) > larger.headingFontSize(level: 2))
        #expect(larger.headingFontSize(level: 2) > larger.fontSize)
        #expect(larger.codeBlockFontSize > baseline.codeBlockFontSize)
        #expect(larger.tableBodyFontSize > baseline.tableBodyFontSize)
        #expect(larger.headingLineHeightMultiple > baseline.headingLineHeightMultiple)
    }
}
