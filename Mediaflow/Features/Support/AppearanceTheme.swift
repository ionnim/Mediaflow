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

    var foreground: RGBColor { control.legibleForeground }
}

/// Legacy profile identifiers. All presets resolve to the current neutral theme.
enum AccentPreset: String, Sendable {
    case systemBlue = "system"
    case orange
    case violet
    case silver

    static func fromStoredRawValue(_ rawValue: String) -> Self? {
        switch rawValue {
        case "ocean", "mint", "rose", "sunset", "lavender", "cobalt", "emerald", "crimson",
             "amber", "amethyst", "cyan", "magenta", "lime", "ultraviolet", "solarOrange",
             "petrol", "burgundy", "indigo", "copper", "gold": .systemBlue
        default: Self(rawValue: rawValue)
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
