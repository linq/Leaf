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

        #expect(ThemePreset.allCases == [.system, .warmPaper, .midnight])
        #expect(BodyFontFamily.allCases == [.system, .serif, .rounded, .monospace])
        #expect(ThemePreset.system.forcesDarkAppearance == false)
        #expect(ThemePreset.warmPaper.forcesDarkAppearance == false)
        #expect(ThemePreset.midnight.forcesDarkAppearance == true)
    }

    @Test("preferences clamp out-of-range font size, line height, and reading width and round-trip via JSON")
    func preferencesClampAndRoundTripJSON() throws {
        let tooSmall = EditorPreferences(
            themePreset: .warmPaper,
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
