import Foundation

/// `/api/v1/collection/{id}`: a TMDB movie collection with its parts, release-date sorted by the server.
/// `parts` runs through Jellyseerr's own `mapMovieResult`, so every entry carries `mediaType` and the same
/// `mediaInfo` the discover rows use; the availability badge on each card needs no extra lookup.
struct SeerrCollection: nonisolated Codable, Sendable, Identifiable {
    let id: Int
    let name: String
    let overview: String?
    let posterPath: String?
    let backdropPath: String?
    let parts: [SeerrMedia]?
}

/// The `collection` stub `/movie/{id}` already carries: enough to label and open the entry point without a
/// second request. Only the collection endpoint returns the parts. TV has no equivalent, TMDB collections are
/// a movie-only concept.
struct SeerrCollectionRef: Codable, Sendable, Identifiable, Equatable, Hashable {
    let id: Int
    let name: String
    let posterPath: String?
    let backdropPath: String?
}

struct SeerrCollectionRequestPlan: Identifiable {
    struct Movie: Sendable {
        let id: Int
        let releaseDate: Date
    }

    let id = UUID()
    let movies: [Movie]
    let skippedCount: Int

    /// The parts a bulk request should actually post. `.pending`/`.processing` are already requested and
    /// `.available`/`.partiallyAvailable` are already on the server, so re-requesting either would only earn a 202
    /// from Seerr. `.deleted` and `.failed` are deliberately included: a removed or failed title has to stay re-requestable.
    static func missingParts(in parts: [SeerrMedia]) -> [SeerrMedia] {
        parts.filter { SeerrRequestDraft.isWorthRequesting($0.mediaInfo?.displayStatus) }
    }

    static func resolve(
        in parts: [SeerrMedia],
        loadReleases: @escaping @Sendable (Int) async throws -> SeerrReleases?,
        now: Date = .now
    ) async -> Self {
        let missing = missingParts(in: parts)
        // The collection lists the general release date. Only individual details identify the release type.
        let dates = await withTaskGroup(of: Movie?.self, returning: [Int: Date].self) { group in
            for part in missing {
                group.addTask {
                    guard !Task.isCancelled,
                          let releases = try? await loadReleases(part.id),
                          let date = releases.earliestDownloadRelease, date <= now
                    else { return nil }
                    return Movie(id: part.id, releaseDate: date)
                }
            }
            var dates: [Int: Date] = [:]
            for await movie in group {
                if let movie { dates[movie.id] = movie.releaseDate }
            }
            return dates
        }
        let movies = missing.compactMap { part in
            dates[part.id].map { Movie(id: part.id, releaseDate: $0) }
        }
        return Self(movies: movies, skippedCount: missing.count - movies.count)
    }
}
