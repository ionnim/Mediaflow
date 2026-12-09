import Foundation
import SQLite3
import Testing
@testable import Mediaflow
#if os(iOS) || os(tvOS)
import MediaflowAI
#endif

@MainActor
struct StatisticsTests {
    private let profile = ProfileRef(serverID: "fixture-server", userID: "fixture-viewer")
    private let admin = #"{"Id":"fixture-viewer","Name":"Fixture","ServerId":"fixture-server","Policy":{"IsAdministrator":true}}"#
    private let viewer = #"{"Id":"fixture-viewer","Name":"Fixture","ServerId":"fixture-server","Policy":{"IsAdministrator":false}}"#

    @Test func viewerNeverRequestsAdministrativeData() async {
        let http = StatisticsHTTPStub([viewer, ""], statusCodes: [200, 404])
        let vm = StatisticsViewModel(service: service(http))
        vm.section = .history
        await vm.loadSelection()
        #expect(vm.role == .viewer)
        #expect(vm.streams == nil && vm.report == nil && vm.users.isEmpty)
        #expect(http.paths == ["/Users/Me", "/Mediaflow/v1/statistics/capabilities"])
        #expect(vm.observedAvailable == false && vm.displayedObservedHistory == nil && vm.failure == nil)
    }

    @Test func activityUsesThePluginAndKeepsImportedTimeSeparate() async throws {
        let payload = """
        {"sessionTotals":\(dashboardSessionTotals),"starts":[{"key":"2026-12","observed":1,"imported":2}],
         "patterns":[],"clients":[],"methods":[],"videoDecisions":[],"titles":[],
         "playback":{"activeStreamMs":3000,"peakConcurrentStreams":2,"observedViews":2,"partialViews":1,"completedViews":0}}
        """
        let http = StatisticsHTTPStub([admin, dashboardCapabilities, admin, try dashboardPage(payload)])
        let model = StatisticsViewModel(service: service(http))
        model.section = .activity
        model.range.period = .all
        await model.loadSelection()
        let report = try #require(model.activityDashboard?.data)
        #expect(report.sessionTotals.observedSessions == 1 && report.sessionTotals.importedSessions == 2)
        #expect(report.sessionTotals.importedDurationMs == 120_000 && report.playback.activeStreamMs == 3000)
        #expect(http.paths.last == "/Mediaflow/v1/statistics/admin/dashboard/activity")
        #expect(!http.paths.contains("/user_usage_stats/submit_custom_query"))
        #expect(http.queries.last?.contains { $0.name == "includeUndated" && $0.value == "true" } == true)
    }

    @Test func usersPagingKeepsTheOriginalWindowAndSourceTotals() async throws {
        func payload(_ id: String, next: String?) -> String {
            let rows = """
            [{"userId":"\(id)","observedSessions":1,"importedSessions":2,"importedWithDuration":1,
              "importedDurationMs":120000,"activeProfileMs":1250,"observedDirectPlay":1,"observedTranscode":0,
              "tracearrEstimatedBytes":120000000}]
            """
            return """
            {"sessionTotals":\(dashboardSessionTotals),"rows":\(rows),"nextUser":\(next.map { "\"\($0)\"" } ?? "null")}
            """
        }
        let http = StatisticsHTTPStub([admin, dashboardCapabilities, admin, try dashboardPage(payload("first", next: "first")),
                                       admin, "[\(admin)]", admin, try dashboardPage(payload("second", next: nil))])
        let model = StatisticsViewModel(service: service(http))
        model.section = .users
        model.range.period = .all
        await model.loadSelection()
        #expect(model.usersDashboard?.data.rows.first?.activeProfileMs == 1250)
        #expect(model.usersDashboard?.data.rows.first?.tracearrEstimatedBytes == 120_000_000)
        await model.loadMoreDashboardUsers()
        #expect(model.usersDashboard?.data.rows.map(\.userId) == ["first", "second"])
        #expect(model.usersDashboard?.data.sessionTotals.importedSessions == 2)
        #expect(http.paths.last == "/Mediaflow/v1/statistics/admin/dashboard/users")
        let first = try #require(http.queries.indices.contains(3) ? http.queries[3] : nil)
        let second = try #require(http.queries.last)
        #expect(second.filter { $0.name != "afterUser" } == first)
        #expect(second.contains { $0.name == "afterUser" && $0.value == "first" })
    }

    @Test func viewerTrafficKeepsARecordedZeroSeparateFromAnUnavailableEstimate() async throws {
        let payload = #"{"meterEnabled":true,"totals":{"measuredBytes":0,"eligibleRequests":1,"measuredRequests":1},"days":[]}"#
        let http = StatisticsHTTPStub([viewer, dashboardCapabilities, observedPage(), #"{"rows":[]}"#, try dashboardPage(payload)])
        let model = StatisticsViewModel(service: service(http))
        model.personalRange.period = .all
        await model.loadSelection()
        #expect(model.role == .viewer && model.failure == nil && model.personalTrafficFailed == false)
        #expect(model.personalTraffic?.data.totals.measuredBytes == 0)
        #expect(model.personalTraffic?.data.totals.estimatedBytes == nil)
        #expect(model.personalTraffic?.data.totals.tracearrEstimatedBytes == nil)
        #expect(http.paths.last == "/Mediaflow/v1/statistics/self/dashboard/traffic")
        #expect(!http.paths.contains { $0.contains("/admin/") })
        #expect(http.queries.last?.contains { $0.name == "includeUndated" } == false)
    }

    @Test func viewerTrafficReadsBothEstimateSourcesWithTheMeterOff() async throws {
        let payload = """
        {"meterEnabled":false,"totals":{"estimatedBytes":64000,"tracearrEstimatedBytes":120000000,
         "tracearrSessionsWithEstimate":1,"tracearrSessions":2},
         "days":[{"key":"2026-12-01","tracearrEstimatedBytes":120000000},{"key":"2026-12-02","estimatedBytes":64000}]}
        """
        let http = StatisticsHTTPStub([viewer, dashboardCapabilities, observedPage(), #"{"rows":[]}"#, try dashboardPage(payload)])
        let model = StatisticsViewModel(service: service(http))
        model.personalRange.period = .all
        await model.loadSelection()
        let traffic = try #require(model.personalTraffic?.data)
        #expect(!traffic.meterEnabled && traffic.totals.measuredBytes == nil)
        #expect(traffic.totals.estimatedBytes == 64_000 && traffic.totals.tracearrEstimatedBytes == 120_000_000)
        #expect(traffic.totals.tracearrSessionsWithEstimate == 1 && traffic.totals.tracearrSessions == 2)
        #expect(traffic.days.map(\.tracearrEstimatedBytes) == [120_000_000, nil])
        #expect(traffic.days.map(\.estimatedBytes) == [nil, 64_000])
    }

    @Test func v3TrafficUsesItsExistingSummaryAndDeliverySources() async throws {
        let asOf = try #require(ISODateParser.parse("2026-12-06T15:00:00.1234567+00:00"))
        let window = StatisticsDashboardWindow(range: .init(period: .all), asOf: asOf, legacy: true)
        let bounds = "\"fromUtcMs\":\(window.from),\"untilUtcMs\":\(window.until)"
        let summary = "{\(bounds),\"stream\":{\"estimatedBytes\":64000,\"activeStreamMs\":4000,\"bitrateCoveredMs\":1000}}"
        let delivery = "{\(bounds),\"enabled\":false,\"totals\":{\"eligibleRequests\":0,\"measuredRequests\":0},\"days\":[]}"
        let http = StatisticsHTTPStub([summary, delivery])
        let page = try await service(http).dashboardTraffic(window, scope: .personal, legacy: true, after: nil)
        #expect(page.data.totals.estimatedBytes == 64_000 && page.data.totals.measuredBytes == nil)
        #expect(page.data.meterEnabled == false && window.until - window.from == 366 * 86_400_000)
        #expect(http.paths == ["/Mediaflow/v1/statistics/self/summary", "/Mediaflow/v1/statistics/self/delivery"])
    }

    @Test func pluginPersonalPagingKeepsTheOriginalWindowAndOmitsOtherViewerFilters() async throws {
        let http = StatisticsHTTPStub([viewer, capabilities, observedPage(cursor: "page-2"), observedPage(id: "second")])
        let vm = StatisticsViewModel(service: service(http))
        vm.personalRange.period = .all
        vm.personalFilters.search = "Бэтмен & Robin"
        vm.personalFilters.userID = "another-viewer"
        vm.personalFilters.client = "Jellyfin Web"
        vm.personalFilters.method = "directPlay"
        vm.personalFilters.sort = .duration
        await vm.loadSelection()
        #expect(vm.role == .viewer && vm.observedAvailable == true)
        #expect(vm.displayedObservedHistory?.activeSeconds == 65)
        #expect(vm.displayedObservedHistory?.rows.first?.progress == 0.5)
        let first = try #require(vm.displayedObservedHistory?.coverage)
        #expect(first.gaps.count == 1 && first.gaps[0].end == nil)
        #expect(first.retentionBoundary == "2026-12-06T00:00:00Z")

        await vm.loadMoreObservedHistory()
        #expect(vm.displayedObservedHistory?.rows.map(\.id) == ["first", "second"])
        #expect(vm.displayedObservedHistory?.nextCursor == nil)
        #expect(http.paths == ["/Users/Me", "/Mediaflow/v1/statistics/capabilities",
                               "/Mediaflow/v1/statistics/self/history/page", "/Mediaflow/v1/statistics/self/history/page"])
        let query = Dictionary(uniqueKeysWithValues: http.queries[2].compactMap { item in item.value.map { (item.name, $0) } })
        let second = Dictionary(uniqueKeysWithValues: http.queries[3].compactMap { item in item.value.map { (item.name, $0) } })
        #expect(query["userId"] == nil && query["from"] == nil)
        #expect(query["search"] == "Бэтмен & Robin" && query["client"] == "Jellyfin Web" && query["method"] == "directPlay")
        #expect(query["sort"] == "duration" && query["cursor"] == nil && second["cursor"] == "page-2")
        #expect(query["to"] != nil && query["to"] == second["to"])
        #expect(http.freshRequests.allSatisfy { $0 })
    }

    @Test func importedSessionsAppearInTheSameHistoryAndDoNotChangeActiveTime() async throws {
        let archiveCaps = capabilities.replacingOccurrences(of: "\"apiVersion\":1", with: "\"apiVersion\":1,\"statisticsVersion\":3")
        let item = "00000000000000000000000000000001"
        let datedRow: (Int) -> String = { cursor in
            """
            {"cursor":\(cursor),"userId":"fixture-viewer","itemId":"\(item)","source":"tracearr",
             "startedUtcMs":1796300000000,"reportedDurationMs":120000,"client":"Web"}
            """
        }
        let items = #"{"Items":[{"Id":"00000000000000000000000000000001","Name":"Archived film","Type":"Movie","ImageTags":{"Primary":"archive"}}],"TotalRecordCount":1}"#
        let first = (2...101).reversed().map(datedRow).joined(separator: ",")
        let http = StatisticsHTTPStub([viewer, archiveCaps, observedPage(), "{\"rows\":[\(first)]}", items,
                                       "{\"rows\":[\(datedRow(1))]}", items, "{\"rows\":[]}"])
        let vm = StatisticsViewModel(service: service(http))
        vm.personalRange.period = .all
        await vm.loadSelection()
        #expect(vm.displayedObservedHistory?.activeSeconds == 65)
        #expect(vm.displayedArchive?.rows.count == 100)
        #expect(vm.displayedArchive?.rows.first?.reportedDurationMs == 120_000)
        #expect(vm.displayedArchive?.titles[item] == "Archived film")
        #expect(vm.displayedArchive?.posters[item]?.path == "/Items/\(item)/Images/Primary")
        #expect(vm.sessionHistoryRows.count == 101)
        #expect(vm.sessionHistoryRows.first?.id == "recorded:first")
        #expect(vm.sessionHistoryRows.first?.duration == 65)
        let imported = try #require(vm.sessionHistoryRows.first { $0.id == "imported:101" })
        #expect(imported.title == "Archived film")
        #expect(imported.duration == 120 && imported.progress == nil && imported.viewer == nil)
        try #require(http.paths.count == 5)
        #expect(http.paths[3] == "/Mediaflow/v1/statistics/self/imported")
        #expect(http.queries[3].first { $0.name == "includeUndated" }?.value == "true")
        let until = try #require(http.queries[3].first { $0.name == "until" }?.value)
        let from = try #require(http.queries[3].first { $0.name == "from" }?.value)

        await vm.loadMoreSessionHistory()
        #expect(vm.displayedArchive?.rows.count == 101)
        #expect(vm.sessionHistoryRows.count == 102 && vm.nextHistoryPageIsEarlier)
        try #require(http.paths.count == 7)
        #expect(http.queries[5].first { $0.name == "before" }?.value == "2")
        #expect(http.queries[5].first { $0.name == "until" }?.value == until)
        await vm.loadMoreSessionHistory()
        try #require(http.paths.count == 8)
        #expect(http.queries[7].first { $0.name == "until" }?.value == from)
        #expect(!http.queries[7].contains { $0.name == "before" || $0.name == "includeUndated" })
        #expect(vm.displayedObservedHistory?.activeSeconds == 65)
    }

    @Test func combinedPersonalHistoryUsesOneCursorAcrossTheFullPeriod() async throws {
        let combined = capabilities.replacingOccurrences(of: "\"apiVersion\":1", with: "\"apiVersion\":1,\"features\":[\"combinedHistory\"]")
        let second = """
        {"rows":[{"id":"-10","itemId":"movie","title":"Old film","itemType":"Movie","startedAt":"2012-01-02T03:04:05Z",
          "activeSeconds":null,"reportedSeconds":1800,"positionTicks":300000000,"runtimeTicks":600000000,"isIncomplete":false}],
         "totalSessions":2,"activeSeconds":65,"historicalSeconds":1800,"nativeSessions":1,"coverage":\(observedCoverage)}
        """
        let http = StatisticsHTTPStub([viewer, combined, observedPage(cursor: "first"), second])
        let vm = StatisticsViewModel(service: service(http))
        #expect(vm.personalRange.period == .all)
        await vm.loadSelection()
        await vm.loadMoreSessionHistory()
        let page = try #require(vm.displayedObservedHistory)
        #expect(page.rows.map(\.id) == ["first", "-10"] && page.historicalSeconds == 1800 && page.activeSeconds == 65)
        #expect(vm.sessionHistoryRows.last?.duration == 1800 && vm.sessionHistoryRows.last?.progress == 0.5)
        #expect(vm.displayedArchive == nil && !vm.sessionHistoryHasMore)
        #expect(http.paths == ["/Users/Me", "/Mediaflow/v1/statistics/capabilities", "/Mediaflow/v1/statistics/self/history/page",
                               "/Mediaflow/v1/statistics/self/history/page"])
        #expect(http.queries[2].contains(URLQueryItem(name: "combined", value: "true")))
        #expect(!http.queries[2].contains { $0.name == "from" })
        #expect(http.queries[3].contains(URLQueryItem(name: "cursor", value: "first")))
    }

    @Test func visibleImportedSessionsUseTheHistoryFilters() async {
        let importCapabilities = capabilities.replacingOccurrences(of: "\"apiVersion\":1", with: "\"apiVersion\":1,\"statisticsVersion\":3")
        let rows = """
        {"rows":[
        {"cursor":2,"userId":"fixture-viewer","itemId":"00000000000000000000000000000001","source":"tracearr","client":"Web","method":"Transcode"},
        {"cursor":1,"userId":"fixture-viewer","itemId":"00000000000000000000000000000001","source":"tracearr","client":"Web","method":"DirectPlay"}
        ]}
        """
        let items = #"{"Items":[{"Id":"00000000000000000000000000000001","Name":"History fixture","Type":"Movie"}]}"#
        let emptyHistory = #"{"rows":[],"totalSessions":0,"activeSeconds":0,"coverage":"#
            + observedCoverage + "}"
        let http = StatisticsHTTPStub([viewer, importCapabilities, emptyHistory, rows, items])
        let vm = StatisticsViewModel(service: service(http))
        vm.personalRange.period = .all
        vm.personalFilters.search = "history"
        vm.personalFilters.client = "web"
        vm.personalFilters.method = "directPlay"
        await vm.loadSelection()
        #expect(vm.sessionHistoryRows.map(\.id) == ["imported:1"])
    }

    @Test func personalArchiveRejectsForeignRowsWithoutHidingObservedHistory() async {
        let archiveCaps = capabilities.replacingOccurrences(of: "\"apiVersion\":1", with: "\"apiVersion\":1,\"statisticsVersion\":3")
        let foreign = #"{"rows":[{"cursor":9,"userId":"another-viewer","itemId":"00000000000000000000000000000001"}]}"#
        let http = StatisticsHTTPStub([viewer, archiveCaps, observedPage(), foreign])
        let vm = StatisticsViewModel(service: service(http))
        await vm.loadSelection()
        #expect(vm.archiveLoadFailed && vm.displayedArchive == nil && vm.failure == nil)
        #expect(vm.displayedObservedHistory?.activeSeconds == 65)
        #expect(http.paths.last == "/Mediaflow/v1/statistics/self/imported")
    }

    @Test func pluginAdminHistoryChecksRoleAgainAndFiltersOnServer() async throws {
        let http = StatisticsHTTPStub([admin, capabilities, admin, observedPage(administrative: true), admin, "[\(admin)]"])
        let vm = StatisticsViewModel(service: service(http))
        vm.section = .history
        vm.historyFilters.userID = "selected-viewer"
        await vm.loadSelection()
        #expect(vm.role == .administrator && vm.report == nil && vm.failure == nil)
        #expect(vm.displayedObservedHistory?.rows.first?.userName == "Fixture viewer")
        #expect(http.paths == ["/Users/Me", "/Mediaflow/v1/statistics/capabilities", "/Users/Me",
                               "/Mediaflow/v1/statistics/admin/history/page", "/Users/Me", "/Users"])
        #expect(http.queries[3].first { $0.name == "userId" }?.value == "selected-viewer")
    }

    @Test func pluginHistoryNeverFallsBackAfterAnAccessError() async {
        let http = StatisticsHTTPStub([admin, capabilities, admin, ""], statusCodes: [200, 200, 200, 403])
        let vm = StatisticsViewModel(service: service(http))
        vm.section = .history
        await vm.loadSelection()
        #expect(vm.role == .denied && vm.failure == .access)
        #expect(vm.displayedObservedHistory == nil && vm.report == nil && vm.users.isEmpty)
        #expect(http.paths.last == "/Mediaflow/v1/statistics/admin/history/page" && http.paths.count == 4)
    }

    @Test func pluginPersonalHistoryRejectsAnAdministrativeRow() async {
        let http = StatisticsHTTPStub([viewer, capabilities, observedPage(administrative: true)])
        let vm = StatisticsViewModel(service: service(http))
        await vm.loadSelection()
        #expect(vm.role == .viewer && vm.failure == .invalid && vm.displayedObservedHistory == nil)
    }

    @Test func pluginCapabilitiesMustBelongToTheActiveServer() async {
        let http = StatisticsHTTPStub([viewer, capabilities.replacingOccurrences(of: "fixture-server", with: "another-server")])
        let vm = StatisticsViewModel(service: service(http))
        await vm.loadSelection()
        #expect(vm.role == .denied && vm.failure == .access)
        #expect(http.paths.count == 2 && vm.displayedObservedHistory == nil)
    }

    @Test func legacyHistoryRemainsReadableWhenPluginIsMissing() async throws {
        let http = StatisticsHTTPStub([admin, "", admin, admin, admin, "[\(admin)]"], statusCodes: [200, 404])
        http.database = try StatisticsSQLiteFixture()
        let vm = StatisticsViewModel(service: service(http))
        vm.section = .history
        vm.range.period = .all
        await vm.loadSelection()
        #expect(vm.role == .administrator && vm.observedAvailable == false && vm.failure == nil)
        #expect(vm.report?.total?.sessions == 4 && vm.historyRows.count == 4)
        #expect(!http.paths.contains { $0.hasSuffix("/history/page") })
    }

    @Test func observedCustomDayUsesLocalDateAndExclusiveEnd() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Moscow"))
        var range = StatisticsRange()
        range.period = .custom
        range.start = try #require(ISODateParser.parse("2026-12-05T22:30:00Z"))
        range.end = range.start
        let later = try #require(ISODateParser.parse("2026-12-07T05:30:00Z"))
        let window = StatisticsObservedHistoryWindow(range: range, asOf: later, calendar: calendar)
        #expect(window.from == ISODateParser.parse("2026-12-05T21:00:00Z"))
        #expect(window.to == ISODateParser.parse("2026-12-06T21:00:00Z"))
        #expect(StatisticsObservedHistoryWindow(range: range, asOf: range.end, calendar: calendar).to == range.end)
    }

    @Test func absentPolicyDoesNotGrantAdministration() async throws {
        let http = StatisticsHTTPStub([#"{"Id":"fixture-viewer","Name":"Fixture","ServerId":"fixture-server"}"#])
        await #expect(throws: StatisticsServiceError.self) { try await service(http).liveStreams() }
        #expect(http.paths == ["/Users/Me"])
    }

    @Test func identityMismatchCannotUseAnAdministratorResponse() async {
        let http = StatisticsHTTPStub([admin.replacingOccurrences(of: "fixture-server", with: "another-server")])
        let vm = StatisticsViewModel(service: service(http))
        await vm.loadSelection()
        #expect(vm.role == .denied && vm.failure == .access)
        #expect(http.paths == ["/Users/Me"])
    }

    @Test func emptyServerAndDeniedServerAreDifferent() async {
        let empty = StatisticsHTTPStub([admin, "[]"])
        let vm = StatisticsViewModel(service: service(empty))
        await vm.loadSelection()
        #expect(vm.role == .administrator && vm.streams == [])
        #expect(vm.failure == nil && vm.updatedAt != nil)
        #expect(empty.paths == ["/Users/Me", "/Sessions"])
        #expect(empty.freshRequests.allSatisfy { $0 })

        let forbidden = StatisticsHTTPStub([admin, "[]"], statusCodes: [200, 403])
        let denied = StatisticsViewModel(service: service(forbidden))
        await denied.loadSelection()
        #expect(denied.role == .denied && denied.streams == nil)
        #expect(denied.failure == .access)
    }

    @Test func expiredSessionDoesNotLookLikeAnEmptyServer() async {
        let http = StatisticsHTTPStub([""], statusCodes: [401])
        let vm = StatisticsViewModel(service: service(http))
        await vm.loadSelection()
        #expect(vm.role == .denied && vm.failure == .access && vm.streams == nil)
    }

    @Test func roleRevocationClearsAdministrativeRows() async {
        let http = StatisticsHTTPStub([admin, sessionJSON, viewer])
        let vm = StatisticsViewModel(service: service(http))
        await vm.loadSelection()
        #expect(vm.streams?.count == 1)
        await vm.loadSelection()
        #expect(vm.role == .viewer && vm.streams == nil && vm.users.isEmpty)
        #expect(Array(http.paths.prefix(3)) == ["/Users/Me", "/Sessions", "/Users/Me"])
    }

    #if os(iOS) || os(tvOS)
    @Test func warmAssistantIndexReusesOnlyTheValidatedProfileSnapshot() async throws {
        let validation = String(repeating: "a", count: 64)
        let item = String(repeating: "1", count: 32)
        let http = StatisticsHTTPStub([
            assistantCapabilities, assistantPage(ids: [item], validation: validation),
            assistantPage(ids: [], validation: validation, unchanged: true),
        ])
        let jellyfin = client(http)
        let library = JellyfinLibraryService(client: jellyfin)
        let target = ProfileKey(serverID: profile.serverID, userID: profile.userID)
        let scope = try library.assistantIndexScope(for: target)
        let cold = try #require(try await library.assistantIndex(for: scope, vectors: false))
        let warm = try #require(try await library.assistantIndex(for: scope, vectors: false, previous: cold))
        #expect(warm.id == cold.id && warm.items.map(\.id) == [item])
        #expect(http.queries[2].contains(URLQueryItem(name: "validation", value: validation)))
        jellyfin.accessToken = "replacement-fixture-token"
        await #expect(throws: CancellationError.self) {
            try await library.assistantIndex(for: scope, vectors: false, previous: warm)
        }
        #expect(http.paths.count == 3)
    }

    @Test func assistantReactionsReadPersistedPluginCatalogueAndVectorsWithoutRefetching() async throws {
        let target = ProfileKey(serverID: profile.serverID, userID: profile.userID)
        let ids = (1...1_271).map { String(format: "%032llx", UInt64($0)) }
        let candidates = Set(ids.prefix(4))
        let validation = String(repeating: "a", count: 64)
        let pages = stride(from: 0, to: ids.count, by: 128).map { offset in
            let end = min(offset + 128, ids.count)
            return assistantPage(ids: Array(ids[offset..<end]), validation: validation,
                                 next: end < ids.count ? ids[end - 1] : nil, unplayed: candidates)
        }
        let items = "{\"Items\":[\(ids.prefix(4).map { assistantItem($0) }.joined(separator: ","))]}"
        let http = StatisticsHTTPStub([assistantCapabilities] + pages + [items, items, items])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var index = MobileMovieLibraryIndex(directory: directory)
        let search = MobileAssistantSearch()
        let preferences = Task<MobileMovieRecommendations.PreparedProfile, Error> {
            .init(watched: [], history: [], favoriteActors: [], extraRatings: [], reviewNotes: [],
                  modelProfile: .init(scope: target.storageScope, evidence: [], actors: [], summary: ""))
        }
        let weights = directory.appendingPathComponent("unused-on-complete-server-index.gguf")
        let load: MobileAssistantSearch.Loader = { feedback, shown, request, execution, metrics, building in
            let recommendations = MobileMovieRecommendations(profile: target, library: JellyfinLibraryService(client: client(http)), index: index)
            return try await recommendations.load(preparedProfile: preferences, engine: .local(.bonsai, nil), indexFile: weights,
                feedback: feedback, alreadyShown: shown, execution: execution, metrics: metrics, viewingRequest: request,
                onBuildingIndex: building)
        }
        func selection() async throws -> JellyfinItem {
            let deadline = ContinuousClock.now + .seconds(5)
            while search.searching, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            return try #require(search.suggestion)
        }

        search.start(for: target, load: load)
        let first = try await selection()
        #expect(search.metrics?.snapshot.catalogueFromCache == false)
        #expect(search.metrics?.snapshot.vectors == ids.count)
        #expect(Array(http.paths.prefix(2)) == ["/Mediaflow/v1/capabilities", "/Mediaflow/v1/index"])
        #expect(DependencyContainer.assistantDiskUsage(index.catalogueDirectory) > 0)
        index = MobileMovieLibraryIndex(directory: directory)

        var seen = Set([first.id])
        var last = first
        for reaction in [AssistantReaction.like, .dislike] {
            let requestsBefore = http.paths.count
            search.react(reaction, to: last, for: target, load: load)
            last = try await selection()
            let measured = try #require(search.metrics?.snapshot)
            #expect(seen.insert(last.id).inserted)
            #expect(measured.catalogueFromCache == true && measured.vectors == ids.count && measured.encoded == 0)
            #expect(http.paths.count == requestsBefore + 1)
            #expect(http.queries.last?.contains { $0.name == "Ids" } == true)
            #expect(http.freshRequests.last == true)
            let catalogueMs = measured.milliseconds[.catalogue, default: 0]
            print("Assistant catalogue fixture \(reaction.rawValue): \(catalogueMs) ms, zero index requests")
        }
        #expect(http.paths.filter { $0.hasPrefix("/Mediaflow/v1/") }.count == pages.count + 1)
    }

    @Test func assistantPluginCacheRefreshKeepsServingTheOldSnapshotUntilTheNewOneIsComplete() async throws {
        let target = ProfileKey(serverID: profile.serverID, userID: profile.userID)
        let oldID = String(repeating: "1", count: 32), newID = String(repeating: "2", count: 32)
        let marker = String(repeating: "a", count: 64)
        let oldHTTP = StatisticsHTTPStub([assistantCapabilities, assistantPage(ids: [oldID], validation: marker)])
        let newHTTP = StatisticsHTTPStub([
            assistantCapabilities, assistantPage(ids: [newID], revision: "b", validation: String(repeating: "b", count: 64)),
            assistantPage(ids: [newID], revision: "b", validation: String(repeating: "b", count: 64)),
        ])
        let library = JellyfinLibraryService(client: client(oldHTTP))
        let refreshedLibrary = JellyfinLibraryService(client: client(newHTTP))
        let scope = try library.assistantIndexScope(for: target)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let initial = MobileMovieLibraryIndex(directory: directory)
        let now = Date()
        _ = try #require(try await initial.serverIndex(for: scope, vectors: true, now: now) { vectors, previous in
            try await library.assistantIndex(for: scope, vectors: vectors, previous: previous)
        })
        let restored = MobileMovieLibraryIndex(directory: directory)
        let refreshAt = now.addingTimeInterval(MobileMovieLibraryIndex.serverValidationInterval + 1)
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        defer { started.continuation.finish(); release.continuation.finish() }

        let whileRefreshing = try #require(try await restored.serverIndex(for: scope, vectors: true, now: refreshAt) { vectors, previous in
            started.continuation.yield(())
            for await _ in release.stream { break }
            return try await refreshedLibrary.assistantIndex(for: scope, vectors: vectors, previous: previous)
        })
        #expect(whileRefreshing.fromCache && whileRefreshing.index.items.map(\.id) == [oldID])
        for await _ in started.stream { break }
        let unexpected: MobileMovieLibraryIndex.ServerLoader = { _, _ in
            Issue.record("Started a second refresh")
            return nil
        }
        let repeated = try await restored.serverIndex(for: scope, vectors: true, now: refreshAt, load: unexpected)
        #expect(repeated?.index.id == whileRefreshing.index.id && newHTTP.paths.isEmpty)
        release.continuation.yield(())
        let deadline = ContinuousClock.now + .seconds(5)
        var updated = repeated
        while updated?.index.id == whileRefreshing.index.id, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
            updated = try await restored.serverIndex(for: scope, vectors: true, now: refreshAt, load: unexpected)
        }
        #expect(updated?.index.items.map(\.id) == [newID] && updated?.index.vectors.keys.sorted() == [newID])
        #expect(newHTTP.queries[1].contains(URLQueryItem(name: "validation", value: marker)))
        #expect(newHTTP.queries[2].contains(URLQueryItem(name: "vectors", value: "true")))

        let rotated = MobileAssistantServerIndex.Scope(profile: target, token: "other-fixture-token", base: nil)
        let rotatedCache = try await restored.serverIndex(for: rotated, vectors: true, now: refreshAt) { _, previous in
            #expect(previous == nil)
            return nil
        }
        #expect(rotatedCache == nil)
    }

    private var assistantCapabilities: String { #"{"apiVersion":1,"features":["index"]}"# }

    private func assistantItem(_ id: String, played: Bool = false) -> String {
        "{\"Id\":\"\(id)\",\"Name\":\"Fixture \(id.suffix(4))\",\"Type\":\"Movie\",\"Genres\":[\"Drama\"],\"UserData\":{\"Played\":\(played)}}"
    }

    private func assistantPage(ids: [String], revision: String = "a", validation: String, unchanged: Bool = false,
                               next: String? = nil, unplayed: Set<String>? = nil) -> String {
        let rows = ids.map { id in
            let ordinal = Int(id.suffix(4), radix: 16) ?? 0
            var values = [Float](repeating: 0, count: 640)
            values[ordinal % 640] = ordinal / 640 % 2 == 0 ? 1 : -1
            let vector = values.withUnsafeBytes { Data($0).base64EncodedString() }
            let played = unplayed.map { !$0.contains(id) } ?? false
            return "{\"item\":\(assistantItem(id, played: played)),\"moods\":[],\"vector\":\"\(vector)\"}"
        }.joined(separator: ",")
        let cursor = next.map { "\"\($0)\"" } ?? "null"
        return """
        {"schema":1,"moodSchema":2,"dimensions":640,"revision":"\(revision)","serverId":"fixture-server",
         "userId":"fixture-viewer","model":"harrier","sha256":"\(AssistantModel.harrier.asset.sha256)",
         "normalization":"movie-text-v1/eos-last-causal/l2-f32le","rows":[\(rows)],
         "next":\(cursor),"unchanged":\(unchanged),"validation":"\(validation)"}
        """
    }
    #endif

    @Test func tokenChangeAfterPreflightCannotSendASessionRequest() async {
        let http = StatisticsHTTPStub([admin])
        let client = client(http)
        let bound = JellyfinStatisticsService(client: client, profile: profile) { true }
        http.didRespond = { _ in client.accessToken = "replacement-fixture-token" }
        await #expect(throws: CancellationError.self) { try await bound.liveStreams() }
        #expect(http.paths == ["/Users/Me"])
    }

    @Test func sessionPostersUseOnlyRequestedItemsVisibleToTheCurrentProfile() async throws {
        let movie = "00000000000000000000000000000001"
        let episode = "00000000000000000000000000000002"
        let unavailable = "00000000000000000000000000000003"
        let series = "00000000000000000000000000000004"
        let unsolicited = "00000000000000000000000000000005"
        let items = """
        {"Items":[{"Id":"\(movie)","Name":"Film","Type":"Movie","ImageTags":{"Primary":"movie"}},
                  {"Id":"\(episode)","Name":"Episode","Type":"Episode","SeriesId":"\(series)",
                   "SeriesPrimaryImageTag":"series","ImageTags":{"Primary":"still"}},
                  {"Id":"\(unsolicited)","Name":"Unexpected","Type":"Movie","ImageTags":{"Primary":"other"}}],
         "TotalRecordCount":3}
        """
        let http = StatisticsHTTPStub([items])
        let posters = try await service(http).sessionPosters(itemIDs: [
            "00000000-0000-0000-0000-000000000001", movie, episode, unavailable, "unexpected/id"
        ])

        #expect(http.paths == ["/Users/fixture-viewer/Items"])
        #expect(http.queries[0].contains(.init(name: "Ids", value: [movie, episode, unavailable].joined(separator: ","))))
        #expect(http.queries[0].contains(.init(name: "EnableUserData", value: "false")))
        #expect(Set(posters.keys) == [movie, episode])
        #expect(posters[movie]?.path == "/Items/\(movie)/Images/Primary")
        #expect(posters[episode]?.path == "/Items/\(series)/Images/Primary")
        #expect(posters[episode]?.query()?.contains("tag=series") == true)
    }

    @Test func profileSwitchDiscardsThePosterReply() async {
        let http = StatisticsHTTPStub([#"{"Items":[],"TotalRecordCount":0}"#])
        let client = client(http)
        let statistics = JellyfinStatisticsService(client: client, profile: profile) { true }
        http.didRespond = { _ in client.accessToken = "replacement-fixture-token" }

        await #expect(throws: CancellationError.self) {
            try await statistics.sessionPosters(itemIDs: ["00000000000000000000000000000001"])
        }
        #expect(http.paths == ["/Users/fixture-viewer/Items"])
    }

    @Test func serverSwitchDuringAReplyCannotPublishOldStreams() async {
        let http = StatisticsHTTPStub([admin, sessionJSON])
        var current = true
        let bound = JellyfinStatisticsService(client: client(http), profile: profile) { current }
        let vm = StatisticsViewModel(service: bound)
        http.didRespond = { count in
            if count == 2 { current = false; vm.invalidate() }
        }
        await vm.loadSelection()
        #expect(vm.role == .checking && vm.streams == nil && vm.updatedAt == nil)
        #expect(vm.failure == nil)
    }

    @Test func cancellationEvenIfTransportIgnoresItCannotPublish() async {
        let http = StatisticsHTTPStub([admin, sessionJSON])
        let vm = StatisticsViewModel(service: service(http))
        http.delay = .milliseconds(50)
        let task = Task { await vm.loadSelection() }
        try? await Task.sleep(for: .milliseconds(15))
        task.cancel()
        await task.value
        #expect(vm.streams == nil && vm.failure == nil)
    }

    @Test func sparseSessionAndTranscodeBitrateRemainUnknown() async throws {
        let rows = """
        [{"Id":"s1","UserName":"Fixture","Client":"Web","DeviceName":"Browser","RemoteEndPoint":"[::1]:8096",
          "NowPlayingItem":{"Id":"m1","Name":"Movie","RunTimeTicks":1000000000,
           "MediaSources":[{"Id":"v1","Bitrate":9000000}]},
          "PlayState":{"PositionTicks":500000000,"IsPaused":true,"PlayMethod":"Transcode"}},
         {"Id":"s2","NowPlayingItem":{"Name":"Live"}},
         {"Id":"idle","NowViewingItem":{"Name":"Only browsing"}}]
        """
        let http = StatisticsHTTPStub([admin, rows])
        let result = try await service(http).liveStreams()
        #expect(result.count == 2)
        let first = try #require(result.first { $0.id == "s1" })
        #expect(first.progress == 0.5 && first.paused == true)
        #expect(first.bitrate == nil && first.method == .transcode && first.network == .local)
        let sparse = try #require(result.first { $0.id == "s2" })
        #expect(sparse.progress == nil && sparse.paused == nil && sparse.method == .unknown)
    }

    @Test func liveDetailsUseTheSelectedTracksAndConfirmedTime() async throws {
        let http = StatisticsHTTPStub([admin, liveDetailSessions, liveDetailAccess])
        let detail = try #require(try await service(http).liveSession(liveDetailTarget))
        #expect(detail.stream.title == "Fixture series" && detail.stream.episodeNumber == 2)
        #expect(detail.stream.progress == 0.4 && detail.stream.bitrate == 3_000_000 && !detail.stream.bitrateIsSource)
        #expect(detail.stream.media.sourceVideo?.codec == "hevc" && detail.stream.media.sourceVideo?.height == 2160)
        #expect(detail.stream.media.outputVideo?.codec == "h264" && detail.stream.media.outputVideo?.height == 1080)
        #expect(detail.stream.media.outputVideo?.framesPerSecond == nil)
        #expect(detail.stream.media.sourceAudio?.language == "rus" && detail.stream.media.outputAudio?.sampleRate == 48_000)
        #expect(detail.stream.media.subtitle?.codec == "subrip")
        #expect(detail.access?.observation?.activeMs == 6000 && detail.access?.observation?.startedAt != nil)
        #expect(http.paths == ["/Users/Me", "/Sessions", "/Mediaflow/v1/statistics/admin/live/session"])
        #expect(http.queries.last?.contains(.init(name: "sessionId", value: "fixture-session")) == true)
    }

    @Test func liveDetailsHandleAChangedTargetAndAnOlderPlugin() async throws {
        let changed = StatisticsHTTPStub([admin, liveDetailSessions.replacingOccurrences(of: "queue-item", with: "new-item")])
        #expect(try await service(changed).liveSession(liveDetailTarget) == nil)
        #expect(changed.paths == ["/Users/Me", "/Sessions"])

        let older = StatisticsHTTPStub([admin, liveDetailSessions, ""], statusCodes: [200, 200, 404])
        let detail = try #require(try await service(older).liveSession(liveDetailTarget))
        #expect(detail.stream.media.sourceVideo?.codec == "hevc" && detail.access == nil)
    }

    @Test func liveCommandPostsTheBoundPlaybackAndUsesTheCurrentRole() async throws {
        let access = try JSONDecoder().decode(StatisticsLiveSessionAccess.self, from: Data(liveDetailAccess.utf8))
        let http = StatisticsHTTPStub([admin, ""], statusCodes: [200, 204])
        try await service(http).sendLiveAction(.message("  Fixture message  "), access: access)
        #expect(http.paths == ["/Users/Me", "/Mediaflow/v1/statistics/admin/live/command"])
        let body = try #require(http.liveCommands.first)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["command"] as? String == "DisplayMessage" && json["text"] as? String == "Fixture message")
        #expect(json["observationId"] as? Int == 8)
        #expect((json["target"] as? [String: String])?["playlistItemId"] == "queue-item")

        let denied = StatisticsHTTPStub([viewer])
        await #expect(throws: StatisticsServiceError.self) { try await service(denied).sendLiveAction(.pause, access: access) }
        #expect(denied.paths == ["/Users/Me"])

        let conflict = StatisticsHTTPStub([admin, ""], statusCodes: [200, 409])
        await #expect(throws: StatisticsLiveCommandError.sessionChanged) { try await service(conflict).sendLiveAction(.stop, access: access) }
        #expect(conflict.paths.count == 2)

        let switched = StatisticsHTTPStub([admin])
        let client = client(switched)
        let bound = JellyfinStatisticsService(client: client, profile: profile) { true }
        switched.didRespond = { _ in client.accessToken = "replacement-fixture-token" }
        await #expect(throws: CancellationError.self) { try await bound.sendLiveAction(.stop, access: access) }
        #expect(switched.paths == ["/Users/Me"])
    }

    private var liveDetailTarget: StatisticsLivePlaybackTarget {
        .init(sessionId: "fixture-session", userId: "fixture-viewer", itemId: "fixture-item",
              playlistItemId: "queue-item", mediaSourceId: "fixture-source", liveStreamId: nil)
    }

    private var liveDetailAccess: String {
        """
        {"target":{"sessionId":"fixture-session","userId":"fixture-viewer","itemId":"fixture-item",
                   "playlistItemId":"queue-item","mediaSourceId":"fixture-source"},
         "observation":{"id":8,"observedSinceUtcMs":1680000000000,"startedUtcMs":1680000000000,"activeMs":6000},
         "canControlPlayback":true,"canDisplayMessage":true}
        """
    }

    private var liveDetailSessions: String {
        """
        [{"Id":"fixture-session","UserId":"fixture-viewer","DeviceType":"Browser","ApplicationVersion":"1.0",
          "PlaylistItemId":"queue-item","IsActive":true,
          "NowPlayingItem":{"Id":"fixture-item","Name":"Fixture episode","SeriesName":"Fixture series",
            "IndexNumber":2,"ParentIndexNumber":1,"RunTimeTicks":1000000000,"MediaStreams":[
              {"Index":0,"Type":"Video","Codec":"hevc","Width":3840,"Height":2160,"AverageFrameRate":24},
              {"Index":1,"Type":"Audio","Codec":"aac","Language":"eng"},
              {"Index":3,"Type":"Audio","Codec":"ac3","Language":"rus","SampleRate":48000},
              {"Index":5,"Type":"Subtitle","Codec":"subrip","Language":"rus"}]},
          "PlayState":{"MediaSourceId":"fixture-source","PositionTicks":400000000,"PlayMethod":"Transcode",
            "AudioStreamIndex":3,"SubtitleStreamIndex":5},
          "TranscodingInfo":{"VideoCodec":"h264","Width":1920,"Height":1080,"Bitrate":3000000,"IsAudioDirect":true}}]
        """
    }

    @Test(arguments: ["10.1.2.3", "172.16.0.4:8096", "192.168.9.4", "127.0.0.1", "169.254.1.1", "[fd12::1]:443", "fe80::1%en0", "::ffff:192.168.1.1"])
    func localNetworkDoesNotNeedExternalGeocoding(_ address: String) {
        #expect(StatisticsNetwork.classify(address) == .local)
    }

    @Test func publicAndMissingAddressesHaveNoLocation() {
        #expect(StatisticsNetwork.classify("203.0.113.1:8096") == .locationUnavailable)
        #expect(StatisticsNetwork.classify("2001:db8::1") == .locationUnavailable)
        #expect(StatisticsNetwork.classify(nil) == .unknown)
    }

    @Test func reportingAbsenceIsNotZeroActivity() async {
        let http = StatisticsHTTPStub([admin, ""], statusCodes: [200, 404])
        await #expect(throws: StatisticsServiceError.self) { try await service(http).playbackReport(range: .init(period: .all)) }
    }

    @Test func realSQLiteQueriesCountSessionsAndExcludeInvalidDurations() async throws {
        let database = try StatisticsSQLiteFixture()
        let http = StatisticsHTTPStub([admin])
        http.database = database
        let report = try await service(http).playbackReport(range: .init(period: .all))
        let total = try #require(report.total)
        #expect(total.sessions == 4 && total.seconds == 350)
        #expect(total.viewers == 2 && total.direct == 1 && total.transcoded == 1)
        #expect(total.directRate == 0.25)
        #expect(report.invalidDurations == 1 && report.retainedSessions == 4)
        #expect(report.earliest == "2026-01-01 10:00:00")
        #expect(report.rows("content").count == 2)
        #expect(report.rows("user").first { $0.key == "u1" }?.seconds == 300)
        #expect(http.sql.allSatisfy { $0.hasPrefix("SELECT") || $0.hasPrefix("WITH") })
    }

    @Test func customPeriodIsInclusiveAndUsesTheServerCalendar() async throws {
        let database = try StatisticsSQLiteFixture()
        let http = StatisticsHTTPStub([admin]); http.database = database
        let calendar = Calendar(identifier: .gregorian)
        let day = try #require(calendar.date(from: DateComponents(year: 2026, month: 1, day: 1)))
        let report = try await service(http).playbackReport(range: .init(period: .custom, start: day, end: day))
        #expect(report.total?.sessions == 3 && report.total?.seconds == 350)
        #expect(report.retainedSessions == 4) // coverage remains the full source retention window
    }

    @Test func historyPreservesInvalidDurationAndUsesAStableCursor() async throws {
        let http = StatisticsHTTPStub([admin, admin]); http.database = try StatisticsSQLiteFixture()
        let bound = service(http)
        let page = try await bound.history(range: .init(period: .all), before: nil)
        #expect(page.rows.count == 4 && !page.hasMore)
        #expect(page.rows.first?.duration == nil)
        let next = try await bound.history(range: .init(period: .all), before: page.rows[1])
        #expect(next.rows.map(\.id) == [2, 1])
        #expect(http.sql.last?.contains("rowid < 3") == true)
    }

    @Test func downloadLogOnlyIncludesConfirmedDownloadEventsAndKeepsTheRawCursor() async throws {
        let log = #"{"Items":[{"Id":1,"Name":"Fixture requested a file","Type":"UserDownloadingContent","Date":"2026-01-01T10:00:00Z","UserId":"fixture-viewer","ItemId":"m1"},{"Id":2,"Type":"VideoPlayback","Date":"2026-01-01T11:00:00Z"}],"TotalRecordCount":8}"#
        let http = StatisticsHTTPStub([admin, log])
        let page = try await service(http).downloads(startIndex: 0)
        #expect(page.events.count == 1 && page.scannedCount == 2 && page.totalCount == 8)
    }

    @Test func librarySeparatesLogicalItemsVersionsAndMissingSizes() throws {
        let source = #"{"Id":"v1","Path":"/fixture/shared.mkv","Size":512,"MediaStreams":[{"Index":0,"Type":"Video","Width":3840,"Height":2160,"Codec":"hevc"}]}"#
        let a = try item(id: "m1", sources: "[\(source),\(source)]")
        let b = try item(id: "m2", sources: "[\(source)]")
        let missing = try item(id: "m3", sources: "null")
        var accumulator = StatisticsLibraryAccumulator()
        accumulator.add(folder: .init(name: "A", itemID: "a", collectionType: "movies"), items: [a, missing], total: 3, complete: false)
        accumulator.add(folder: .init(name: "B", itemID: "b", collectionType: "movies"), items: [b, a], total: 2, complete: true)
        let snapshot = accumulator.snapshot()
        #expect(snapshot.logicalItems == 3 && snapshot.movies == 3)
        #expect(snapshot.knownBytes == 512 && snapshot.versions == 1 && snapshot.unknownSizes == 1)
        #expect(snapshot.libraries[1].knownBytes == 0)
        #expect(!snapshot.complete && snapshot.resolutions.first?.name == "4K+")
    }

    @Test func libraryScanUsesOnlyCollectionRootsVisibleToTheActiveProfile() async throws {
        let http = StatisticsHTTPStub([admin, libraryRoot, libraryPage, admin])
        let snapshot = try await service(http).librarySnapshot()

        #expect(snapshot.libraries.map(\.id) == ["allowed-library"])
        #expect(snapshot.movies == 1 && snapshot.knownBytes == 512 && snapshot.complete)
        #expect(http.paths == ["/Users/Me", "/Users/fixture-viewer/Items", "/Items", "/Users/Me"])
        #expect(http.queries[1].contains(URLQueryItem(name: "Recursive", value: "false")))
        #expect(http.queries[2].contains(URLQueryItem(name: "ParentId", value: "allowed-library")))
        #expect(http.queries[2].contains(URLQueryItem(name: "UserId", value: profile.userID)))
        #expect(http.queries[2].contains(URLQueryItem(name: "Filters", value: "IsNotFolder")))
        #expect(http.freshRequests.allSatisfy { $0 })
    }

    @Test(arguments: [401, 403])
    func libraryRejectionDoesNotBlockOtherSectionsForAnAuthenticatedAdministrator(status: Int) async {
        let http = StatisticsHTTPStub([admin, admin, "", admin, libraryRoot, "", admin, admin, sessionJSON],
                                     statusCodes: [200, 200, 404, 200, 200, status, 200, 200, 200])
        let vm = StatisticsViewModel(service: service(http))
        vm.section = .library
        await vm.loadSelection()
        #expect(vm.role == .administrator && vm.failure == .libraryAccess && vm.library == nil)
        #expect(http.paths.last == "/Users/Me")

        vm.section = .live
        await vm.loadSelection()
        #expect(vm.role == .administrator && vm.failure == nil && vm.streams?.count == 1)
    }

    @Test func libraryScanDoesNotPublishAfterAdministratorRoleIsRevoked() async {
        let http = StatisticsHTTPStub([admin, admin, "", admin, libraryRoot, libraryPage, viewer],
                                     statusCodes: [200, 200, 404, 200, 200, 200, 200])
        let vm = StatisticsViewModel(service: service(http))
        vm.section = .library
        await vm.loadSelection()
        #expect(vm.role == .denied && vm.failure == .access && vm.library == nil)

        let ordinary = StatisticsHTTPStub([viewer])
        await #expect(throws: StatisticsServiceError.self) { try await service(ordinary).librarySnapshot() }
        #expect(ordinary.paths == ["/Users/Me"])
    }

    @Test func personalCoverageUsesAvailableEpisodesAndNeverCompletesATruncatedSeries() throws {
        let json = #"[{"Id":"m1","Name":"Complete","Type":"Movie","UserData":{"Played":true}}, {"Id":"m2","Name":"Progress","Type":"Movie","UserData":{"Played":false,"PlaybackPositionTicks":10}}, {"Id":"m3","Name":"New","Type":"Movie","UserData":{"Played":false,"PlaybackPositionTicks":0}}, {"Id":"e1","Name":"One","Type":"Episode","SeriesId":"s1","UserData":{"Played":true}}, {"Id":"e2","Name":"Two","Type":"Episode","SeriesId":"s1","UserData":{"Played":true}}, {"Id":"e3","Name":"One","Type":"Episode","SeriesId":"s2","UserData":{"Played":true}}, {"Id":"e4","Name":"Two","Type":"Episode","SeriesId":"s2","UserData":{"Played":false,"PlaybackPositionTicks":0}}, {"Id":"virtual","Name":"Unaired","Type":"Episode","SeriesId":"s1","LocationType":"Virtual","UserData":{"Played":false,"PlaybackPositionTicks":0}}]"#
        let items = try JSONDecoder().decode([JellyfinItem].self, from: Data(json.utf8))
        var accumulator = WatchCoverageAccumulator()
        accumulator.add(items + items) // duplicate pages do not inflate the denominator
        let full = accumulator.snapshot(availableItems: 7, complete: true)
        #expect(full.scanned == 7 && full.movies.total == 3 && full.series.total == 2)
        #expect(full.movies.completed == 1 && full.movies.inProgress == 1 && full.movies.notStarted == 1)
        #expect(full.series.completed == 1 && full.series.inProgress == 1)
        let partial = accumulator.snapshot(availableItems: 100, complete: false)
        #expect(partial.series.completed == 0 && partial.series.unknown == 2)
    }

    @Test func personalStatisticsExcludeVirtualItemsOnTheWire() {
        var query = ItemQuery(fields: "")
        query.isVirtualItem = false
        let fields = JellyfinEndpoint.items(userID: "fixture-viewer", query: query).queryItems ?? []
        #expect(fields.contains { $0.name == "IsVirtualItem" && $0.value == "false" })
    }

    @Test func personalTimeIsAnEstimateAndMissingRuntimeIsNotAZeroLengthView() {
        var estimate = WatchTimeEstimate()
        estimate.add(runtimeTicks: 54_000_000_000, playCount: 0)
        estimate.add(runtimeTicks: nil, playCount: 0)
        #expect(estimate.seconds == 0 && estimate.missingRuntimeItems == 0)
        estimate.add(runtimeTicks: 54_000_000_000, playCount: 2)
        estimate.add(runtimeTicks: nil, playCount: 3)
        estimate.add(runtimeTicks: -1, playCount: 1)
        #expect(estimate.seconds == 10_800 && estimate.missingRuntimeItems == 2)
        estimate.add(runtimeTicks: .max, playCount: .max)
        #expect(estimate.seconds == .max) // malformed metadata cannot trap on multiplication
    }

    @Test func qualityBucketsPreserveCropsAndDoNotCallQHDFourK() throws {
        for (width, height, expected) in [(3840, 1600, "4K+"), (2560, 1440, "1440p"),
            (1920, 800, "1080p"), (1080, 1920, "1080p"), (1280, 720, "720p"), (720, 576, "SD")] {
            let source = "[{\"Id\":\"v1\",\"Size\":1,\"MediaStreams\":[{\"Index\":0,\"Type\":\"Video\",\"Width\":\(width),\"Height\":\(height)}]}]"
            var scan = StatisticsLibraryAccumulator()
            scan.add(folder: .init(name: "Fixture", itemID: "library", collectionType: "movies"),
                     items: [try item(id: "movie", sources: source)], total: 1, complete: true)
            #expect(scan.snapshot().resolutions.first?.name == expected)
        }
    }

    private var sessionJSON: String {
        #"[{"Id":"session","UserName":"Fixture","NowPlayingItem":{"Id":"movie","Name":"Fixture movie"},"PlayState":{"IsPaused":false,"PlayMethod":"DirectPlay"}}]"#
    }

    private let libraryRoot = #"{"Items":[{"Id":"allowed-library","Name":"Allowed library","Type":"CollectionFolder","CollectionType":"movies"},{"Id":"not-a-library","Name":"Collection","Type":"BoxSet"}],"TotalRecordCount":2}"#
    private let libraryPage = #"{"Items":[{"Id":"movie","Name":"Fixture movie","Type":"Movie","MediaSources":[{"Id":"version","Size":512}]}],"TotalRecordCount":1}"#

    private var observedCoverage: String {
        #"{"collectionStartedAt":"2026-12-05T23:30:00Z","earliestRecordedAt":"2026-12-06T05:30:00Z","latestRecordedAt":"2026-12-06T05:30:00Z","retainedSince":"2026-12-06T00:00:00Z","gaps":[{"start":"2026-12-06T12:15:00Z","end":null}],"asOf":"2026-12-06T15:00:00.1234567+00:00"}"#
    }

    private var capabilities: String {
        "{\"apiVersion\":1,\"serverId\":\"fixture-server\",\"coverage\":\(observedCoverage)}"
    }

    private var dashboardCapabilities: String {
        """
        {"apiVersion":1,"statisticsVersion":4,"serverId":"fixture-server","coverage":\(observedCoverage),
         "features":["dashboardHistory","dashboardTraffic"]}
        """
    }

    private var dashboardSessionTotals: String {
        #"{"observedSessions":1,"importedSessions":2,"importedWithDuration":1,"importedDurationMs":120000,"undatedImportedSessions":0}"#
    }

    private func dashboardPage(_ payload: String) throws -> String {
        let asOf = try #require(ISODateParser.parse("2026-12-06T15:00:00.1234567+00:00"))
        let window = StatisticsDashboardWindow(range: .init(period: .all), asOf: asOf)
        return """
        {"fromUtcMs":\(window.from),"untilUtcMs":\(window.until),"timeZone":"UTC","bucket":"month",
         "collectionCoveredMs":1000,"data":\(payload)}
        """
    }

    private func observedPage(id: String = "first", cursor: String? = nil, administrative: Bool = false) -> String {
        let cursorJSON = cursor.map { "\"\($0)\"" } ?? "null"
        let identity = administrative ? #""userId":"viewer-id","userName":"Fixture viewer","# : ""
        return """
        {"rows":[{"id":"\(id)",\(identity)"itemId":"movie","title":"Fixture movie","itemType":"Movie",
         "client":"Jellyfin Web","startedAt":"2026-12-06T05:30:00.2Z","endedAt":"2026-12-06T05:40:00.62Z",
         "activeSeconds":65,"positionTicks":500000000,"runtimeTicks":1000000000,"isIncomplete":true}],
         "totalSessions":2,"activeSeconds":65,"nextCursor":\(cursorJSON),"coverage":\(observedCoverage)}
        """
    }
    private func item(id: String, sources: String) throws -> JellyfinItem {
        try JSONDecoder().decode(JellyfinItem.self, from: Data("{\"Id\":\"\(id)\",\"Name\":\"Fixture\",\"Type\":\"Movie\",\"MediaSources\":\(sources)}".utf8))
    }
    private func client(_ http: StatisticsHTTPStub) -> JellyfinClient {
        let client = JellyfinClient(httpClient: http)
        client.baseURL = URL(string: "https://statistics.example.invalid")
        client.accessToken = "fixture-token"
        return client
    }
    private func service(_ http: StatisticsHTTPStub) -> JellyfinStatisticsService {
        JellyfinStatisticsService(client: client(http), profile: profile) { true }
    }
}

@MainActor
extension StatisticsTests {
    @Test func yearRecapIsAOneRequestSelfReportWithAValidatedYearAndServer() async throws {
        let http = StatisticsHTTPStub([try yearRecapJSON(serverID: profile.serverID)])
        let report = try #require(try await service(http).yearRecap(year: 2026))
        #expect(report.slides == [.cover, .time, .finale])
        #expect(report.isInProgress)
        #expect(http.paths == ["/Mediaflow/v1/statistics/self/analytics/year"])
        #expect(http.queries == [[URLQueryItem(name: "year", value: "2026")]])
        #expect(http.freshRequests == [true])

        let wrongServer = StatisticsHTTPStub([try yearRecapJSON(serverID: "different-server")])
        await #expect(throws: StatisticsServiceError.self) { try await service(wrongServer).yearRecap(year: 2026) }
        let wrongYear = StatisticsHTTPStub([try yearRecapJSON(serverID: profile.serverID)])
        await #expect(throws: StatisticsServiceError.self) { try await service(wrongYear).yearRecap(year: 2025) }
    }

    @Test func yearRecapDistinguishesMissingPartialAndKnownZeroHistory() async throws {
        let cases: [(Double, Bool, YearRecapReport.Empty)] = [
            (0, false, .noHistory), (0.25, false, .partialHistory), (1, false, .zero), (1, true, .noConfirmedViews)
        ]
        for (coverage, starts, expected) in cases {
            let http = StatisticsHTTPStub([try yearRecapJSON(serverID: profile.serverID, coverage: coverage,
                                                            hasPlayback: false, hasStarts: starts)])
            let report = try #require(try await service(http).yearRecap(year: 2026))
            #expect(report.empty == expected)
            #expect(report.slides.isEmpty)
        }
    }

    @Test func yearRecapCombinesViewingTimeAndSessionsInTheSameSlides() async throws {
        let historical = #"{"sessions":3,"sessionsWithDuration":2,"reportedWatchMs":240000,"movies":1,"episodes":1}"#
        let archiveOnly = StatisticsHTTPStub([try yearRecapJSON(serverID: profile.serverID, coverage: 0, hasPlayback: false,
                                                               hasStarts: false, tracearr: historical)])
        let archiveReport = try #require(try await service(archiveOnly).yearRecap(year: 2026))
        #expect(archiveReport.slides == [.cover, .time])
        #expect(archiveReport.recordedSessions == 3 && archiveReport.viewingMs == 240_000)
        #expect(archiveReport.activeMs == 0 && archiveReport.coveredMs == 0)
        #expect(archiveOnly.paths == ["/Mediaflow/v1/statistics/self/analytics/year"])

        let mixed = StatisticsHTTPStub([try yearRecapJSON(serverID: profile.serverID, tracearr: historical)])
        let mixedReport = try #require(try await service(mixed).yearRecap(year: 2026))
        #expect(mixedReport.slides == [.cover, .time, .finale])
        #expect(mixedReport.recordedSessions == 4 && mixedReport.viewingMs == 241_000)
        #expect(mixedReport.activeMs == 1_000 && mixedReport.facts.sessions == 1 && mixedReport.facts.movies == 1)
    }

    @Test func yearRecapPreservesUnknownTracearrDurationAndRejectsAnInvalidAggregate() async throws {
        let unknown = #"{"sessions":1,"sessionsWithDuration":0,"reportedWatchMs":null,"movies":0,"episodes":1}"#
        let http = StatisticsHTTPStub([try yearRecapJSON(serverID: profile.serverID, tracearr: unknown)])
        let report = try #require(try await service(http).yearRecap(year: 2026))
        let archive = try #require(report.tracearr)
        #expect(archive.reportedWatchMs == nil && archive.sessions == 1)

        let invalid = #"{"sessions":1,"sessionsWithDuration":2,"reportedWatchMs":5000,"movies":0,"episodes":1}"#
        let invalidResponse = StatisticsHTTPStub([try yearRecapJSON(serverID: profile.serverID, tracearr: invalid)])
        await #expect(throws: StatisticsServiceError.self) { try await service(invalidResponse).yearRecap(year: 2026) }
    }

    @Test func yearRecapFallsBackToAnUnavailableScreenOnOlderServers() async {
        let http = StatisticsHTTPStub([""], statusCodes: [404])
        let model = YearRecapViewModel(source: service(http), isCurrent: { true })
        await model.refresh(year: 2026)
        #expect(model.state == .unavailable)
        #expect(http.paths.count == 1)
    }

    @Test func yearRecapClearsAVisibleReportOnAnAccessFailure() async throws {
        for status in [401, 403, 409] {
            let http = StatisticsHTTPStub([try yearRecapJSON(serverID: profile.serverID), ""], statusCodes: [200, status])
            let model = YearRecapViewModel(source: service(http), isCurrent: { true })
            #expect(await model.refresh(year: 2026))
            #expect(!(await model.refresh(year: 2026)))
            #expect(model.state == .denied)
        }
    }

    @Test func yearRecapDiscardsAnInFlightRefreshAcrossProfiles() async throws {
        let http = StatisticsHTTPStub([try yearRecapJSON(serverID: profile.serverID), try yearRecapJSON(serverID: profile.serverID)])
        let model = YearRecapViewModel(source: service(http), isCurrent: { true })
        #expect(await model.refresh(year: 2026))
        http.didRespond = { _ in model.clear() }
        #expect(!(await model.refresh(year: 2026)))
        #expect(model.state == .loading)
    }

    @Test func yearRecapDemoAndLeapYearBoundariesUseUtc() throws {
        let report = YearRecapReport.demo(year: 2024)
        #expect(report.isValid(for: 2024))
        #expect(report.hasCompleteCollection && !report.isInProgress)
        #expect(report.untilUtcMs - report.fromUtcMs == 366 * 86_400_000)
        #expect(report.slides == [.cover, .time, .genres, .rewatch, .rhythm, .marathon, .finale])
        #expect(report.peakMonth?.month == 10)
        let nearMidnight = try #require(ISODateParser.parse("2026-01-01T00:15:00+03:00"))
        #expect(YearRecapCalendar.year(at: nearMidnight) == 2025)
        #expect(YearRecapCalendar.ms(year: 2024, month: 13) == YearRecapCalendar.ms(year: 2025))
    }

    @Test func yearRecapCountsRetainedSeerrRequestsInsideTheReportWindow() async throws {
        let http = StatisticsHTTPStub([
            seerrPage(total: 5,
                #"{"id":5,"requestedBy":{"id":7},"createdAt":"2026-07-01T00:00:00.000Z","type":"movie","status":1}"#,
                #"{"id":4,"requestedBy":{"id":7},"createdAt":"2026-06-02T00:00:00Z","type":"tv","status":3,"seasons":[{"id":1,"seasonNumber":1},{"id":2,"seasonNumber":2}]}"#),
            seerrPage(total: 5,
                #"{"id":3,"requestedBy":{"id":7},"createdAt":"2026-01-01T00:00:00Z","type":"movie","status":1}"#,
                #"{"id":2,"requestedBy":{"id":7},"createdAt":"2026-01-01T00:15:00+03:00","type":"movie","status":2}"#)
        ])
        let service = SeerrRequestService(client: seerrClient(http))
        let start = YearRecapCalendar.date(YearRecapCalendar.ms(year: 2026))
        let cutoff = YearRecapCalendar.date(YearRecapCalendar.ms(year: 2026, month: 7))
        let result = try await service.yearRecapRequestCount(userID: 7, from: start, until: cutoff, sessionIsCurrent: { true })
        #expect(result == 2)
        #expect(http.paths == ["/api/v1/request", "/api/v1/request"])
        #expect(http.freshRequests == [true, true])
        #expect(http.queries.map { $0.first { $0.name == "skip" }?.value } == ["0", "2"])
        for query in http.queries {
            #expect(query.contains(URLQueryItem(name: "requestedBy", value: "7")))
            #expect(query.contains(URLQueryItem(name: "sort", value: "added")))
            #expect(query.contains(URLQueryItem(name: "filter", value: "all")))
        }
    }

    @Test func yearRecapSeparatesAnEmptySeerrYearFromAnUnreliableResponse() async throws {
        let valid = #"{"id":1,"requestedBy":{"id":7},"createdAt":"2026-03-01T00:00:00Z","type":"movie","status":1}"#
        let otherUser = #"{"id":1,"requestedBy":{"id":8},"createdAt":"2026-03-01T00:00:00Z","type":"movie","status":1}"#
        let noDate = #"{"id":1,"requestedBy":{"id":7},"type":"movie","status":1}"#
        let cases: [([String], Int?)] = [
            ([seerrPage(total: 0)], 0),
            ([seerrPage(total: 1, otherUser)], nil),
            ([seerrPage(total: 1, noDate)], nil),
            ([seerrPage(total: 2, valid), seerrPage(total: 2, valid)], nil),
            ([seerrPage(total: 2, valid), seerrPage(total: 1)], nil)
        ]
        for (pages, expected) in cases {
            let service = SeerrRequestService(client: seerrClient(StatisticsHTTPStub(pages)))
            let count = try await service.yearRecapRequestCount(userID: 7, from: seerrYear.start, until: seerrYear.end,
                                                                sessionIsCurrent: { true })
            #expect(count == expected)
        }
    }

    @Test func yearRecapCancelsSeerrAfterSessionChanges() async {
        for changesDuringRouteAdmission in [false, true] {
            let http = StatisticsHTTPStub([seerrPage(total: 0)])
            let client = seerrClient(http)
            let generation = client.sessionGeneration
            if changesDuringRouteAdmission {
                client.baseURL = URL(string: "http://192.168.1.10")
                client.routeHold = { current in
                    client.sessionCookie = "connect.sid=changed-fixture"
                    return try #require(current())
                }
            } else {
                http.didRespond = { _ in client.sessionCookie = "connect.sid=changed-fixture" }
            }
            let service = SeerrRequestService(client: client)
            await #expect(throws: CancellationError.self) {
                try await service.yearRecapRequestCount(userID: 7, from: seerrYear.start, until: seerrYear.end,
                                                         sessionIsCurrent: { client.sessionGeneration == generation })
            }
            #expect(http.paths.count == (changesDuringRouteAdmission ? 0 : 1))
            client.routeHold = nil
            http.didRespond = nil
        }
    }

    private var seerrYear: DateInterval {
        DateInterval(start: YearRecapCalendar.date(YearRecapCalendar.ms(year: 2026)),
                     end: YearRecapCalendar.date(YearRecapCalendar.ms(year: 2027)))
    }

    private func seerrClient(_ http: StatisticsHTTPStub) -> SeerrClient {
        let client = SeerrClient(httpClient: http)
        client.baseURL = URL(string: "https://seerr.example")
        client.sessionCookie = "connect.sid=fixture"
        return client
    }

    private func seerrPage(total: Int, _ rows: String...) -> String {
        """
        {"pageInfo":{"pages":1,"pageSize":100,"results":\(total),"page":1},"results":[\(rows.joined(separator: ","))]}
        """
    }

    private func yearRecapJSON(serverID: String, coverage: Double = 1, hasPlayback: Bool = true,
                               hasStarts: Bool = true, tracearr: String? = nil) throws -> String {
        let from = YearRecapCalendar.ms(year: 2026), end = from + 86_400_000
        let coveredMs = Int64(Double(end - from) * coverage)
        let first = coveredMs > 0 ? end - coveredMs : nil
        let last = coveredMs > 0 ? end : nil
        let views = hasStarts ? 1 : 0
        let confirmed = hasPlayback ? 1 : 0
        let history = tracearr.map { #","tracearr": "# + $0 } ?? ""
        return """
            {"serverId":"\(serverID)","year":2026,"timeZone":"UTC","rulesVersion":1,"fromUtcMs":\(from),"untilUtcMs":\(end),
             "coverage":{"coveredFromUtcMs":\(first.map(String.init) ?? "null"),"coveredUntilUtcMs":\(last.map(String.init) ?? "null")},
             "facts":{"observedViews":\(views),"sessions":\(views),"confirmedViews":\(confirmed),
                 "completedViews":0,"movies":\(confirmed),"episodes":0},
             "months":[{"month":1,"activeMs":\(confirmed * 1000),"activeDays":\(confirmed),"unknownMs":0,"coveredMs":\(coveredMs)}],
             "genres":[],"rewatch":null,"marathon":null\(history)}
            """
    }
}

@MainActor
private final class StatisticsHTTPStub: HTTPClientProtocol, @unchecked Sendable {
    let responses: [String]
    let statusCodes: [Int]
    var paths: [String] = []
    var queries: [[URLQueryItem]] = []
    var freshRequests: [Bool] = []
    var liveCommands: [Data] = []
    var sql: [String] = []
    var database: StatisticsSQLiteFixture?
    var didRespond: ((Int) -> Void)?
    var delay: Duration = .zero
    private var plainReplyIndex = 0
    init(_ responses: [String], statusCodes: [Int] = []) { self.responses = responses; self.statusCodes = statusCodes }

    func request<T: Decodable>(baseURL: URL, endpoint: APIEndpoint, headers: [String: String], responseType: T.Type) async throws -> T {
        let (data, _) = try await requestData(baseURL: baseURL, endpoint: endpoint, headers: headers)
        return try JSONDecoder().decode(responseType, from: data)
    }
    func request(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws {
        _ = try await requestData(baseURL: baseURL, endpoint: endpoint, headers: headers)
    }
    func requestData(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws -> (Data, HTTPURLResponse) {
        paths.append(endpoint.path)
        queries.append(endpoint.queryItems ?? [])
        freshRequests.append(endpoint.bypassesResponseCache)
        if endpoint.path == "/Mediaflow/v1/statistics/admin/live/command", let body = endpoint.body {
            #expect(endpoint.method == .post)
            liveCommands.append(try JSONEncoder().encode(body))
        }
        if delay > .zero { try? await Task.sleep(for: delay) }
        let data: Data
        var status = 200
        if endpoint.path == "/user_usage_stats/submit_custom_query", let database, let body = endpoint.body {
            let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(body)) as? [String: Any])
            let query = try #require(object["CustomQueryString"] as? String)
            sql.append(query)
            data = try database.query(query)
        } else {
            let index = plainReplyIndex
            plainReplyIndex += 1
            data = Data((responses.indices.contains(index) ? responses[index] : "[]").utf8)
            status = statusCodes.indices.contains(index) ? statusCodes[index] : 200
        }
        didRespond?(paths.count)
        if status == 401 { throw APIError.unauthorized(message: nil) }
        guard (200...299).contains(status) else { throw APIError.httpError(statusCode: status, data: nil) }
        return (data, try #require(HTTPURLResponse(url: baseURL, statusCode: status, httpVersion: nil, headerFields: nil)))
    }
}

@MainActor
private final class StatisticsSQLiteFixture {
    private let db: OpaquePointer
    init() throws {
        var pointer: OpaquePointer?
        guard sqlite3_open(":memory:", &pointer) == SQLITE_OK, let pointer else { throw APIError.invalidResponse }
        db = pointer
        let setup = """
            CREATE TABLE PlaybackActivity (DateCreated DATETIME NOT NULL, UserId TEXT, ItemId TEXT, ItemType TEXT,
              ItemName TEXT, PlaybackMethod TEXT, ClientName TEXT, DeviceName TEXT, PlayDuration INT);
            INSERT INTO PlaybackActivity VALUES ('2026-01-01 10:00:00','u1','m1','Movie','Movie A','DirectPlay','Web','Browser',100);
            INSERT INTO PlaybackActivity VALUES ('2026-01-01 10:00:00','u1','m1','Movie','Movie A','Transcode (v:h264 a:aac)','TV','TV',200);
            INSERT INTO PlaybackActivity VALUES ('2026-01-01 11:00:00','u2','m2','Movie','Movie B','DirectStream','Web','Browser',50);
            INSERT INTO PlaybackActivity VALUES ('2026-01-02 12:00:00','u2','m2','Movie','Movie B','na','Web','Browser',-4);
            """
        guard sqlite3_exec(db, setup, nil, nil, nil) == SQLITE_OK else { throw APIError.invalidResponse }
    }
    isolated deinit { sqlite3_close(db) }
    func query(_ sql: String) throws -> Data {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw APIError.invalidResponse }
        defer { sqlite3_finalize(statement) }
        let count = sqlite3_column_count(statement)
        let columns = (0..<count).map { String(cString: sqlite3_column_name(statement, $0)) }
        var rows: [[Any]] = []
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            rows.append((0..<count).map { index -> Any in
                switch sqlite3_column_type(statement, index) {
                case SQLITE_INTEGER: sqlite3_column_int64(statement, index)
                case SQLITE_NULL: NSNull()
                default: String(cString: sqlite3_column_text(statement, index))
                }
            })
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw APIError.invalidResponse }
        return try JSONSerialization.data(withJSONObject: ["colums": columns, "results": rows, "message": "Query executed successfully"])
    }
}
