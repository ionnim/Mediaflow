import Foundation
import AetherEngine

/// Formats TrackInfo into localized player-UI strings (language names via
/// `Locale.current.localizedString(forLanguageCode:)`).
/// Audio: "Deutsch · Dolby Digital 5.1", subtitle: "Englisch".
enum TrackDisplayFormatter {

    /// Title words that distinguish a subtitle track in compact player labels.
    static let subtitleDescriptorWords: Set<String> = [
        "sdh", "commentary", "cc", "signs", "songs", "full", "hearing", "forced", "musik", "music",
    ]

    /// Whole-word match on a track title. A substring match put "cc" into "Occitan".
    static func title(_ title: String?, hasAnyWordOf words: some Collection<String>) -> Bool {
        guard let title, !title.isEmpty else { return false }
        return title.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .contains { words.contains(String($0)) }
    }

    static func hasSubtitleDescriptor(_ title: String?) -> Bool {
        Self.title(title, hasAnyWordOf: subtitleDescriptorWords)
    }

    static func audioDisplayName(for track: TrackInfo) -> String {
        var parts: [String] = []

        if let lang = languageName(for: track) {
            parts.append(lang)
        }

        // Atmos overrides the bed-channel description (5.1 + JOC = "Dolby
        // Atmos", not "Dolby Digital+ 5.1"), matching other Atmos UIs.
        if track.isAtmos {
            parts.append("Dolby Atmos")
        } else if isTrueHDAtmos(track) {
            parts.append("Dolby TrueHD Atmos")
        } else if isDTSX(track) {
            parts.append("DTS:X")
        } else {
            let quality = audioQuality(for: track)
            if !quality.isEmpty {
                parts.append(quality)
            }
        }

        if track.isVisualImpaired {
            parts.append(String(localized: "player.track.audioDescription", defaultValue: "Audio Description"))
        }

        if parts.isEmpty {
            return String(localized: "player.track.unknown", defaultValue: "Unknown")
        }
        return parts.joined(separator: " · ")
    }

    /// Subtitle MediaStream name: Jellyfin displayTitle if useful, else built
    /// from language + flags.
    static func subtitleStreamDisplayName(for stream: MediaStream) -> String {
        let lang = streamLanguageName(for: stream)

        var descriptors: [String] = []
        if stream.isForced == true { descriptors.append("Forced") }
        if let title = stream.title, hasSubtitleDescriptor(title) {
            if let lang { return "\(lang) (\(title))" }
            return title
        }
        if !descriptors.isEmpty, let lang {
            return "\(lang) (\(descriptors.joined(separator: ", ")))"
        }
        return lang ?? stream.displayTitle
            ?? String(localized: "player.track.unknown", defaultValue: "Unknown")
    }

    static func subtitleShortName(for stream: MediaStream) -> String {
        streamLanguageName(for: stream) ?? stream.displayTitle ?? "Sub"
    }

    /// Keep the release's own title (dubbing studio, translation or commentary) alongside
    /// the language. Jellyfin sometimes includes it only in the generated DisplayTitle.
    static func pickerLabel(for stream: MediaStream, engineTrack: TrackInfo? = nil) -> (title: String, detail: String) {
        let language = languageName(forCode: stream.language)
        var attributes = trackAttributes(stream, name: "")
        if stream.type == .subtitle {
            if let format = subtitleFormat(stream.codec) { attributes.insert(format, at: 0) }
            if stream.isExternal == true {
                attributes.append(String(localized: "downloads.options.externalSubtitles"))
            }
        }
        let name = releaseTitle(for: stream, language: language, attributes: attributes)
            ?? engineTrack.flatMap(audioTrackTitle)
        var title = [language, name].compactMap { $0 }.joined(separator: " · ")
        if title.isEmpty {
            title = attributes.isEmpty ? String(localized: "player.track.unknown", defaultValue: "Unknown") : attributes.removeFirst()
        }
        let detail = attributes.filter {
            if ["AD", "CC", "SDH"].contains($0) {
                return !Self.title(title, hasAnyWordOf: [$0.lowercased()])
            }
            return !title.localizedCaseInsensitiveContains($0)
        }.joined(separator: " · ")
        return (title, detail)
    }

    /// Downloads and tracks found only by the demuxer may have no Jellyfin metadata.
    static func audioPickerLabel(for track: TrackInfo, stream: MediaStream?) -> (title: String, detail: String) {
        if let stream { return pickerLabel(for: stream, engineTrack: track) }
        let description = audioDisplayName(for: track)
        guard let name = audioTrackTitle(track) else { return (description, "") }
        return (name, description)
    }

    private static func audioTrackTitle(_ track: TrackInfo) -> String? {
        let name = track.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !audioDisplayName(for: track).localizedCaseInsensitiveContains(name),
              name.lowercased() != track.language?.lowercased(),
              !name.hasPrefix("Track \(track.id) (") else { return nil }
        return name
    }

    private static func releaseTitle(for stream: MediaStream, language: String?, attributes: [String]) -> String? {
        let english = stream.language.flatMap { Locale(identifier: "en").localizedString(forLanguageCode: $0) }
        let known = [language, english, stream.language, stream.codec].compactMap { $0 } + attributes
        var redundant = Set(known.map { $0.lowercased() })
        if stream.type == .audio {
            redundant.insert(channelLayout(stream.channels ?? 0).lowercased())
            redundant.insert(codecDisplayName(stream.codec ?? "").lowercased())
        }
        if stream.isForced == true { redundant.insert("forced") }
        if stream.isExternal == true { redundant.insert("external") }
        if stream.isDefault == true { redundant.insert("default") }
        for value in [stream.title, stream.displayTitle].compactMap({ $0 }) {
            let parts = value.components(separatedBy: " - ")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !redundant.contains($0.lowercased()) }
            if !parts.isEmpty { return parts.joined(separator: " - ") }
        }
        return nil
    }

    private static func subtitleFormat(_ codec: String?) -> String? {
        guard let codec = codec?.trimmingCharacters(in: .whitespacesAndNewlines), !codec.isEmpty else { return nil }
        switch codec.lowercased() {
        case "pgs", "pgssub", "hdmv_pgs_subtitle": return "PGS"
        case "dvdsub", "dvd_sub", "dvd_subtitle", "vobsub": return "VobSub"
        case "dvbsub", "dvb_sub", "dvb_subtitle": return "DVB"
        case "srt", "subrip": return "SRT"
        case "vtt", "webvtt": return "WebVTT"
        case "mov_text", "tx3g": return "TX3G"
        default: return codec.uppercased()
        }
    }

    static func trackAttributes(_ stream: MediaStream, name: String) -> [String] {
        if stream.type == .audio {
            let quality = TrackDisplayFormatter.audioQuality(for: stream)
            var attributes = quality.isEmpty || name.localizedCaseInsensitiveContains(quality) ? [] : [quality]
            if isDescriptiveAudio(stream) { attributes.append("AD") }
            return attributes
        }
        var attributes: [String] = []
        if isSDH(stream) { attributes.append("SDH") }
        if hasTrackWord(stream, "cc") { attributes.append("CC") }
        if stream.isForced == true {
            attributes.append(String(localized: "detail.title.forcedSubtitles", defaultValue: "Forced"))
        }
        return attributes
    }

    static func isSDH(_ stream: MediaStream) -> Bool {
        stream.isHearingImpaired == true || hasTrackWord(stream, "sdh")
    }

    static func isDescriptiveAudio(_ stream: MediaStream) -> Bool {
        hasTrackWord(stream, "ad") || [stream.title, stream.displayTitle].compactMap { $0 }.contains { title in
            ["audio description", "descriptive audio", "аудиодескрипция", "тифлокомментарий"].contains {
                title.localizedCaseInsensitiveContains($0)
            }
        }
    }

    private static func hasTrackWord(_ stream: MediaStream, _ word: String) -> Bool {
        TrackDisplayFormatter.title(stream.title, hasAnyWordOf: [word])
            || TrackDisplayFormatter.title(stream.displayTitle, hasAnyWordOf: [word])
    }

    /// Transport-bar label: the language, which is what a viewer picks by. Live channels routinely
    /// tag no language at all, and the container's own name for such a track is "Track 0 (aac)", so
    /// the fallback is the format description the menu row also carries. `track.name` is the last
    /// resort, for a track that has neither.
    static func shortName(for track: TrackInfo) -> String {
        if let lang = languageName(for: track) { return lang }
        if track.isAtmos { return "Dolby Atmos" }
        if isTrueHDAtmos(track) { return "Dolby TrueHD Atmos" }
        if isDTSX(track) { return "DTS:X" }
        let quality = audioQuality(for: track)
        return quality.isEmpty ? track.name : quality
    }

    /// AetherEngine#731: `TrackInfo.isAtmos` answers for E-AC-3 JOC only. A TrueHD Atmos track is told by
    /// the profile FFmpeg reads off its major sync, the same test `MediaBadges` applies to the server's
    /// stream profile, and with the heights setting on it is the track that keeps them.
    static func isTrueHDAtmos(_ track: TrackInfo) -> Bool {
        track.codec.lowercased() == "truehd"
            && (track.profile?.localizedCaseInsensitiveContains("Dolby Atmos") ?? false)
    }

    /// AetherEngine#744: DTS:X keeps its heights the same way. The engine's flag covers the profile
    /// FFmpeg reads and a track the engine's DTS:X decoder confirmed while it played, which FFmpeg labels plain DTS-HD MA.
    static func isDTSX(_ track: TrackInfo) -> Bool {
        track.isDTSX
    }

    private static func isDTS(_ codec: String) -> Bool {
        ["dca", "dts"].contains(codec.lowercased())
    }

    // MARK: - Private

    private static func streamLanguageName(for stream: MediaStream) -> String? {
        languageName(forCode: stream.language)
    }

    private static func languageName(for track: TrackInfo) -> String? {
        languageName(forCode: track.language)
    }

    /// The viewer's name for a language tag, or nil when the tag carries no language. "und" is the
    /// ISO code for undetermined, i.e. the container stating it does not know, and Locale turns that
    /// into "Unknown language", which reads like a language and is worse on a chip than the format.
    /// Live channels tag their streams that way routinely.
    static func languageName(forCode code: String?) -> String? {
        guard let code = code?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty else { return nil }
        let normalized = code.lowercased()
        guard normalized != "und", normalized != "unknown" else { return nil }
        let locale = Locale.current
        let languageName = code.contains("-") || code.contains("_")
            ? locale.localizedString(forIdentifier: code)
            : locale.localizedString(forLanguageCode: code)
        if let name = languageName {
            return name.prefix(1).uppercased() + name.dropFirst()
        }
        return code.uppercased()
    }

    private static func audioQuality(for track: TrackInfo) -> String {
        audioQuality(codec: track.codec, profile: track.profile, channels: track.channels)
    }

    static func audioQuality(for stream: MediaStream) -> String {
        let description = [stream.profile, stream.title, stream.displayTitle].compactMap { $0 }
        if description.contains(where: { $0.localizedCaseInsensitiveContains("Atmos") }) {
            return "Dolby Atmos"
        }
        if description.contains(where: { $0.localizedCaseInsensitiveContains("DTS:X") }) {
            return "DTS:X"
        }
        return audioQuality(codec: stream.codec ?? "", profile: stream.profile, channels: stream.channels ?? 0)
    }

    private static func audioQuality(codec: String, profile: String?, channels: Int) -> String {
        let codecDisplay = isDTS(codec) ? dtsDisplayName(profile: profile) : codecDisplayName(codec)
        let channelDisplay = channelLayout(channels)

        if !codecDisplay.isEmpty && !channelDisplay.isEmpty {
            return "\(codecDisplay) \(channelDisplay)"
        }
        return codecDisplay.isEmpty ? channelDisplay : codecDisplay
    }

    private static func codecDisplayName(_ codec: String) -> String {
        switch codec.lowercased() {
        case "aac": return "AAC"
        case "ac3": return "Dolby Digital"
        case "eac3": return "Dolby Digital+"
        case "truehd": return "Dolby TrueHD"
        case "dts": return "DTS"
        case "dts-hd", "dtshd": return "DTS-HD"
        case "flac": return "FLAC"
        case "opus": return "Opus"
        case "vorbis": return "Vorbis"
        case "mp3", "mp3float": return "MP3"
        case "pcm_s16le", "pcm_s24le", "pcm_s32le": return "PCM"
        default: return codec.uppercased()
        }
    }

    /// The DTS family shares one codec, so the profile is what says which member a track is.
    private static func dtsDisplayName(profile: String?) -> String {
        guard let profile else { return "DTS" }
        for name in ["DTS-HD MA", "DTS-HD HRA"] where profile.hasPrefix(name) { return name }
        return "DTS"
    }

    private static func channelLayout(_ channels: Int) -> String {
        switch channels {
        case 1: return "Mono"
        case 2: return "Stereo"
        case 6: return "5.1"
        case 8: return "7.1"
        case let n where n > 0: return "\(n)ch"
        default: return ""
        }
    }
}
