import Foundation

/// A short next-episode countdown may appear before the viewer is done with a short episode.
/// Completion follows the actual credits or the watch threshold, independently of the overlay.
enum PlaybackCompletionReport {
    static func isFinished(item: JellyfinItem, ticks: Int64, outroStart: Double?, sourceTime: Double) -> Bool {
        if item.isFinished(byStopAt: ticks) { return true }
        guard let outroStart, outroStart > 0, sourceTime >= outroStart else { return false }
        return item.runTimeTicks.map { outroStart < $0.ticksToSeconds } ?? true
    }

    /// Leaving during marked credits must cross Jellyfin's completion threshold.
    /// Without a runtime there is nothing to round up to, and nothing for Jellyfin to compare against
    /// either, so the playhead stands. Never rounds DOWN: a playhead already past the runtime (a
    /// container whose duration undershoots) is left alone.
    static func positionTicks(
        playhead: Int64,
        runtimeTicks: Int64?,
        reachedEndOfContent: Bool
    ) -> Int64 {
        guard reachedEndOfContent, let runtimeTicks, runtimeTicks > 0 else { return playhead }
        return max(playhead, runtimeTicks)
    }
}
