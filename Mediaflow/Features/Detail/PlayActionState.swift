import Foundation

/// What the detail pages' primary action does for the item it will start (upstream #146).
enum PlayActionState: Equatable {
    /// Never started.
    case fresh
    /// Carries a resume position.
    case resume
    /// Watched through, with no resume position left.
    case again

    /// The position is what decides, not the watched flag. Jellyfin writes "watched" and a new
    /// position together on a re-watch (the same middle branch of `UpdatePlayState` the resume
    /// capsule had to learn about in upstream #99), so an item that is both is being watched now.
    static func resolve(positionTicks: Int64?, isPlayed: Bool) -> PlayActionState {
        if (positionTicks ?? 0) > 0 { return .resume }
        return isPlayed ? .again : .fresh
    }

    static func buttonLabel(for item: JellyfinItem?, positionTicks: Int64? = nil, locale: Locale) -> String {
        guard let item, item.type != .series else { return "" }
        let position = max(0, positionTicks ?? item.userData?.playbackPositionTicks ?? 0)
        let duration = item.runTimeTicks.flatMap { runtime in
            runtime > position ? compactDuration((runtime - position).ticksToSeconds, locale: locale) : nil
        }
        let episode = item.type == .episode
            ? EpisodeMetadataFormatter.seasonEpisode(season: item.parentIndexNumber,
                                                     episode: item.indexNumber, compact: true)
            : ""
        return [duration, episode].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: EpisodeMetadataFormatter.separator)
    }

    private static func compactDuration(_ seconds: TimeInterval, locale: Locale) -> String {
        guard locale.language.languageCode?.identifier == "ru" else { return seconds.durationDisplay(locale: locale) }
        let totalMinutes = Int64((seconds / 60).rounded(.up))
        let (hours, minutes) = totalMinutes.quotientAndRemainder(dividingBy: 60)
        if hours == 0 { return "\(minutes)м" }
        return minutes == 0 ? "\(hours)ч" : "\(hours)ч \(minutes)м"
    }
}
