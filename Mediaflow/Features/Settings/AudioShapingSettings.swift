import Foundation
import AetherEngine

/// AetherEngine#923 and #1044: the audio shaping settings, as the viewer picks them. Device values: they
/// describe the room and the speakers behind this box, so every profile on it shares them.

/// Headphones needs the entire bed, including heights, before rendering binaural stereo.
enum SpeakerLayout: String, CaseIterable, Sendable, Identifiable {
    case auto, stereo, surround51, headphones
    var id: String { rawValue }
    var titleKey: String { "settings.playback.speakers.\(rawValue)" }
    var maxChannels: Int? {
        switch self {
        case .auto, .headphones: return nil
        case .stereo:            return 2
        case .surround51:        return 6
        }
    }
    var binaural: Bool { self == .headphones }
}

/// Tracks eligible for delivery to an HDMI receiver on Apple TV. AetherEngine checks
/// the route, playback rate and active audio processing before enabling passthrough.
enum BitstreamPassthroughMode: String, CaseIterable, Sendable, Identifiable {
    case off, compressed, lossless
    var id: String { rawValue }
    var titleKey: String { "settings.playback.bitstream.\(rawValue)" }
}

extension LoadOptions {
    func withBitstreamPassthrough(_ mode: BitstreamPassthroughMode) -> LoadOptions {
        var options = self
        options.audioBitstreamPassthrough = mode != .off
        options.audioBitstreamPassthroughLossless = mode == .lossless
        return options
    }
}

/// How far the dialogue is lifted against the rest of the mix.
enum DialogueBoost: String, CaseIterable, Sendable, Identifiable {
    case off, low, medium, high
    var id: String { rawValue }
    var titleKey: String { "settings.playback.dialogueBoost.\(rawValue)" }
    var gainDB: Double {
        switch self {
        case .off:    return 0
        case .low:    return 3
        case .medium: return 6
        case .high:   return 9
        }
    }
}

/// Dynamic-range compression: off, always on, or on between two hours of the day.
enum NightMode: String, CaseIterable, Sendable, Identifiable {
    case off, on, scheduled
    var id: String { rawValue }
    var titleKey: String { "settings.playback.nightMode.\(rawValue)" }
}

/// Everything the engine needs, resolved against the clock.
struct AudioShapingSettings: Equatable, Sendable {
    var speakers: SpeakerLayout = .auto
    var dialogue: DialogueBoost = .off
    var nightMode: NightMode = .off
    /// Hours of the day, 0...23. A start after the end runs across midnight (22 to 7).
    var nightStartHour: Int = 22
    var nightEndHour: Int = 7
    /// AetherEngine#1044: for a 2.1 system behind a stereo route. Only does anything when the engine
    /// folds, which here means the stereo cap; with Auto tvOS folds and drops the LFE on its own.
    var lfeInStereoDownmix: Bool = false

    /// Whether night mode is in force at `date`. Start inclusive, end exclusive; equal hours mean the
    /// whole day, which is what someone who set both to the same hour most likely meant.
    func nightModeActive(at date: Date, calendar: Calendar = .current) -> Bool {
        switch nightMode {
        case .off: return false
        case .on: return true
        case .scheduled:
            let hour = calendar.component(.hour, from: date)
            if nightStartHour == nightEndHour { return true }
            if nightStartHour < nightEndHour { return hour >= nightStartHour && hour < nightEndHour }
            return hour >= nightStartHour || hour < nightEndHour
        }
    }

    func shaping(at date: Date, calendar: Calendar = .current) -> AudioShaping {
        AudioShaping(maxChannels: speakers.maxChannels,
                     dialogueGainDB: dialogue.gainDB,
                     compressor: nightModeActive(at: date, calendar: calendar) ? .night : nil,
                     // 0 dB is libswresample's lfe_mix_level, so each side gets the LFE 3 dB down.
                     lfeMixDB: lfeInStereoDownmix ? 0 : nil,
                     binaural: speakers.binaural)
    }

    /// "22:00" in the viewer's locale, for the schedule rows.
    static func hourLabel(_ hour: Int, calendar: Calendar = .current) -> String {
        let date = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: Date()) ?? Date()
        return date.formatted(date: .omitted, time: .shortened)
    }
}
