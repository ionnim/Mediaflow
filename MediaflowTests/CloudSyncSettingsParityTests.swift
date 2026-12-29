import Foundation
import Testing
@testable import Mediaflow

/// A setting that never made it into a payload does not sync, and nothing says so: it looks exactly
/// like sync being broken. That is what the OLED background did in 1.0.0 (upstream #45, the reporter
/// spent a round on it), and `liveTeletextPage` had drifted out the same way.
/// So pin the two sides against each other: every stored setting of a synced store must appear in
/// its payload, with every exemption named here on purpose.
@Suite("CloudSync settings parity", .serialized)
@MainActor
struct CloudSyncSettingsParityTests {

    /// Stored property names of an @Observable store, minus the macro's registrar and the
    /// UserDefaults handle. The macro backs each stored property with an underscored field.
    private func storedSettingNames(of store: Any) -> Set<String> {
        Set(
            Mirror(reflecting: store).children
                .compactMap(\.label)
                .filter { $0.hasPrefix("_") && $0 != "_$observationRegistrar" }
                .map { String($0.dropFirst()) }
        )
    }

    private func payloadFieldNames(_ key: CloudSyncStoreKey) -> Set<String> {
        let container = DependencyContainer(keychainService: InMemoryKeychain(), defaults: scratchDefaults("fields"))
        return container.collectSettingsPayload(key, stamp: .distantPast)
            .knownFields
            .subtracting(["schemaVersion", "updatedAt"])
    }

    private func legacyDeviceNames(_ defaults: UserDefaults) -> Set<String> {
        var names = storedSettingNames(of: DevicePreferences(store: defaults))
        // The mode is still encoded as a Boolean for the original decoder.
        if names.remove("engineDiagnosticsMode") != nil { names.insert("showEngineDiagnostics") }
        return names
    }

    private func scratchDefaults(_ name: String) -> UserDefaults {
        let defaults = UserDefaults(suiteName: "parity.\(name)")!
        defaults.removePersistentDomain(forName: "parity.\(name)")
        return defaults
    }

    /// The legacy playback record still carries every value it carried before per-profile settings:
    /// the profile values of the store plus the device values passed through it. Nothing may sit in
    /// both, and every device value has to land in exactly one of the two legacy records.
    ///
    /// Named exemptions, all still written for older decoders and no longer settings this build
    /// stores: `skipIntervalSeconds` is the pre-split single interval (upstream #144), the two
    /// overlay flags are required by 1.0.0's synthesized decoder. `playerControls` (upstream #194)
    /// postdates the legacy record and travels in the profile record alone; no build that reads the
    /// legacy record knows it, and its Stats half still goes out as `showStatsForNerds`. `versionOrder`
    /// and later optional preferences are covered separately.
    @Test func everyPlaybackSettingIsInThePayload() {
        let defaults = scratchDefaults("playback")
        let device = legacyDeviceNames(defaults)
        let profile = storedSettingNames(of: PlaybackPreferences(store: defaults))
            .subtracting(["playerControls", "versionOrder", "playThemeSongs", "autoSkipCommercials",
                          "playPrerolls", "showPlayerClock"])
        let payload = payloadFieldNames(.playback)
            .subtracting(["skipIntervalSeconds", "showDiagnosticOverlay", "focusDiagnosticOverlayOnDV"])
        #expect(profile.isDisjoint(with: device))
        #expect(profile.union(device.intersection(payload)) == payload)
    }

    @Test func everyAppearanceSettingIsInThePayload() {
        let defaults = scratchDefaults("appearance")
        let device = legacyDeviceNames(defaults)
        // The newer fields travel only in the profile record. The television's local
        // platformAppearance is intentionally in neither payload (see the round trip below).
        let profile = storedSettingNames(of: AppearancePreferences(store: defaults))
            .subtracting(["pinnedLibraryTabs", "uprightArtwork", "showPosterRating", "tabOrder",
                          "interfaceAppearanceRawValue", "spoilerHideReviews", "platformAppearance"])
        let payload = payloadFieldNames(.appearance)
        #expect(profile.isDisjoint(with: device))
        // Older builds need the master switch derived from the three independent filters.
        #expect(profile.union(device.intersection(payload)).union(["spoilerProtectionEnabled", "topShelfImage"]) == payload)
    }

    @Test func oldArtworkChoicePassesThroughOnlyInTheLegacyRecord() throws {
        let defaults = scratchDefaults("oldArtwork")
        defaults.set("backdrop", forKey: "appearance.topShelfImage")
        let container = DependencyContainer(keychainService: InMemoryKeychain(), defaults: defaults)
        guard case .appearance(let record) = container.collectSettingsPayload(.appearance, stamp: .distantPast) else {
            Issue.record("Missing legacy appearance record")
            return
        }
        #expect(record.topShelfImage == "backdrop")
        #expect(container.devicePreferences.showTopShelfRow)
    }

    @Test func legacyFieldsTrackTheCurrentPreferences() {
        let container = DependencyContainer(keychainService: InMemoryKeychain(), defaults: scratchDefaults("legacy"))
        let appearance = container.appearancePreferences
        for enabled in [false, true] {
            container.devicePreferences.engineDiagnosticsMode = enabled ? .developers : .nerds
            guard case .playback(let playback) = container.collectSettingsPayload(.playback, stamp: .distantPast) else {
                Issue.record("Missing legacy playback record")
                return
            }
            #expect(playback.showEngineDiagnostics == enabled)
        }
        for (episodes, movies, reviews) in [(false, false, false), (true, false, false),
                                           (false, true, false), (false, false, true)] {
            appearance.spoilerHideEpisodes = episodes
            appearance.spoilerHideMovies = movies
            appearance.spoilerHideReviews = reviews
            guard case .appearance(let record) = container.collectSettingsPayload(.appearance, stamp: .distantPast) else {
                Issue.record("Missing legacy appearance record")
                return
            }
            #expect(record.spoilerProtectionEnabled == (episodes || movies || reviews))
            #expect(record.spoilerHideEpisodes == episodes)
            #expect(record.spoilerHideMovies == movies)
        }
    }

    @Test func syncRoundTripPreservesLocalDeviceSettingsAndTransfersProfileFilters() throws {
        let sender = DependencyContainer(keychainService: InMemoryKeychain(), defaults: scratchDefaults("sender"))
        let destination = scratchDefaults("receiver")
        let receiver = DependencyContainer(keychainService: InMemoryKeychain(), defaults: destination)
        sender.devicePreferences.engineDiagnosticsMode = .developers
        sender.devicePreferences.playbackHapticsEnabled = true
        sender.devicePreferences.playbackHapticsStrength = .strong
        sender.playbackPreferences.autoSkipIntro = true
        receiver.devicePreferences.engineDiagnosticsMode = .nerds
        receiver.devicePreferences.playbackHapticsEnabled = false
        receiver.devicePreferences.playbackHapticsStrength = .weak
        receiver.playbackPreferences.autoSkipIntro = false

        let playback = try sender.collectSettingsPayload(.playback, stamp: .distantPast).encoded()
        receiver.applySettingsPayload(try SettingsSyncPayload.decode(playback, key: .playback))
        #expect(receiver.profileSettings.legacy.playback.autoSkipIntro)
        #expect(receiver.devicePreferences.engineDiagnosticsMode == .nerds)
        #expect(!receiver.devicePreferences.playbackHapticsEnabled)
        #expect(receiver.devicePreferences.playbackHapticsStrength == .weak)

        sender.appearancePreferences.spoilerHideMovies = true
        sender.appearancePreferences.spoilerHideEpisodes = false
        sender.appearancePreferences.spoilerHideReviews = true
        let target = receiver.profileSettings.legacy.appearance
        #if os(tvOS)
        sender.appearancePreferences.platformAppearance = .light
        target.platformAppearance = .automatic
        #endif
        target.spoilerHideMovies = false
        target.spoilerHideEpisodes = true
        target.spoilerHideReviews = false
        let appearance = try sender.collectSettingsPayload(.appearance, stamp: .distantPast).encoded()
        receiver.applySettingsPayload(try SettingsSyncPayload.decode(appearance, key: .appearance))
        #if os(tvOS)
        #expect(target.platformAppearance == .automatic)
        #endif
        #expect(target.spoilerHideMovies)
        #expect(!target.spoilerHideEpisodes)
        #expect(!target.spoilerHideReviews)

        // Only a profile record can carry the review filter to the other device.
        let profile = ProfileAppearancePayload(collecting: sender.appearancePreferences, stamp: .distantPast)
        let bytes = try ProfileSyncPayload.appearance(profile).encoded()
        guard case .appearance(let decoded) = try ProfileSyncPayload.decode(bytes, kind: .appearance) else {
            Issue.record("Missing profile appearance record")
            return
        }
        let destinationProfile = AppearancePreferences(store: destination, scope: "s:u")
        #if os(tvOS)
        destinationProfile.platformAppearance = .automatic
        #endif
        decoded.apply(to: destinationProfile)
        let reloaded = AppearancePreferences(store: destination, scope: "s:u")
        #if os(tvOS)
        #expect(reloaded.platformAppearance == .automatic)
        #endif
        #expect(reloaded.spoilerHideReviews)
        #expect(reloaded.spoilerHideMovies)
        #expect(!reloaded.spoilerHideEpisodes)
        #expect(!target.spoilerHideReviews)
    }

    /// Named exemptions: the two streaming-quality rungs (upstream #87), the TrueHD Atmos heights
    /// switch (AetherEngine#731) and its bed layout, the live delay (AetherEngine 7.45.0) and the six audio shaping values
    /// (AetherEngine#923, #1044), the upscaling switches (AetherEngine#846, #1039, the 1080p one), Decomb and the audio delay
    /// (AetherEngine#464), HDR10+ (upstream #245), playback haptics, carousel energy saving and receiver passthrough
    /// postdate the legacy records.
    /// Those records exist only for builds that already read them, and no such build knows any of them.
    @Test func everyDeviceValueTravelsInOneLegacyRecord() {
        let device = legacyDeviceNames(scratchDefaults("device"))
            .subtracting(["streamingQualityWifi", "streamingQualityCellular", "trueHDAtmosHeights", "objectAudioLayout", "liveDelay",
                          "speakerLayout", "dialogueBoost", "nightMode", "nightModeStartHour", "nightModeEndHour", "lfeInStereoDownmix",
                          "enhancedUpscaling", "lineArtUpscaling", "fullHDUpscaling", "deinterlaceDecomb", "audioDelayMilliseconds",
                          "preferHDR10PlusOverForcedDolbyVision", "playbackHapticsEnabled", "playbackHapticsStrength",
                          "carouselEnergySaving", "bitstreamPassthrough"])
        let playback = device.intersection(payloadFieldNames(.playback))
        let appearance = device.intersection(payloadFieldNames(.appearance))
        #expect(playback.isDisjoint(with: appearance))
        #expect(playback.union(appearance) == device)
    }

    /// Two named exemptions: `defaultUserIDRevision` is an observation counter rather than a
    /// setting, and the payload's `defaultUserID` is the retired global pin, still written for
    /// older builds and deliberately never applied.
    ///
    /// `forgottenServers` is a third shape: it lives in UserDefaults behind a computed property, so
    /// the mirror sees only the counter that makes it observable. Substituted rather than exempted,
    /// so the payload side stays under the same check as every other setting.
    @Test func everyAuthSettingIsInThePayload() {
        let store = AuthPreferences(store: scratchDefaults("auth"))
        var stored = storedSettingNames(of: store).subtracting(["defaultUserIDRevision"])
        if stored.remove("forgottenServersRevision") != nil { stored.insert("forgottenServers") }
        #expect(stored == payloadFieldNames(.auth).subtracting(["defaultUserID"]))
    }

    @Test func everySeerrNotificationSettingIsInThePayload() {
        let store = SeerrNotificationPreferences(defaults: scratchDefaults("seerr"))
        // The my-requests switch is per profile and device-local by design; its revision only re-renders rows.
        let stored = storedSettingNames(of: store).subtracting(["myRequestsRevision"])
        #expect(stored == payloadFieldNames(.seerrNotifications))
    }

    @Test func everyParentalControlsSettingIsInThePayload() {
        let store = ParentalControlsPreferences(store: scratchDefaults("parental"))
        #expect(storedSettingNames(of: store) == payloadFieldNames(.parentalControls))
    }

    /// The other store keys are per-entry memories, not preference stores: their payload is one
    /// `entries` map that CloudSyncMerge merges per key, so there is no field list to keep in step.
    /// The reveals carry a second such map, their hides (upstream #222), merged the same way.
    @Test func theMemoryStoresAreCoveredByTheirPerKeyMerge() {
        #expect(payloadFieldNames(.trackMemory) == ["entries"])
        #expect(payloadFieldNames(.spoilerReveals) == ["entries", "hiddenAt"])
        #expect(payloadFieldNames(.spoilerSeriesRules) == ["entries"])
    }
}
