import Testing
import Foundation
@testable import Mediaflow

@MainActor
struct SpoilerSettingsTests {

    private func defaults(_ name: String) -> UserDefaults {
        let suite = "SpoilerSettingsTests.\(name)"
        let store = UserDefaults(suiteName: suite)!
        store.removePersistentDomain(forName: suite)
        return store
    }

    @Test("spoiler filters are off by default")
    func defaultValues() {
        let prefs = AppearancePreferences(store: defaults("defaults"))
        #expect(!prefs.spoilerHideEpisodes)
        #expect(!prefs.spoilerHideMovies)
        #expect(!prefs.spoilerHideEpisodeTitles)
        #expect(!prefs.spoilerHideReviews)
    }

    @Test("review spoilers can be enabled independently and persist per profile")
    func writeThrough() {
        let store = defaults("persist")
        let prefs = AppearancePreferences(store: store, scope: "primary")
        prefs.spoilerHideReviews = true

        let reloaded = AppearancePreferences(store: store, scope: "primary")
        #expect(reloaded.spoilerHideReviews)
        #expect(!reloaded.spoilerHideEpisodes)
        #expect(!reloaded.spoilerHideMovies)
        #expect(!AppearancePreferences(store: store, scope: "other").spoilerHideReviews)
    }

    @Test("legacy profiles keep their effective settings until an independent choice is saved",
          arguments: [false, true])
    func legacySettings(masterWasEnabled: Bool) {
        let store = defaults("legacy.\(masterWasEnabled)")
        store.set(masterWasEnabled, forKey: "profile/appearance.spoilerProtection")
        store.set(true, forKey: "profile/appearance.spoilerHideMovies")
        store.set(true, forKey: "profile/appearance.spoilerHideEpisodeTitles")

        let migrated = AppearancePreferences(store: store, scope: "profile")
        #expect(migrated.spoilerHideEpisodes == masterWasEnabled)
        #expect(migrated.spoilerHideMovies == masterWasEnabled)
        #expect(migrated.spoilerHideReviews == masterWasEnabled)
        #expect(migrated.spoilerHideEpisodeTitles)
        migrated.spoilerHideReviews = !masterWasEnabled

        let reloaded = AppearancePreferences(store: store, scope: "profile")
        #expect(reloaded.spoilerHideReviews != masterWasEnabled)
        #expect(reloaded.spoilerHideEpisodes == masterWasEnabled)
        #expect(reloaded.spoilerHideMovies == masterWasEnabled)
    }

    @Test("appearance exposes the individual spoiler switches")
    func rowsPresent() throws {
        let source = try sourceFile("Mediaflow/Features/Support/AppearanceSettingsView.swift")
        #expect(!source.contains("\"settings.appearance.spoiler\""))
        #expect(source.contains("\"settings.appearance.spoilerEpisodes\""))
        #expect(source.contains("\"settings.appearance.spoilerMovies\""))
        #expect(source.contains("\"settings.appearance.spoilerEpisodeTitles\""))
        #expect(source.contains("\"settings.appearance.spoilerReviews\""))
    }

    private func sourceFile(_ relativePath: String) throws -> String {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(
            contentsOf: repository.appendingPathComponent(relativePath),
            encoding: .utf8
        )
    }
}
