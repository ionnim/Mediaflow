import Foundation

struct SeerrMedia: nonisolated Codable, Sendable, Identifiable, Equatable, Hashable {
    let id: Int
    let mediaType: SeerrMediaType
    let title: String?
    let name: String?
    let originalTitle: String?
    let originalName: String?
    let overview: String?
    let posterPath: String?
    let backdropPath: String?
    let releaseDate: String?
    let firstAirDate: String?
    let voteAverage: Double?
    let mediaInfo: SeerrMediaInfo?
    var genreIds: [Int]?

    var displayTitle: String {
        title ?? name ?? originalTitle ?? originalName ?? ""
    }

    var displayYear: String? {
        let raw = releaseDate ?? firstAirDate
        guard let raw, raw.count >= 4 else { return nil }
        return String(raw.prefix(4))
    }

    /// Cross-type stable id for dedup + ForEach: TMDB reuses numeric ids per type, so the mediaType prefix is required.
    var stableKey: String { "\(mediaType.rawValue)-\(id)" }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(mediaType)
    }

    static func == (lhs: SeerrMedia, rhs: SeerrMedia) -> Bool {
        lhs.id == rhs.id && lhs.mediaType == rhs.mediaType
    }

    /// Stub for navigating to CatalogDetailView with only a TMDB id; its load() issues `/movie/{id}` or `/tv/{id}` and fills the rest.
    static func stub(tmdbID: Int, mediaType: SeerrMediaType, title: String? = nil,
                     mediaInfo: SeerrMediaInfo? = nil) -> SeerrMedia {
        SeerrMedia(
            id: tmdbID,
            mediaType: mediaType,
            title: title, name: nil,
            originalTitle: nil, originalName: nil,
            overview: nil,
            posterPath: nil, backdropPath: nil,
            releaseDate: nil, firstAirDate: nil,
            voteAverage: nil,
            mediaInfo: mediaInfo
        )
    }
}

struct SeerrMediaInfo: Codable, Sendable, Equatable {
    let id: Int?
    let tmdbId: Int?
    let status: SeerrMediaStatus?
    let requests: [SeerrRequest]?
    /// Sonarr-scan per-season status, authoritative for "is season N on the server?" independent of `requests` (manual imports show `.available`, deleted files revert to `.unknown`).
    let seasons: [SeerrMediaSeason]?
    /// Jellyfin item id, written by Jellyseerr's own library scan. The only exact Seerr-to-Jellyfin link there is: Jellyfin cannot filter by provider id, so resolving the title any other way is a title search plus verification. Absent on Overseerr and on titles Jellyseerr has not matched.
    let jellyfinMediaId: String?
    var downloadStatus: [SeerrDownload]? = nil
    var downloadStatus4k: [SeerrDownload]? = nil
}

extension SeerrMediaInfo {
    init(requestMedia: SeerrRequestMedia) {
        self.init(id: requestMedia.id, tmdbId: requestMedia.tmdbId, status: requestMedia.status,
                  requests: nil, seasons: nil, jellyfinMediaId: requestMedia.jellyfinMediaId,
                  downloadStatus: requestMedia.downloadStatus, downloadStatus4k: requestMedia.downloadStatus4k)
    }
}

struct SeerrMediaSeason: Codable, Sendable, Equatable, Identifiable {
    let id: Int
    let seasonNumber: Int
    let status: SeerrMediaStatus?
    let status4k: SeerrMediaStatus?
}
