import Observation
import SwiftUI

/// A local installation latch. An interrupted presentation is never replayed on another profile
/// or launch, but a first launch that ends before sign-in remains eligible.
@MainActor
@Observable
final class FirstRunOnboarding {
    private enum Phase {
        case waitingForSignIn, presenting(ProfileKey), handled
    }

    private static let handledKey = "onboarding.firstRunHandled"
    private let defaults: UserDefaults
    private var phase: Phase

    var awaitsFirstProfile: Bool {
        if case .waitingForSignIn = phase { true } else { false }
    }

    var presentedProfile: ProfileKey? {
        if case .presenting(let profile) = phase { profile } else { nil }
    }

    var defersNavigation: Bool {
        if case .handled = phase { false } else { true }
    }

    init(defaults: UserDefaults, hasServerHistory: @autoclosure () -> Bool) {
        self.defaults = defaults
        if let handled = defaults.object(forKey: Self.handledKey) as? Bool {
            phase = handled ? .handled : .waitingForSignIn
        } else {
            let existing = ChangelogPreferences.hasSeenVersion(in: defaults)
                || ProfileSettingsRegistry.hasMigrated(in: defaults)
                || hasServerHistory()
            phase = existing ? .handled : .waitingForSignIn
            defaults.set(existing, forKey: Self.handledKey)
        }
    }

    func update(profile: ProfileKey?, canPresent: Bool) {
        if let presentedProfile {
            if presentedProfile != profile { phase = .handled }
        } else if awaitsFirstProfile, canPresent, let profile {
            defaults.set(true, forKey: Self.handledKey)
            phase = .presenting(profile)
        }
    }

    func finish(for profile: ProfileKey, activeProfile: ProfileKey?, applyChanges: () -> Void) {
        guard presentedProfile == profile, activeProfile == profile else { return }
        applyChanges()
        phase = .handled
    }

    func markInstallationHandled() {
        defaults.set(true, forKey: Self.handledKey)
        phase = .handled
    }
}

struct FirstRunReplaySession: Hashable, Identifiable {
    let profile: ProfileKey
    private let credentialGeneration: UInt64
    private let serverSwitch: Int

    var id: Self { self }

    init?(appState: AppState, credentialGeneration: UInt64) {
        guard appState.isAuthenticated, appState.activeUser?.policy?.isAdministrator == true,
              appState.activeServer != nil, let profile = appState.profileKey else { return nil }
        self.profile = profile
        self.credentialGeneration = credentialGeneration
        self.serverSwitch = appState.serverDidSwitch
    }
}

enum FirstRunSetting: String, CaseIterable {
    case systemTheme, spoilers, themeSongs
    case rememberTracks, autoplayNextEpisode, autoSkipIntro
    case haptics, losslessAudio, upscaling

    func isEnabled(in settings: ProfileSettingsRegistry.Settings) -> Bool {
        switch self {
        case .systemTheme: settings.appearance.interfaceAppearance == .automatic
        case .spoilers:
            settings.appearance.spoilerHideEpisodes && settings.appearance.spoilerHideMovies
                && settings.appearance.spoilerHideEpisodeTitles && settings.appearance.spoilerHideReviews
        case .themeSongs: settings.playback.playThemeSongs
        case .rememberTracks: settings.playback.rememberTrackSelections
        case .autoplayNextEpisode: settings.playback.autoplayNextEpisode
        case .autoSkipIntro: settings.playback.autoSkipIntro
        case .haptics: settings.playback.device.playbackHapticsEnabled
        case .losslessAudio: settings.playback.device.preferLosslessAudioBridge
        case .upscaling: settings.playback.upscalingMode != .off
        }
    }

    fileprivate func apply(_ enabled: Bool, to settings: ProfileSettingsRegistry.Settings,
                           fixedAppearance: InterfaceAppearance) {
        switch self {
        case .systemTheme: settings.appearance.interfaceAppearance = enabled ? .automatic : fixedAppearance
        case .spoilers:
            let appearance = settings.appearance
            appearance.spoilerHideEpisodes = enabled
            appearance.spoilerHideMovies = enabled
            appearance.spoilerHideEpisodeTitles = enabled
            appearance.spoilerHideReviews = enabled
        case .themeSongs: settings.playback.playThemeSongs = enabled
        case .rememberTracks: settings.playback.rememberTrackSelections = enabled
        case .autoplayNextEpisode: settings.playback.autoplayNextEpisode = enabled
        case .autoSkipIntro: settings.playback.autoSkipIntro = enabled
        case .haptics: settings.playback.device.playbackHapticsEnabled = enabled
        case .losslessAudio: settings.playback.device.preferLosslessAudioBridge = enabled
        case .upscaling: settings.playback.upscalingMode = enabled ? .on : .off
        }
    }
}

struct FirstRunOnboardingDraft {
    private var edits: [FirstRunSetting: Bool] = [:]
    private var fixedAppearance = InterfaceAppearance.dark

    func isEnabled(_ setting: FirstRunSetting, in settings: ProfileSettingsRegistry.Settings) -> Bool {
        edits[setting] ?? setting.isEnabled(in: settings)
    }

    mutating func set(_ enabled: Bool, for setting: FirstRunSetting,
                      in settings: ProfileSettingsRegistry.Settings, colorScheme: ColorScheme) {
        edits[setting] = enabled == setting.isEnabled(in: settings) ? nil : enabled
        if setting == .systemTheme, !enabled {
            fixedAppearance = InterfaceAppearance(fixed: colorScheme)
        }
    }

    func apply(to settings: ProfileSettingsRegistry.Settings, onThemeSongsChanged: () -> Void) {
        for (setting, enabled) in edits where enabled != setting.isEnabled(in: settings) {
            setting.apply(enabled, to: settings, fixedAppearance: fixedAppearance)
            if setting == .themeSongs { onThemeSongsChanged() }
        }
    }
}
