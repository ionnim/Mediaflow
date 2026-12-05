import SwiftUI

/// Title metadata and the technical details of the selected file, shared by the page and its details sheet.
struct TechFacts: Equatable {

    enum RowLabel: Equatable {
        case key(LocalizedStringKey)
        case verbatim(String)
    }

    struct Row: Equatable, Identifiable {
        let id: String
        let label: RowLabel
        let value: String
    }

    struct Section: Equatable, Identifiable {
        let id: String
        let title: LocalizedStringKey
        let rows: [Row]
    }

    struct MovieFinances: Sendable {
        let budget: Double?
        let revenue: Double?

        var rows: [Row] {
            let amounts: [(String, LocalizedStringKey, Double?)] = [
                ("budget", "catalog.title.budget", budget),
                ("revenue", "catalog.title.revenue", revenue)
            ]
            return amounts.compactMap { id, label, amount in
                guard let amount, amount.isFinite, amount > 0 else { return nil }
                return Row(id: id, label: .key(label),
                           value: amount.formatted(.currency(code: "USD").precision(.fractionLength(0))))
            }
        }
    }

    struct MovieReleases: Sendable {
        let releases: SeerrReleases?
        let region: String
        let fallbackPremiere: String?

        var rows: [Row] {
            let theatrical = release(for: .theatrical)
            let digital = release(for: .digital)
            let physical = release(for: .physical)
            var rows: [Row] = []
            if let theatrical {
                rows.append(Row(id: "premiere", label: .key("catalog.title.theatricalRelease"), value: display(theatrical)))
            } else if let fallbackPremiere, fallbackPremiere != digital?.date, fallbackPremiere != physical?.date {
                rows.append(Row(id: "premiere", label: .key("detail.tech.premiere"), value: fallbackPremiere))
            }
            if let digital {
                rows.append(Row(id: "digital", label: .key("catalog.title.digitalRelease"), value: display(digital)))
            }
            if let physical {
                rows.append(Row(id: "physical", label: .key("catalog.title.physicalRelease"), value: display(physical)))
            }
            return rows
        }

        private struct RegionalRelease {
            let date: String
            let region: String
        }

        private func release(for distribution: SeerrReleases.Distribution) -> RegionalRelease? {
            guard let releases else { return nil }
            // A country with a theatrical date can still lack digital or physical dates.
            for country in region == "US" ? [region] : [region, "US"] {
                if let date = releases.dates(for: distribution, in: country).lazy.compactMap(TechFacts.premiereText).first {
                    return RegionalRelease(date: date, region: country)
                }
            }
            return nil
        }

        private func display(_ release: RegionalRelease) -> String {
            guard release.region != region else { return release.date }
            let country = Locale.current.localizedString(forRegionCode: release.region) ?? release.region
            return "\(release.date) · \(country)"
        }
    }

    let sections: [Section]

    /// The one-line caption for the bottom of the page, after Infuse: filename, size, video codec,
    /// audio codec and layout, bitrate. nil when the server told us nothing worth a line.
    let caption: String?

    var isEmpty: Bool { sections.isEmpty && caption == nil }

    // MARK: - Extraction

    /// `sourceID` is the version the page is showing. Without it a multi-version item describes its
    /// first source while the viewer is looking at the one they picked, which is Sodalite#139 again.
    static func resolve(item: JellyfinItem, sourceID: String?, carriesHDR10Plus: Bool = false,
                        originalLanguageFallback: String? = nil, movieFinances: MovieFinances? = nil) -> TechFacts {
        let streams = item.effectiveMediaStreams(id: sourceID) ?? []
        let video = streams.first { $0.type == .video }
        let audioStreams = streams.filter { $0.type == .audio }
        let subtitleStreams = streams.filter { $0.type == .subtitle }
        let source = item.effectiveMediaSource(id: sourceID)

        var sections: [Section] = []

        // The title can have information even when it has no playable media source.
        var about: [Row] = []
        if let premiere = premiereText(item.premiereDate) ?? item.productionYear.map(String.init) {
            about.append(Row(id: "premiere", label: .key("detail.tech.premiere"), value: premiere))
        }
        if let certification = item.officialRating, !certification.isEmpty {
            about.append(Row(id: "certification", label: .key("detail.title.certification"), value: certification))
        }
        if let locations = item.productionLocations, !locations.isEmpty {
            about.append(Row(id: "countries", label: .key("detail.title.originRegion"),
                             value: locations.joined(separator: ", ")))
        }
        if item.type == .series {
            if let status = seriesStatus(item.status) {
                about.append(Row(id: "status", label: .key("detail.tech.status"), value: status))
            }
            // Jellyfin's ChildCount on a series is its season count. Absent on a slim item, and zero
            // on a series whose seasons have not been scanned, so both fall out.
            if let seasons = item.childCount, seasons > 0 {
                about.append(Row(id: "seasons", label: .key("detail.tech.seasons"), value: "\(seasons)"))
            }
        }
        let genres = item.displayGenres
        if !genres.isEmpty {
            about.append(Row(id: "genres", label: .key("detail.tech.genres"),
                             value: genres.joined(separator: ", ")))
        }
        if let studios = item.studios, !studios.isEmpty {
            // The same three the panel used to print: past that it is a distributor list, not a
            // credit.
            about.append(Row(id: "studios", label: .key("detail.studios"),
                             value: studios.prefix(3).map(\.name).joined(separator: ", ")))
        }
        if let runtime = item.runTimeTicks, runtime > 0 {
            about.append(Row(id: "runtime", label: .key("detail.title.runtime"), value: runtime.ticksToDurationDisplay))
        }
        if item.type == .movie, let movieFinances {
            about += movieFinances.rows
        }
        if !about.isEmpty {
            sections.append(Section(id: "about", title: "detail.title.information", rows: about))
        }

        if let languages = languages(
            originalLanguage: item.originalLanguage, fallback: originalLanguageFallback,
            audio: audioStreams, subtitles: subtitleStreams
        ) {
            sections.append(languages)
        }
        var accessibility: [Row] = []
        if subtitleStreams.contains(where: isSDH) {
            accessibility.append(Row(id: "sdh", label: .verbatim("SDH"),
                                     value: String(localized: "detail.title.accessibility.sdh",
                                                   defaultValue: "Subtitles that include dialogue and relevant sounds.")))
        }
        if audioStreams.contains(where: isDescriptiveAudio) {
            accessibility.append(Row(id: "ad", label: .verbatim("AD"),
                                     value: String(localized: "detail.title.accessibility.ad",
                                                   defaultValue: "An audio track that describes what is happening on screen.")))
        }
        if !accessibility.isEmpty {
            sections.append(Section(id: "accessibility", title: "detail.title.accessibility", rows: accessibility))
        }

        if let video {
            var rows: [Row] = []
            if let w = video.width, let h = video.height {
                rows.append(Row(id: "resolution", label: .key("detail.tech.resolution"), value: "\(w)×\(h)\(video.isInterlaced == true ? "i" : "")"))
            }
            if let codec = video.codec?.uppercased() {
                let profile = video.profile ?? ""
                rows.append(Row(id: "codec", label: .key("detail.tech.codec"),
                                value: profile.isEmpty ? codec : "\(codec) \(profile)"))
            }
            if let fps = video.realFrameRate ?? video.averageFrameRate {
                rows.append(Row(id: "framerate", label: .key("detail.tech.framerate"),
                                value: FrameRateFormat.fps(fps)))
            }
            if let range = carriesHDR10Plus ? "HDR10+" : dynamicRangeLabel(video) {
                rows.append(Row(id: "dynamicRange", label: .key("detail.tech.dynamicRange"), value: range))
            }
            if !rows.isEmpty {
                sections.append(Section(id: "video", title: "detail.tech.video", rows: rows))
            }
        }

        if let source {
            var rows: [Row] = []
            if let container = source.container?.uppercased() {
                rows.append(Row(id: "format", label: .key("detail.tech.format"), value: container))
            }
            if let bitrate = source.bitrate {
                rows.append(Row(id: "bitrate", label: .key("detail.tech.bitrate"), value: formatBitrate(bitrate)))
            }
            if let size = source.size {
                rows.append(Row(id: "size", label: .key("detail.tech.size"), value: formatFileSize(size)))
            }
            if let name = filename(of: source) {
                rows.append(Row(id: "filename", label: .key("detail.tech.filename"), value: name))
            }
            if !rows.isEmpty {
                sections.append(Section(id: "file", title: "detail.tech.file", rows: rows))
            }
        }

        return TechFacts(sections: sections,
                         caption: captionLine(source: source, video: video, audio: audioStreams.first))
    }

    static func languages(originalLanguage: String?, fallback: String? = nil,
                          audio: [MediaStream] = [], subtitles: [MediaStream] = []) -> Section? {
        var rows: [Row] = []
        if let language = TrackDisplayFormatter.languageName(forCode: originalLanguage)
            ?? TrackDisplayFormatter.languageName(forCode: fallback) {
            rows.append(Row(id: "original", label: .key("detail.title.originalLanguage"), value: language))
        }
        if !audio.isEmpty {
            rows.append(Row(id: "audio", label: .key("detail.tech.audio"), value: languageSummary(audio)))
        }
        if !subtitles.isEmpty {
            rows.append(Row(id: "subtitles", label: .key("detail.tech.subtitles"), value: languageSummary(subtitles)))
        }
        return rows.isEmpty ? nil : Section(id: "languages", title: "detail.title.languages", rows: rows)
    }

    private static func languageSummary(_ streams: [MediaStream]) -> String {
        let tracks = streams.map { stream in
            let name = TrackDisplayFormatter.languageName(forCode: stream.language)
                ?? [stream.title, stream.displayTitle]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty }
                ?? String(localized: "player.track.unknown", defaultValue: "Unknown")
            return (name: name, attributes: trackAttributes(stream, name: name))
        }
        let byName = Dictionary(grouping: tracks, by: \.name)
        var seen = Set<String>()
        return tracks.compactMap { track in
            guard seen.insert(track.name).inserted, let variants = byName[track.name] else { return nil }
            var seenAttributes = Set<String>()
            let attributes = variants.flatMap(\.attributes).filter { seenAttributes.insert($0).inserted }
            return attributes.isEmpty ? track.name : "\(track.name) (\(attributes.joined(separator: ", ")))"
        }.joined(separator: ", ")
    }

    private static func trackAttributes(_ stream: MediaStream, name: String) -> [String] {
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

    private static func isSDH(_ stream: MediaStream) -> Bool {
        stream.isHearingImpaired == true || hasTrackWord(stream, "sdh")
    }

    private static func isDescriptiveAudio(_ stream: MediaStream) -> Bool {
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

    /// filename · size · video codec · audio codec and layout · bitrate. Whatever the server holds,
    /// which in practice is the short form rather than a full release name.
    private static func captionLine(source: MediaSource?, video: MediaStream?, audio: MediaStream?) -> String? {
        guard let source else { return nil }
        var parts: [String] = []
        if let name = filename(of: source) { parts.append(name) }
        if let size = source.size { parts.append(formatFileSize(size)) }
        if let codec = video?.codec?.uppercased() { parts.append(codec) }
        if let codec = audio?.codec?.uppercased() {
            if let channels = audio?.channels {
                parts.append("\(codec) \(channelLayout(channels))")
            } else {
                parts.append(codec)
            }
        }
        if let bitrate = source.bitrate { parts.append(formatBitrate(bitrate)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Jellyfin's series status, which is the raw English word it stores ("Continuing" / "Ended").
    /// Anything else the server invents is passed through rather than swallowed.
    private static func seriesStatus(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        switch raw {
        case "Continuing": return String(localized: "detail.status.continuing", defaultValue: "Continuing")
        case "Ended": return String(localized: "detail.status.ended", defaultValue: "Ended")
        default: return raw
        }
    }

    /// The premiere as a date in the viewer's locale. Only the day is parsed: Jellyfin writes seven
    /// fractional digits ("2005-02-21T00:00:00.0000000Z"), which `ISO8601DateFormatter` rejects at
    /// any setting of `.withFractionalSeconds`, and a premiere has no time of day worth printing.
    static func premiereText(_ raw: String?) -> String? {
        guard let raw, raw.count >= 10 else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: String(raw.prefix(10))) else { return nil }
        var format = Date.FormatStyle(date: .abbreviated, time: .omitted)
        format.timeZone = formatter.timeZone
        return date.formatted(format)
    }

    private static func filename(of source: MediaSource) -> String? {
        guard let path = source.path, let name = path.split(separator: "/").last else { return nil }
        return String(name)
    }

    /// The version the page is describing, for the line under the overlay's heading. Nil unless the
    /// item offers a choice: one file needs no caption, and a caption that can only ever repeat
    /// itself is noise.
    ///
    /// The server's version name carries the line where there is one. The derived specs do not
    /// repeat here, they are the fallback for a source the server never named, so the line is never
    /// blank (Sodalite#139).
    static func versionSubtitle(for item: JellyfinItem, sourceID: String?) -> String? {
        guard VersionSelection.isOffered(for: item),
              let source = item.effectiveMediaSource(id: sourceID) else { return nil }
        let name = source.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let line = name.isEmpty ? source.versionLabel : name
        return line.isEmpty ? nil : line
    }

    // MARK: - Formatters

    /// Matches the player stats overlay: DV P<profile>, then VideoRangeType, falling back to the raw
    /// VideoRange string. A DV file with an HDR10+ base layer names both (Sodalite#211).
    static func dynamicRangeLabel(_ video: MediaStream) -> String? {
        let range = video.videoRangeType?.uppercased()
        let dolbyVision = video.dvProfile.map { "Dolby Vision P\($0)" } ?? "Dolby Vision"
        switch range {
        case "DOVIWITHHDR10PLUS", "DOVIWITHELHDR10PLUS":
            return "\(dolbyVision) + HDR10+"
        case _ where video.dvProfile != nil:
            return dolbyVision
        case "HDR10":     return "HDR10"
        case "HDR10PLUS": return "HDR10+"
        case "HLG":       return "HLG"
        case "DOVI", "DOVIWITHHDR10", "DOVIWITHHLG", "DOVIWITHSDR", "DOVIWITHEL":
            return "Dolby Vision"
        case "SDR":       return "SDR"
        default:          return video.videoRange
        }
    }

    static func channelLayout(_ channels: Int) -> String {
        switch channels {
        case 1: String(localized: "tech.channels.mono", defaultValue: "Mono")
        case 2: String(localized: "tech.channels.stereo", defaultValue: "Stereo")
        case 6: "5.1"
        case 8: "7.1"
        default: "\(channels)ch"
        }
    }

    static func formatBitrate(_ bps: Int) -> String {
        let mbps = Double(bps) / 1_000_000
        if mbps >= 1 { return String(format: "%.1f Mbps", mbps) }
        return "\(bps / 1000) Kbps"
    }

    static func formatFileSize(_ bytes: Int64) -> String {
        let gb = Double(bytes) / 1_073_741_824
        if gb >= 1 { return String(format: "%.1f GB", gb) }
        return String(format: "%.0f MB", Double(bytes) / 1_048_576)
    }
}
