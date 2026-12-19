import AppKit
import LeafCore
import QuartzCore
import SwiftUI

// MARK: - Motion Timing Specification (120–180ms Interruptible Core Animation)

enum LeafMotion {
    static let allowedDurationRange: ClosedRange<TimeInterval> = 0.12...0.18
    static let standardDuration: TimeInterval = 0.15
    static let compactDuration: TimeInterval = 0.14
    static let dismissDuration: TimeInterval = 0.12
    static let caretDuration: TimeInterval = 0.135

    static var easeOutTimingFunction: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
    }

    static var springSettleTimingFunction: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.22, 1.08, 0.36, 1.0)
    }
}

// MARK: - Typography Resolution

enum LeafTypography {
    static func bodyFont(
        family: BodyFontFamily,
        size: CGFloat,
        weight: NSFont.Weight = .regular
    ) -> NSFont {
        let clampedSize = max(10, size)
        switch family {
        case .system:
            let fontName: String
            if weight >= .bold {
                fontName = "HelveticaNeue-Bold"
            } else if weight >= .semibold {
                fontName = "HelveticaNeue-Bold"
            } else if weight >= .medium {
                fontName = "HelveticaNeue-Medium"
            } else {
                fontName = "HelveticaNeue"
            }
            return NSFont(name: fontName, size: clampedSize) ?? NSFont.systemFont(ofSize: clampedSize, weight: weight)
        case .serif:
            let base = NSFont.systemFont(ofSize: clampedSize, weight: weight)
            if let descriptor = base.fontDescriptor.withDesign(.serif),
               let font = NSFont(descriptor: descriptor, size: clampedSize) {
                return font
            }
            return NSFont(name: "Georgia", size: clampedSize) ?? base
        case .rounded:
            let base = NSFont.systemFont(ofSize: clampedSize, weight: weight)
            if let descriptor = base.fontDescriptor.withDesign(.rounded),
               let font = NSFont(descriptor: descriptor, size: clampedSize) {
                return font
            }
            return base
        case .monospace:
            return NSFont.monospacedSystemFont(ofSize: clampedSize, weight: weight)
        }
    }

    static func styledFont(from base: NSFont, style: InlineStyle) -> NSFont {
        if style.contains(.code) || style.contains(.htmlComment) {
            let monoSize = max(11.0, (base.pointSize * 0.85 * 2.0).rounded() / 2.0)
            return NSFont.monospacedSystemFont(ofSize: monoSize, weight: .regular)
        }

        var descriptorTraits = base.fontDescriptor.symbolicTraits
        var managerTraits: NSFontTraitMask = []
        if style.contains(.bold) {
            descriptorTraits.insert(.bold)
            managerTraits.insert(.boldFontMask)
        }
        if style.contains(.italic) {
            descriptorTraits.insert(.italic)
            managerTraits.insert(.italicFontMask)
        }
        guard !managerTraits.isEmpty else {
            return base
        }

        // Preserve font design (.serif / .rounded / .monospace) by transforming the descriptor first.
        let updatedDescriptor = base.fontDescriptor.withSymbolicTraits(descriptorTraits)
        if let converted = NSFont(descriptor: updatedDescriptor, size: base.pointSize) {
            let resultTraits = converted.fontDescriptor.symbolicTraits
            let boldOK = !style.contains(.bold) || resultTraits.contains(.bold)
            let italicOK = !style.contains(.italic) || resultTraits.contains(.italic)
            if boldOK && italicOK {
                return converted
            }
        }
        return NSFontManager.shared.convert(base, toHaveTrait: managerTraits)
    }
}

// MARK: - Adaptive macOS 26 Theme Palette

struct LeafThemePalette {
    let preset: ThemePreset
    let forcedAppearanceName: NSAppearance.Name?

    let canvasBackground: NSColor
    let surfaceBackground: NSColor
    let elevatedSurfaceBackground: NSColor
    let headerTintBackground: NSColor

    let primaryText: NSColor
    let secondaryText: NSColor
    let tertiaryText: NSColor
    let caretColor: NSColor
    let accent: NSColor
    let link: NSColor

    let border: NSColor
    let subtleBorder: NSColor
    let headingRule: NSColor
    let thematicBreak: NSColor
    let codeBlockBackground: NSColor
    let codeBlockBorder: NSColor
    let tableBorder: NSColor
    let tableStripeBackground: NSColor
    let taskCheckboxCheckedFill: NSColor
    let htmlComment: NSColor
    let htmlPanelBackground: NSColor
    let selectionFill: NSColor

    let inlineCodeFill: NSColor
    let inlineCodeBorder: NSColor
    let blockquoteBarPrimary: NSColor
    let blockquoteBarNested: NSColor

    let sidebarTint: NSColor
    let sidebarDivider: NSColor
    let bannerBackground: NSColor

    let findMatchFill: NSColor
    let findActiveFill: NSColor
    let findActiveStroke: NSColor

    let syntaxKeyword: NSColor
    let syntaxType: NSColor
    let syntaxString: NSColor
    let syntaxNumber: NSColor
    let syntaxComment: NSColor
    let syntaxAttribute: NSColor
    let syntaxProperty: NSColor

    var forcedAppearance: NSAppearance? {
        forcedAppearanceName.flatMap { NSAppearance(named: $0) }
    }

    func syntaxColor(for kind: SyntaxTokenKind) -> NSColor {
        switch kind {
        case .keyword: return syntaxKeyword
        case .type: return syntaxType
        case .string: return syntaxString
        case .number: return syntaxNumber
        case .comment: return syntaxComment
        case .attribute: return syntaxAttribute
        case .property: return syntaxProperty
        }
    }
}

enum LeafTheme {
    static func palette(for preset: ThemePreset) -> LeafThemePalette {
        switch preset {
        case .system:
            return systemPalette
        case .warmPaper:
            return warmPaperPalette
        case .midnight:
            return midnightPalette
        }
    }

    /// Computes the WCAG 2.1 contrast ratio between foreground and background colors resolved under an appearance.
    static func contrastRatio(
        foreground: NSColor,
        background: NSColor,
        appearance: NSAppearance
    ) -> Double {
        var fgLuminance = 0.0
        var bgLuminance = 0.0
        appearance.performAsCurrentDrawingAppearance {
            let resolvedBG = sRGBColor(background)
            let resolvedFG = alphaComposite(foreground: sRGBColor(foreground), over: resolvedBG)
            fgLuminance = relativeLuminance(resolvedFG)
            bgLuminance = relativeLuminance(resolvedBG)
        }
        let lighter = max(fgLuminance, bgLuminance)
        let darker = min(fgLuminance, bgLuminance)
        return (lighter + 0.05) / (darker + 0.05)
    }

    // MARK: - Curated Presets

    private static let systemPalette = LeafThemePalette(
        preset: .system,
        forcedAppearanceName: nil,
        canvasBackground: .textBackgroundColor,
        surfaceBackground: NSColor.controlBackgroundColor.withAlphaComponent(0.68),
        elevatedSurfaceBackground: NSColor.windowBackgroundColor.withAlphaComponent(0.92),
        headerTintBackground: NSColor.quaternaryLabelColor.withAlphaComponent(0.14),
        primaryText: adaptive(
            light: srgb(0.200, 0.200, 0.200),
            dark: .labelColor
        ),
        secondaryText: adaptive(
            light: srgb(0.467, 0.467, 0.467),
            dark: .secondaryLabelColor
        ),
        tertiaryText: adaptive(
            light: srgb(0.580, 0.580, 0.580),
            dark: .tertiaryLabelColor
        ),
        caretColor: adaptive(
            light: srgb(0.000, 0.478, 1.000),
            dark: srgb(0.039, 0.518, 1.000)
        ),
        accent: .controlAccentColor,
        link: adaptive(
            light: srgb(0.255, 0.514, 0.769),
            dark: srgb(0.420, 0.675, 0.945)
        ),
        border: NSColor.separatorColor.withAlphaComponent(0.62),
        subtleBorder: NSColor.separatorColor.withAlphaComponent(0.45),
        headingRule: adaptive(
            light: srgb(0.933, 0.933, 0.933),
            dark: NSColor.separatorColor.withAlphaComponent(0.38)
        ),
        thematicBreak: adaptive(
            light: srgb(0.906, 0.906, 0.906),
            dark: NSColor.separatorColor.withAlphaComponent(0.45)
        ),
        codeBlockBackground: adaptive(
            light: srgb(0.973, 0.973, 0.973),
            dark: NSColor.controlBackgroundColor.withAlphaComponent(0.68)
        ),
        codeBlockBorder: adaptive(
            light: srgb(0.906, 0.918, 0.929),
            dark: NSColor.separatorColor.withAlphaComponent(0.52)
        ),
        tableBorder: adaptive(
            light: srgb(0.875, 0.886, 0.898),
            dark: NSColor.separatorColor.withAlphaComponent(0.45)
        ),
        tableStripeBackground: adaptive(
            light: srgb(0.973, 0.973, 0.973),
            dark: NSColor.controlBackgroundColor.withAlphaComponent(0.42)
        ),
        taskCheckboxCheckedFill: adaptive(
            light: srgb(0.925, 0.929, 0.933),
            dark: NSColor.controlBackgroundColor.withAlphaComponent(0.85)
        ),
        htmlComment: adaptive(
            light: srgb(0.635, 0.498, 0.012, 0.65),
            dark: srgb(0.855, 0.725, 0.310, 0.72)
        ),
        htmlPanelBackground: adaptive(
            light: srgb(0.976, 0.976, 0.976),
            dark: NSColor.controlBackgroundColor.withAlphaComponent(0.52)
        ),
        selectionFill: .selectedTextBackgroundColor,
        inlineCodeFill: adaptive(
            light: srgb(0.953, 0.957, 0.957),
            dark: NSColor.labelColor.withAlphaComponent(0.085)
        ),
        inlineCodeBorder: adaptive(
            light: srgb(0.906, 0.918, 0.929),
            dark: NSColor.separatorColor.withAlphaComponent(0.24)
        ),
        blockquoteBarPrimary: adaptive(
            light: srgb(0.875, 0.886, 0.898),
            dark: NSColor.controlAccentColor.withAlphaComponent(0.55)
        ),
        blockquoteBarNested: adaptive(
            light: srgb(0.918, 0.925, 0.933),
            dark: NSColor.controlAccentColor.withAlphaComponent(0.28)
        ),
        sidebarTint: .clear,
        sidebarDivider: NSColor.separatorColor.withAlphaComponent(0.55),
        bannerBackground: NSColor.controlAccentColor.withAlphaComponent(0.08),
        findMatchFill: NSColor.systemYellow.withAlphaComponent(0.32),
        findActiveFill: NSColor.systemOrange.withAlphaComponent(0.55),
        findActiveStroke: NSColor.systemOrange.withAlphaComponent(0.92),
        syntaxKeyword: adaptive(
            light: srgb(0.467, 0.000, 0.533),
            dark: srgb(0.847, 0.494, 0.878)
        ),
        syntaxType: adaptive(
            light: srgb(0.000, 0.333, 0.667),
            dark: srgb(0.427, 0.722, 0.969)
        ),
        syntaxString: adaptive(
            light: srgb(0.667, 0.067, 0.067),
            dark: srgb(0.945, 0.545, 0.463)
        ),
        syntaxNumber: adaptive(
            light: srgb(0.067, 0.400, 0.267),
            dark: srgb(0.518, 0.835, 0.678)
        ),
        syntaxComment: adaptive(
            light: srgb(0.667, 0.333, 0.000),
            dark: srgb(0.549, 0.600, 0.675)
        ),
        syntaxAttribute: adaptive(
            light: srgb(0.000, 0.000, 0.800),
            dark: srgb(0.957, 0.722, 0.427)
        ),
        syntaxProperty: adaptive(
            light: srgb(0.000, 0.333, 0.667),
            dark: srgb(0.569, 0.776, 0.980)
        )
    )

    private static let warmPaperPalette = LeafThemePalette(
        preset: .warmPaper,
        forcedAppearanceName: nil,
        canvasBackground: adaptive(
            light: srgb(0.978, 0.967, 0.939),
            dark: srgb(0.122, 0.110, 0.098)
        ),
        surfaceBackground: adaptive(
            light: srgb(0.946, 0.927, 0.888),
            dark: srgb(0.161, 0.145, 0.129)
        ),
        elevatedSurfaceBackground: adaptive(
            light: srgb(0.968, 0.955, 0.922, 0.96),
            dark: srgb(0.188, 0.169, 0.149, 0.96)
        ),
        headerTintBackground: adaptive(
            light: srgb(0.922, 0.898, 0.851),
            dark: srgb(0.192, 0.173, 0.153)
        ),
        primaryText: adaptive(
            light: srgb(0.165, 0.145, 0.122),
            dark: srgb(0.925, 0.898, 0.851)
        ),
        secondaryText: adaptive(
            light: srgb(0.388, 0.349, 0.302),
            dark: srgb(0.690, 0.651, 0.596)
        ),
        tertiaryText: adaptive(
            light: srgb(0.545, 0.498, 0.439),
            dark: srgb(0.522, 0.486, 0.439)
        ),
        caretColor: adaptive(
            light: srgb(0.643, 0.380, 0.184),
            dark: srgb(0.847, 0.608, 0.345)
        ),
        accent: adaptive(
            light: srgb(0.643, 0.380, 0.184),
            dark: srgb(0.847, 0.608, 0.345)
        ),
        link: adaptive(
            light: srgb(0.569, 0.322, 0.141),
            dark: srgb(0.878, 0.651, 0.396)
        ),
        border: adaptive(
            light: srgb(0.847, 0.808, 0.741),
            dark: srgb(0.275, 0.247, 0.216)
        ),
        subtleBorder: adaptive(
            light: srgb(0.878, 0.843, 0.784),
            dark: srgb(0.231, 0.208, 0.180)
        ),
        headingRule: adaptive(
            light: srgb(0.898, 0.867, 0.816),
            dark: srgb(0.231, 0.208, 0.180)
        ),
        thematicBreak: adaptive(
            light: srgb(0.867, 0.831, 0.773),
            dark: srgb(0.255, 0.227, 0.196)
        ),
        codeBlockBackground: adaptive(
            light: srgb(0.946, 0.927, 0.888),
            dark: srgb(0.161, 0.145, 0.129)
        ),
        codeBlockBorder: adaptive(
            light: srgb(0.878, 0.843, 0.784),
            dark: srgb(0.247, 0.220, 0.192)
        ),
        tableBorder: adaptive(
            light: srgb(0.878, 0.843, 0.784),
            dark: srgb(0.247, 0.220, 0.192)
        ),
        tableStripeBackground: adaptive(
            light: srgb(0.955, 0.938, 0.902),
            dark: srgb(0.153, 0.137, 0.122)
        ),
        taskCheckboxCheckedFill: adaptive(
            light: srgb(0.910, 0.882, 0.831),
            dark: srgb(0.220, 0.196, 0.169)
        ),
        htmlComment: adaptive(
            light: srgb(0.600, 0.467, 0.040, 0.65),
            dark: srgb(0.839, 0.710, 0.300, 0.70)
        ),
        htmlPanelBackground: adaptive(
            light: srgb(0.955, 0.938, 0.902),
            dark: srgb(0.153, 0.137, 0.122)
        ),
        selectionFill: adaptive(
            light: srgb(0.855, 0.725, 0.569, 0.42),
            dark: srgb(0.847, 0.608, 0.345, 0.30)
        ),
        inlineCodeFill: adaptive(
            light: srgb(0.486, 0.392, 0.282, 0.10),
            dark: srgb(0.925, 0.898, 0.851, 0.09)
        ),
        inlineCodeBorder: adaptive(
            light: srgb(0.588, 0.490, 0.376, 0.24),
            dark: srgb(0.847, 0.784, 0.698, 0.20)
        ),
        blockquoteBarPrimary: adaptive(
            light: srgb(0.643, 0.380, 0.184, 0.60),
            dark: srgb(0.847, 0.608, 0.345, 0.62)
        ),
        blockquoteBarNested: adaptive(
            light: srgb(0.643, 0.380, 0.184, 0.30),
            dark: srgb(0.847, 0.608, 0.345, 0.30)
        ),
        sidebarTint: adaptive(
            light: srgb(0.961, 0.941, 0.902, 0.42),
            dark: srgb(0.133, 0.118, 0.102, 0.48)
        ),
        sidebarDivider: adaptive(
            light: srgb(0.831, 0.792, 0.725, 0.78),
            dark: srgb(0.275, 0.247, 0.216, 0.78)
        ),
        bannerBackground: adaptive(
            light: srgb(0.643, 0.380, 0.184, 0.10),
            dark: srgb(0.847, 0.608, 0.345, 0.12)
        ),
        findMatchFill: adaptive(
            light: srgb(0.945, 0.769, 0.220, 0.36),
            dark: srgb(0.910, 0.745, 0.255, 0.30)
        ),
        findActiveFill: adaptive(
            light: srgb(0.886, 0.494, 0.157, 0.52),
            dark: srgb(0.922, 0.553, 0.208, 0.52)
        ),
        findActiveStroke: adaptive(
            light: srgb(0.765, 0.380, 0.102, 0.90),
            dark: srgb(0.961, 0.647, 0.314, 0.92)
        ),
        syntaxKeyword: adaptive(
            light: srgb(0.584, 0.200, 0.365),
            dark: srgb(0.886, 0.490, 0.604)
        ),
        syntaxType: adaptive(
            light: srgb(0.145, 0.439, 0.451),
            dark: srgb(0.455, 0.765, 0.749)
        ),
        syntaxString: adaptive(
            light: srgb(0.678, 0.267, 0.165),
            dark: srgb(0.914, 0.576, 0.427)
        ),
        syntaxNumber: adaptive(
            light: srgb(0.188, 0.380, 0.620),
            dark: srgb(0.525, 0.725, 0.941)
        ),
        syntaxComment: adaptive(
            light: srgb(0.545, 0.498, 0.439),
            dark: srgb(0.522, 0.486, 0.439)
        ),
        syntaxAttribute: adaptive(
            light: srgb(0.663, 0.400, 0.114),
            dark: srgb(0.898, 0.682, 0.365)
        ),
        syntaxProperty: adaptive(
            light: srgb(0.369, 0.318, 0.569),
            dark: srgb(0.710, 0.647, 0.902)
        )
    )

    // Catppuccin Macchiato — https://catppuccin.com/palette/
    private enum Macchiato {
        static let base = srgb(0x24273A)
        static let mantle = srgb(0x1E2030)
        static let crust = srgb(0x181926)
        static let surface0 = srgb(0x363A4F)
        static let surface1 = srgb(0x494D64)
        static let overlay2 = srgb(0x939AB7)
        static let subtext0 = srgb(0xA5ADCB)
        static let text = srgb(0xCAD3F5)
        static let rosewater = srgb(0xF4DBD6)
        static let mauve = srgb(0xC6A0F6)
        static let peach = srgb(0xF5A97F)
        static let yellow = srgb(0xEED49F)
        static let green = srgb(0xA6DA95)
        static let teal = srgb(0x8BD5CA)
        static let blue = srgb(0x8AADF4)
        static let lavender = srgb(0xB7BDF8)
    }

    private static let midnightPalette = LeafThemePalette(
        preset: .midnight,
        forcedAppearanceName: .darkAqua,
        canvasBackground: Macchiato.base,
        surfaceBackground: Macchiato.mantle,
        elevatedSurfaceBackground: Macchiato.surface0.withAlphaComponent(0.96),
        headerTintBackground: Macchiato.surface0,
        primaryText: Macchiato.text,
        secondaryText: Macchiato.subtext0,
        tertiaryText: Macchiato.overlay2,
        caretColor: Macchiato.rosewater,
        accent: Macchiato.lavender,
        link: Macchiato.blue,
        border: Macchiato.surface1,
        subtleBorder: Macchiato.surface0,
        headingRule: Macchiato.surface0,
        thematicBreak: Macchiato.surface1,
        codeBlockBackground: Macchiato.mantle,
        codeBlockBorder: Macchiato.surface0,
        tableBorder: Macchiato.surface1,
        tableStripeBackground: Macchiato.mantle,
        taskCheckboxCheckedFill: Macchiato.surface1,
        htmlComment: Macchiato.overlay2,
        htmlPanelBackground: Macchiato.mantle,
        selectionFill: Macchiato.lavender.withAlphaComponent(0.22),
        // Inline code is drawn over selection and find highlights.
        inlineCodeFill: Macchiato.text.withAlphaComponent(0.11),
        inlineCodeBorder: Macchiato.overlay2.withAlphaComponent(0.22),
        blockquoteBarPrimary: Macchiato.lavender.withAlphaComponent(0.72),
        blockquoteBarNested: Macchiato.lavender.withAlphaComponent(0.32),
        sidebarTint: Macchiato.crust.withAlphaComponent(0.72),
        sidebarDivider: Macchiato.surface0,
        bannerBackground: Macchiato.lavender.withAlphaComponent(0.12),
        findMatchFill: Macchiato.yellow.withAlphaComponent(0.18),
        findActiveFill: Macchiato.peach.withAlphaComponent(0.30),
        findActiveStroke: Macchiato.peach,
        syntaxKeyword: Macchiato.mauve,
        syntaxType: Macchiato.yellow,
        syntaxString: Macchiato.green,
        syntaxNumber: Macchiato.peach,
        syntaxComment: Macchiato.overlay2,
        syntaxAttribute: Macchiato.teal,
        syntaxProperty: Macchiato.blue
    )

    // MARK: - Color Helpers

    private static func srgb(_ hex: UInt32) -> NSColor {
        srgb(
            CGFloat((hex >> 16) & 0xFF) / 255,
            CGFloat((hex >> 8) & 0xFF) / 255,
            CGFloat(hex & 0xFF) / 255
        )
    }

    private static func srgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> NSColor {
        NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    private static func adaptive(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark ? dark : light
        }
    }

    private static func sRGBColor(_ color: NSColor) -> NSColor {
        color.usingColorSpace(.sRGB) ?? color
    }

    private static func alphaComposite(foreground: NSColor, over background: NSColor) -> NSColor {
        let alpha = foreground.alphaComponent
        guard alpha < 1.0 else { return foreground }
        let r = foreground.redComponent * alpha + background.redComponent * (1.0 - alpha)
        let g = foreground.greenComponent * alpha + background.greenComponent * (1.0 - alpha)
        let b = foreground.blueComponent * alpha + background.blueComponent * (1.0 - alpha)
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }

    private static func relativeLuminance(_ color: NSColor) -> Double {
        func linearize(_ channel: CGFloat) -> Double {
            let c = Double(max(0, min(1, channel)))
            return c <= 0.04045 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
        }
        let r = linearize(color.redComponent)
        let g = linearize(color.greenComponent)
        let b = linearize(color.blueComponent)
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }
}

// MARK: - Theme Swatch Preview Colors (for Preferences UI)

struct ThemeSwatchPreview {
    let canvas: Color
    let sidebar: Color
    let text: Color
    let secondaryText: Color
    let accent: Color

    static func preview(for preset: ThemePreset, colorScheme: ColorScheme) -> ThemeSwatchPreview {
        let palette = LeafTheme.palette(for: preset)
        let targetAppearanceName: NSAppearance.Name = palette.forcedAppearanceName
            ?? (colorScheme == .dark ? .darkAqua : .aqua)
        let appearance = NSAppearance(named: targetAppearanceName) ?? NSAppearance.currentDrawing()

        var canvas = NSColor.textBackgroundColor
        var sidebar = NSColor.controlBackgroundColor
        var text = NSColor.labelColor
        var secondary = NSColor.secondaryLabelColor
        var accent = NSColor.controlAccentColor

        appearance.performAsCurrentDrawingAppearance {
            canvas = palette.canvasBackground.usingColorSpace(.sRGB) ?? palette.canvasBackground
            sidebar = palette.surfaceBackground.usingColorSpace(.sRGB) ?? palette.surfaceBackground
            text = palette.primaryText.usingColorSpace(.sRGB) ?? palette.primaryText
            secondary = palette.secondaryText.usingColorSpace(.sRGB) ?? palette.secondaryText
            accent = palette.accent.usingColorSpace(.sRGB) ?? palette.accent
        }

        return ThemeSwatchPreview(
            canvas: Color(nsColor: canvas),
            sidebar: Color(nsColor: sidebar),
            text: Color(nsColor: text),
            secondaryText: Color(nsColor: secondary),
            accent: Color(nsColor: accent)
        )
    }
}
