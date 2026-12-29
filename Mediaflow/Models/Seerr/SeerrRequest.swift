import Foundation

struct SeerrRequest: nonisolated Codable, Sendable, Identifiable, Equatable {
    let id: Int
    let status: SeerrRequestStatus
    let createdAt: String?
    let updatedAt: String?
    let type: SeerrMediaType
    let is4k: Bool?
    let media: SeerrRequestMedia?
    let seasons: [SeerrRequestSeason]?
    let requestedBy: SeerrUser?
    /// The request's own Radarr/Sonarr routing. nil means "Seerr's default", which an edit has to send back
    /// as nil: the PUT assigns these fields rather than merging them.
    let serverId: Int?
    let profileId: Int?
    let rootFolder: String?
    let languageProfileId: Int?
    /// nil and [] differ on the server ([] is stored as "none", an explicit no-tags choice).
    let tags: [Int]?
    var ignoreQuota: Bool? = nil

    /// Still in the pipeline as far as Jellyseerr is concerned. Declined, failed and completed requests are history: they keep their stale season entries forever (Jellyseerr never reverts them), so anything reading a pipeline state has to gate on this.
    var isOpen: Bool {
        status == .pendingApproval || status == .approved
    }

    var catalogMedia: SeerrMedia? {
        guard type == .movie || type == .tv, let media, let tmdbID = media.tmdbId, tmdbID > 0 else { return nil }
        return .stub(tmdbID: tmdbID, mediaType: type, mediaInfo: SeerrMediaInfo(requestMedia: media))
    }
}

struct SeerrRequestMedia: Codable, Sendable, Equatable {
    let id: Int?
    let tmdbId: Int?
    let mediaType: SeerrMediaType?
    let status: SeerrMediaStatus?
    /// Sonarr/Radarr server id the media is attached to.
    let serviceId: Int?
    /// Written by Jellyseerr's library scan; absent on Overseerr and on unmatched titles.
    let jellyfinMediaId: String?
    var downloadStatus: [SeerrDownload]? = nil
    var downloadStatus4k: [SeerrDownload]? = nil
}

/// Seerr forwards the download client's estimate independently of request approval and scheduling.
struct SeerrDownload: Codable, Equatable, Sendable {
    struct Episode: Codable, Equatable, Sendable {
        let seasonNumber: Int?
        let episodeNumber: Int?
    }
    let status: String?
    let estimatedCompletionTime: String?
    let episode: Episode?
}

enum SeerrDelivery: Equatable {
    case download(Date, episode: Int?)
    case movieRelease(Date)
    case episodeRelease(Date, episode: Int)

    static func next(_ type: SeerrMediaType, seasons: [Int]?, downloads: [SeerrDownload]?,
                     movie: SeerrMovieDetail?, series: SeerrTVDetail?, now: Date = .now) -> Self? {
        let selected = Set(seasons ?? [])
        let active = downloads?.compactMap { item -> (date: Date, episode: Int?)? in
            guard item.status?.lowercased() == "downloading",
                  let raw = item.estimatedCompletionTime, let date = ISODateParser.parse(raw), date > now else { return nil }
            if type == .tv {
                guard let season = item.episode?.seasonNumber, selected.contains(season),
                      let number = item.episode?.episodeNumber, number > 0 else { return nil }
                return (date, number)
            }
            return (date, nil)
        }.min { $0.date < $1.date }
        if let active { return .download(active.date, episode: active.episode) }

        if type == .movie, let date = movie?.releases?.earliestDownloadRelease, date > now {
            return .movieRelease(date)
        }
        guard type == .tv, let series else { return nil }
        if let episode = series.nextEpisodeToAir, let season = episode.seasonNumber, selected.contains(season),
           episode.episodeNumber > 0, let date = SeerrSeasonRelease.airDate(episode.airDate), date >= Calendar.current.startOfDay(for: now) {
            return .episodeRelease(date, episode: episode.episodeNumber)
        }
        let premieres = series.seasons?.compactMap { season -> Date? in
            guard selected.contains(season.seasonNumber), let date = SeerrSeasonRelease.airDate(season.airDate),
                  date > now else { return nil }
            return date
        }
        return premieres?.min().map { .episodeRelease($0, episode: 1) }
    }
}

struct SeerrRequestSeason: Codable, Sendable, Identifiable, Equatable {
    let id: Int
    let seasonNumber: Int
    /// Request axis (MediaRequestStatus), NOT the MediaStatus that `SeerrMediaSeason.status` carries. The two overlap numerically (2 is APPROVED here, PENDING there), so decoding this as SeerrMediaStatus made every auto-approved season read as "waiting for approval".
    let status: SeerrRequestStatus?
}

struct SeerrCreateRequestBody: Encodable, Sendable {
    let mediaType: SeerrMediaType
    let mediaId: Int
    let seasons: [Int]?
    let serverId: Int?
    let profileId: Int?
    let rootFolder: String?
    let languageProfileId: Int?
    /// Sonarr/Radarr tag ids for the download; send nil (not []) for "no tags" to stay compatible with older Jellyseerr that lacks the field.
    let tags: [Int]?

    init(
        mediaType: SeerrMediaType,
        mediaId: Int,
        seasons: [Int]? = nil,
        serverId: Int? = nil,
        profileId: Int? = nil,
        rootFolder: String? = nil,
        languageProfileId: Int? = nil,
        tags: [Int]? = nil
    ) {
        self.mediaType = mediaType
        self.mediaId = mediaId
        self.seasons = seasons
        self.serverId = serverId
        self.profileId = profileId
        self.rootFolder = rootFolder
        self.languageProfileId = languageProfileId
        self.tags = tags
    }
}
