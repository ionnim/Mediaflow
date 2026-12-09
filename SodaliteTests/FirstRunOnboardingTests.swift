import Foundation
import SwiftUI
import Testing
@testable import Mediaflow

@MainActor
struct FirstRunOnboardingTests {
    private let alice = ProfileKey(serverID: "server", userID: "alice")
    private let bob = ProfileKey(serverID: "server", userID: "bob")

    private func withDefaults(_ test: (UserDefaults) -> Void) {
        let suite = "firstRunTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        test(defaults)
    }

    @Test func firstPresentationWaitsForAuthenticationAndAnAvailableRoot() {
        withDefaults { defaults in
            let firstLaunch = FirstRunOnboarding(defaults: defaults, hasServerHistory: false)
            firstLaunch.update(profile: nil, canPresent: true)
            #expect(firstLaunch.awaitsFirstProfile)
            #expect(firstLaunch.presentedProfile == nil)

            // These are written during the first process even if it exits before the profile opens.
            ProfileSettingsRegistry(defaults: defaults).migrateIfNeeded(profiles: [])
            defaults.set("1.1.1", forKey: "changelog.lastSeenVersion")
            let nextLaunch = FirstRunOnboarding(defaults: defaults, hasServerHistory: true)
            nextLaunch.update(profile: alice, canPresent: false)
            #expect(nextLaunch.defersNavigation)
            #expect(nextLaunch.presentedProfile == nil)
            nextLaunch.update(profile: alice, canPresent: true)
            #expect(nextLaunch.presentedProfile == alice)
            #expect(nextLaunch.defersNavigation)

            // A quit while presenting drops the draft and keeps the one-time latch.
            let afterInterruption = FirstRunOnboarding(defaults: defaults, hasServerHistory: true)
            afterInterruption.update(profile: alice, canPresent: true)
            #expect(!afterInterruption.defersNavigation)
        }
    }

    @Test(arguments: ["changelog", "profileMigration", "keychain"])
    func upgradeWithNoFirstRunFlagKeepsNormalLaunch(evidence: String) {
        withDefaults { defaults in
            if evidence == "changelog" { defaults.set("1.0.0", forKey: "changelog.lastSeenVersion") }
            if evidence == "profileMigration" { ProfileSettingsRegistry(defaults: defaults).migrateIfNeeded(profiles: []) }
            let onboarding = FirstRunOnboarding(defaults: defaults, hasServerHistory: evidence == "keychain")
            onboarding.update(profile: alice, canPresent: true)
            #expect(!onboarding.defersNavigation)
            #expect(onboarding.presentedProfile == nil)
        }
    }

    @Test func replayIsBoundToTheCurrentAdministratorSession() throws {
        let state = AppState()
        let server = JellyfinServer(id: alice.serverID, name: "Server", url: URL(string: "https://example.invalid")!)
        let admin = try JSONDecoder().decode(JellyfinUser.Policy.self, from: Data(#"{"IsAdministrator":true}"#.utf8))
        let member = try JSONDecoder().decode(JellyfinUser.Policy.self, from: Data(#"{"IsAdministrator":false}"#.utf8))

        #expect(FirstRunReplaySession(appState: state, credentialGeneration: 1) == nil)
        state.setAuthenticated(server: server, user: JellyfinUser(
            id: alice.userID, name: "Alice", serverID: alice.serverID, hasPassword: nil,
            primaryImageTag: nil, policy: nil
        ))
        #expect(FirstRunReplaySession(appState: state, credentialGeneration: 1) == nil)
        state.updateActiveUserIdentity(name: "Alice", policy: admin)

        let replay = try #require(FirstRunReplaySession(appState: state, credentialGeneration: 1))
        #expect(replay.profile == alice)
        #expect(FirstRunReplaySession(appState: state, credentialGeneration: 2) != replay)

        state.serverDidSwitch += 1
        #expect(FirstRunReplaySession(appState: state, credentialGeneration: 1) != replay)
        state.updateActiveUserIdentity(name: "Alice", policy: member)
        #expect(FirstRunReplaySession(appState: state, credentialGeneration: 1) == nil)
    }

    @Test func skipAndProfileChangeDiscardTheDraft() {
        withDefaults { defaults in
            let onboarding = FirstRunOnboarding(defaults: defaults, hasServerHistory: false)
            let registry = ProfileSettingsRegistry(defaults: defaults)
            let settings = registry.settings(for: alice)
            let initial = settings.playback.playThemeSongs
            var draft = FirstRunOnboardingDraft()
            onboarding.update(profile: alice, canPresent: true)
            draft.set(!initial, for: .themeSongs, in: settings, colorScheme: .dark)
            #expect(draft.isEnabled(.themeSongs, in: settings) == !initial)
            #expect(settings.playback.playThemeSongs == initial)

            onboarding.finish(for: alice, activeProfile: bob) {
                Issue.record("A stale action applied a different profile's draft")
            }
            onboarding.finish(for: alice, activeProfile: alice) { }
            #expect(settings.playback.playThemeSongs == initial)
            onboarding.update(profile: nil, canPresent: true)
            onboarding.update(profile: bob, canPresent: true)
            #expect(!onboarding.defersNavigation)
            #expect(!FirstRunOnboarding(defaults: defaults, hasServerHistory: true).defersNavigation)
        }
        withDefaults { defaults in
            let onboarding = FirstRunOnboarding(defaults: defaults, hasServerHistory: false)
            onboarding.update(profile: alice, canPresent: true)
            onboarding.update(profile: bob, canPresent: true)
            #expect(!onboarding.defersNavigation)
            onboarding.update(profile: alice, canPresent: true)
            onboarding.finish(for: alice, activeProfile: alice) {
                Issue.record("A discarded presentation accepted a stale action")
            }
        }
    }

    @Test func donePersistsAllEditsInTheExistingPreferenceScopes() {
        withDefaults { defaults in
            let onboarding = FirstRunOnboarding(defaults: defaults, hasServerHistory: false)
            onboarding.update(profile: alice, canPresent: true)
            let registry = ProfileSettingsRegistry(defaults: defaults)
            let settings = registry.settings(for: alice)
            let other = registry.settings(for: bob)
            let card = settings.playback.showNextEpisodeCard
            let movieSpoilers = settings.appearance.spoilerHideMovies
            registry.device.fullHDUpscaling = true

            let original = FirstRunSetting.allCases.map { $0.isEnabled(in: settings) }
            let otherOriginal = FirstRunSetting.allCases.map { $0.isEnabled(in: other) }
            var draft = FirstRunOnboardingDraft()
            for (setting, initial) in zip(FirstRunSetting.allCases, original) {
                draft.set(!initial, for: setting, in: settings, colorScheme: .light)
            }
            #expect(FirstRunSetting.allCases.map { $0.isEnabled(in: settings) } == original)

            var themeEvaluations = 0
            onboarding.finish(for: alice, activeProfile: alice) {
                draft.apply(to: settings) { themeEvaluations += 1 }
            }
            let reloaded = ProfileSettingsRegistry(defaults: defaults)
            let aliceAfter = reloaded.settings(for: alice)
            let bobAfter = reloaded.settings(for: bob)
            #expect(FirstRunSetting.allCases.map { $0.isEnabled(in: aliceAfter) } == original.map { !$0 })
            #expect(Array(FirstRunSetting.allCases.prefix(6)).map { $0.isEnabled(in: bobAfter) } == Array(otherOriginal.prefix(6)))
            #expect(bobAfter.playback.device.preferLosslessAudioBridge == aliceAfter.playback.device.preferLosslessAudioBridge)
            #expect(bobAfter.playback.device.playbackHapticsEnabled == aliceAfter.playback.device.playbackHapticsEnabled)
            #expect(bobAfter.playback.upscalingMode == .on)
            #expect(aliceAfter.appearance.interfaceAppearance == .light)
            #expect(aliceAfter.appearance.spoilerHideMovies == movieSpoilers)
            #expect(aliceAfter.playback.showNextEpisodeCard == card)
            #expect(aliceAfter.playback.fullHDUpscaling)
            #expect(themeEvaluations == 1)
            #expect(!onboarding.defersNavigation)
        }
    }

    @Test func unchangedSwitchesPreserveAdvancedModesAndUpdatesFromSettings() {
        withDefaults { defaults in
            let registry = ProfileSettingsRegistry(defaults: defaults)
            let settings = registry.settings(for: alice)
            settings.playback.upscalingMode = .withAnimation
            var draft = FirstRunOnboardingDraft()
            draft.set(false, for: .upscaling, in: settings, colorScheme: .dark)
            draft.set(true, for: .upscaling, in: settings, colorScheme: .dark)
            settings.playback.playThemeSongs = true
            draft.apply(to: settings) { Issue.record("An untouched setting was written") }
            #expect(settings.playback.upscalingMode == .withAnimation)
            #expect(settings.playback.playThemeSongs)

            draft.set(false, for: .upscaling, in: settings, colorScheme: .dark)
            draft.apply(to: settings) { Issue.record("An untouched setting was written") }
            #expect(settings.playback.upscalingMode == .off)
        }
    }
}
