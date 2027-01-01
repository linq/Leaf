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

/// Shared 60Hz cubic ease-out animation driver for interruptible AppKit/CoreGraphics transitions
/// (e.g. Typewriter scroll centering and Paragraph Focus fragment fading).
@MainActor
final class EaseOutAnimationDriver {
    private var timer: Timer?
    private var startTime: CFTimeInterval = 0
    private var duration: TimeInterval = 0
    private var onFrame: ((CGFloat) -> Void)?
    private var onComplete: (() -> Void)?

    var isRunning: Bool { timer != nil }

    func start(
        duration: TimeInterval,
        onFrame: @escaping (CGFloat) -> Void,
        onComplete: (() -> Void)? = nil
    ) {
        self.startTime = CACurrentMediaTime()
        self.duration = duration
        self.onFrame = onFrame
        self.onComplete = onComplete

        guard timer == nil else { return }
        let newTimer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        onFrame = nil
        onComplete = nil
    }

    private func tick() {
        let elapsed = CACurrentMediaTime() - startTime
        let progress = duration > 0 ? min(1.0, max(0.0, elapsed / duration)) : 1.0
        let eased = CGFloat(1.0 - pow(1.0 - progress, 3.0))
        onFrame?(eased)
        if progress >= 1.0 {
            let completion = onComplete
            stop()
            completion?()
        }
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
        case .light:
            return lightPalette
        case .midnight:
            return midnightPalette
        case .system:
            return systemPalette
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

    private static let lightPalette = LeafThemePalette(
        preset: .light,
        forcedAppearanceName: .aqua,
        canvasBackground: .textBackgroundColor,
        surfaceBackground: NSColor.controlBackgroundColor.withAlphaComponent(0.68),
        elevatedSurfaceBackground: NSColor.windowBackgroundColor.withAlphaComponent(0.92),
        headerTintBackground: NSColor.quaternaryLabelColor.withAlphaComponent(0.14),
        primaryText: srgb(0.200, 0.200, 0.200),
        secondaryText: srgb(0.467, 0.467, 0.467),
        tertiaryText: srgb(0.580, 0.580, 0.580),
        caretColor: srgb(0.000, 0.478, 1.000),
        accent: .controlAccentColor,
        link: srgb(0.255, 0.514, 0.769),
        border: NSColor.separatorColor.withAlphaComponent(0.62),
        subtleBorder: NSColor.separatorColor.withAlphaComponent(0.45),
        headingRule: srgb(0.933, 0.933, 0.933),
        thematicBreak: srgb(0.906, 0.906, 0.906),
        codeBlockBackground: srgb(0.973, 0.973, 0.973),
        codeBlockBorder: srgb(0.906, 0.918, 0.929),
        tableBorder: srgb(0.875, 0.886, 0.898),
        tableStripeBackground: srgb(0.973, 0.973, 0.973),
        taskCheckboxCheckedFill: srgb(0.925, 0.929, 0.933),
        htmlComment: srgb(0.635, 0.498, 0.012, 0.65),
        htmlPanelBackground: srgb(0.976, 0.976, 0.976),
        selectionFill: .selectedTextBackgroundColor,
        inlineCodeFill: srgb(0.953, 0.957, 0.957),
        inlineCodeBorder: srgb(0.906, 0.918, 0.929),
        blockquoteBarPrimary: srgb(0.875, 0.886, 0.898),
        blockquoteBarNested: srgb(0.918, 0.925, 0.933),
        sidebarTint: .clear,
        sidebarDivider: NSColor.separatorColor.withAlphaComponent(0.55),
        bannerBackground: NSColor.controlAccentColor.withAlphaComponent(0.08),
        findMatchFill: NSColor.systemYellow.withAlphaComponent(0.32),
        findActiveFill: NSColor.systemOrange.withAlphaComponent(0.55),
        findActiveStroke: NSColor.systemOrange.withAlphaComponent(0.92),
        syntaxKeyword: srgb(0.467, 0.000, 0.533),
        syntaxType: srgb(0.000, 0.333, 0.667),
        syntaxString: srgb(0.667, 0.067, 0.067),
        syntaxNumber: srgb(0.067, 0.400, 0.267),
        syntaxComment: srgb(0.667, 0.333, 0.000),
        syntaxAttribute: srgb(0.000, 0.000, 0.800),
        syntaxProperty: srgb(0.000, 0.333, 0.667)
    )

    private static let systemPalette = makeAdaptivePalette(
        preset: .system,
        light: lightPalette,
        dark: midnightPalette
    )

    private static func makeAdaptivePalette(
        preset: ThemePreset,
        light: LeafThemePalette,
        dark: LeafThemePalette
    ) -> LeafThemePalette {
        LeafThemePalette(
            preset: preset,
            forcedAppearanceName: nil,
            canvasBackground: adaptive(light: light.canvasBackground, dark: dark.canvasBackground),
            surfaceBackground: adaptive(light: light.surfaceBackground, dark: dark.surfaceBackground),
            elevatedSurfaceBackground: adaptive(light: light.elevatedSurfaceBackground, dark: dark.elevatedSurfaceBackground),
            headerTintBackground: adaptive(light: light.headerTintBackground, dark: dark.headerTintBackground),
            primaryText: adaptive(light: light.primaryText, dark: dark.primaryText),
            secondaryText: adaptive(light: light.secondaryText, dark: dark.secondaryText),
            tertiaryText: adaptive(light: light.tertiaryText, dark: dark.tertiaryText),
            caretColor: adaptive(light: light.caretColor, dark: dark.caretColor),
            accent: adaptive(light: light.accent, dark: dark.accent),
            link: adaptive(light: light.link, dark: dark.link),
            border: adaptive(light: light.border, dark: dark.border),
            subtleBorder: adaptive(light: light.subtleBorder, dark: dark.subtleBorder),
            headingRule: adaptive(light: light.headingRule, dark: dark.headingRule),
            thematicBreak: adaptive(light: light.thematicBreak, dark: dark.thematicBreak),
            codeBlockBackground: adaptive(light: light.codeBlockBackground, dark: dark.codeBlockBackground),
            codeBlockBorder: adaptive(light: light.codeBlockBorder, dark: dark.codeBlockBorder),
            tableBorder: adaptive(light: light.tableBorder, dark: dark.tableBorder),
            tableStripeBackground: adaptive(light: light.tableStripeBackground, dark: dark.tableStripeBackground),
            taskCheckboxCheckedFill: adaptive(light: light.taskCheckboxCheckedFill, dark: dark.taskCheckboxCheckedFill),
            htmlComment: adaptive(light: light.htmlComment, dark: dark.htmlComment),
            htmlPanelBackground: adaptive(light: light.htmlPanelBackground, dark: dark.htmlPanelBackground),
            selectionFill: adaptive(light: light.selectionFill, dark: dark.selectionFill),
            inlineCodeFill: adaptive(light: light.inlineCodeFill, dark: dark.inlineCodeFill),
            inlineCodeBorder: adaptive(light: light.inlineCodeBorder, dark: dark.inlineCodeBorder),
            blockquoteBarPrimary: adaptive(light: light.blockquoteBarPrimary, dark: dark.blockquoteBarPrimary),
            blockquoteBarNested: adaptive(light: light.blockquoteBarNested, dark: dark.blockquoteBarNested),
            sidebarTint: adaptive(light: light.sidebarTint, dark: dark.sidebarTint),
            sidebarDivider: adaptive(light: light.sidebarDivider, dark: dark.sidebarDivider),
            bannerBackground: adaptive(light: light.bannerBackground, dark: dark.bannerBackground),
            findMatchFill: adaptive(light: light.findMatchFill, dark: dark.findMatchFill),
            findActiveFill: adaptive(light: light.findActiveFill, dark: dark.findActiveFill),
            findActiveStroke: adaptive(light: light.findActiveStroke, dark: dark.findActiveStroke),
            syntaxKeyword: adaptive(light: light.syntaxKeyword, dark: dark.syntaxKeyword),
            syntaxType: adaptive(light: light.syntaxType, dark: dark.syntaxType),
            syntaxString: adaptive(light: light.syntaxString, dark: dark.syntaxString),
            syntaxNumber: adaptive(light: light.syntaxNumber, dark: dark.syntaxNumber),
            syntaxComment: adaptive(light: light.syntaxComment, dark: dark.syntaxComment),
            syntaxAttribute: adaptive(light: light.syntaxAttribute, dark: dark.syntaxAttribute),
            syntaxProperty: adaptive(light: light.syntaxProperty, dark: dark.syntaxProperty)
        )
    }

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
