import Testing
import Foundation
@testable import Mediaflow

/// Audit 2026-09-25 DIAG-4. `loadStats()` swallows `CancellationError` and leaves `stats` and
/// `errorMessage` both nil ("leave state as-is"). WatchStatsView used to gate loading on
/// `viewModel == nil`, a one-shot guard, so a cancel mid-scan (tvOS keeps the view's @State alive
/// across a tab switch but still cancels and re-fires `.task`) stuck the spinner forever: the
/// guard never let a second `loadStats()` run on the surviving view model.
@MainActor
struct WatchStatsCancelRecoveryTests {

    final class SlowStatsService: JellyfinLibraryServiceProtocol, @unchecked Sendable {
        var delay: Duration = .milliseconds(200)
        var total = 0
        var pageSize = 500
        var pages: [Int: [Int]] = [:]
        var scanOffsets: [Int] = []
        var lastLimit: Int?

        struct Unused: Error {}

        func getItems(userID: String, query: ItemQuery) async throws -> JellyfinItemsResponse {
            if delay > .zero {
                try await Task.sleep(for: delay)
            }
            if query.fields == "Genres", let start = query.startIndex, let limit = query.limit {
                scanOffsets.append(start)
                lastLimit = limit
                let ids = pages[start] ?? Array(start..<min(total, start + min(pageSize, limit)))
                let items = ids.map { JellyfinItem(id: String($0), name: "test", type: .movie) }
                return JellyfinItemsResponse(items: items, totalRecordCount: total)
            }
            return JellyfinItemsResponse(items: [], totalRecordCount: 0)
        }

        func getLibraries(userID: String) async throws -> [JellyfinLibrary] { [] }
        func getLatestMedia(userID: String, parentID: String?, includeItemTypes: [ItemType]?, limit: Int) async throws -> [JellyfinItem] { [] }
        func getResumeItems(userID: String, mediaType: String, limit: Int) async throws -> JellyfinItemsResponse { throw Unused() }
        func getNextUp(userID: String, seriesID: String?, limit: Int, rewatching: Bool) async throws -> JellyfinItemsResponse { throw Unused() }
        func getGenres(userID: String) async throws -> [NamedItem] { [] }
    }

    private func scan(_ service: SlowStatsService) async -> WatchStatsViewModel {
        service.delay = .zero
        let vm = WatchStatsViewModel(libraryService: service,
            imageService: JellyfinImageService(baseURLProvider: { nil }), userID: "demo")
        await vm.loadStats()
        return vm
    }

    @Test func shortPageContinuesToAdvertisedTotal() async {
        let service = SlowStatsService()
        service.total = 2
        service.pageSize = 1
        let vm = await scan(service)
        #expect(service.scanOffsets == [0, 1])
        #expect(vm.stats?.scannedItemCount == 2)
        #expect(vm.stats?.scanCapped == false)
    }

    @Test(arguments: [0, 1, 500, 20_000, 20_001])
    func scanStopsAtTotalOrCap(_ total: Int) async {
        let service = SlowStatsService()
        service.total = total
        if total > 20_000 { service.pageSize = 499 }
        let vm = await scan(service)
        #expect(vm.stats?.scannedItemCount == min(total, 20_000))
        #expect(vm.stats?.scanCapped == (total > 20_000))
        if total > 20_000 { #expect(service.lastLimit == 40) }
    }

    @Test(arguments: [true, false])
    func overlappingPagesCountOnceAndStopWhenNoMoreIDs(_ repeated: Bool) async {
        let service = SlowStatsService()
        service.total = 50
        service.pages = [0: [1, 2], 2: [2, 3], 4: repeated ? [2, 3] : []]
        let vm = await scan(service)
        #expect(service.scanOffsets == [0, 2, 4])
        #expect(vm.progressCount == 3)
        #expect(vm.stats?.scannedItemCount == 3)
        #expect(vm.stats?.scanCapped == true)
    }

    @Test("a cancel mid-scan leaves stats and errorMessage nil, and a rerun on the same view model recovers")
    func cancelMidScanThenRerunRecovers() async {
        let service = SlowStatsService()
        service.delay = .milliseconds(200)
        let vm = WatchStatsViewModel(
            libraryService: service,
            imageService: JellyfinImageService(baseURLProvider: { nil }),
            userID: "u1"
        )

        let task = Task { await vm.loadStats() }
        try? await Task.sleep(for: .milliseconds(40))
        task.cancel()
        await task.value

        #expect(vm.stats == nil, "a cancelled scan should leave stats untouched, not a partial result")
        #expect(vm.errorMessage == nil, "a cancellation must not surface as a user-facing error")

        // WatchStatsView's fix reruns loadStats() on the SAME view model whenever stats and
        // errorMessage are both nil; pin that the view model supports being rerun cleanly.
        service.delay = .zero
        await vm.loadStats()

        #expect(vm.stats != nil, "a rerun on the same view model did not recover from the earlier cancel")
    }
}
