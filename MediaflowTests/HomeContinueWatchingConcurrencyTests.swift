import Testing
import Foundation
@testable import Mediaflow

/// upstream #117. In merged mode the Continue Watching row fetches resume items AND Next Up, and it
/// used to await the first before issuing the second. Every other row in Home's fan-out issues one
/// call and they all run concurrently, so this row was alone in paying two serial round trips, and
/// it is the row at the top of the screen. The pair now rides together.
///
/// Ordering, not wall-clock: a loaded CI box can stretch any duration, but it cannot make a call
/// that was issued after another one's return appear before it.
@MainActor
struct HomeContinueWatchingConcurrencyTests {

    /// Items are handed in rather than built here: `JellyfinItem`'s stub init is MainActor-isolated
    /// under default isolation, and these methods are not.
    final class PairedService: JellyfinLibraryServiceProtocol, @unchecked Sendable {
        private let lock = NSLock()
        private var log: [String] = []

        let resumeItems: [JellyfinItem]
        let nextUpItems: [JellyfinItem]
        let watchedEpisodes: [JellyfinItem]
        /// Long enough that a serialized pair could not overlap by accident, short enough to keep
        /// the suite fast.
        let resumeDelay: Duration
        let resumeFails: Bool
        let nextUpFails: Bool

        init(
            resumeItems: [JellyfinItem],
            nextUpItems: [JellyfinItem],
            watchedEpisodes: [JellyfinItem] = [],
            resumeDelay: Duration = .milliseconds(200),
            resumeFails: Bool = false,
            nextUpFails: Bool = false
        ) {
            self.resumeItems = resumeItems
            self.nextUpItems = nextUpItems
            self.watchedEpisodes = watchedEpisodes
            self.resumeDelay = resumeDelay
            self.resumeFails = resumeFails
            self.nextUpFails = nextUpFails
        }

        struct Unused: Error {}

        var events: [String] { lock.withLock { log } }
        private func note(_ event: String) { lock.withLock { log.append(event) } }

        func getResumeItems(userID: String, mediaType: String, limit: Int) async throws -> JellyfinItemsResponse {
            note("resume:start")
            // A zero-delay source must answer inline. Even sleep(.zero) yields to the scheduler
            // and can turn the fast source into a second timeout on a busy simulator.
            if resumeDelay > .zero { try? await Task.sleep(for: resumeDelay) }
            note("resume:end")
            if resumeFails { throw Unused() }
            return JellyfinItemsResponse(items: resumeItems, totalRecordCount: resumeItems.count)
        }

        func getNextUp(userID: String, seriesID: String?, limit: Int, rewatching: Bool) async throws -> JellyfinItemsResponse {
            note("nextUp:start")
            if nextUpFails { throw Unused() }
            return JellyfinItemsResponse(items: nextUpItems, totalRecordCount: nextUpItems.count)
        }

        func getLibraries(userID: String) async throws -> [JellyfinLibrary] { [] }
        func getItems(userID: String, query: ItemQuery) async throws -> JellyfinItemsResponse {
            guard query.includeItemTypes == [.episode], query.sortBy == "DatePlayed",
                  query.sortOrder == "Descending", query.filters == ["IsPlayed"] else { throw Unused() }
            return JellyfinItemsResponse(items: watchedEpisodes, totalRecordCount: watchedEpisodes.count)
        }
        func getLatestMedia(userID: String, parentID: String?, includeItemTypes: [ItemType]?, limit: Int) async throws -> [JellyfinItem] { [] }
        func getGenres(userID: String) async throws -> [NamedItem] { [] }
    }

    private func item(_ id: String) -> JellyfinItem {
        JellyfinItem(seriesStub: id, name: id)
    }

    /// The repeated "resumed" is deliberate: Next Up excludes resumables server-side, so a repeat is
    /// the belt-and-suspenders case the row's dedupe exists for.
    private func makeService(
        resumeFails: Bool = false,
        nextUpFails: Bool = false
    ) -> PairedService {
        PairedService(
            resumeItems: [item("resumed")],
            nextUpItems: [item("resumed"), item("next")],
            resumeFails: resumeFails,
            nextUpFails: nextUpFails
        )
    }

    /// A fresh server id per test: the merge switch and the reconciled row config are both stored
    /// per server, and these must not inherit or leave behind one another's.
    private func makeViewModel(service: PairedService, merged: Bool) -> (HomeViewModel, String) {
        let serverID = "cw-\(UUID().uuidString)"
        HomeRowConfig.setMergeContinueWatchingNextUp(
            merged, scope: ProfileKey(serverID: serverID, userID: "u1").storageScope
        )
        let vm = HomeViewModel(
            libraryService: service,
            imageService: JellyfinImageService(baseURLProvider: { nil }),
            userID: "u1",
            serverID: serverID
        )
        return (vm, serverID)
    }

    private func forget(serverID: String) {
        let scope = ProfileKey(serverID: serverID, userID: "u1").storageScope
        UserDefaults.standard.removeObject(forKey: "homeRowConfigs.\(scope)")
        UserDefaults.standard.removeObject(forKey: "homeMergeCWNextUp.\(scope)")
    }

    private var config: HomeRowConfig {
        HomeRowConfig(type: .continueWatching, isEnabled: true, sortOrder: 0)
    }

    @Test func externalPlaybackUsesHomeResumeAndMergedNextUp() async throws {
        for merged in [true, false] {
            let (vm, server) = makeViewModel(service: makeService(), merged: merged)
            defer { forget(serverID: server) }
            let items = try await vm.resumeQueue()
            #expect(items.map(\.id) == (merged ? ["resumed", "next"] : ["resumed"]))
            #expect(items.allSatisfy { $0.serverID == server })
        }
    }

    @Test func latestSkipsDroppedSeriesAndOnlyIncludesNextUpWhenMerged() async throws {
        let hidden = try episode("hidden", series: "removed")
        let next = try episode("next", series: "visible")
        let movie = try movie("movie", 100)
        for merged in [true, false] {
            for hasMovie in [true, false] {
                let service = PairedService(resumeItems: hasMovie ? [hidden, movie] : [hidden],
                                            nextUpItems: [next], resumeDelay: .zero)
                let (vm, server) = makeViewModel(service: service, merged: merged)
                defer {
                    forget(serverID: server)
                    UserDefaults.standard.removeObject(forKey: "homeDroppedSeries.\(vm.homeScope)")
                }
                let dropped = DroppedSeries(seriesID: "removed", name: "Hidden", serverID: server)
                DroppedSeriesStore.setRawData(try JSONEncoder().encode([dropped]), scope: vm.homeScope)
                let queue = try await vm.resumeQueue()
                let target = ResumeTarget.latest.select(in: queue)
                #expect(target?.id == (hasMovie ? "movie" : merged ? "next" : nil))
            }
        }
    }

    @Test func mobileHomeCombinesAndRestoresNextUpWithoutChangingSavedOrder() async {
        let server = "mobile-merge-\(UUID().uuidString)"
        defer { forget(serverID: server) }
        let vm = HomeViewModel(libraryService: makeService(), imageService: JellyfinImageService(baseURLProvider: { nil }),
                               userID: "u1", serverID: server, surface: .mobileHome)
        let initial = vm.mobileHomeOptions.map(\.id)
        #expect(vm.playbackPlan.map(\.type) == [.continueWatching, .nextUp])
        HomeRowConfig.setMergeContinueWatchingNextUp(true, scope: vm.homeScope)
        vm.reloadConfig()
        #expect(vm.playbackPlan.map(\.type) == [.continueWatching])
        let combined = await vm.loadRow(config: config)
        #expect(combined?.items.map(\.id) == ["resumed", "next"])
        HomeRowConfig.setMergeContinueWatchingNextUp(false, scope: vm.homeScope)
        vm.reloadConfig()
        #expect(vm.mobileHomeOptions.map(\.id) == initial)
        #expect(vm.playbackPlan.map(\.type) == [.continueWatching, .nextUp])
        let resumed = await vm.loadRow(config: config)
        #expect(resumed?.items.map(\.id) == ["resumed"])
    }

    @Test("the merged row issues Next Up while resume items are still outstanding")
    func bothFetchesRideTogether() async {
        let service = makeService()
        let (vm, serverID) = makeViewModel(service: service, merged: true)
        defer { forget(serverID: serverID) }

        _ = await vm.loadRow(config: config)

        let events = service.events
        guard let nextUpStart = events.firstIndex(of: "nextUp:start"),
              let resumeEnd = events.firstIndex(of: "resume:end") else {
            Issue.record("one of the two calls never happened: \(events)")
            return
        }
        #expect(nextUpStart < resumeEnd, "Next Up waited for the resume response: \(events)")
    }

    @Test("resume items still lead the row, with Next Up deduped behind them")
    func mergedOrderAndDedupeSurvive() async {
        let service = makeService()
        let (vm, serverID) = makeViewModel(service: service, merged: true)
        defer { forget(serverID: serverID) }

        let row = await vm.loadRow(config: config)

        #expect(row?.items.map(\.id) == ["resumed", "next"])
    }

    /// The `try?` on the Next Up side: a Next Up failure must not take the resume items down with
    /// it. Concurrency moved the call, not that guarantee.
    @Test("a failing Next Up leaves the resume items showing")
    func failingNextUpKeepsResumeItems() async {
        let service = makeService(nextUpFails: true)
        let (vm, serverID) = makeViewModel(service: service, merged: true)
        defer { forget(serverID: serverID) }

        let row = await vm.loadRow(config: config)

        #expect(row?.items.map(\.id) == ["resumed"])
    }

    /// The other direction is unchanged too: resume is the row, so its failure is the row's.
    @Test("a failing resume still takes the row down")
    func failingResumeDropsTheRow() async {
        let service = makeService(resumeFails: true)
        let (vm, serverID) = makeViewModel(service: service, merged: true)
        defer { forget(serverID: serverID) }

        let row = await vm.loadRow(config: config)

        #expect(row == nil)
    }

    /// Unmerged is the default, and it must stay a single request: Next Up has its own row there.
    @Test("the unmerged row fetches resume items only")
    func unmergedRowIssuesOneCall() async {
        let service = makeService()
        let (vm, serverID) = makeViewModel(service: service, merged: false)
        defer { forget(serverID: serverID) }

        let row = await vm.loadRow(config: config)

        #expect(row?.items.map(\.id) == ["resumed"])
        #expect(!service.events.contains("nextUp:start"), "unmerged mode fetched Next Up: \(service.events)")
    }
}

extension HomeContinueWatchingConcurrencyTests {
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }

    private func movie(_ id: String, _ ticks: Int64, server: String? = nil, date: String = "") throws -> JellyfinItem {
        let json = #"{"Id":"\#(id)","Name":"test","Type":"Movie","RunTimeTicks":10000,"UserData":{"PlaybackPositionTicks":\#(ticks),"LastPlayedDate":"\#(date)","Played":false}}"#
        var item = try JSONDecoder().decode(JellyfinItem.self, from: Data(json.utf8))
        item.serverID = server
        return item
    }

    private func episode(_ id: String, series: String, playedAt: String? = nil) throws -> JellyfinItem {
        let data = playedAt.map { #""Played":true,"LastPlayedDate":"\#($0)""# } ?? #""Played":false"#
        let json = #"{"Id":"\#(id)","Name":"test","Type":"Episode","SeriesId":"\#(series)","UserData":{"PlaybackPositionTicks":0,\#(data)}}"#
        return try JSONDecoder().decode(JellyfinItem.self, from: Data(json.utf8))
    }

    @Test func fullShelfTransfersImmediatelyAndKeepsWatchDatesAfterRefreshAndRelaunch() async throws {
        let server = "mobile-merge-\(UUID().uuidString)"
        let movies = try (1...12).reversed().map { day in
            try movie("movie-\(day)", 100, date: String(format: "2026-12-%02dT10:00:00Z", day))
        }
        let service = PairedService(resumeItems: movies,
                                    nextUpItems: [try episode("older", series: "A"), movies[0],
                                                  try episode("latest", series: "B"), try episode("unknown", series: "C")],
                                    watchedEpisodes: [
                                        try episode("b1", series: "B", playedAt: "2026-12-13T10:00:00Z"),
                                        try episode("a2", series: "A", playedAt: "2026-12-11T12:00:00Z"),
                                        try episode("a1", series: "A", playedAt: "2026-11-11T12:00:00Z")
                                    ], resumeDelay: .zero)
        func makeHome() -> HomeViewModel {
            HomeViewModel(libraryService: service, imageService: JellyfinImageService(baseURLProvider: { nil }),
                          userID: "u1", serverID: server, surface: .mobileHome)
        }
        let vm = makeHome()
        defer {
            forget(serverID: server)
            FilterCache.shared.evict(identity: vm.feedIdentity)
        }
        await vm.refreshPlaybackRows()
        let calls = service.events
        let expected = ["latest", "movie-12", "older"] + movies.dropFirst().map(\.id) + ["unknown"]
        HomeRowConfig.setMergeContinueWatchingNextUp(true, scope: vm.homeScope)
        vm.reloadConfig()
        #expect(service.events == calls)
        #expect(!vm.rows.contains { $0.type == .nextUp })
        let combined = try #require(vm.rows.first { $0.type == .continueWatching })
        #expect(combined.items.map(\.id) == expected)
        let first = try #require(combined.items.first)
        #expect(first.userData?.played == false)
        #expect(first.userData?.lastPlayedDate == nil)
        #expect(first.userData?.playbackPositionTicks == 0)
        #expect(vm.currentPlaybackItem(first)?.id == "latest")
        #expect(HomeMerger.combinedPlayback([combined], limit: 3).items.map(\.id) == Array(expected.prefix(3)))
        FilterCache.shared.flush()
        #expect(makeHome().rows.first { $0.type == .continueWatching }?.items.map(\.id) == expected)
        await vm.refreshPlaybackRows()
        #expect(vm.rows.first { $0.type == .continueWatching }?.items.map(\.id) == expected)
        let restored = try JSONDecoder().decode(HomeRowData.self, from: JSONEncoder().encode(combined))
        HomeRowConfig.setMergeContinueWatchingNextUp(false, scope: vm.homeScope)
        vm.rows = [restored]
        vm.reloadConfig()
        #expect(vm.rows.first { $0.type == .continueWatching }?.items.map(\.id) == movies.map(\.id))
        #expect(vm.rows.first { $0.type == .nextUp }?.items.map(\.id) == ["latest", "older", "unknown"])
    }

    @Test func mergeDuringRefreshRejectsOldResponsesAndRetainsEpisodesOnNetworkFailure() async throws {
        let service = PairedService(resumeItems: [item("film")], nextUpItems: [], nextUpFails: true)
        let (vm, server) = makeViewModel(service: service, merged: false)
        defer { forget(serverID: server) }
        vm.rowConfigs = [config, .init(type: .nextUp, isEnabled: true, sortOrder: 1)]
        vm.rows = [.init(type: .continueWatching, items: [item("film").stamped(serverID: server)]),
                   .init(type: .nextUp, items: [item("next").stamped(serverID: server)])]
        let read = Task { await vm.refreshPlaybackRows() }
        try await waitUntil { service.events.contains("resume:start") }
        HomeRowConfig.setMergeContinueWatchingNextUp(true, scope: vm.homeScope)
        vm.reloadConfig()
        let accepted = await read.value
        #expect(!accepted)
        #expect(vm.rows.flatMap(\.items).map(\.id) == ["film", "next"])
        let refreshed = await vm.loadRow(config: config)
        #expect(refreshed?.items.map(\.id) == ["film", "next"])
    }

    @Test func userDataIsAnInvalidationOnlyForTheRightUser() throws {
        var filter = JellyfinUserDataMessage.Filter(userID: "AB-CD")
        let foreign = try #require(JellyfinUserDataMessage.decode(.string(
            #"{"MessageType":"UserDataChanged","MessageId":"one","Data":{"UserId":"other","UserDataList":[{"ItemId":"1"}]}}"#
        )))
        #expect(filter.changes(in: foreign) == nil)
        let own = try #require(JellyfinUserDataMessage.decode(.string(
            #"{"MessageType":"UserDataChanged","MessageId":"one","Data":{"UserId":"abcd","UserDataList":[{"ItemId":"a-b","PlaybackPositionTicks":100},{"ItemId":"AB"}]}}"#
        )))
        #expect(filter.changes(in: own) == ["ab"])
        #expect(filter.changes(in: own) == nil)
        let keepAlive = try #require(JellyfinUserDataMessage.decode(.string(#"{"MessageType":"ForceKeepAlive","Data":60}"#)))
        #expect(filter.changes(in: keepAlive) == nil)
        #expect(JellyfinUserDataMessage.decode(.string(#"{"MessageType":"UserDataChanged","Data":{}}"#)) == nil)
    }

    @Test func socketUsesTheVerifiedSessionAndPreservesBasePath() async throws {
        let client = JellyfinClient()
        let url = try #require(URL(string: "https://192.168.1.10:8096/jellyfin/"))
        client.baseURL = url
        client.accessToken = "fixture-only"
        let gate = RouteGate(isEnforced: true)
        client.routeGate = gate
        gate.reset()
        let pending = Task { try await JellyfinUserDataSocket.request(client: client) }
        await Task.yield()
        pending.cancel()
        let cancelled = try? await pending.value
        #expect(cancelled == nil)
        gate.record(url, identity: .matches, epoch: gate.epoch)
        let request = try await JellyfinUserDataSocket.request(client: client)
        #expect(request.url?.absoluteString == "wss://192.168.1.10:8096/jellyfin/socket")
        #expect(request.value(forHTTPHeaderField: "Authorization") == client.buildAuthHeader())
        client.accessToken = nil
        let absent = try? await JellyfinUserDataSocket.request(client: client)
        #expect(absent == nil)
    }

    @Test func failedUpgradeFallsBackThenReconnectCatchesTheMissedWindow() async throws {
        let client = JellyfinClient()
        client.baseURL = URL(string: "https://example.invalid/jellyfin")
        client.accessToken = "fixture-only"
        let service = PairedService(resumeItems: [try movie("film", 100)], nextUpItems: [], resumeDelay: .zero)
        let (vm, server) = makeViewModel(service: service, merged: false)
        defer { forget(serverID: server) }
        vm.rowConfigs = [config]
        let monitor = HomePlaybackMonitor(vm, current: { !vm.isHidden })
        vm.loadFailedEntirely = true
        let welcome = try #require(JellyfinUserDataMessage.decode(.string(#"{"MessageType":"ForceKeepAlive","Data":60}"#)))
        var signals: [String] = []
        var attempts = 0
        let task = Task {
            await JellyfinUserDataSocket.follow(client: client, userID: vm.userID, current: { !vm.isHidden }, connect: { _, received in
                attempts += 1
                guard attempts > 1 else { return } // A proxy rejected the upgrade.
                _ = received(welcome)
                try? await Task.sleep(for: .seconds(10))
            }) { signal in
                switch signal {
                case .fallback: signals.append("fallback")
                case .connected: signals.append("connected")
                case .changed: Issue.record("Unexpected event")
                }
                monitor.submit(signal, serverID: server)
            }
        }
        defer { task.cancel(); monitor.stop() }
        try await waitUntil { !vm.rows.isEmpty }
        #expect(!vm.loadFailedEntirely)
        #expect(!vm.isLoading)
        #expect(vm.rows.first?.items.first?.userData?.playbackPositionTicks == 100)
        vm.rows = []
        try await waitUntil { !vm.rows.isEmpty }
        vm.isHidden = true
        task.cancel()
        await task.value
        #expect(signals == ["fallback", "connected"])
        #expect(vm.rows.first?.items.first?.id == "film")
        #expect(vm.loadGeneration == 0)
    }

    @Test func openHomeAcceptsARewindAndRefreshesThePlayTargetWithoutReloading() async throws {
        let service = PairedService(resumeItems: [try movie("film", 100), try movie("new", 800)],
                                    nextUpItems: [], resumeDelay: .zero)
        let (vm, server) = makeViewModel(service: service, merged: false)
        defer { forget(serverID: server) }
        vm.rowConfigs = [config]
        let old = try movie("film", 4000, server: server)
        vm.rows = [.init(type: .continueWatching, items: [old]), .init(type: .latestMovies, items: [old])]
        vm.heroItems = [old]
        let monitor = HomePlaybackMonitor(vm, current: { true })
        for _ in 0..<8 { monitor.submit(.changed(["film"]), serverID: server) }
        try await waitUntil { vm.rows.first?.items.count == 2 }
        monitor.stop()
        #expect(service.events == ["resume:start", "resume:end"])
        #expect(vm.loadGeneration == 0)
        #expect(vm.rows[0].items.map(\.id) == ["film", "new"])
        #expect(vm.currentPlaybackItem(old)?.userData?.playbackPositionTicks == 100)
        #expect(vm.rows[1].items.first?.userData?.playbackPositionTicks == 100)
        #expect(vm.heroItems.first?.userData?.playbackPositionTicks == 100)
        #expect(vm.lastLoadedAt == nil)
    }

    @Test func completedEpisodeLeavesAndItsSuccessorUsesTheConfiguredRow() async throws {
        for merged in [true, false] {
            let service = PairedService(resumeItems: [], nextUpItems: [item("next")], resumeDelay: .zero)
            let (vm, server) = makeViewModel(service: service, merged: merged)
            defer { forget(serverID: server) }
            vm.rowConfigs = [config, HomeRowConfig(type: .nextUp, isEnabled: true, sortOrder: 1)]
            vm.rows = [.init(type: .continueWatching, items: [item("done")])]
            await vm.refreshPlaybackRows()
            #expect(vm.rows.count == 1)
            #expect(vm.rows.first?.type == (merged ? .continueWatching : .nextUp))
            #expect(vm.rows.first?.items.map(\.id) == ["next"])
            #expect(vm.rows.first?.items.first?.serverID == server)
        }
    }

    @Test func hiddenAndDisabledRowsAndFailedRequestsKeepTheirSemantics() async {
        let service = makeService(resumeFails: true)
        let (vm, server) = makeViewModel(service: service, merged: false)
        defer { forget(serverID: server) }
        vm.rowConfigs = []
        await vm.refreshPlaybackRows()
        vm.rowConfigs = [config]
        vm.isHidden = true
        await vm.refreshPlaybackRows()
        #expect(service.events.isEmpty)
        vm.isHidden = false
        vm.rows = [.init(type: .continueWatching, items: [item("old")])]
        let succeeded = await vm.refreshPlaybackRows()
        #expect(!succeeded)
        #expect(vm.rows.first?.items.first?.id == "old")
    }

    @Test func lateResponseCannotUndoLocalProgressOrAProfileChange() async throws {
        let service = makeService()
        let (vm, server) = makeViewModel(service: service, merged: false)
        defer { forget(serverID: server) }
        vm.rowConfigs = [config]
        // Keep both positions inside the resume interval so the assertion tests the race.
        vm.rows = [.init(type: .continueWatching, items: [try movie("old", 400)])]
        let stale = Task { await vm.refreshPlaybackRows() }
        try await waitUntil { !service.events.isEmpty }
        vm.applyPlaybackPosition(itemID: "old", ticks: 500)
        let result = await stale.value
        #expect(!result)
        #expect(vm.rows.first?.items.first?.userData?.playbackPositionTicks == 500)
        var sameProfile = true
        let pending = Task { await vm.refreshPlaybackRows { sameProfile } }
        try await waitUntil { service.events.count >= 3 }
        sameProfile = false
        let accepted = await pending.value
        #expect(!accepted)
        #expect(vm.rows.first?.items.first?.id == "old")
    }

    @Test func aLateFullReloadCannotUndoAnAcceptedLiveRewind() async throws {
        let slow = PairedService(resumeItems: [try movie("film", 900)], nextUpItems: [])
        let fresh = PairedService(resumeItems: [try movie("film", 100)], nextUpItems: [], resumeDelay: .zero)
        let (vm, server) = makeViewModel(service: slow, merged: false)
        defer { forget(serverID: server) }
        vm.rowConfigs = [config]
        let full = Task { await vm.loadContent() }
        try await waitUntil { slow.events.contains("resume:start") }
        vm.sources = [.init(serverID: server, serverName: "", userID: vm.userID, libraryService: fresh, isActive: true)]
        await vm.refreshPlaybackRows()
        await full.value
        let old = try movie("film", 900)
        #expect(vm.currentPlaybackItem(old)?.userData?.playbackPositionTicks == 100)
        #expect(!vm.loadFailedEntirely)
    }

    @Test func cancelledReadCannotPublishEvenIfTheServiceReturnsData() async throws {
        let service = makeService()
        let (vm, server) = makeViewModel(service: service, merged: false)
        defer { forget(serverID: server) }
        vm.rowConfigs = [config]
        let request = Task { await vm.refreshPlaybackRows() }
        try await waitUntil { !service.events.isEmpty }
        request.cancel()
        let accepted = await request.value
        #expect(!accepted)
        #expect(service.events.last == "resume:end")
        #expect(vm.rows.isEmpty)
    }

    @Test func switchingRoutesAndUsersInvalidatesTheOpenSubscription() async throws {
        let service = makeService()
        let (vm, serverID) = makeViewModel(service: service, merged: false)
        defer { forget(serverID: serverID) }
        vm.rowConfigs = [config]
        let dependencies = DependencyContainer(keychainService: KeychainService(service: serverID))
        let registry = dependencies.sessionRegistry
        let server = JellyfinServer(id: serverID, name: "test", internalURL: URL(string: "https://example.invalid"), externalURL: nil)
        registry.apply(active: (server, vm.userID), secondaries: [], baseURL: { $0.url })
        dependencies.activeJellyfinRoute = .internal
        let local = try #require(HomePlaybackBinding(vm, dependencies: dependencies))
        dependencies.activeJellyfinRoute = .external
        let remote = try #require(HomePlaybackBinding(vm, dependencies: dependencies))
        #expect(local != remote)
        let refresh = Task { await vm.refreshPlaybackRows { HomePlaybackBinding(vm, dependencies: dependencies) == remote } }
        try await waitUntil { !service.events.isEmpty }
        registry.apply(active: (server, "other"), secondaries: [], baseURL: { $0.url })
        #expect(HomePlaybackBinding(vm, dependencies: dependencies) == nil)
        let accepted = await refresh.value
        #expect(!accepted)
        #expect(vm.rows.isEmpty)
    }

    @Test func aSlowActiveServerDoesNotBlockLiveUpdatesFromAnotherSession() async throws {
        let slow = PairedService(resumeItems: [item("late")], nextUpItems: [], resumeDelay: .seconds(2))
        let other = PairedService(resumeItems: [item("new")], nextUpItems: [], resumeDelay: .zero)
        let (vm, server) = makeViewModel(service: slow, merged: false)
        defer { forget(serverID: server) }
        vm.secondaryDeadline = .milliseconds(100)
        vm.sources.append(.init(serverID: "other", serverName: "", userID: "u2", libraryService: other, isActive: false))
        vm.rowConfigs = [config]
        vm.rows = [.init(type: .continueWatching, items: [item("keep")])]
        await vm.refreshPlaybackRows()
        #expect(vm.rows.first?.items.map(\.id) == ["keep", "new"])
    }

    @Test func combinedHomeKeepsOriginAndFailedSourceAndPatchesOnlyTheRightCopy() async throws {
        let service = PairedService(resumeItems: [], nextUpItems: [], resumeDelay: .zero, resumeFails: true)
        let other = PairedService(resumeItems: [try movie("same", 170)], nextUpItems: [], resumeDelay: .zero)
        let (vm, server) = makeViewModel(service: service, merged: false)
        defer { forget(serverID: server) }
        vm.rowConfigs = [config]
        vm.sources.append(.init(serverID: "second", serverName: "", userID: "u2", libraryService: other, isActive: false))
        let first = try movie("same", 200, server: server)
        let second = try movie("same", 500, server: "second")
        vm.rows = [.init(type: .continueWatching, items: [first, second])]
        vm.applyPlaybackPosition(itemID: "same", ticks: 680, from: "second")
        #expect(vm.currentPlaybackItem(first)?.userData?.playbackPositionTicks == 200)
        await vm.refreshPlaybackRows()
        #expect(vm.currentPlaybackItem(first)?.userData?.playbackPositionTicks == 200)
        #expect(vm.currentPlaybackItem(second)?.userData?.playbackPositionTicks == 170)
    }

    @Test func focusedOriginSurvivesReorderAndRemovalChoosesANeighbour() throws {
        let a = try movie("same", 200, server: "a")
        let b = try movie("same", 800, server: "b")
        let c = try movie("third", 300, server: "a")
        let focus = PlaybackRowFocus(origin: b.originKey, index: 1)
        let items = focus.pin(in: [b, a, c])
        #expect(items[1].originKey == b.originKey)
        #expect(focus.replacement(in: items.map(\.originKey)) == nil)
        #expect(focus.replacement(in: [a.originKey, c.originKey]) == c.originKey)
        #expect(focus.replacement(in: [a.originKey]) == a.originKey)
        #expect(focus.replacement(in: []) == nil)
    }
}

extension HomeContinueWatchingConcurrencyTests {
    @Test func aSingleServerEventNeverReadsAnotherParticipantsRows() async throws {
        let first = makeService()
        let other = PairedService(resumeItems: [try movie("film", 750)], nextUpItems: [], resumeDelay: .zero)
        let (vm, server) = makeViewModel(service: first, merged: true)
        defer { forget(serverID: server) }
        vm.sources.append(.init(serverID: "other", serverName: "", userID: "u2", libraryService: other, isActive: false))
        vm.rowConfigs = [config]
        let previous = try movie("other-film", 550, server: server)
        vm.rows = [.init(type: .continueWatching, items: [previous])]
        let monitor = HomePlaybackMonitor(vm, current: { true })
        defer { monitor.stop() }
        monitor.submit(.fallback, serverID: "other")
        monitor.submit(.changed(["film"]), serverID: "other")
        monitor.submit(.connected, serverID: "obsolete")
        try await waitUntil { vm.rows.first?.items.count == 2 }
        #expect(first.events.isEmpty)
        #expect(other.events.filter { $0 == "resume:start" }.count == 1)
        #expect(other.events.filter { $0 == "nextUp:start" }.count == 1)
        #expect(vm.currentPlaybackItem(previous)?.userData?.playbackPositionTicks == 550)
    }

    @Test func sourceRemovalRevealsDuplicateWithoutRereadingItsServer() async throws {
        let first = PairedService(resumeItems: [], nextUpItems: [], resumeDelay: .zero)
        let other = makeService()
        let (vm, server) = makeViewModel(service: first, merged: false)
        defer { forget(serverID: server) }
        vm.sources.append(.init(serverID: "other", serverName: "", userID: "u2", libraryService: other, isActive: false))
        vm.rowConfigs = [config]
        func copy(_ origin: String, date: String) throws -> JellyfinItem {
            let json = #"{"Id":"\#(origin)","Name":"test","Type":"Movie","ProviderIds":{"Tmdb":"882"},"UserData":{"PlaybackPositionTicks":500,"LastPlayedDate":"\#(date)"}}"#
            return try JSONDecoder().decode(JellyfinItem.self, from: Data(json.utf8)).stamped(serverID: origin)
        }
        let newest = try copy(server, date: "2026-01-02")
        let older = try copy("other", date: "2026-01-01")
        _ = vm.installPlaybackRows([.init(type: .continueWatching, items: [newest], serverID: server),
                                    .init(type: .continueWatching, items: [older], serverID: "other")])
        #expect(vm.rows.first?.items.map(\.id) == [server])
        vm.applyPlaybackPosition(itemID: "other", ticks: 110, from: "other")
        await vm.refreshPlaybackRows(changes: [server: [server]])
        #expect(other.events.isEmpty)
        #expect(vm.currentPlaybackItem(older)?.userData?.playbackPositionTicks == 110)
        #expect(vm.currentPlaybackItem(newest) == nil)
    }

    @Test func burstDuringAReadFinishesItAndRunsOneTrailingBatch() async throws {
        var batches: [Set<String>] = []
        var gate: CheckedContinuation<Void, Never>?
        var finished = false
        let queue = UserDataRefreshQueue { ids in
            batches.append(ids)
            if batches.count == 1 {
                await withCheckedContinuation { gate = $0 }
                finished = !Task.isCancelled
            }
            return true
        }
        defer { queue.stop() }
        queue.submit(.changed(["first"]))
        try await waitUntil { gate != nil }
        for index in 0..<100 { queue.submit(.changed(["id\(index % 2)"])) }
        gate?.resume()
        try await waitUntil { batches.count == 2 }
        #expect(finished)
        #expect(batches == [["first"], ["id0", "id1"]])
    }

    @Test func parallelEventsAndLocalWritesAreScopedToOneServer() async throws {
        let local = PairedService(resumeItems: [try movie("film", 300)], nextUpItems: [], resumeDelay: .milliseconds(500))
        let other = PairedService(resumeItems: [try movie("film", 400)], nextUpItems: [], resumeDelay: .milliseconds(90))
        let (vm, server) = makeViewModel(service: local, merged: false)
        defer { forget(serverID: server) }
        vm.sources.append(.init(serverID: "other", serverName: "", userID: "u2", libraryService: other, isActive: false))
        vm.rowConfigs = [config]
        let first = try movie("film", 200, server: server)
        let second = try movie("film", 100, server: "other")
        vm.rows = [.init(type: .continueWatching, items: [first, second])]
        let read = Task { await vm.refreshPlaybackRows() }
        try await waitUntil { local.events.contains("resume:start") && other.events.contains("resume:start") }
        vm.applyPlaybackPosition(itemID: "film", ticks: 650, from: server)
        try await waitUntil { vm.currentPlaybackItem(second)?.userData?.playbackPositionTicks == 400 }
        #expect(!local.events.contains("resume:end"))
        _ = await read.value
        #expect(vm.currentPlaybackItem(first)?.userData?.playbackPositionTicks == 650)
        #expect(vm.currentPlaybackItem(second)?.userData?.playbackPositionTicks == 400)
    }
}

extension HomeContinueWatchingConcurrencyTests {
    @Test func homeAndDetailShareOneConnectionUntilTheLastReaderLeaves() async throws {
        let suite = "feed-test-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = DependencyContainer(keychainService: InMemoryKeychain(), defaults: defaults)
        let server = JellyfinServer(id: "s", name: "test", internalURL: URL(string: "https://example.invalid"), externalURL: nil)
        app.sessionRegistry.apply(active: (server, "u"), secondaries: [], baseURL: { $0.url })
        let session = app.sessionRegistry.active
        session.client.baseURL = server.url
        session.client.accessToken = "fixture-only"
        let binding = try #require(UserDataBinding(session, app))
        let welcome = try #require(JellyfinUserDataMessage.decode(.string(#"{"MessageType":"ForceKeepAlive","Data":60}"#)))
        let event = try #require(JellyfinUserDataMessage.decode(.string(
            #"{"MessageType":"UserDataChanged","MessageId":"1","Data":{"UserId":"u","UserDataList":[{"ItemId":"film"}]}}"#)))
        var connections = 0
        var disconnected = false
        let (events, sender) = AsyncStream<JellyfinUserDataMessage>.makeStream()
        let feed = JellyfinUserDataFeed { _, received in
            connections += 1
            _ = received(welcome)
            for await event in events where !received(event) { break }
            disconnected = true
        }
        var joined = 0
        var delivered = 0
        func reader() -> Task<Void, Never> {
            Task {
                await feed.follow(binding, session: session, dependencies: app) { signal in
                    switch signal {
                    case .connected: joined += 1
                    case .changed(let ids) where ids == ["film"]: delivered += 1
                    default: Issue.record("Unexpected signal")
                    }
                }
            }
        }
        let home = reader()
        let detail = reader()
        defer { home.cancel(); detail.cancel(); sender.finish() }
        try await waitUntil { joined >= 2 }
        sender.yield(event)
        sender.yield(event)
        try await waitUntil { delivered >= 2 }
        home.cancel()
        await home.value
        #expect(!disconnected)
        detail.cancel()
        await detail.value
        try await waitUntil { disconnected }
        #expect(connections == 1)
        #expect(delivered == 2)
    }
}
