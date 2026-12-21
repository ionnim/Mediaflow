import Foundation

struct SeerrMovieDetail: nonisolated Codable, Sendable {
    let id: Int
    let title: String
    let originalTitle: String?
    let overview: String?
    let posterPath: String?
    let backdropPath: String?
    let releaseDate: String?
    let runtime: Int?
    let voteAverage: Double?
    let genres: [SeerrGenre]?
    let mediaInfo: SeerrMediaInfo?
    let credits: SeerrCredits?
    let watchProviders: [SeerrWatchProviderRegion]?
    let releases: SeerrReleases?
    let externalIds: SeerrExternalIds?
    /// TMDB's `belongs_to_collection`, present only for movies that are part of one; drives the collection entry point.
    let collection: SeerrCollectionRef?
    var originalLanguage: String? = nil
    var relatedVideos: [SeerrRelatedVideo]? = nil
    var productionCompanies: [SeerrNamedMetadata]? = nil
    var productionCountries: [SeerrNamedMetadata]? = nil
    var keywords: [SeerrNamedMetadata]? = nil
    var budget: Double? = nil
    var revenue: Double? = nil
    var onUserWatchlist: Bool? = nil

    var displayYear: String? {
        guard let releaseDate, releaseDate.count >= 4 else { return nil }
        return String(releaseDate.prefix(4))
    }

    func certification(region: String) -> String? {
        seerrCertification(movieReleases: releases, region: region)
    }
}

struct SeerrTVDetail: nonisolated Codable, Sendable {
    let id: Int
    let name: String
    let originalName: String?
    let overview: String?
    let posterPath: String?
    let backdropPath: String?
    let firstAirDate: String?
    let voteAverage: Double?
    let genres: [SeerrGenre]?
    let numberOfSeasons: Int?
    let seasons: [SeerrSeason]?
    let mediaInfo: SeerrMediaInfo?
    let credits: SeerrCredits?
    let watchProviders: [SeerrWatchProviderRegion]?
    let contentRatings: SeerrContentRatings?
    let externalIds: SeerrExternalIds?
    /// TMDB's next scheduled episode, nil once a show has nothing announced. Feeds the Upcoming row
    /// for series whose Jellyfin library lists no future episode (upstream #198).
    let nextEpisodeToAir: SeerrEpisode?
    var inProduction: Bool? = nil
    var originalLanguage: String? = nil
    var relatedVideos: [SeerrRelatedVideo]? = nil
    var productionCompanies: [SeerrNamedMetadata]? = nil
    var productionCountries: [SeerrNamedMetadata]? = nil
    var keywords: [SeerrNamedMetadata]? = nil
    var networks: [SeerrNamedMetadata]? = nil
    var episodeRunTime: [Int]? = nil
    var onUserWatchlist: Bool? = nil

    var displayYear: String? {
        guard let firstAirDate, firstAirDate.count >= 4 else { return nil }
        return String(firstAirDate.prefix(4))
    }

    func certification(region: String) -> String? {
        seerrCertification(tvRatings: contentRatings, region: region)
    }
}

struct SeerrNamedMetadata: Codable, Sendable {
    let name: String?
}

struct SeerrRelatedVideo: Codable, Sendable {
    let name: String?
    let site: String?
    let key: String?
    let url: String?
    let type: String?

    private var youTubeVideoID: String? {
        let isYouTube = site?.caseInsensitiveCompare("YouTube") == .orderedSame
        guard site == nil || isYouTube else { return nil }
        if let id = RemoteTrailer(url: url, name: name).youTubeVideoID { return id }
        guard isYouTube, let key, RemoteTrailer.isVideoID(key) else { return nil }
        return key
    }

    static func trailers(_ videos: [Self]) -> [YouTubeTrailer] {
        var seen = Set<String>()
        return videos.compactMap { video in
            guard video.type == "Trailer" || video.type == "Teaser",
                  let id = video.youTubeVideoID, seen.insert(id).inserted else { return nil }
            let title = video.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            return YouTubeTrailer(videoID: id, title: title?.isEmpty == false ? title : nil)
        }
    }
}

/// External provider ids from `/movie|tv/{id}` (TMDB-shaped `external_ids`). Used to match a Seerr title against the Jellyfin library: Sonarr-pipeline series often carry only a Tvdb id in Jellyfin and lack a Tmdb id, so tvdbId/imdbId are required fallbacks for a reliable presence check.
struct SeerrExternalIds: Codable, Sendable, Equatable {
    let tvdbId: Int?
    let imdbId: String?
}

struct SeerrSeason: Codable, Sendable, Identifiable, Equatable {
    let id: Int
    let seasonNumber: Int
    let name: String?
    let overview: String?
    let episodeCount: Int?
    let airDate: String?
    let posterPath: String?
}

struct SeerrGenre: Codable, Sendable, Identifiable, Equatable, Hashable {
    let id: Int
    let name: String
}

/// Per-season detail from `/tv/{id}/season/{n}` for episode browsing and request eligibility.
nonisolated struct SeerrSeasonDetail: Codable, Sendable, Equatable {
    let id: Int
    let seasonNumber: Int
    let name: String?
    let overview: String?
    let airDate: String?
    let episodes: [SeerrEpisode]?

    func regularEpisodes(for number: Int) -> [SeerrEpisode] {
        guard number > 0, seasonNumber == number else { return [] }
        return (episodes ?? []).filter {
            $0.episodeNumber > 0 && ($0.seasonNumber == nil || $0.seasonNumber == number)
        }
    }
}

struct SeerrEpisode: Codable, Sendable, Identifiable, Equatable, Hashable {
    let id: Int
    let episodeNumber: Int
    let seasonNumber: Int?
    let name: String?
    let overview: String?
    let stillPath: String?
    let airDate: String?
    let voteAverage: Double?
    let runtime: Int?
}

enum SeerrSeasonRelease: Equatable {
    case notStarted(firstEpisode: Date)
    case airing(finale: Date?)
    case complete
    case unconfirmed

    static func resolve(
        season: SeerrSeason, detail: SeerrSeasonDetail?, now: Date = .now, timeZone: TimeZone = .current
    ) -> Self {
        let episodes = detail?.regularEpisodes(for: season.seasonNumber) ?? []
        var dates: [Int: Date] = [:]
        for episode in episodes {
            if let date = airDate(episode.airDate, timeZone: timeZone) {
                dates[episode.episodeNumber] = date
            }
        }

        guard dates.values.contains(where: { $0 <= now }) else {
            let premiere = dates[1] ?? airDate(detail?.airDate, timeZone: timeZone)
                ?? airDate(season.airDate, timeZone: timeZone)
            if let premiere, premiere > now { return .notStarted(firstEpisode: premiere) }
            return .unconfirmed
        }

        // The schedule can list fewer episodes than Seerr reports for the season.
        let finale = max(episodes.map(\.episodeNumber).max() ?? 0, season.episodeCount ?? 0)
        if dates.count == finale, dates.values.allSatisfy({ $0 <= now }) { return .complete }
        return .airing(finale: dates[finale])
    }

    private static func airDate(_ raw: String?, timeZone: TimeZone) -> Date? {
        guard let raw else { return nil }
        if raw.count == 10 {
            // TMDB supplies a calendar day without an airing time.
            let format = Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day()
            guard let date = try? format.parse(raw), format.format(date) == raw else { return nil }
            return date
        }
        return ISODateParser.parse(raw)
    }
}

// MARK: - Credits

struct SeerrCastMember: Codable, Sendable, Identifiable, Equatable, Hashable {
    let id: Int
    let name: String
    let character: String?
    let profilePath: String?
}

struct SeerrCredits: Codable, Sendable, Equatable {
    let cast: [SeerrCastMember]?
}

// MARK: - Watch Providers

struct SeerrWatchProvider: Codable, Sendable, Identifiable, Equatable, Hashable {
    let id: Int
    let name: String
    let logoPath: String?
}

struct SeerrWatchProviderRegion: Codable, Sendable, Equatable {
    let iso31661: String
    let link: String?
    let flatrate: [SeerrWatchProvider]?
    let buy: [SeerrWatchProvider]?
    let rent: [SeerrWatchProvider]?
}

// MARK: - Releases and certification

struct SeerrReleases: Codable, Sendable, Equatable {
    enum Distribution: Int {
        case theatrical = 3
        case digital = 4
        case physical = 5
    }

    struct RegionReleases: Codable, Sendable, Equatable {
        let iso31661: String
        let releaseDates: [ReleaseDate]?
    }
    struct ReleaseDate: Codable, Sendable, Equatable {
        let certification: String?
        var releaseDate: String? = nil
        var type: Int? = nil
    }
    let results: [RegionReleases]?

    func dates(for distribution: Distribution, in region: String) -> [String] {
        let releases = results?.first { $0.iso31661 == region }?.releaseDates ?? []
        return releases.compactMap { $0.type == distribution.rawValue ? $0.releaseDate : nil }
    }

    nonisolated var earliestDownloadRelease: Date? {
        (results ?? []).lazy
            .flatMap { $0.releaseDates ?? [] }
            .compactMap { release -> Date? in
                guard release.type == Distribution.digital.rawValue
                        || release.type == Distribution.physical.rawValue,
                      let raw = release.releaseDate
                else { return nil }
                if raw.count == 10 {
                    let format = Date.ISO8601FormatStyle().year().month().day()
                    guard let day = try? format.parse(raw), format.format(day) == raw else { return nil }
                    return day
                }
                return ISODateParser.parse(raw)
            }
            .min()
    }
}

/// Rotten Tomatoes rating from `/movie/{id}/ratings` (or `/tv/...`); `criticsScore` is the Tomatometer (0-100), fresh/rotten splits at 60 (matches Jellyfin badge). The endpoint also returns criticsRating/audienceScore/audienceRating/url, which are intentionally not decoded since only the Tomatometer is surfaced.
nonisolated struct SeerrRTRating: Codable, Sendable, Equatable {
    let criticsScore: Int?
}

/// IMDb score from `/movie/{id}/ratingscombined`, which Seerr reads through Radarr's public IMDb proxy. `criticsScore` is the IMDb user rating (0-10) despite the name. Movies only: Seerr has no IMDb source for series.
nonisolated struct SeerrIMDbRating: Codable, Sendable, Equatable {
    let criticsScore: Double?
}

/// Everything the ratings endpoints return. A movie reads `/ratingscombined` (RT and IMDb), a series `/ratings` (RT only), so `imdb` is always nil for a series.
nonisolated struct SeerrRatings: Codable, Sendable, Equatable {
    let rt: SeerrRTRating?
    let imdb: SeerrIMDbRating?
}

struct SeerrContentRatings: Codable, Sendable, Equatable {
    struct RegionRating: Codable, Sendable, Equatable {
        let iso31661: String
        let rating: String?
    }
    let results: [RegionRating]?
}

func seerrCertification(movieReleases: SeerrReleases?, region: String) -> String? {
    guard let results = movieReleases?.results else { return nil }
    let pick = results.first { $0.iso31661 == region }
        ?? results.first { $0.iso31661 == "US" }
    return pick?.releaseDates?
        .compactMap { $0.certification }
        .first { !$0.isEmpty }
}

func seerrCertification(tvRatings: SeerrContentRatings?, region: String) -> String? {
    guard let results = tvRatings?.results else { return nil }
    let pick = results.first { $0.iso31661 == region }
        ?? results.first { $0.iso31661 == "US" }
    return pick?.rating.flatMap { $0.isEmpty ? nil : $0 }
}
