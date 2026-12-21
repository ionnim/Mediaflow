import Foundation
import enum SwiftUI.ColorScheme
import Testing
@testable import Mediaflow

@Suite("Appearance theme")
struct AppearanceThemeTests {
    @Test("legacy accent IDs and current backgrounds remain readable")
    func catalogMembership() {
        #expect(AccentPreset.allCases == [.systemBlue, .orange, .violet, .silver])
        #expect(BackgroundStyle.allCases == [.graphiteGlass, .oledBlack])
    }

    @Test("retired accent identifiers resolve to System Blue", arguments: [
        "ocean", "mint", "rose", "sunset", "lavender", "cobalt", "emerald", "crimson",
        "amber", "amethyst", "cyan", "magenta", "lime", "ultraviolet", "solarOrange",
        "petrol", "burgundy", "indigo", "copper", "gold"
    ])
    func retiredAccent(raw: String) {
        #expect(AccentPreset.fromStoredRawValue(raw) == .systemBlue)
    }

    @Test("role colors meet fixed reference contrast")
    func roleContrast() {
        let lightGlass = RGBColor(hex: 0xF2F2F7)
        let darkSurface = RGBColor(hex: 0x16181D)
        for preset in AccentPreset.allCases {
            #expect(preset.palette.navigation.contrastRatio(with: lightGlass) >= 4.5)
            #expect(preset.palette.focus.contrastRatio(with: darkSurface) >= 3.0)
            // Measured against whatever the glyph constants actually are, so trading pure black for
            // a softer near-black later has to survive this floor instead of quietly undercutting it.
            let onControl = preset.palette.foreground.contrastRatio(with: preset.palette.control)
            #expect(onControl >= 3.0, "\(preset.rawValue) draws its label at \(onControl):1")
        }
    }

    /// The catalog assertion above checks four hand-picked hexes. The rule itself is
    /// a claim about every colour, and the 0.30 threshold is the whole of it: nudge it up and the
    /// fills just under the new value keep a white label that no longer clears 3:1.
    @Test("the derived foreground clears 3:1 on any fill, not just the catalog")
    func foregroundRuleHoldsOffCatalog() {
        func check(_ color: RGBColor) {
            #expect(color.legibleForeground.contrastRatio(with: color) >= 3.0,
                    "\(String(format: "%06X", color.hex)) is illegible under its own foreground")
        }
        for step in 0...255 {
            let value = UInt32(step)
            check(RGBColor(hex: value << 16 | value << 8 | value))
            check(RGBColor(hex: value << 16))
            check(RGBColor(hex: value << 8))
            check(RGBColor(hex: value))
        }
    }

    /// upstream #112. The Now Playing Play/Pause circle is accent-filled in both states, so the glyph
    /// is drawn on `restingControl` as often as on `control`. Darkening moves the fill AWAY from a
    /// white glyph and TOWARD a dark one, so it is the dark-glyph presets that have to be checked,
    /// and they are checked here rather than at the button, which owns no colour logic.
    @Test("the derived foreground clears 3:1 on the resting fill as well")
    func foregroundSurvivesTheRestingFill() {
        for preset in AccentPreset.allCases {
            let ratio = preset.palette.foreground.contrastRatio(with: preset.palette.restingControl)
            #expect(ratio >= 3.0, "\(preset.rawValue) draws its glyph at \(ratio):1 while unfocused")
        }
        // Same argument as the rule above: the claim is about every colour, not those in the
        // catalog. Measured floor is 3.72:1, at a magenta just over the foreground threshold.
        for step in 0...255 {
            let value = UInt32(step)
            for hex in [value << 16 | value << 8 | value, value << 16, value << 8, value] {
                let color = RGBColor(hex: hex)
                let resting = color.darkened(by: AccentPalette.restingDarkening)
                #expect(color.legibleForeground.contrastRatio(with: resting) >= 3.0,
                        "\(String(format: "%06X", hex)) loses its glyph when darkened")
            }
        }
    }

    /// The other half of #112: the resting shade is the focus signal, so it has to be a real step.
    /// The focus state needs a visible change in fill for each accent choice.
    @Test("the resting fill is a visible step below the accent")
    func restingFillIsAVisibleStep() {
        for preset in AccentPreset.allCases {
            let step = preset.palette.control.contrastRatio(with: preset.palette.restingControl)
            #expect(step >= 1.30, "\(preset.rawValue) only steps \(step):1 on focus")
            #expect(preset.palette.restingControl != preset.palette.control)
        }
    }

    @Test("a stored choice falls back independently of the other setting", arguments: [
        ("ultraviolet", "oledBlack", AccentPreset.systemBlue, BackgroundStyle.oledBlack),
        ("orange", "cinemaNoir", .orange, .graphiteGlass),
        ("violet", "accentAurora", .violet, .graphiteGlass)
    ])
    @MainActor
    func storedChoiceFallback(accent: String, background: String, expectedAccent: AccentPreset, expectedBackground: BackgroundStyle) {
        let suite = "AppearanceThemeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(accent, forKey: "appearance.accentChoice")
        defaults.set(background, forKey: "appearance.backgroundStyle")

        let preferences = AppearancePreferences(store: defaults)
        #if os(tvOS)
        // A legacy profile can carry an OLED or light preference. Preserve both
        // decoded values while presenting the same dark surface on this TV.
        #expect(preferences.backgroundStyle == expectedBackground)
        #expect(preferences.resolvedTheme(for: .dark) == .default)
        #expect(preferences.resolvedTheme(for: .light) == .default)
        #else
        #expect(preferences.resolvedTheme(for: .dark) == ResolvedAppearanceTheme(background: expectedBackground, colorScheme: .dark))
        #endif
        #expect(preferences.storedAccentRawValue == expectedAccent.rawValue)
        #expect(preferences.storedBackgroundRawValue == expectedBackground.rawValue)
    }

    @Test("active accent follows the interface scheme")
    func monochromeAccent() {
        let light = ResolvedAppearanceTheme(background: .graphiteGlass, colorScheme: .light).palette
        let dark = ResolvedAppearanceTheme(background: .graphiteGlass, colorScheme: .dark).palette

        #expect(light.control == .black && light.navigation == .black && light.focus == .black)
        #expect(light.foreground == .white)
        #expect(dark.control == .white && dark.navigation == .white && dark.focus == .white)
        #expect(dark.foreground == .black)
    }

    @Test("background defaults to graphite and persists")
    @MainActor
    func backgroundPreference() {
        let suite = "AppearanceThemeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = AppearancePreferences(store: defaults)
        #expect(first.backgroundStyle == .graphiteGlass)
        first.backgroundStyle = .oledBlack

        let second = AppearancePreferences(store: defaults)
        #expect(second.backgroundStyle == .oledBlack)
    }

    @Test("removed crystal preference falls back to graphite")
    @MainActor
    func removedCrystalPreferenceFallback() {
        let suite = "AppearanceThemeTests.removedCrystal.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("polishedCrystal", forKey: "appearance.backgroundStyle")

        let preferences = AppearancePreferences(store: defaults)

        #expect(preferences.backgroundStyle == .graphiteGlass)
    }

    @Test("mobile appearance preserves a legacy OLED preference and round-trips an explicit choice")
    @MainActor
    func interfaceAppearancePreference() throws {
        let suite = "AppearanceThemeTests.interface.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = AppearancePreferences(store: defaults, scope: "s:legacy")
        let target = AppearancePreferences(store: defaults, scope: "s:target")
        #expect(legacy.interfaceAppearance == .automatic)
        legacy.backgroundStyle = .oledBlack
        #expect(legacy.interfaceAppearance == .dark)
        let olderPayload = ProfileAppearancePayload(collecting: legacy, stamp: .now)

        legacy.interfaceAppearance = .light
        let reloaded = AppearancePreferences(store: defaults, scope: "s:legacy")
        #expect(reloaded.interfaceAppearance == .light)
        let payload = ProfileAppearancePayload(collecting: reloaded, stamp: .now)
        let decoded = try JSONDecoder().decode(ProfileAppearancePayload.self, from: JSONEncoder().encode(payload))
        decoded.apply(to: target)
        olderPayload.apply(to: target)
        #expect(target.interfaceAppearance == .light)

        target.interfaceAppearance = .automatic
        let automatic = AppearancePreferences(store: defaults, scope: "s:target")
        #expect(automatic.backgroundStyle == .oledBlack)
        #expect(automatic.interfaceAppearance == .automatic)
        #expect(automatic.interfaceAppearance.colorScheme == nil)
    }

    #if os(tvOS)
    @Test("TV uses a fixed dark theme without rewriting viewer or phone preferences")
    @MainActor
    func televisionAppearance() {
        let suite = "AppearanceThemeTests.tv.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = AppearancePreferences(store: defaults, scope: "server:first")
        #expect(first.resolvedTheme(for: .light).colorScheme == .dark)
        first.backgroundStyle = .oledBlack
        first.platformAppearance = .light
        let restored = AppearancePreferences(store: defaults, scope: "server:first")
        #expect(restored.resolvedTheme(for: .dark) == .default)
        #expect(restored.backgroundStyle == .oledBlack)
        let second = AppearancePreferences(store: defaults, scope: "server:second")
        second.interfaceAppearance = .dark
        ProfileAppearancePayload(collecting: second, stamp: .now).apply(to: restored)
        #expect(restored.platformAppearance == .light)
        #expect(second.platformAppearance == .dark)
        restored.platformAppearance = .automatic
        #expect(restored.resolvedTheme(for: .dark).colorScheme == .dark)
        #expect(restored.resolvedTheme(for: .light) == .default)
    }
    #endif

    @Test("accents and backgrounds expose localized titles")
    func localizedTitles() {
        #expect(AccentPreset.allCases.map(\.title) == [
            String(localized: "appearance.accent.system", defaultValue: "System Blue"),
            String(localized: "appearance.accent.orange", defaultValue: "Orange"),
            String(localized: "appearance.accent.violet", defaultValue: "Violet"),
            String(localized: "appearance.accent.silver", defaultValue: "Silver")
        ])
        #expect(BackgroundStyle.allCases.map(\.title) == [
            String(localized: "appearance.background.graphite", defaultValue: "Graphite Glass"),
            String(localized: "appearance.background.oled", defaultValue: "OLED Black")
        ])
    }
}
