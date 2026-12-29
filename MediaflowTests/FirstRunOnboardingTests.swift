import AVFoundation
#if os(iOS)
import CoreHaptics
#endif
import Foundation
import SwiftUI
import Testing
#if os(iOS) || os(tvOS)
import UIKit
#endif
@testable import Mediaflow

@MainActor
struct FirstRunOnboardingTests {
    @Test func releaseNotesShowEachMediaflowVersionOnce() throws {
        let versions = Changelog.entries.map(\.version)
        let latest = try #require(Changelog.latest)
        #expect(versions.first == latest.version)
        #expect(versions.last == "0.9.0")
        #expect(Set(versions).count == versions.count)
    }

    private let alice = ProfileKey(serverID: "server", userID: "alice")
    private let bob = ProfileKey(serverID: "server", userID: "bob")

    private func withDefaults(_ test: (UserDefaults) -> Void) {
        let suite = "firstRunTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        test(defaults)
    }

    #if os(iOS) || os(tvOS)
    @Test func launchMovieSurvivesFirstProfileSetup() {
        withDefaults { defaults in
            let first = FirstRunOnboarding(defaults: defaults, hasServerHistory: false)
            let expected: Duration = UIAccessibility.isReduceMotionEnabled ? .milliseconds(1_200) : .milliseconds(2_800)
            #expect(first.awaitsFirstProfile)
            #expect(SplashView.minimumDisplayDuration(awaitsFirstProfile: first.awaitsFirstProfile) == expected)
            first.markInstallationHandled()
            let returning = FirstRunOnboarding(defaults: defaults, hasServerHistory: true)
            #expect(!returning.awaitsFirstProfile)
            #expect(SplashView.minimumDisplayDuration(awaitsFirstProfile: returning.awaitsFirstProfile) == expected)
        }
        #if os(tvOS)
        let variants = ["TV"]
        #else
        let variants = ["iPhone", "iPadPortrait", "iPadLandscape"]
        #endif
        for variant in variants {
            #expect(Bundle.main.url(forResource: "MediaflowSplash\(variant)", withExtension: "mp4") != nil)
        }
    }
    #endif

    @Test func fourExamplesPrecedeTheSettings() {
        let steps = FirstRunOnboardingView.Step.allCases
        #expect(steps.map(\.feature) == [.recommendations, .reviews, .sound, .channels, nil, nil, nil])
        #expect(steps.suffix(3) == [.appearance, .viewing, .playback])
        #if os(iOS)
        #expect(FirstRunOnboardingView.Step.appearance.settings == [.systemTheme, .spoilers, .themeSongs])
        #else
        #expect(FirstRunOnboardingView.Step.appearance.settings == [.spoilers, .themeSongs])
        #endif
    }

    @Test func storyTurnsStayOnTheFirstAndLastPages() {
        typealias Step = FirstRunOnboardingView.Step
        let next = YearRecapNavigation.tap(x: 350, width: 390)
        let back = YearRecapNavigation.tap(x: 40, width: 390)
        #expect(Step.recommendations.turning(back) == .recommendations)
        #expect(Step.recommendations.turning(next) == .reviews)
        #expect(Step.playback.turning(next) == .playback)
        #expect(Step.playback.turning(back) == .viewing)
        for step in Step.allCases.dropLast() {
            #expect(step.turning(next).turning(back) == step)
        }
    }

    #if os(iOS) || os(tvOS)
    @Test func storyMediaIsBundledAndTheActionLoopIsSilent() async throws {
        let films = FirstRunFilm.allCases
        #expect(films.count == 7)
        #expect(Set(films.map { String(localized: $0.title) }).count == 7)
        for film in films {
            let poster = UIImage(resource: film.images.poster)
            let backdrop = UIImage(resource: film.images.backdrop)
            #expect(poster.size.height > poster.size.width)
            #expect(backdrop.size.width > backdrop.size.height)
        }
        let url = try #require(Bundle.main.url(forResource: "FirstRunAction", withExtension: "mp4"))
        let asset = AVURLAsset(url: url)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let video = try await asset.loadTracks(withMediaType: .video)
        let duration = try await asset.load(.duration)
        #expect(audio.isEmpty)
        #expect(video.count == 1)
        #expect(abs(duration.seconds - FirstRunSoundCue.duration) < 0.05)
        let track = try #require(video.first)
        let fps = try await track.load(.nominalFrameRate)
        #expect(abs(Double(fps) - FirstRunSoundCue.framesPerSecond) < 0.01)
    }
    #endif

    #if os(iOS)
    @Test func soundPreviewMatchesTheEditAndRendersAtAllStrengths() throws {
        let events = FirstRunHapticTrack.events
        let impacts = events.filter { $0.kind == .impact }
        #expect(impacts.count == 4)
        #expect(impacts.max { $0.intensity < $1.intensity }?.sourceTime == 38.0 / 30)
        let hits = events.filter { $0.kind == .blast }
        let expectedTimes: [Double] = [122.0 / 30, 200.0 / 30]
        #expect(hits.map(\.sourceTime) == expectedTimes)
        #expect(hits.allSatisfy { $0.intensity == 1 })
        let enginePeak = FirstRunSoundCue.engines.time
        #expect(enginePeak == 122.0 / 30)
        let engine = try #require(events.last { $0.isEngineBed && $0.sourceTime <= enginePeak })
        guard case .engineBed(let duration, let levels, _) = engine.shape else {
            Issue.record("Missing engine rumble")
            return
        }
        let peak = try #require(levels.firstIndex(of: FirstRunSoundCue.engines.levels.max() ?? 0))
        let peakTime = engine.sourceTime + duration * Double(peak) / Double(levels.count - 1)
        #expect(abs(peakTime - enginePeak) < 0.001)
        for event in events {
            for strength in PlaybackHapticStrength.allCases {
                let pattern = try FirstRunHapticTrack.pattern(for: event, strength: strength)
                #expect(pattern.duration > 0)
                #expect(pattern.duration <= PlaybackHapticEvent.maximumPatternDuration)
                #expect(event.sourceTime + pattern.duration < FirstRunSoundCue.duration)
            }
        }
        if UIDevice.current.userInterfaceIdiom != .phone {
            #expect(!PlaybackHaptics.isSupported)
        }
    }

    @Test func soundPreviewKeepsThrustThroughCutsAndLiftoff() throws {
        let beds = FirstRunHapticTrack.events.filter(\.isEngineBed)
        var frames: [Float] = []
        var lastSharpness: Float?
        for bed in beds {
            guard case .engineBed(let duration, let levels, let sharpness) = bed.shape else {
                Issue.record("Missing engine rumble")
                return
            }
            let firstFrame = max(0, frames.count - 1)
            #expect(abs(bed.sourceTime * 30 - Double(firstFrame)) < 0.001)
            #expect(abs(duration * 30 - Double(levels.count - 1)) < 0.001)
            #expect(levels.count == sharpness.count)
            if let lastSharpness {
                #expect(levels.first == frames.last)
                #expect(sharpness.first == lastSharpness)
                frames.append(contentsOf: levels.dropFirst())
            } else {
                frames = levels
            }
            lastSharpness = sharpness.last
        }
        try #require(frames.count == 240)
        #expect(frames.first == 0 && frames.last == 0)
        #expect(frames.dropFirst().dropLast().allSatisfy { $0 > 0 && $0 <= 1 })
        #expect(frames[80] > 0.6 && frames[160] > 0.6)
        #expect(frames[118] < frames[122] * 0.6)
        #expect(frames[122...192].allSatisfy { $0 >= 0.8 })
        #expect(frames[196] < frames[200] * 0.6)
        #expect(frames[200...228].allSatisfy { $0 >= 0.9 })
    }

    @Test func soundPreviewHoldsMorePowerAfterThePlumeAtEveryStrength() throws {
        let beds = FirstRunHapticTrack.events.filter(\.isEngineBed)
        for strength in PlaybackHapticStrength.allCases {
            var power: [Float] = []
            for bed in beds {
                guard case .engineBed(_, let levels, _) = bed.shape else { continue }
                let gain = strength.intensity(for: bed.intensity)
                power.append(contentsOf: levels.dropLast().map { $0 * gain })
            }
            try #require(power.count == 239)
            // Compare sustained sections outside the two short impact envelopes.
            func mean(_ frames: Range<Int>) -> Float {
                power[frames].reduce(0, +) / Float(frames.count)
            }
            let approach = mean(80..<115)
            let plume = mean(130..<190)
            let ascent = mean(208..<228)
            #expect(plume > approach * 1.1)
            #expect(ascent > plume)
            #expect(power.allSatisfy { (0...1).contains($0) })
        }
    }

    @Test func soundPreviewFollowsVideoTimeAcrossStallsAndLoops() {
        var track = FirstRunHapticTrack()
        #expect(track.due(at: .nan).isEmpty)
        for _ in 0..<2 {
            var scheduled: [PlaybackHapticEvent] = []
            for frame in 0..<240 {
                let time = Double(frame) / 30
                let batch = track.due(at: time)
                for event in batch {
                    #expect((0...PlaybackHapticTimeline.schedulingLead).contains(event.sourceTime - time))
                }
                scheduled += batch
                #expect(track.due(at: time).isEmpty)
            }
            #expect(scheduled == FirstRunHapticTrack.events)
        }
        // Reconnecting halfway through the rumble must not replay ignition.
        let resumed = track.due(at: 3.83)
        #expect(resumed.count == 1)
        #expect(resumed.first?.isEngineBed == true)
        #expect(resumed.first?.sourceTime == 3.83)
        let pastPlume = track.due(at: 4.2)
        #expect(pastPlume.map(\.kind) == [.engine])
        let pastLiftoff = track.due(at: 6.9)
        #expect(pastLiftoff.map(\.kind) == [.engine])
        #expect(pastLiftoff.first?.sourceTime == 6.9)
        #expect(track.due(at: 8).isEmpty)
    }
    #endif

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
            settings.appearance.spoilerHideReviews = true
            #if os(tvOS)
            settings.appearance.interfaceAppearance = .light
            #endif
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
            #if os(tvOS)
            // Turning system appearance on from the TV's default dark mode must leave the
            // phone's setting intact, even though both screens share the same profile.
            #expect(aliceAfter.appearance.platformAppearance == .automatic)
            #expect(aliceAfter.appearance.interfaceAppearance == .light)
            #expect(bobAfter.appearance.platformAppearance == .dark)
            #else
            #expect(aliceAfter.appearance.interfaceAppearance == .light)
            #endif
            #expect(aliceAfter.appearance.spoilerHideMovies)
            #expect(aliceAfter.appearance.spoilerHideEpisodes)
            #expect(aliceAfter.appearance.spoilerHideEpisodeTitles)
            #expect(aliceAfter.appearance.spoilerHideReviews)
            #expect(aliceAfter.playback.showNextEpisodeCard == card)
            #expect(aliceAfter.playback.fullHDUpscaling)
            #expect(themeEvaluations == 1)
            #expect(!onboarding.defersNavigation)
        }
    }

    @Test func spoilerSwitchGroupsAllFourFiltersOnlyOnCommit() {
        withDefaults { defaults in
            let registry = ProfileSettingsRegistry(defaults: defaults)
            let settings = registry.settings(for: alice)
            settings.appearance.spoilerHideEpisodes = true
            settings.appearance.spoilerHideReviews = true

            @MainActor func filters(_ profile: ProfileKey) -> [Bool] {
                let appearance = ProfileSettingsRegistry(defaults: defaults).settings(for: profile).appearance
                return [appearance.spoilerHideEpisodes, appearance.spoilerHideMovies,
                        appearance.spoilerHideEpisodeTitles, appearance.spoilerHideReviews]
            }

            var draft = FirstRunOnboardingDraft()
            #expect(!draft.isEnabled(.spoilers, in: settings))
            draft.apply(to: settings) {}
            #expect(filters(alice) == [true, false, false, true])

            draft.set(true, for: .spoilers, in: settings, colorScheme: .light)
            #expect(draft.isEnabled(.spoilers, in: settings))
            #expect(filters(alice) == [true, false, false, true])
            draft.apply(to: settings) {}
            #expect(filters(alice) == [true, true, true, true])
            #expect(filters(bob) == [false, false, false, false])

            var replay = FirstRunOnboardingDraft()
            #expect(replay.isEnabled(.spoilers, in: settings))
            replay.set(false, for: .spoilers, in: settings, colorScheme: .dark)
            #expect(filters(alice) == [true, true, true, true])
            replay.apply(to: settings) {}
            #expect(filters(alice) == [false, false, false, false])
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
