import Foundation

@Observable
@MainActor
final class WatchStatsViewModel {
    var stats: WatchStats?
    var errorMessage: String?
    /// Items summed so far during the scan, surfaced as live progress.
    var progressCount = 0

    let imageService: JellyfinImageService

    private let libraryService: JellyfinLibraryServiceProtocol
    private let userID: String
    private var generation = UUID()

    private let pageSize = 500
    private let scanCap = 20_000

    init(
        libraryService: JellyfinLibraryServiceProtocol,
        imageService: JellyfinImageService,
        userID: String
    ) {
        self.libraryService = libraryService
        self.imageService = imageService
        self.userID = userID
    }

    func loadStats() async {
        let request = UUID()
        generation = request
        errorMessage = nil
        progressCount = 0
        do {
            async let playedMovies = count(types: [.movie], playedOnly: true)
            async let totalMovies = count(types: [.movie], playedOnly: false)
            async let playedEpisodes = count(types: [.episode], playedOnly: true)
            async let totalEpisodes = count(types: [.episode], playedOnly: false)
            async let rewatched = fetchRewatched()

            let scan = try await runScan(request: request)

            let result = WatchStats(
                moviesWatched: try await playedMovies,
                totalMovies: try await totalMovies,
                episodesWatched: try await playedEpisodes,
                totalEpisodes: try await totalEpisodes,
                seriesStarted: scan.distinctSeries,
                estimatedSeconds: scan.seconds,
                topGenres: scan.topGenres,
                mostRewatched: try await rewatched,
                scannedItemCount: scan.count,
                scanCapped: scan.capped,
                missingRuntimeItems: scan.missingRuntimeItems
            )
            try Task.checkCancellation()
            guard generation == request else { return }
            stats = result
        } catch is CancellationError {
            // View went away mid-load; leave state as-is.
        } catch {
            guard generation == request, !Task.isCancelled else { return }
            errorMessage = String(localized: "stats.error.generic", defaultValue: "Couldn't load your stats.")
        }
    }

    /// Only used when the server does not have a detailed snapshot for this profile.
    func loadCoverage() async throws -> WatchLibraryCoverage {
        var accumulator = WatchCoverageAccumulator()
        var start = 0
        while true {
            try Task.checkCancellation()
            let limit = min(pageSize, scanCap - start)
            let query = ItemQuery(includeItemTypes: [.movie, .episode], sortBy: "SortName", sortOrder: "Ascending",
                                  limit: limit, startIndex: start, enableTotalRecordCount: true, enableUserData: true,
                                  enableImages: false, isMissing: false, isVirtualItem: false, fields: "")
            let page = try await libraryService.getItems(userID: userID, query: query)
            try Task.checkCancellation()
            let batch = Array(page.items.prefix(limit))
            accumulator.add(batch)
            start += batch.count
            let complete = start >= page.totalRecordCount && page.items.count <= limit
            if complete || start >= scanCap || batch.isEmpty {
                return accumulator.snapshot(availableItems: page.totalRecordCount, complete: complete)
            }
        }
    }

    // MARK: - Cheap count

    private func count(types: [ItemType], playedOnly: Bool) async throws -> Int {
        var q = ItemQuery(fields: "")  // no per-item payload needed for a count
        q.includeItemTypes = types
        q.isMissing = false
        q.isVirtualItem = false
        q.limit = 0
        if playedOnly { q.filters = ["IsPlayed"] }
        let resp = try await libraryService.getItems(userID: userID, query: q)
        return resp.totalRecordCount
    }

    // MARK: - Rails

    private func fetchRewatched() async throws -> [JellyfinItem] {
        var q = ItemQuery(fields: JellyfinEndpoint.homeRowFields)
        q.includeItemTypes = [.movie, .episode]
        q.isMissing = false
        q.isVirtualItem = false
        q.filters = ["IsPlayed"]
        q.sortBy = "PlayCount"
        q.sortOrder = "Descending"
        q.limit = 12
        let resp = try await libraryService.getItems(userID: userID, query: q)
        return resp.items.filter { ($0.userData?.playCount ?? 0) > 1 }
    }

    // MARK: - Heavy scan

    private struct ScanResult {
        var seconds: Int64
        var missingRuntimeItems: Int
        var topGenres: [GenreCount]
        var distinctSeries: Int
        var count: Int
        var capped: Bool
    }

    private func runScan(request: UUID) async throws -> ScanResult {
        var estimate = WatchTimeEstimate()
        var genreCounts: [String: Int] = [:]
        var seriesIDs = Set<String>()
        var seen = Set<String>()
        var scanned = 0
        var start = 0
        var capped = false

        while true {
            try Task.checkCancellation()
            var q = ItemQuery(fields: "Genres")  // runtime / seriesId / userData ride along free
            q.includeItemTypes = [.movie, .episode]
            q.isMissing = false
            q.isVirtualItem = false
            q.filters = ["IsPlayed"]
            q.sortBy = "DatePlayed"
            q.sortOrder = "Descending"
            let limit = min(pageSize, scanCap - start)
            q.limit = limit
            q.startIndex = start
            let resp = try await libraryService.getItems(userID: userID, query: q)
            try Task.checkCancellation()
            guard generation == request else { throw CancellationError() }
            let page = resp.items.prefix(limit)
            let previousCount = seen.count

            for item in page where seen.insert(item.id).inserted && !item.isVirtual {
                scanned += 1
                let count = item.userData?.playCount ?? (item.userData?.lastPlayedDate == nil ? 0 : 1)
                estimate.add(runtimeTicks: item.runTimeTicks, playCount: count)
                for genre in item.displayGenres { genreCounts[genre, default: 0] += 1 }
                if item.type == .episode, let sid = item.seriesId {
                    seriesIDs.insert(sid)
                }
            }

            // Jellyfin can return fewer than Limit even in the middle of a result.
            // Advance by raw rows, count overlapping items only once and stop on a
            // server that returns the same page regardless of StartIndex.
            start += page.count
            progressCount = scanned

            if start >= resp.totalRecordCount || start >= scanCap || seen.count == previousCount {
                capped = seen.count < resp.totalRecordCount
                break
            }
        }

        let top = genreCounts
            .sorted { $0.value > $1.value }
            .prefix(5)
            .map { GenreCount(name: $0.key, count: $0.value) }

        return ScanResult(
            seconds: estimate.seconds,
            missingRuntimeItems: estimate.missingRuntimeItems,
            topGenres: Array(top),
            distinctSeries: seriesIDs.count,
            count: scanned,
            capped: capped
        )
    }
}
