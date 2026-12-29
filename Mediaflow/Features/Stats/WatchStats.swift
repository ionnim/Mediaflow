import Foundation

struct GenreCount: Identifiable, Sendable, Equatable {
    let name: String
    let count: Int
    var id: String { name }
}

/// Client-side aggregates of Jellyfin UserData; `estimatedSeconds` = sum of runtime over played items × play count (includes rewatches).
struct WatchStats: Sendable, Equatable {
    var moviesWatched: Int
    var totalMovies: Int
    var episodesWatched: Int
    var totalEpisodes: Int
    /// Distinct series with at least one watched episode (from the scan).
    var seriesStarted: Int
    var estimatedSeconds: Int64
    var topGenres: [GenreCount]
    var mostRewatched: [JellyfinItem]
    /// How many items the scan actually summed (for the "based on N" note).
    var scannedItemCount: Int
    /// True when the scan hit its hard cap before reaching the end.
    var scanCapped: Bool
    var missingRuntimeItems = 0

    /// Fraction 0...1 of all movies+episodes that are played.
    var completionRate: Double {
        let total = totalMovies + totalEpisodes
        guard total > 0 else { return 0 }
        return Double(moviesWatched + episodesWatched) / Double(total)
    }

    var isEmpty: Bool { moviesWatched == 0 && episodesWatched == 0 }

    var estimatedHours: Int { Int(estimatedSeconds / 3600) }
    var estimatedDays: Double { Double(estimatedSeconds) / 86_400 }
}

struct WatchTimeEstimate {
    private(set) var seconds: Int64 = 0
    private(set) var missingRuntimeItems = 0

    mutating func add(runtimeTicks: Int64?, playCount: Int?) {
        guard (playCount ?? 1) > 0 else { return } // A played mark can be imported without any playback.
        guard let ticks = runtimeTicks, ticks > 0 else { missingRuntimeItems += 1; return }
        let product = (ticks / 10_000_000).multipliedReportingOverflow(by: Int64(playCount ?? 1))
        let sum = seconds.addingReportingOverflow(product.overflow ? .max : product.partialValue)
        seconds = sum.overflow ? .max : sum.partialValue
    }
}

nonisolated struct WatchCoverageCounts: Equatable, Sendable {
    var completed = 0
    var inProgress = 0
    var notStarted = 0
    var unknown = 0
    var total: Int { completed + inProgress + notStarted + unknown }

    func combining(_ other: Self) -> Self? {
        guard !total.addingReportingOverflow(other.total).overflow else { return nil }
        return .init(completed: completed + other.completed, inProgress: inProgress + other.inProgress,
                     notStarted: notStarted + other.notStarted, unknown: unknown + other.unknown)
    }

    mutating func add(_ item: JellyfinItem) {
        guard let data = item.userData, let played = data.played else { unknown += 1; return }
        if played { completed += 1 }
        else if let position = data.playbackPositionTicks {
            if position > 0 { inProgress += 1 } else { notStarted += 1 }
        } else { unknown += 1 }
    }
}

struct WatchLibraryCoverage: Equatable {
    let movies: WatchCoverageCounts
    let series: WatchCoverageCounts
    let scanned: Int
    let availableItems: Int
    let complete: Bool
    let episodesWithoutSeries: Int
}

struct WatchCoverageAccumulator {
    private var seen = Set<String>()
    private var movies = WatchCoverageCounts()
    private var series: [String: WatchCoverageCounts] = [:]
    private var episodesWithoutSeries = 0

    mutating func add(_ items: [JellyfinItem]) {
        for item in items where !item.isVirtual && seen.insert(item.id).inserted {
            if item.type == .movie { movies.add(item) }
            else if item.type == .episode {
                if let id = item.seriesId { series[id, default: .init()].add(item) }
                else { episodesWithoutSeries += 1 }
            }
        }
    }

    func snapshot(availableItems: Int, complete: Bool) -> WatchLibraryCoverage {
        var counts = WatchCoverageCounts()
        for value in series.values {
            // A capped scan can end in the middle of any series. Do not infer completion.
            if !complete || value.unknown > 0 { counts.unknown += 1 }
            else if value.completed == value.total { counts.completed += 1 }
            else if value.completed > 0 || value.inProgress > 0 { counts.inProgress += 1 }
            else { counts.notStarted += 1 }
        }
        return WatchLibraryCoverage(movies: movies, series: counts, scanned: seen.count,
            availableItems: availableItems, complete: complete, episodesWithoutSeries: episodesWithoutSeries)
    }
}
