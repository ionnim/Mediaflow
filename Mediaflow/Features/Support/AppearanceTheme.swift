import SwiftUI

struct RGBColor: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double

    init(hex: UInt32) {
        red = Double((hex >> 16) & 0xff) / 255
        green = Double((hex >> 8) & 0xff) / 255
        blue = Double(hex & 0xff) / 255
    }

    var color: Color {
        Color(.sRGB, red: red, green: green, blue: blue)
    }

    /// Round-trips `init(hex:)`, for the handful of consumers that need the packed value back
    /// (the Top Shelf accent mirror). Rounds rather than truncates so 0xFF stays 0xFF.
    var hex: UInt32 {
        func channel(_ value: Double) -> UInt32 {
            UInt32(min(255, max(0, (value * 255).rounded())))
        }
        return channel(red) << 16 | channel(green) << 8 | channel(blue)
    }

    func contrastRatio(with other: RGBColor) -> Double {
        let high = max(relativeLuminance, other.relativeLuminance)
        let low = min(relativeLuminance, other.relativeLuminance)
        return (high + 0.05) / (low + 0.05)
    }

    static let white = RGBColor(hex: 0xFFFFFF)
    static let black = RGBColor(hex: 0x000000)

    /// What stays legible drawn on top of this colour. The threshold is not a taste value: white
    /// on a fill of relative luminance L scores 1.05 / (L + 0.05), which is exactly 3:1 at
    /// L = 0.30. Below it the app keeps its white label, at or above it the glyph goes dark and
    /// scores 7:1 or better, so the floor holds for any colour and not just today's catalog.
    var legibleForeground: RGBColor {
        relativeLuminance >= 0.30 ? .black : .white
    }

    /// The same colour one step darker, still fully opaque. A control that is accent-filled at all
    /// times has no room for a fill/no-fill focus step, so its resting state wears this and its
    /// focused state the accent itself. Mixed toward black in the gamma-encoded space the presets
    /// are authored in, which is where a layer blend would have happened anyway.
    func darkened(by amount: Double) -> RGBColor {
        let factor = 1 - amount
        func channel(_ value: Double) -> UInt32 {
            UInt32((min(1, max(0, value * factor)) * 255).rounded())
        }
        return RGBColor(hex: channel(red) << 16 | channel(green) << 8 | channel(blue))
    }

    private var relativeLuminance: Double {
        func linear(_ value: Double) -> Double {
            value <= 0.04045
                ? value / 12.92
                : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red)
            + 0.7152 * linear(green)
            + 0.0722 * linear(blue)
    }
}

struct AccentPalette: Equatable, Sendable {
    let control: RGBColor
    let navigation: RGBColor
    let focus: RGBColor

    /// What a label or glyph drawn on a `control` fill is painted in. Derived from the fill instead
    /// of authored per preset, so a new accent cannot ship without one.
    var foreground: RGBColor { control.legibleForeground }

    /// An always-filled control is darker at rest. Focus restores the control color while keeping
    /// the glyph legible in both states.
    var restingControl: RGBColor { control.darkened(by: Self.restingDarkening) }

    /// Named so the tests sweep the value the palette actually ships instead of a copy of it.
    static let restingDarkening: Double = 0.30
}

enum AccentPreset: String, CaseIterable, Identifiable, Sendable {
    case systemBlue = "system"
    case orange
    case violet
    case silver

    var id: String { rawValue }

    static func fromStoredRawValue(_ rawValue: String) -> Self? {
        switch rawValue {
        case "ocean", "mint", "rose", "sunset", "lavender", "cobalt", "emerald", "crimson",
             "amber", "amethyst", "cyan", "magenta", "lime", "ultraviolet", "solarOrange",
             "petrol", "burgundy", "indigo", "copper", "gold": .systemBlue
        default: Self(rawValue: rawValue)
        }
    }

    var palette: AccentPalette {
        switch self {
        case .systemBlue: .init(control: .init(hex: 0x007AFF), navigation: .init(hex: 0x006ADE), focus: .init(hex: 0x007AFF))
        case .orange: .init(control: .init(hex: 0xFF9500), navigation: .init(hex: 0xA15E00), focus: .init(hex: 0xFF9500))
        case .violet: .init(control: .init(hex: 0xAF52DE), navigation: .init(hex: 0x9C49C6), focus: .init(hex: 0xAF52DE))
        // The player's own white and grey rather than a colour (Blexbi): a light control fill wears
        // a dark label through `foreground`, and the darker grey carries navigation on light glass.
        case .silver: .init(control: .init(hex: 0xE5E5EA), navigation: .init(hex: 0x636366), focus: .init(hex: 0xE5E5EA))
        }
    }
}

extension AccentPreset {
    var title: String {
        switch self {
        case .systemBlue: String(localized: "appearance.accent.system", defaultValue: "System Blue")
        case .orange: String(localized: "appearance.accent.orange", defaultValue: "Orange")
        case .violet: String(localized: "appearance.accent.violet", defaultValue: "Violet")
        case .silver: String(localized: "appearance.accent.silver", defaultValue: "Silver")
        }
    }
}

enum BackgroundStyle: String, CaseIterable, Identifiable, Sendable {
    case graphiteGlass
    case oledBlack

    var id: String { rawValue }

    static func fromStoredRawValue(_ rawValue: String) -> Self? {
        switch rawValue {
        case "accentAurora", "cinemaNoir": .graphiteGlass
        default: Self(rawValue: rawValue)
        }
    }

    var title: String {
        switch self {
        case .graphiteGlass: String(localized: "appearance.background.graphite", defaultValue: "Graphite Glass")
        case .oledBlack: String(localized: "appearance.background.oled", defaultValue: "OLED Black")
        }
    }
}

enum InterfaceAppearance: String, Sendable {
    case automatic, light, dark

    init(fixed colorScheme: ColorScheme) {
        self = colorScheme == .dark ? .dark : .light
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .automatic: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

struct ResolvedAppearanceTheme: Equatable, Sendable {
    let background: BackgroundStyle
    let colorScheme: ColorScheme

    var palette: AccentPalette {
        let accent: RGBColor = colorScheme == .dark ? .white : .black
        return AccentPalette(control: accent, navigation: accent, focus: accent)
    }

    static let `default` = ResolvedAppearanceTheme(background: .graphiteGlass, colorScheme: .dark)
}
