import Foundation
import enum SwiftUI.ColorScheme
import Testing
@testable import Mediaflow

@Suite("Appearance theme")
struct AppearanceThemeTests {
    @Test("legacy accent IDs and current backgrounds remain readable")
    func catalogMembership() {
        #expect(["system", "orange", "violet", "silver"].compactMap(AccentPreset.fromStoredRawValue) == [.systemBlue, .orange, .violet, .silver])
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

    @Test("the derived foreground clears 3:1 on any fill, not just the catalog")
    func foregroundRuleHoldsOffCatalog() {
        func check(_ color: RGBColor) {
            #expect(color.legibleForeground.contrastRatio(with: color) >= 3.0,
                    "\(color) is illegible under its own foreground")
        }
        for step in 0...255 {
            let value = UInt32(step)
            check(RGBColor(hex: value << 16 | value << 8 | value))
            check(RGBColor(hex: value << 16))
            check(RGBColor(hex: value << 8))
            check(RGBColor(hex: value))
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

    @Test("backgrounds expose localized titles")
    func localizedTitles() {
        #expect(BackgroundStyle.allCases.map(\.title) == [
            String(localized: "appearance.background.graphite", defaultValue: "Graphite Glass"),
            String(localized: "appearance.background.oled", defaultValue: "OLED Black")
        ])
    }
}
