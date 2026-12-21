import Foundation

/// The physically next episode, deliberately NOT Jellyfin's NextUp: NextUp returns the next
/// UNWATCHED episode series-wide and skips partly watched seasons (S1E5 -> S3E1 over a partial S2).
/// The player's auto-advance and the episode page's advance after a finished episode (upstream #230)
/// both mean the episode that comes next on the disc, so they share this rule.
enum EpisodeSuccession {
    /// Ask about the last episode this account can play today, even for an
    /// ongoing show. NextUp, the autoplay setting and the release calendar
    /// cannot establish that. A partial response cannot establish it either.
    static func isLastAvailable(_ episode: JellyfinItem, in result: JellyfinItemsResponse) -> Bool {
        guard episode.type == .episode, !episode.isVirtual, let series = episode.seriesId,
              let season = episode.parentIndexNumber, season > 0,
              let number = episode.indexNumber, number > 0,
              result.items.count == result.totalRecordCount else { return false }
        var found = false
        for item in result.items where !item.isVirtual {
            guard item.type == .episode, item.seriesId == series,
                  let s = item.parentIndexNumber, s >= 0 else { return false }
            if s == 0 { continue } // Specials have their own ordering.
            guard let n = item.indexNumber else { return false }
            if s > season || (s == season && n > number) { return false }
            if item.id == episode.id && s == season && n == number { found = true }
        }
        return found
    }

    /// Autoplay must leave the player at the last available file. The
    /// watchlist can also consider announced episodes that still have no file.
    static func next(after episode: JellyfinItem, in seasonEpisodes: [JellyfinItem],
                     includingVirtual: Bool = false) -> JellyfinItem? {
        guard let index = episode.indexNumber else { return nil }
        return seasonEpisodes
            .filter { $0.id != episode.id && ($0.indexNumber ?? -1) > index && (includingVirtual || !$0.isVirtual) }
            .min { ($0.indexNumber ?? .max) < ($1.indexNumber ?? .max) }
    }

    /// The season after `seasonID` by index. Strictly greater skips Specials (season 0), so a finale
    /// advances to S2E1 and not into the specials.
    static func season(after seasonID: String, in seasons: [JellyfinItem]) -> JellyfinItem? {
        guard let current = seasons.first(where: { $0.id == seasonID })?.indexNumber else { return nil }
        return seasons
            .filter { ($0.indexNumber ?? -1) > current && !$0.isVirtual }
            .min { ($0.indexNumber ?? .max) < ($1.indexNumber ?? .max) }
    }

    /// Where a season starts.
    static func first(in seasonEpisodes: [JellyfinItem]) -> JellyfinItem? {
        seasonEpisodes.lazy.filter { !$0.isVirtual }.min { ($0.indexNumber ?? .max) < ($1.indexNumber ?? .max) }
    }
}
