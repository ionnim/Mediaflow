import Foundation

protocol SeerrMediaServiceProtocol: Sendable {
    func movieDetail(tmdbID: Int) async throws -> SeerrMovieDetail
    func tvDetail(tmdbID: Int) async throws -> SeerrTVDetail
    func tvSeasonDetail(tmdbID: Int, seasonNumber: Int) async throws -> SeerrSeasonDetail
    func collection(collectionID: Int) async throws -> SeerrCollection
    func recommendations(mediaType: SeerrMediaType, tmdbID: Int) async throws -> [SeerrMedia]
    func similar(mediaType: SeerrMediaType, tmdbID: Int) async throws -> [SeerrMedia]
    /// Rotten Tomatoes for both kinds, IMDb for movies. Throws (404) when Seerr found neither.
    func ratings(mediaType: SeerrMediaType, tmdbID: Int) async throws -> SeerrRatings
    func personDetail(tmdbID: Int, language: String?) async throws -> SeerrPersonDetail
    func personCredits(tmdbID: Int) async throws -> SeerrPersonCredits

    /// Removes the Radarr DB entry for a TMDB id. true = Seerr record found and delete issued; false = no Seerr record (deletion service treats as a successful no-op).
    func removeMovieFromRadarr(tmdbID: Int) async throws -> Bool

    /// Same as `removeMovieFromRadarr` for series.
    func removeSeriesFromSonarr(tmdbID: Int) async throws -> Bool
}

extension SeerrMediaServiceProtocol {
    func details(forRequest media: SeerrMedia) async throws -> SeerrMedia {
        switch media.mediaType {
        case .movie:
            let detail = try await movieDetail(tmdbID: media.id)
            return SeerrMedia(
                id: detail.id, mediaType: .movie, title: detail.title, name: nil,
                originalTitle: detail.originalTitle, originalName: nil, overview: detail.overview,
                posterPath: detail.posterPath, backdropPath: detail.backdropPath, releaseDate: detail.releaseDate,
                firstAirDate: nil, voteAverage: detail.voteAverage, mediaInfo: detail.mediaInfo ?? media.mediaInfo
            )
        case .tv:
            let detail = try await tvDetail(tmdbID: media.id)
            return SeerrMedia(
                id: detail.id, mediaType: .tv, title: nil, name: detail.name,
                originalTitle: nil, originalName: detail.originalName, overview: detail.overview,
                posterPath: detail.posterPath, backdropPath: detail.backdropPath, releaseDate: nil,
                firstAirDate: detail.firstAirDate, voteAverage: detail.voteAverage, mediaInfo: detail.mediaInfo ?? media.mediaInfo
            )
        case .person, .unknown:
            return media
        }
    }
}

@MainActor
final class SeerrMediaService: SeerrMediaServiceProtocol {
    private let client: SeerrClient

    init(client: SeerrClient) {
        self.client = client
    }

    func movieDetail(tmdbID: Int) async throws -> SeerrMovieDetail {
        try await client.request(
            endpoint: SeerrEndpoint.movieDetail(tmdbID: tmdbID),
            responseType: SeerrMovieDetail.self
        )
    }

    func tvDetail(tmdbID: Int) async throws -> SeerrTVDetail {
        try await client.request(
            endpoint: SeerrEndpoint.tvDetail(tmdbID: tmdbID),
            responseType: SeerrTVDetail.self
        )
    }

    func tvSeasonDetail(tmdbID: Int, seasonNumber: Int) async throws -> SeerrSeasonDetail {
        try await client.request(
            endpoint: SeerrEndpoint.tvSeasonDetail(tmdbID: tmdbID, seasonNumber: seasonNumber),
            responseType: SeerrSeasonDetail.self
        )
    }

    func collection(collectionID: Int) async throws -> SeerrCollection {
        try await client.request(
            endpoint: SeerrEndpoint.collection(collectionID: collectionID),
            responseType: SeerrCollection.self
        )
    }

    func recommendations(mediaType: SeerrMediaType, tmdbID: Int) async throws -> [SeerrMedia] {
        let endpoint: SeerrEndpoint
        switch mediaType {
        case .movie: endpoint = .movieRecommendations(tmdbID: tmdbID, page: 1)
        case .tv: endpoint = .tvRecommendations(tmdbID: tmdbID, page: 1)
        case .person, .unknown: return []
        }
        let result = try await client.request(
            endpoint: endpoint,
            responseType: SeerrDiscoverResult.self
        )
        return result.results.filter { $0.mediaType == .movie || $0.mediaType == .tv }
    }

    func similar(mediaType: SeerrMediaType, tmdbID: Int) async throws -> [SeerrMedia] {
        let endpoint: SeerrEndpoint
        switch mediaType {
        case .movie: endpoint = .movieSimilar(tmdbID: tmdbID, page: 1)
        case .tv: endpoint = .tvSimilar(tmdbID: tmdbID, page: 1)
        case .person, .unknown: return []
        }
        let result = try await client.request(
            endpoint: endpoint,
            responseType: SeerrDiscoverResult.self
        )
        return result.results.filter { $0.mediaType == .movie || $0.mediaType == .tv }
    }

    func ratings(mediaType: SeerrMediaType, tmdbID: Int) async throws -> SeerrRatings {
        switch mediaType {
        case .movie:
            return try await client.request(
                endpoint: SeerrEndpoint.movieRatings(tmdbID: tmdbID),
                responseType: SeerrRatings.self
            )
        case .tv:
            let rt = try await client.request(
                endpoint: SeerrEndpoint.tvRatings(tmdbID: tmdbID),
                responseType: SeerrRTRating.self
            )
            return SeerrRatings(rt: rt, imdb: nil)
        case .person, .unknown:
            return SeerrRatings(rt: nil, imdb: nil)
        }
    }

    func personDetail(tmdbID: Int, language: String?) async throws -> SeerrPersonDetail {
        let generation = client.sessionGeneration
        let serverID = client.serverID
        let isCurrent: @MainActor () -> Bool = { [client] in
            client.sessionGeneration == generation && client.serverID == serverID
        }
        var person = try await client.request(
            endpoint: SeerrEndpoint.personDetail(tmdbID: tmdbID, language: language),
            responseType: SeerrPersonDetail.self, sessionIsCurrent: isCurrent
        )
        // TMDB can return an empty biography for the requested language.
        if language == "ru", person.biography?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
           let original = try? await client.request(
               endpoint: SeerrEndpoint.personDetail(tmdbID: tmdbID, language: "en"),
               responseType: SeerrPersonDetail.self, sessionIsCurrent: isCurrent
           ), original.id == person.id {
            person.biography = original.biography
        }
        guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
        return person
    }

    func personCredits(tmdbID: Int) async throws -> SeerrPersonCredits {
        try await client.request(
            endpoint: SeerrEndpoint.personCombinedCredits(tmdbID: tmdbID),
            responseType: SeerrPersonCredits.self
        )
    }

    func removeMovieFromRadarr(tmdbID: Int) async throws -> Bool {
        // mediaInfo.id present only when Seerr has a record (requested via Seerr or library-scanned); nil = nothing to remove.
        let detail = try await movieDetail(tmdbID: tmdbID)
        guard let seerrMediaID = detail.mediaInfo?.id else { return false }
        try await client.request(
            endpoint: SeerrEndpoint.mediaFileDelete(seerrMediaID: seerrMediaID)
        )
        return true
    }

    func removeSeriesFromSonarr(tmdbID: Int) async throws -> Bool {
        let detail = try await tvDetail(tmdbID: tmdbID)
        guard let seerrMediaID = detail.mediaInfo?.id else { return false }
        try await client.request(
            endpoint: SeerrEndpoint.mediaFileDelete(seerrMediaID: seerrMediaID)
        )
        return true
    }
}
