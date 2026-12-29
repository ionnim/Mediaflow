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

    @Test func monthlyPopularityUsesOnlyVisibleRankedIDs() async throws {
        let film = String(repeating: "a", count: 32)
        let show = String(repeating: "b", count: 32)
        let missing = String(repeating: "c", count: 32)
        let ranking = #"["BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB","\#(missing)","\#(film)","\#(show)","invalid"]"#
        let items = """
        {"Items":[{"Id":"\(film)","Type":"Movie","Name":"Film"},
                  {"Id":"\(show)","Type":"Series","Name":"Show"},
                  {"Id":"\(missing)","Type":"Episode","Name":"Wrong type"}],"TotalRecordCount":3}
        """
        let key = ProfileKey(serverID: profile.serverID, userID: profile.userID)
        for isAdmin in [false, true] {
            let http = StatisticsHTTPStub([ranking, items])
            let reporting = JellyfinPlaybackReporting(client: client(http))
            let result = try await reporting.monthlyPopularTitles(for: key, isAdministrator: isAdmin) { true }
            #expect(result.map(\.id) == [show, film])
            #expect(http.paths.count == 2)
            #expect(http.paths.first == "/Mediaflow/v1/statistics/popular")
            #expect(http.queries.first?.isEmpty == true)
            #expect(http.paths.last?.hasSuffix("/Items") == true)
            #expect(http.queries.last?.first { $0.name == "Ids" }?.value == [show, missing, film].joined(separator: ","))
        }
        let empty = StatisticsHTTPStub(["[]"])
        let result = try await JellyfinPlaybackReporting(client: client(empty)).monthlyPopularTitles(for: key) { true }
        #expect(result.isEmpty && empty.paths.count == 1)
    }

    @Test func monthlyPopularityDoesNotEscalateDeniedOrMissingRequests() async {
        let key = ProfileKey(serverID: profile.serverID, userID: profile.userID)
        for (isAdmin, status) in [(false, 404), (false, 403), (false, 401), (true, 403), (true, 401)] {
            let http = StatisticsHTTPStub([""], statusCodes: [status])
            let reporting = JellyfinPlaybackReporting(client: client(http))
            do {
                _ = try await reporting.monthlyPopularTitles(for: key, isAdministrator: isAdmin) { true }
                Issue.record("Expected failure for HTTP \(status)")
            } catch let error as APIError {
                #expect(status == 404 ? error.isNotFound : error.isUnauthorized)
            } catch { Issue.record("Unexpected error \(error)") }
            #expect(http.paths == ["/Mediaflow/v1/statistics/popular"])
        }
    }

    @Test func monthlyPopularityCancelsAfterProfileChange() async {
        let key = ProfileKey(serverID: profile.serverID, userID: profile.userID)
        let http = StatisticsHTTPStub([#"["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"]"#])
        let reporting = JellyfinPlaybackReporting(client: client(http))
        do {
            _ = try await reporting.monthlyPopularTitles(for: key) { http.paths.isEmpty }
            Issue.record("The original profile was replaced")
        } catch is CancellationError {
            #expect(http.paths == ["/Mediaflow/v1/statistics/popular"])
        } catch { Issue.record("Unexpected error \(error)") }
    }

    @Test func monthlyPopularityRanksMoviesAndSeriesByWatchTime() async throws {
        let short = String(repeating: "a", count: 32)
        let long = String(repeating: "b", count: 32)
        let first = String(repeating: "c", count: 32)
        let second = String(repeating: "d", count: 32)
        let third = String(repeating: "e", count: 32)
        let seriesA = String(repeating: "1", count: 32)
        let seriesB = String(repeating: "2", count: 32)
        let report = """
        [{"label":"\(short)","count":50,"time":60},{"label":"\(long)","count":1,"time":6600},
         {"label":"\(first)","count":6,"time":35},{"label":"\(second)","count":7,"time":35},
         {"label":"\(third)","count":1,"time":90},{"label":"\(seriesA)","count":1,"time":15},
         {"label":"BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB","count":1,"time":30}]
        """
        let items = """
        {"Items":[{"Id":"\(short)","Type":"Movie","Name":"Often opened"},
          {"Id":"\(long)","Type":"Movie","Name":"Watched"},
          {"Id":"\(first)","Type":"Episode","Name":"A1","SeriesId":"\(seriesA)"},
          {"Id":"\(first)","Type":"Episode","Name":"Duplicate","SeriesId":"\(seriesA)"},
          {"Id":"\(second)","Type":"Episode","Name":"A2","SeriesId":"\(seriesA)"},
          {"Id":"\(third)","Type":"Episode","Name":"B1","SeriesId":"\(seriesB)"},
          {"Id":"\(seriesA)","Type":"Series","Name":"A"}],"TotalRecordCount":7}
        """
        let otherSeries = """
        {"Items":[{"Id":"\(seriesB)","Type":"Series","Name":"B"}],"TotalRecordCount":1}
        """
        let http = StatisticsHTTPStub(["", report, items, otherSeries], statusCodes: [404])
        let service = JellyfinPlaybackReporting(client: client(http))
        let key = ProfileKey(serverID: profile.serverID, userID: profile.userID)
        let result = try await service.monthlyPopularTitles(for: key, isAdministrator: true) { true }
        // 6630, 90, 85, 60 seconds. A duplicate episode must not promote A above B.
        #expect(result.map(\.id) == [long, seriesB, seriesA, short])
        #expect(http.paths.prefix(2) == ["/Mediaflow/v1/statistics/popular", "/user_usage_stats/ItemId/BreakdownReport"])
        #expect(http.queries.dropFirst().first == [URLQueryItem(name: "days", value: "30")])
        #expect(http.paths.count == 4)
    }

    @Test func monthlyPopularitySkipsStartsWithoutWatchTime() async throws {
        let report = """
        [{"label":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","count":70,"time":0},
         {"label":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","count":1,"time":-1},
         {"label":"unknown","count":1,"time":200}]
        """
        let http = StatisticsHTTPStub(["", report], statusCodes: [404])
        let service = JellyfinPlaybackReporting(client: client(http))
        let key = ProfileKey(serverID: profile.serverID, userID: profile.userID)
        let result = try await service.monthlyPopularTitles(for: key, isAdministrator: true) { true }
        #expect(result.isEmpty)
        #expect(http.paths.count == 2)
        #expect(FilterCache.SearchShelf.monthlyPopular.rawValue != "monthlyPopular")
        #expect(FilterCache.SearchShelf.monthlyPopular.rawValue != "monthlyWatchTime")
    }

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
        let http = StatisticsHTTPStub([admin, dashboardCapabilities, try dashboardPage(payload)])
        let model = StatisticsViewModel(service: service(http))
        model.section = .activity
        model.range.period = .all
        await model.loadSelection()
        let report = try #require(model.activityDashboard?.data)
        #expect(report.sessionTotals.observedSessions == 1 && report.sessionTotals.importedSessions == 2)
        #expect(report.sessionTotals.importedDurationMs == 120_000 && report.playback.activeStreamMs == 3000)
        #expect(http.paths == ["/Users/Me", "/Mediaflow/v1/statistics/capabilities", "/Mediaflow/v1/statistics/admin/dashboard/activity"])
        #expect(http.queries[1].contains(.init(name: "featuresOnly", value: "true")))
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
        let http = StatisticsHTTPStub([admin, dashboardCapabilities, try dashboardPage(payload("first", next: "first")),
                                       "[\(admin)]", admin, try dashboardPage(payload("second", next: nil))])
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
        let first = try #require(http.queries.indices.contains(2) ? http.queries[2] : nil)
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
        #expect(vm.sessionHistoryRows.count == 102 && vm.sessionHistoryHasMore)
        #expect(vm.displayedArchive?.query.earlier != nil && vm.displayedArchive?.cursor == nil)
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

    @Test func pluginAdminHistoryChecksRoleOncePerSelectionAndFiltersOnServer() async throws {
        let http = StatisticsHTTPStub([admin, capabilities, observedPage(administrative: true), "[\(admin)]"])
        let vm = StatisticsViewModel(service: service(http))
        vm.section = .history
        vm.historyFilters.userID = "selected-viewer"
        await vm.loadSelection()
        #expect(vm.role == .administrator && vm.report == nil && vm.failure == nil)
        #expect(vm.displayedObservedHistory?.rows.first?.userName == "Fixture viewer")
        #expect(http.paths == ["/Users/Me", "/Mediaflow/v1/statistics/capabilities",
                               "/Mediaflow/v1/statistics/admin/history/page", "/Users"])
        #expect(http.queries[2].first { $0.name == "userId" }?.value == "selected-viewer")
    }

    @Test func historyRetainsPagesOnBackAndRevalidatesOnlyTheViewerAfterBackground() async throws {
        let first = observedPage(cursor: "next", administrative: true)
        let second = observedPage(id: "second", administrative: true)
        let http = StatisticsHTTPStub([admin, capabilities, first, "[\(admin)]", admin, second, admin, admin])
        let vm = StatisticsViewModel(service: service(http))
        vm.section = .history
        await vm.followSelection()
        await vm.loadMoreSessionHistory()
        #expect(vm.sessionHistoryRows.count == 2)
        let allowed = try await vm.canReadHistory(personal: false)
        #expect(allowed)
        let before = http.paths
        await vm.followSelection()
        #expect(http.paths == before && vm.sessionHistoryRows.count == 2)
        vm.enterBackground()
        #expect(vm.requiresRevalidation)
        await vm.followSelection()
        #expect(!vm.requiresRevalidation && http.paths == before + ["/Users/Me"])
        #expect(vm.sessionHistoryRows.count == 2 && !vm.sessionHistoryHasMore)
        vm.invalidate()
        #expect(vm.displayedObservedHistory == nil && vm.users.isEmpty)
    }

    @Test func historyDoesNotRevealThePreviousPageAfterRevocation() async throws {
        for inDetail in [true, false] {
            let http = StatisticsHTTPStub([admin, capabilities, observedPage(administrative: true), "[\(admin)]",
                                           viewer, viewer, capabilities, observedPage()])
            let vm = StatisticsViewModel(service: service(http))
            vm.section = .history
            await vm.followSelection()
            #expect(vm.role == .administrator && vm.users.count == 1)
            if inDetail {
                let allowed = try await vm.canReadHistory(personal: false)
                #expect(!allowed)
            } else {
                vm.enterBackground()
                await vm.followSelection()
                #expect(vm.role == .viewer && vm.failure == nil)
            }
            #expect(vm.users.isEmpty && vm.role != .administrator)
            #expect(vm.sessionHistoryRows.allSatisfy { $0.viewer == nil })
            #expect(http.paths.filter { $0.hasSuffix("/admin/history/page") }.count == 1)
        }
    }

    @Test func historyCachesOnlyTheSameSelectionAndRefreshIsExplicit() async {
        let page = observedPage(administrative: true)
        let http = StatisticsHTTPStub([admin, capabilities, page, "[\(admin)]", admin, "[]", admin,
                                       admin, capabilities, page, admin, capabilities, page])
        let vm = StatisticsViewModel(service: service(http))
        vm.section = .history
        await vm.followSelection()
        vm.section = .live
        await vm.loadSelection()
        vm.section = .history
        await vm.followSelection()
        #expect(vm.sessionHistoryRows.count == 1 && http.paths.count == 7)
        vm.historyFilters.userID = "viewer-id"
        await vm.followSelection()
        #expect(http.queries.last?.first { $0.name == "userId" }?.value == "viewer-id")
        await vm.loadSelection()
        #expect(http.paths.filter { $0.hasSuffix("/admin/history/page") }.count == 3)
        #expect(vm.failure == nil)
    }

    @Test func sparseHistoryShowsOnlySupportedDurations() throws {
        func observation(_ fields: String) throws -> StatisticsObservedHistoryRow {
            let json = """
            {"id":"a","itemId":"item","title":"Sample","itemType":"Movie","startedAt":"2025-01-01T10:00:00Z",
             "isIncomplete":true,"activeSeconds":0,\(fields)}
            """
            return try JSONDecoder().decode(StatisticsObservedHistoryRow.self, from: Data(json.utf8))
        }
        let estimate = try observation(#""estimatedSeconds":127"#)
        let estimated = StatisticsSessionHistoryRow(estimate)
        #expect(estimate.isValid && estimated.duration == 127 && estimated.isEstimated)
        #expect(estimated.observation?.activeSeconds == 0 && estimated.elapsedSeconds == nil)
        let old = StatisticsSessionHistoryRow(try observation(#""endedAt":"2025-01-01T10:02:00Z""#))
        #expect(old.duration == nil && !old.isEstimated && old.elapsedSeconds == 120)
        let unknown = StatisticsSessionHistoryRow(try observation(#""positionTicks":13000000"#))
        #expect(unknown.duration == nil && unknown.elapsedSeconds == nil)
        let held = StatisticsSessionHistoryRow(try observation(#""observedSeconds":185,"lastReportPaused":true"#))
        #expect(held.duration == nil && held.elapsedSeconds == 185 && held.endedAt == nil)
        #expect(held.observation?.lastReportPaused == true && !held.isEstimated)
        let single = StatisticsSessionHistoryRow(try observation(#""observedSeconds":0,"lastReportPaused":true"#))
        #expect(single.duration == nil && single.elapsedSeconds == nil)
        let timed = StatisticsSessionHistoryRow(try observation(#""estimatedSeconds":32,"observedSeconds":240"#))
        #expect(timed.duration == 32 && timed.elapsedSeconds == nil && timed.isEstimated)
        let negative = try observation(#""observedSeconds":-1"#)
        #expect(!negative.isValid)
        let clipped = try observation(#""estimatedSeconds":0"#)
        #expect(clipped.isValid && !StatisticsSessionHistoryRow(clipped).isEstimated)
        let invalid = try observation(#""estimatedSeconds":-1"#)
        #expect(!invalid.isValid)
    }

    @Test func pluginHistoryNeverFallsBackAfterAnAccessError() async {
        let http = StatisticsHTTPStub([admin, capabilities, ""], statusCodes: [200, 200, 403])
        let vm = StatisticsViewModel(service: service(http))
        vm.section = .history
        await vm.loadSelection()
        #expect(vm.role == .denied && vm.failure == .access)
        #expect(vm.displayedObservedHistory == nil && vm.report == nil && vm.users.isEmpty)
        #expect(http.paths.last == "/Mediaflow/v1/statistics/admin/history/page" && http.paths.count == 3)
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
        let http = StatisticsHTTPStub([admin, "", "[\(admin)]"], statusCodes: [200, 404])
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
        let index = MobileMovieLibraryIndex(directory: directory)
        let search = MobileAssistantSearch()
        let preferences = Task<MobileMovieRecommendations.PreparedProfile, Error> {
            .init(watched: [], history: [], favoriteActors: [], extraRatings: [], reviewNotes: [],
                  modelProfile: .init(scope: target.storageScope, evidence: [], actors: [], summary: ""))
        }
        func loader(using cache: MobileMovieLibraryIndex) -> MobileAssistantSearch.Loader {
            let recommendations = MobileMovieRecommendations(profile: target, library: JellyfinLibraryService(client: client(http)), index: cache)
            return { feedback, shown, request, execution, metrics in
                try await recommendations.load(preparedProfile: preferences, engine: .local(.bonsai, nil),
                    feedback: feedback, alreadyShown: shown, execution: execution, metrics: metrics, viewingRequest: request)
            }
        }
        func selection() async throws -> JellyfinItem {
            let deadline = ContinuousClock.now + .seconds(5)
            while search.searching, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            return try #require(search.suggestion)
        }

        search.start(for: target, load: loader(using: index))
        let first = try await selection()
        #expect(search.metrics?.snapshot.catalogueFromCache == false)
        #expect(search.metrics?.snapshot.vectors == ids.count)
        #expect(search.metrics?.snapshot.encoded == 0)
        #expect(http.queries[1].contains(URLQueryItem(name: "vectors", value: "true")))
        #expect(Array(http.paths.prefix(2)) == ["/Mediaflow/v1/capabilities", "/Mediaflow/v1/index"])
        #expect(DependencyContainer.assistantDiskUsage(index.catalogueDirectory) > 0)
        let load = loader(using: MobileMovieLibraryIndex(directory: directory))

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

    @Test func assistantQueryRequiresServerSupportAndValidatesReturnedVector() async throws {
        let target = ProfileKey(serverID: profile.serverID, userID: profile.userID)
        let encoder = MobileAssistantServerIndex.modelDigest
        let legacy = StatisticsHTTPStub([assistantCapabilities])
        let unavailable = try await JellyfinLibraryService(client: client(legacy)).assistantQueryVector("актёр", for: target, matching: encoder)
        #expect(unavailable == nil)
        #expect(legacy.paths.count == 1)
        let vector = [Float(1)] + Array(repeating: Float(0), count: 1023)
        let data = vector.withUnsafeBytes { Data($0).base64EncodedString() }
        let capabilities = #"{"apiVersion":1,"features":["index","indexQuery"]}"#
        let response = #"{"vector":"\#(data)","sha256":"\#(MobileAssistantServerIndex.modelDigest)"}"#
        let http = StatisticsHTTPStub([capabilities, response])
        let reply = try await JellyfinLibraryService(client: client(http)).assistantQueryVector("лёгкий\nбоевик", for: target, matching: encoder)
        #expect(reply == vector)
        #expect(http.paths.last == "/Mediaflow/v1/index/query")
        let stale = StatisticsHTTPStub([capabilities, response])
        let mismatched = try await JellyfinLibraryService(client: client(stale))
            .assistantQueryVector("актёр", for: target, matching: MobileAssistantServerIndex.legacyDigest)
        #expect(mismatched == nil)
        let bad = StatisticsHTTPStub([capabilities, response.replacingOccurrences(of: data, with: "AAAA")])
        await #expect(throws: APIError.self) {
            _ = try await JellyfinLibraryService(client: client(bad)).assistantQueryVector("актёр", for: target, matching: encoder)
        }
    }

    private var assistantCapabilities: String { #"{"apiVersion":1,"features":["index"]}"# }

    private func assistantItem(_ id: String, played: Bool = false) -> String {
        "{\"Id\":\"\(id)\",\"Name\":\"Fixture \(id.suffix(4))\",\"Type\":\"Movie\",\"Genres\":[\"Drama\"],\"UserData\":{\"Played\":\(played)}}"
    }

    private func assistantPage(ids: [String], revision: String = "a", validation: String, unchanged: Bool = false,
                               next: String? = nil, unplayed: Set<String>? = nil) -> String {
        let rows = ids.map { id in
            let ordinal = Int(id.suffix(4), radix: 16) ?? 0
            var values = [Float](repeating: 0, count: 1024)
            values[ordinal % 1024] = ordinal / 1024 % 2 == 0 ? 1 : -1
            let vector = values.withUnsafeBytes { Data($0).base64EncodedString() }
            let played = unplayed.map { !$0.contains(id) } ?? false
            return "{\"item\":\(assistantItem(id, played: played)),\"moods\":[],\"vector\":\"\(vector)\"}"
        }.joined(separator: ",")
        let cursor = next.map { "\"\($0)\"" } ?? "null"
        return """
        {"schema":1,"moodSchema":2,"dimensions":1024,"revision":"\(revision)","serverId":"fixture-server",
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

    @Test func activityClientThresholdKeepsSmallServersReadable() {
        let list = [121, 100, 99, 7].map { GenreCount(name: String($0), count: $0) }
        let mixed = StatisticsClientGroups(list, sessions: \.count)
        #expect(mixed.primary.map(\.count) == [121, 100])
        #expect(mixed.remaining.map(\.count) == [99, 7])
        let small = StatisticsClientGroups(Array(list.suffix(2)), sessions: \.count)
        #expect(small.primary.map(\.count) == [99, 7])
        #expect(small.remaining.isEmpty)
        let large = StatisticsClientGroups(Array(list.prefix(2)), sessions: \.count)
        #expect(large.remaining.isEmpty)
        let empty = StatisticsClientGroups([GenreCount](), sessions: \.count)
        #expect(empty.primary.isEmpty && empty.remaining.isEmpty)
    }

    @Test func historyDetailsRecheckTheRoleAndNeverIssuePlaybackCommands() async throws {
        let http = StatisticsHTTPStub([admin, viewer, viewer])
        let model = StatisticsViewModel(service: service(http))
        let initial = try await model.canReadHistory(personal: false)
        let revoked = try await model.canReadHistory(personal: false)
        let personal = try await model.canReadHistory(personal: true)
        #expect(initial && !revoked && personal)
        #expect(http.paths == Array(repeating: "/Users/Me", count: 3))
    }

    @Test func pastSessionDetailsPreserveEvidenceAndDoNotInferProgress() throws {
        let json = """
        {"id":"42","itemId":"item","title":"Film","itemType":"Movie","userName":"Viewer",
         "startedAt":"2025-02-14T11:00:00Z","endedAt":"2025-02-14T11:09:00Z","isIncomplete":true,
         "activeSeconds":24,"positionTicks":600000000,"runtimeTicks":1200000000,"pausedSeconds":7,
         "client":"Browser","playMethod":"DirectStream","audioCodec":"aac","videoCodec":"h264","bitrate":3400000}
        """
        let data = try JSONDecoder().decode(StatisticsObservedHistoryRow.self, from: Data(json.utf8))
        let row = StatisticsSessionHistoryRow(data)
        #expect(row.observation == data)
        #expect(row.duration == 24 && row.progress == 0.5)
        #expect(row.method == .directStream && row.isIncomplete)
        let card = StatisticsHistorySelection(row: row, item: nil, poster: nil, personal: false)
        #expect(card.viewer == "Viewer" && card.title == "Film")
        #expect(StatisticsHistorySelection(row: row, item: nil, poster: nil, personal: true).viewer == nil)
        let legacy = StatisticsHistoryRow(id: 1, serverDate: "2025-02-14 11:00", userID: "u", itemID: "item",
            itemType: "Movie", title: "Movie", client: "Web", device: "Browser", rawMethod: "DirectPlay", duration: 888)
        let playback = StatisticsSessionHistoryRow(legacy, viewer: "Viewer")
        #expect(playback.startedLabel == legacy.serverDate && playback.duration == 888)
        #expect(playback.progress == nil && playback.observation == nil)
    }

    @Test func sessionPostersUseOnlyRequestedItemsVisibleToTheCurrentProfile() async throws {
        let movie = "00000000000000000000000000000001"
        let episode = "00000000000000000000000000000002"
        let unavailable = "00000000000000000000000000000003"
        let series = "00000000000000000000000000000004"
        let unsolicited = "00000000000000000000000000000005"
        let items = """
        {"Items":[{"Id":"\(movie)","Name":"Film","Type":"Movie","ProductionYear":2017,"ImageTags":{"Primary":"movie"}},
                  {"Id":"\(episode)","Name":"Episode","Type":"Episode","SeriesId":"\(series)",
                   "SeriesName":"Series","ParentIndexNumber":2,"IndexNumber":9,
                   "SeriesPrimaryImageTag":"series","ImageTags":{"Primary":"still"}},
                  {"Id":"\(unsolicited)","Name":"Unexpected","Type":"Movie","ImageTags":{"Primary":"other"}}],
         "TotalRecordCount":3}
        """
        let http = StatisticsHTTPStub([items])
        let artwork = try await service(http).sessionArtwork(itemIDs: [
            "00000000-0000-0000-0000-000000000001", movie, episode, unavailable, "unexpected/id"
        ])

        #expect(http.paths == ["/Users/fixture-viewer/Items"])
        #expect(http.queries[0].contains(.init(name: "Ids", value: [movie, episode, unavailable].joined(separator: ","))))
        #expect(http.queries[0].contains(.init(name: "EnableUserData", value: "false")))
        #expect(artwork[movie]?.subtitle == "2017")
        #expect(artwork[episode]?.title == "Series")
        #expect(artwork[episode]?.subtitle == "S02E09 · Episode")
        #expect(artwork[unavailable] == nil && artwork[unsolicited] == nil)
        let posters = artwork.compactMapValues(\.poster)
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
            try await statistics.sessionArtwork(itemIDs: ["00000000000000000000000000000001"])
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

    @Test func liveBitratesOnlyMatchThePlayingEditionOrTranscode() async throws {
        let id = String(repeating: "a", count: 32)
        let sessions = """
        [{"Id":"chosen","NowPlayingItem":{"Id":"\(id)"},"PlayState":{"PlayMethod":"DirectPlay","MediaSourceId":"second"}},
         {"Id":"ambiguous","NowPlayingItem":{"Id":"\(id)"},"PlayState":{"PlayMethod":"DirectStream"}},
         {"Id":"wrong","NowPlayingItem":{"Id":"\(id)"},"PlayState":{"PlayMethod":"DirectPlay","MediaSourceId":"missing"}},
         {"Id":"trans","UserId":"viewer","NowPlayingItem":{"Id":"\(id)"},"PlayState":{"PlayMethod":"Transcode"}},
         {"Id":"unknown","UserId":"viewer","NowPlayingItem":{"Id":"\(id)"},"PlayState":{"PlayMethod":"Transcode"}}]
        """
        let items = """
        {"TotalRecordCount":1,"Items":[{"Id":"\(id)","Name":"Title","Type":"Movie",
         "MediaSources":[{"Id":"first","Bitrate":5000000},{"Id":"second","Bitrate":8000000}]}]}
        """
        let observation = """
        {"target":{"sessionId":"trans","userId":"viewer","itemId":"\(id)"},
         "observation":{"id":1,"observedSinceUtcMs":1,"playbackMethod":"Transcode",
                        "bitrateSource":"transcodeAdvertised","advertisedBitrate":3000000},
         "canControlPlayback":false,"canDisplayMessage":false}
        """
        let http = StatisticsHTTPStub([admin, sessions, items, observation, observation])
        let service = service(http)
        let user = try await service.viewer()
        let streams = try await service.liveStreams(for: user)
        let rates = try await service.missingLiveBitrates(for: streams, viewer: user)
        #expect(rates == ["chosen": 8_000_000, "trans": 3_000_000])
        #expect(http.queries.filter { $0.contains(URLQueryItem(name: "Ids", value: id)) }.count == 1)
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

    private var mapTarget: String {
        #"{"sessionId":"fixture-session","userId":"fixture-viewer","itemId":"fixture-item","playlistItemId":"queue-item","mediaSourceId":"fixture-source"}"#
    }

    private var mapArea: String {
        #""state":"region","region":"Example","latitude":48.1,"longitude":11.9,"radiusKm":38"#
    }

    private func liveMapJSON(target: String? = nil, area: String? = nil) -> String {
        """
        {"linked":true,"serverId":"fixture-server","lookup":"localDatabase",
         "groups":[{\(area ?? mapArea),"streams":1,"viewers":1,"targets":[\(target ?? mapTarget)]}]}
        """
    }

    @Test func mapOpensOnlyTheMatchedSessionAndRefreshesTheAreaInDetails() async throws {
        let detail = liveDetailAccess.replacingOccurrences(of: #""observation":"#, with: "\"area\":{\(mapArea)},\"observation\":")
        let http = StatisticsHTTPStub([admin, liveDetailSessions, liveMapJSON(), admin, liveDetailSessions, detail])
        let model = StatisticsViewModel(service: service(http))
        await model.loadSelection()
        let map = try #require(model.liveMap)
        #expect(map.status == .ready && map.linked)
        let group = try #require(map.groups.first)
        #expect(group.area.radiusKm == 38 && group.area.point?.latitude == 48.1)
        #expect(group.sessions.first?.target == liveDetailTarget)
        #expect(http.paths == ["/Users/Me", "/Sessions", "/Mediaflow/v1/statistics/admin/map"])
        #expect(http.queries[2] == [URLQueryItem(name: "includeTargets", value: "true")])
        #expect(http.freshRequests.allSatisfy { $0 })
        let target = try #require(group.sessions.first?.target)
        let session = try #require(try await model.liveSession(target))
        #expect(session.access?.area == group.area)
        #expect(session.access?.canControlPlayback == true)
        model.invalidate()
        #expect(model.streams == nil && model.liveMap == nil)
    }

    @Test(arguments: ["fixture-session", "fixture-item", "fixture-viewer", "queue-item", "fixture-source"])
    func changedPlaybackNeverAcquiresAnotherSessionsLocation(part: String) async {
        let changed = mapTarget.replacingOccurrences(of: part, with: "changed")
        let http = StatisticsHTTPStub([admin, liveDetailSessions, liveMapJSON(target: changed)])
        let model = StatisticsViewModel(service: service(http))
        await model.loadSelection()
        #expect(model.liveMap?.areas.isEmpty == true)
        #expect(model.liveMap?.groups.map(\.id) == [.missing])
        #expect(model.streams?.count == 1)
    }

    @Test func liveLocationOmitsOnlyTheTrailingDistrictFromDisplay() {
        for (region, expected) in [
            ("Example (North District), XX", "Example, XX"),
            ("Пример (Центральный район)", "Пример"),
            ("Example, XX", "Example, XX"),
            ("Example (West) Bay, XX", "Example (West) Bay, XX"),
            ("(Island), XX", "(Island), XX")
        ] {
            let area = StatisticsGeoArea(state: "region", region: region, latitude: 48.1, longitude: 11.9,
                                         radiusKm: nil, provider: "dbip")
            #expect(area.title == expected)
            #expect(area.region == region)
            #expect(area.point == .init(latitude: 48.1, longitude: 11.9))
        }
    }

    @Test func globeProjectsOnlyVisibleViewersAndZoomsBackToTheirCoordinates() throws {
        let size = CGSize(width: 400, height: 800)
        let center = StatisticsGeoArea.Point(latitude: 45, longitude: 170)
        let projection = StatisticsGlobeProjection(center: center, size: size)
        #expect(projection.position(.init(latitude: -45, longitude: -10)) == nil)
        #expect(projection.location(at: CGPoint(x: 0, y: 0)) == nil)
        for point in [center, .init(latitude: 50, longitude: -170), .init(latitude: 82, longitude: 92)] {
            let pixel = try #require(projection.position(point))
            let restored = try #require(projection.location(at: pixel))
            #expect(abs(restored.latitude - point.latitude) < 0.00001)
            #expect(abs(restored.longitude - point.longitude) < 0.00001)
        }
        let rotated = projection.rotated(by: CGSize(width: -projection.radius * .pi, height: 0))
        #expect(abs(rotated.longitude + 10) < 0.00001)
        let opposite = StatisticsGlobeProjection(center: .init(latitude: 0, longitude: rotated.longitude), size: size)
        #expect(opposite.position(center) == nil)
        #expect(opposite.position(.init(latitude: -45, longitude: -10)) != nil)
    }

    @Test func globeZoomIsReversibleAndKeepsTheCenterFixed() throws {
        typealias Zoom = StatisticsWorldZoom
        let center = StatisticsGeoArea.Point(latitude: 48, longitude: 179)
        #expect(Zoom.progress(span: 0) == 0)
        #expect(Zoom.progress(span: 1) == 1)
        for size in [CGSize(width: 390, height: 780), CGSize(width: 1200, height: 820)] {
            let globe = StatisticsGlobeProjection(center: center, size: size)
            #expect(globe.progress(magnification: 0.9) == 1)
            #expect(globe.progress(magnification: 100) == 0)
            var previous = Double.infinity
            for step in 0...100 {
                let span = Zoom.mapSpan + (Zoom.globeSpan - Zoom.mapSpan) * Double(step) / 100
                let t = Zoom.progress(span: span)
                let projection = StatisticsGlobeProjection(center: center, size: size, progress: t)
                let magnification = projection.radius / globe.radius
                #expect(abs(t - globe.progress(magnification: magnification)) < 1e-8)
                let pixel = try #require(projection.position(center))
                #expect(abs(pixel.x - size.width / 2) < 1e-8)
                #expect(abs(pixel.y - size.height / 2) < 1e-8)
                #expect(projection.radius < previous)
                previous = projection.radius
            }
        }
    }

    @Test func globeZoomTakesTheShortRouteAcrossTheDateLine() throws {
        let start = StatisticsGeoArea.Point(latitude: 15, longitude: 179)
        let end = StatisticsGeoArea.Point(latitude: 25, longitude: -179)
        #expect(StatisticsWorldZoom.focus(from: start, to: end, progress: 1) == start)
        #expect(StatisticsWorldZoom.focus(from: start, to: end, progress: 0.5) == .init(latitude: 20, longitude: -180))
        #expect(StatisticsWorldZoom.focus(from: start, to: end, progress: 0) == end)
        let map = StatisticsGlobeProjection(center: start, size: CGSize(width: 400, height: 800), progress: 0)
        let viewer = try #require(map.position(.init(latitude: 15, longitude: -179)))
        #expect(abs(viewer.x - 200 - 800 / StatisticsWorldZoom.mapSpan * 2 / 360) < 1e-8)
        #expect(abs(viewer.y - 400) < 1e-8)
    }

    @Test func dbipCityOpensWithoutInventingAnAccuracyRadius() async throws {
        let city = mapArea.replacingOccurrences(of: #""radiusKm":38"#, with: #""radiusKm":null,"provider":"dbip""#)
        let detail = liveDetailAccess.replacingOccurrences(of: #""observation":"#, with: "\"area\":{\(city)},\"observation\":")
        let model = StatisticsViewModel(service: service(StatisticsHTTPStub([admin, liveDetailSessions,
            liveMapJSON(area: city), admin, liveDetailSessions, detail])))
        await model.loadSelection()
        let group = try #require(model.liveMap?.groups.first)
        #expect(group.area.provider == "dbip" && group.area.radiusKm == nil && group.area.point?.latitude == 48.1)
        let target = try #require(group.sessions.first?.target)
        let session = try #require(try await model.liveSession(target))
        #expect(session.access?.area == group.area)
        let missingProvider = city.replacingOccurrences(of: "dbip", with: "unverified")
        #expect(try JSONDecoder().decode(StatisticsGeoArea.self, from: Data("{\(missingProvider)}".utf8)).point == nil)
    }

    @Test func sharedPointCombinesSessionsAndCountsDistinctViewers() async throws {
        let source = String(liveDetailSessions.dropFirst().dropLast())
        let second = source.replacingOccurrences(of: "fixture-session", with: "second")
        let other = second.replacingOccurrences(of: "second", with: "third").replacingOccurrences(of: "fixture-viewer", with: "other")
        let secondTarget = mapTarget.replacingOccurrences(of: "fixture-session", with: "second")
        let thirdTarget = secondTarget.replacingOccurrences(of: "second", with: "third").replacingOccurrences(of: "fixture-viewer", with: "other")
        let otherRadius = mapArea.replacingOccurrences(of: "38", with: "75")
        let report = """
        {"serverId":"fixture-server","linked":true,"lookup":"localDatabase","groups":[
        {\(mapArea),"streams":2,"viewers":1,"targets":[\(secondTarget),\(mapTarget)]},
        {\(otherRadius),"streams":1,"viewers":1,"targets":[\(thirdTarget)]}]}
        """
        let http = StatisticsHTTPStub([admin, "[\(source),\(second),\(other)]", report])
        let model = StatisticsViewModel(service: service(http))
        await model.loadSelection()
        let map = try #require(model.liveMap)
        #expect(map.groups.count == 1)
        let group = try #require(map.groups.first)
        #expect(group.sessions.count == 3 && group.count == 3 && group.viewerCount == 2)
        #expect(group.area.radiusKm == 75 && map.areas["fixture-session"]?.radiusKm == 38)
        let pin = try #require(group.pin)
        #expect(pin.viewers.count == 2 && pin.streamCount == 3)
        let first = StatisticsLiveMap.ViewerChoice(point: pin.point, viewerID: "fixture-viewer")
        #expect(Set(map.sessions(for: first).map(\.id)) == ["fixture-session", "second"])
        #expect(map.sessions(for: .init(point: pin.point, viewerID: "other")).map(\.id) == ["third"])
        #expect(map.sessions(for: .init(point: pin.point, viewerID: "absent")).isEmpty)
        var reordered = group
        reordered.sessions.reverse()
        #expect(reordered.pin == pin)
    }

    @Test func largePointKeepsEveryViewerSelectableEvenWithMatchingNames() async throws {
        let source = String(liveDetailSessions.dropFirst().dropLast())
        let users = ["a-b", "ab", "AB", "d", "e", "f", "g", "h"]
        func payload(_ template: String) -> String {
            users.enumerated().map { index, user in
                template.replacingOccurrences(of: "fixture-session", with: "s\(index)")
                    .replacingOccurrences(of: "fixture-viewer", with: user)
            }.joined(separator: ",")
        }
        let report = """
        {"serverId":"fixture-server","linked":true,"lookup":"localDatabase","groups":[
        {\(mapArea),"streams":8,"viewers":8,"targets":[\(payload(mapTarget))]}]}
        """
        let http = StatisticsHTTPStub([admin, "[\(payload(source))]", report])
        let model = StatisticsViewModel(service: service(http))
        await model.loadSelection()
        let map = try #require(model.liveMap)
        let pin = try #require(map.pins.first)
        #expect(Set(pin.viewers.map(\.id)) == Set(users))
        for (index, user) in users.enumerated() {
            #expect(map.sessions(for: .init(point: pin.point, viewerID: user)).map(\.id) == ["s\(index)"])
        }
    }

    @Test func pausedPlaybackKeepsItsReportedPointAndDistinctPointsCanShareACity() async throws {
        let paused = String(liveDetailSessions.dropFirst().dropLast())
            .replacingOccurrences(of: #""PlayState":{"#, with: #""LastPlaybackCheckIn":"2020-01-01T00:00:00Z","PlayState":{"IsPaused":true,"#)
        func second(_ input: String) -> String {
            input.replacingOccurrences(of: "fixture-session", with: "second-session")
                .replacingOccurrences(of: "fixture-viewer", with: "second-viewer")
        }
        let nearby = mapArea.replacingOccurrences(of: "48.1", with: "48.2")
        let report = """
        {"serverId":"fixture-server","linked":true,"lookup":"localDatabase","groups":[
        {\(mapArea),"streams":1,"viewers":1,"targets":[\(mapTarget)]},
        {\(nearby),"streams":1,"viewers":1,"targets":[\(second(mapTarget))]}]}
        """
        let http = StatisticsHTTPStub([admin, "[\(paused),\(second(paused))]", report])
        let model = StatisticsViewModel(service: service(http))
        await model.loadSelection()
        let map = try #require(model.liveMap)
        #expect(map.groups.allSatisfy { $0.sessions.first?.paused == true })
        #expect(map.pins.map(\.title) == ["Example", "Example"])
        #expect(map.pins.map(\.point.latitude) == [48.1, 48.2])
        #expect(map.pins.map(\.viewers.count) == [1, 1])
        let pin = try #require(map.pins.first)
        #expect(map.sessions(for: .init(point: pin.point, viewerID: "second-viewer")).isEmpty)
    }

    @Test func mapUpdatesProgressWithoutChangingItsPinsOrDroppingThePreviousPlaybackMidRefresh() async throws {
        let next = liveDetailSessions.replacingOccurrences(of: "400000000", with: "600000000")
        let changed = next.replacingOccurrences(of: "queue-item", with: "new-item")
        let report = liveMapJSON(target: mapTarget.replacingOccurrences(of: "queue-item", with: "new-item"))
        let http = StatisticsHTTPStub([admin, liveDetailSessions, liveMapJSON(), admin, next, liveMapJSON(),
                                       admin, changed, report, admin, "[]"])
        let model = StatisticsViewModel(service: service(http))
        await model.loadSelection()
        let original = try #require(model.liveMap?.pins.first)
        let viewer = try #require(original.viewers.first)
        let choice = StatisticsLiveMap.ViewerChoice(point: original.point, viewerID: viewer.id)
        await model.loadSelection()
        #expect(model.liveMap?.pins == [original])
        #expect(model.liveMap?.groups.first?.sessions.first?.progress == 0.6)
        var previousPairVisible = false
        http.didRespond = { count in
            if count == 9 {
                previousPairVisible = model.liveMap?.pins == [original]
                    && model.streams?.first?.target.playlistItemId == "queue-item"
            }
        }
        await model.loadSelection()
        http.didRespond = nil
        #expect(previousPairVisible)
        #expect(model.liveMap?.pins == [original])
        #expect(model.liveMap?.groups.first?.sessions.first?.target.playlistItemId == "new-item")
        #expect(model.liveMap?.sessions(for: choice).first?.target.playlistItemId == "new-item")
        await model.loadSelection()
        #expect(model.liveMap == nil && model.streams?.isEmpty == true)
    }

    @Test func mapAvatarsUseTheVerifiedServerAndOnlyTheMatchedUser() async throws {
        let user = "00000000000000000000000000000001"
        let tag = "00000000000000000000000000000002"
        let sessions = liveDetailSessions.replacingOccurrences(of: "fixture-viewer", with: user)
            .replacingOccurrences(of: #""DeviceType":"#, with: #""UserName":"Viewer","UserPrimaryImageTag":"\#(tag)","DeviceType":"#)
        let report = liveMapJSON(target: mapTarget.replacingOccurrences(of: "fixture-viewer", with: user))
        let http = StatisticsHTTPStub([admin, sessions, report, admin, sessions, liveMapJSON()])
        let model = StatisticsViewModel(service: service(http))
        await model.loadSelection()
        let pin = try #require(model.liveMap?.pins.first)
        let viewer = try #require(pin.viewers.first)
        let avatar = try #require(viewer.avatarURL)
        #expect(viewer.name == "Viewer" && avatar.host == "statistics.example.invalid")
        #expect(avatar.path == "/Users/\(user)/Images/Primary" && avatar.query?.contains(tag) == true)
        #expect(!avatar.absoluteString.contains("fixture-token"))
        #expect(http.paths.count == 3)
        await model.loadSelection()
        #expect(model.liveMap?.pins.isEmpty == true)
        #expect(model.liveMap?.groups.first?.id == .missing)
        #expect(model.liveMap?.sessions(for: .init(point: pin.point, viewerID: viewer.id)).isEmpty == true)
    }

    @Test func mapErrorsAndOlderServersDoNotDisableSessionCards() async throws {
        let legacy = """
        {"lookup":"localDatabase","groups":[{\(mapArea),"streams":1,"viewers":1}]}
        """
        let invalid = liveMapJSON(area: mapArea.replacingOccurrences(of: "48.1", with: "91"))
        for (code, response, state) in [(200, legacy, StatisticsLiveMap.Status.ready),
                                        (200, invalid, .failed), (404, "", .needsPlugin), (500, "", .failed)] {
            let http = StatisticsHTTPStub([admin, liveDetailSessions, response], statusCodes: [200, 200, code])
            let model = StatisticsViewModel(service: service(http))
            await model.loadSelection()
            #expect(model.role == .administrator && model.failure == nil && model.streams?.count == 1)
            let map = try #require(model.liveMap)
            #expect(map.status == state && !map.linked && map.areas.isEmpty)
            #expect(map.groups.allSatisfy { $0.sessions.isEmpty })
        }
    }

    @Test(arguments: ["vpn", "local", "unknown"])
    func unlocatedSessionsKeepTheirViewerButHaveNoPin(state: String) async throws {
        let area = #""state":"\#(state)","latitude":48.1,"longitude":11.9,"radiusKm":38"#
        let http = StatisticsHTTPStub([admin, liveDetailSessions, liveMapJSON(area: area)])
        let model = StatisticsViewModel(service: service(http))
        await model.loadSelection()
        let group = try #require(model.liveMap?.groups.first)
        #expect(group.area.state == state && group.area.point == nil && group.sessions.first?.target == liveDetailTarget)
    }

    @Test func mapRejectsOtherServersRevokedRolesAndSupersededReplies() async {
        let foreign = liveMapJSON().replacingOccurrences(of: "fixture-server", with: "other")
        for (code, response) in [(200, foreign), (401, ""), (403, "")] {
            let http = StatisticsHTTPStub([admin, liveDetailSessions, response], statusCodes: [200, 200, code])
            let model = StatisticsViewModel(service: service(http))
            await model.loadSelection()
            #expect(model.role == .denied && model.liveMap == nil && model.streams == nil)
        }
        let http = StatisticsHTTPStub([admin, liveDetailSessions, liveMapJSON()])
        var current = true
        let bound = JellyfinStatisticsService(client: client(http), profile: profile) { current }
        let model = StatisticsViewModel(service: bound)
        http.didRespond = { count in
            if count == 3 { current = false; model.invalidate() }
        }
        await model.loadSelection()
        #expect(model.liveMap == nil && model.streams == nil && model.role == .checking)
        let ordinary = StatisticsHTTPStub([viewer, ""], statusCodes: [200, 404])
        let personal = StatisticsViewModel(service: service(ordinary))
        await personal.loadSelection()
        #expect(personal.role == .viewer && personal.liveMap == nil)
        #expect(!ordinary.paths.contains { $0.contains("/admin/") })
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

    @Test func remuxKeepsBothTracksUnlessJellyfinReportsAConversion() async throws {
        let session = liveDetailSessions.replacingOccurrences(of: "\"Transcode\"", with: "\"DirectStream\"")
            .replacingOccurrences(of: "\"TranscodingInfo\"", with: "\"Ignored\"")
            .replacingOccurrences(of: "\"MediaStreams\"", with: "\"Container\":\"mkv\",\"MediaStreams\"")
        let http = StatisticsHTTPStub([admin, session, liveDetailAccess])
        let detail = try #require(try await service(http).liveSession(liveDetailTarget))
        let media = detail.stream.media
        #expect(media.sourceVideo != nil && media.outputVideo == media.sourceVideo)
        #expect(media.sourceAudio?.language == "rus" && media.outputAudio == media.sourceAudio)
        #expect(media.sourceContainer == "mkv" && media.outputContainer == nil)
        let mix = session.replacingOccurrences(of: "\"Ignored\":", with: """
          "TranscodingInfo":{"IsAudioDirect":false,"AudioCodec":"aac"},"Ignored":
          """)
        let other = StatisticsHTTPStub([admin, mix, liveDetailAccess])
        let changed = try #require(try await service(other).liveSession(liveDetailTarget))
        #expect(changed.stream.media.outputVideo == media.sourceVideo)
        #expect(changed.stream.media.outputAudio?.codec == "aac")
        #expect(changed.stream.media.outputAudio?.sampleRate == nil)
    }

    @Test func liveOutputUsesTheMatchedSampleAndNeverUsesEncoderSpeedAsFPS() async throws {
        let sessions = liveDetailSessions.replacingOccurrences(of: "\"VideoCodec\"", with: "\"Framerate\":180,\"VideoCodec\"")
        let access = liveDetailAccess.replacingOccurrences(of: "\"observation\":{", with: """
          "sourceContainer":"mkv","sample":{"container":"ts","video":{"codec":"h264","framesPerSecond":25,
          "profile":"High","range":"SDR","bitDepth":8,"colorSpace":"bt709","bitrate":2400000}},
          "observation":{"playbackMethod":"Transcode",
          """)
        let http = StatisticsHTTPStub([admin, sessions, access])
        let detail = try #require(try await service(http).liveSession(liveDetailTarget))
        let media = detail.stream.media
        #expect(media.sourceContainer == "mkv" && media.outputContainer == "ts")
        #expect(media.sourceVideo?.framesPerSecond == 24 && media.outputVideo?.framesPerSecond == 25)
        #expect(media.outputVideo?.height == 1080 && media.outputVideo?.range == "SDR")
        #expect(media.outputVideo?.profile == "High" && media.outputVideo?.colorSpace == "bt709")
        #expect(media.outputVideo?.bitrate == 2_400_000 && media.outputVideo?.sampledBitrate == true)
        #expect(http.queries.last?.contains(.init(name: "inspectStream", value: "true")) == true)
        let stale = StatisticsHTTPStub([admin, sessions, access.replacingOccurrences(of: "Transcode", with: "DirectPlay")])
        let updated = try #require(try await service(stale).liveSession(liveDetailTarget))
        #expect(updated.stream.media.outputVideo?.framesPerSecond == nil)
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
        let http = StatisticsHTTPStub([admin, "", libraryRoot, "", admin, admin, sessionJSON],
                                     statusCodes: [200, 404, 200, status, 200, 200, 200])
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
        let http = StatisticsHTTPStub([admin, "", libraryRoot, libraryPage, viewer],
                                     statusCodes: [200, 404, 200, 200, 200])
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

    @Test func trafficSortsEstimatesMeasurementsAndNamesWithGapsLast() throws {
        let json = #"[{"userId":"a","name":"Beta","estimatedBytes":10,"tracearrEstimatedBytes":30,"measuredBytes":1},{"userId":"b","name":"Alpha","estimatedBytes":20,"measuredBytes":12},{"userId":"c","name":"Gamma"}]"#
        let rows = try JSONDecoder().decode([StatisticsTrafficSample].self, from: Data(json.utf8))
        func ids(_ sort: StatisticsTrafficSort, ascending: Bool = false) -> [String] {
            sort.sorted(rows, ascending: ascending) { $0.name ?? "" }.map(\.id)
        }
        #expect(ids(.estimate) == ["a", "b", "c"])
        #expect(ids(.measured) == ["b", "a", "c"])
        #expect(ids(.measured, ascending: true) == ["a", "b", "c"])
        #expect(ids(.name, ascending: true) == ["b", "a", "c"])
        #expect(ids(.name) == ["c", "a", "b"])
    }

    @Test func downloadGroupsRespectViewerDeviceTimeAndUnknownDelivery() {
        func event(_ id: Int, _ minute: Int, viewer: String? = "p", item: String? = "film", device: String? = "A") -> StatisticsDownloadEvent {
            .init(id: id, name: nil, shortOverview: nil, type: "UserDownloadingContent",
                  date: String(format: "2026-03-01T10:%02d:00Z", minute),
                  userID: viewer, itemID: item, requestCount: id < 0 ? 2 : nil, deliveredBytes: id < 0 ? 500 : nil, device: device)
        }
        let groups = StatisticsDownloadGroup.grouped([
            event(8, 40), event(-8, 40), event(7, 37, viewer: "q"), event(6, 34, item: "FILM"),
            event(5, 23), event(4, 22, device: "B"), event(3, 21, item: nil), event(2, 20, item: nil),
            event(1, 19, viewer: nil), event(0, 18, viewer: nil)
        ])
        #expect(groups.count == 8)
        #expect(groups.first?.requests == 3)
        #expect(groups.first?.events.map(\.id) == [-8, 6])
        #expect(groups.first?.deliveredBytes == nil)
        #expect(StatisticsDownloadGroup.grouped([event(-2, 2), event(-1, 1)]).first?.deliveredBytes == 1000)
    }

    @Test func missingImageTagCanStillUseAnAuthorizedMovieOrSeriesPoster() async throws {
        let movie = String(repeating: "1", count: 32), series = String(repeating: "2", count: 32)
        let episode = String(repeating: "3", count: 32)
        let http = StatisticsHTTPStub(["""
        {"Items":[{"Id":"\(movie)","Name":"Title","Type":"Movie"},
        {"Id":"\(episode)","Name":"Pilot","Type":"Episode","SeriesId":"\(series)"}],"TotalRecordCount":2}
        """])
        let artwork = try await service(http).sessionArtwork(itemIDs: [movie, episode])
        #expect(artwork[movie]?.poster?.path == "/Items/\(movie)/Images/Primary")
        #expect(artwork[episode]?.poster?.path == "/Items/\(series)/Images/Primary")
    }

    @Test func audioLibrariesAndPlaybackAreExcludedWithoutLosingFilmSoundtracks() async throws {
        let track = JellyfinItem(id: "track", name: "Track", type: .audio)
        let album = try JSONDecoder().decode(JellyfinItem.self, from: Data(
            #"{"Id":"album","Name":"Record","Type":"MusicAlbum"}"#.utf8))
        let film = try item(id: "film", sources: #"[{"Id":"f","MediaStreams":[{"Index":0,"Type":"Audio","Codec":"aac"}]}]"#)
        var scan = StatisticsLibraryAccumulator()
        scan.add(folder: .init(name: "Audio", itemID: "one", collectionType: "music"), items: [album], total: 1, complete: true)
        scan.add(folder: .init(name: "Mixed", itemID: "two", collectionType: nil), items: [track, album, film], total: 3, complete: true)
        let result = scan.snapshot()
        #expect(result.libraries.map(\.id) == ["two"] && result.logicalItems == 1)
        #expect(result.libraries.first?.totalItems == 1 && result.audioCodecs.first?.name == "AAC")
        let http = StatisticsHTTPStub([admin, sessionJSON.replacingOccurrences(of: #""Name":"Fixture movie""#, with: #""Type":"Audio""#)])
        let streams = try await service(http).liveStreams()
        #expect(streams.isEmpty)
        let history = StatisticsHTTPStub([viewer, capabilities, observedPage().replacingOccurrences(of: "Movie", with: "Audio")])
        let model = StatisticsViewModel(service: service(history))
        await model.loadSelection()
        #expect(model.sessionHistoryRows.isEmpty && model.failure == nil)
    }

    private var coverageCapabilities: String {
        dashboardCapabilities.replacingOccurrences(of: "dashboardHistory", with: "serverLibraryCoverage\",\"libraryCoverage")
    }

    private var coverageResponse: String {
        #"{"status":"available","progressSource":"jellyfinCurrentUserData","capturedUtcMs":1000,"capped":false,"coverage":[{"kind":"Movie","denominator":5,"completed":3,"inProgress":1,"notStarted":1,"unknown":0},{"kind":"Series","denominator":2,"completed":1,"inProgress":0,"notStarted":0,"unknown":1}]}"#
    }

    @Test func pluginCoverageChecksRoleSourceAndBreakdown() async throws {
        let ordinary = StatisticsHTTPStub([viewer, viewer])
        await #expect(throws: StatisticsServiceError.self) { try await service(ordinary).libraryCoverage(admin: true) }
        await #expect(throws: StatisticsServiceError.self) { try await service(ordinary).viewerCoverage() }
        #expect(ordinary.paths == ["/Users/Me", "/Users/Me"])
        let adminReport = coverageResponse.replacingOccurrences(of: "jellyfinCurrentUserData", with: "jellyfinEnabledProfiles")
        let http = StatisticsHTTPStub([admin, coverageCapabilities, adminReport])
        let report = try await service(http).libraryCoverage(admin: true)
        #expect(http.paths.last == "/Mediaflow/v1/statistics/admin/library/coverage")
        #expect(report?.coverage?.first?.counts.total == 5 && report?.coverage?.last?.counts.unknown == 1)
        let invalid = coverageResponse.replacingOccurrences(of: #""completed":3"#, with: #""completed":6"#)
        for response in [invalid, adminReport] {
            let client = StatisticsHTTPStub([coverageCapabilities, response])
            await #expect(throws: StatisticsServiceError.self) { try await service(client).libraryCoverage(admin: false) }
            #expect(client.paths.last == "/Mediaflow/v1/statistics/self/library/coverage")
        }
        let pending = StatisticsHTTPStub([coverageCapabilities, #"{"status":"noDetailedSnapshot"}"#])
        let missing = try await service(pending).libraryCoverage(admin: false)
        #expect(missing == nil)
    }

    @Test func viewerCoverageUsesOnlyCountsAndRechecksTheAdministrator() async throws {
        let disabled = viewer.replacingOccurrences(of: "fixture-viewer", with: "disabled")
            .replacingOccurrences(of: "IsAdministrator", with: "IsDisabled").replacingOccurrences(of: "false", with: "true")
        let enabled = viewer.replacingOccurrences(of: "fixture-viewer", with: "second")
        let replies = [admin, "[\(admin),\(disabled),\(enabled)]", #"{"TotalRecordCount":4}"#,
                       #"{"TotalRecordCount":3}"#, #"{"TotalRecordCount":0}"#]
        let http = StatisticsHTTPStub(replies + [admin])
        let results = try await service(http).viewerCoverage()
        #expect(results.map(\.id) == ["fixture-viewer", "second"])
        #expect(results.first?.fraction == 0.75 && results.last?.fraction == nil)
        try #require(http.paths == ["/Users/Me", "/Users", "/Items", "/Items", "/Items", "/Users/Me"])
        for index in 2...4 {
            let query = http.queries[index]
            #expect(query.contains(.init(name: "Limit", value: "0")))
            #expect(query.contains(.init(name: "IncludeItemTypes", value: "Movie,Episode")))
            #expect(query.contains(.init(name: "EnableUserData", value: "false")))
            #expect(query.contains(.init(name: "UserId", value: index == 4 ? "second" : "fixture-viewer")))
            #expect(query.contains(.init(name: "Filters", value: "IsPlayed")) == (index == 3))
        }
        let revoked = StatisticsHTTPStub(replies + [viewer])
        await #expect(throws: StatisticsServiceError.self) { try await service(revoked).viewerCoverage() }
    }

    @Test func personalCoverageReusesCurrentProfileUntilExplicitRefreshAndNeverFetchesOtherViewers() async throws {
        let http = StatisticsHTTPStub([viewer, capabilities, observedPage(), coverageCapabilities, coverageResponse,
                                       coverageCapabilities, coverageResponse])
        let model = StatisticsViewModel(service: service(http))
        await model.loadSelection()
        let source = WatchStatsViewModel(libraryService: JellyfinLibraryService(client: client(http)),
            imageService: JellyfinImageService(baseURLProvider: { nil }), userID: profile.userID)
        for _ in 0..<2 {
            guard case .report(let report) = try await model.coverage(personalSource: source) else {
                Issue.record("Missing plugin coverage")
                return
            }
            #expect(report.coverage?.first?.completed == 3)
        }
        #expect(http.paths.count == 5)
        model.clearPersonalCoverage()
        _ = try await model.coverage(personalSource: source)
        #expect(http.paths.filter { $0.hasSuffix("/self/library/coverage") }.count == 2)
        model.invalidate()
        await #expect(throws: CancellationError.self) { try await model.coverage(personalSource: source) }
        #expect(!http.paths.contains { $0.contains("/admin/") || $0 == "/Users" })
    }

    @Test func personalTrophyFollowsTheChosenPeriodAndClearsOnInvalidation() async throws {
        let features = capabilities.replacingOccurrences(of: #""apiVersion":1"#, with: #""apiVersion":1,"features":["leaderboard"]"#)
        let top = #"{"period":"all","coverage":"observedActiveIntervals","rows":[{"rank":2,"hours":4,"isYou":true}]}"#
        let fourth = top.replacingOccurrences(of: #""rank":2"#, with: #""rank":4"#).replacingOccurrences(of: "all", with: "7d")
        let http = StatisticsHTTPStub([viewer, features, observedPage(), top, fourth, top])
        let model = StatisticsViewModel(service: service(http))
        await model.loadSelection()
        _ = try await model.leaderboard(.all)
        #expect(model.personalPodiumRank == 2)
        _ = try await model.leaderboard(.week)
        #expect(model.personalPodiumRank == nil)
        _ = try await model.leaderboard(.all)
        model.invalidate()
        #expect(model.personalPodiumRank == nil)
    }

    @Test func combinedLibraryProgressDoesNotTreatUnreportedTitlesAsUnwatched() throws {
        let films = WatchCoverageCounts(completed: 5, inProgress: 2, notStarted: 3)
        let shows = WatchCoverageCounts(completed: 2, notStarted: 1, unknown: 2)
        let combined = try #require(films.combining(shows))
        #expect(combined.total == 15 && combined.completed == 7)
        #expect(combined.inProgress + combined.notStarted == 6 && combined.unknown == 2)
        #expect(films.combining(.init(unknown: .max)) == nil)
    }

    @Test func partialScanUsesProfileCountsForTheWholeVideoCatalog() async throws {
        let partial = libraryPage.replacingOccurrences(of: #""TotalRecordCount":1"#, with: #""TotalRecordCount":30000"#)
        let http = StatisticsHTTPStub([admin, libraryRoot, partial, #"{"Items":[],"TotalRecordCount":30000}"#,
                                       #"{"TotalRecordCount":25000}"#, #"{"TotalRecordCount":5000}"#,
                                       #"{"TotalRecordCount":190}"#, admin])
        let snapshot = try await service(http).librarySnapshot()
        #expect(!snapshot.complete && snapshot.logicalItems == 1)
        #expect(snapshot.videoTotals?.movies == 25000 && snapshot.videoTotals?.episodes == 5000)
        #expect(snapshot.videoTotals?.series == 190 && snapshot.knownBytes == 512)
        #expect(http.paths.last == "/Users/Me")
    }

    @Test func personalCoverageFallsBackToProfileDataOnceWhenThePluginHasNoSnapshot() async throws {
        let movie = #"{"Items":[{"Id":"movie","Type":"Movie","Name":"Title","UserData":{"Played":true}}],"TotalRecordCount":1}"#
        let http = StatisticsHTTPStub([viewer, capabilities, observedPage(), coverageCapabilities,
                                       #"{"status":"noDetailedSnapshot"}"#, movie])
        let model = StatisticsViewModel(service: service(http))
        await model.loadSelection()
        let source = WatchStatsViewModel(libraryService: JellyfinLibraryService(client: client(http)),
            imageService: JellyfinImageService(baseURLProvider: { nil }), userID: profile.userID)
        for _ in 0..<2 {
            guard case .scan(let scan) = try await model.coverage(personalSource: source) else {
                Issue.record("Missing fallback coverage")
                return
            }
            #expect(scan.complete && scan.movies.completed == 1 && scan.movies.total == 1)
        }
        #expect(http.paths.count == 6)
        #expect(http.queries.last?.contains(.init(name: "EnableImages", value: "false")) == true)
        #expect(http.queries.last?.contains(.init(name: "EnableUserData", value: "true")) == true)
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
    @Test(.timeLimit(.minutes(1)))
    func yearRecapMakesTheStoryInteractiveBeforeSeerrAndKeepsTheSameLength() async throws {
        let archive = #"{"sessions":4,"sessionsWithDuration":0,"movies":1,"episodes":1}"#
        let http = StatisticsHTTPStub([try yearRecapJSON(serverID: profile.serverID, tracearr: archive)])
        let report = try #require(try await service(http).yearRecap(year: 2026))
        #expect(YearRecapStory(report).slides.count == 4)
        let film = "00000000000000000000000000000001", episode = "00000000000000000000000000000002"
        let series = "00000000000000000000000000000003"
        let items: [String: JellyfinItem] = [
            film: .init(id: film, name: "Film", type: .movie, genres: ["Comedy"]),
            episode: .init(id: episode, name: "Episode", type: .episode, seriesId: series),
            series: .init(id: series, name: "Show", type: .series, genres: ["Drama"])
        ]
        let starts = [film, film, episode, episode, film].map {
            YearRecapHighlights.Start(itemID: $0, date: YearRecapCalendar.date(report.fromUtcMs))
        }
        let details = YearRecapHighlights(starts: starts, items: items)
        let requests = YearRecapRequests(serverID: "seerr", userID: 8, sessionGeneration: 1, count: 15)
        for requestsFirst in [true, false] {
            let historyGate = RecapGate(), seerrGate = RecapGate()
            let source = RecapTestSource(report: report) {
                await historyGate.hold()
                return details
            }
            let model = YearRecapViewModel(source: source, isCurrent: { true })
            let task = Task {
                await model.refresh(year: 2026) { _ in
                    await seerrGate.hold()
                    return requests
                }
            }
            await historyGate.waitForEntry()
            await seerrGate.waitForEntry()
            #expect(model.state == .loading && model.preparing == report)
            let first = requestsFirst ? seerrGate : historyGate
            await first.resume()
            if requestsFirst {
                #expect(model.state == .loading && model.highlights == nil)
            } else {
                while model.preparing != nil { await Task.yield() }
                #expect(model.state == .report(report) && model.requests == nil)
                #expect(YearRecapStory(report, highlights: model.highlights, reserveRequests: true).slides.count == 10)
            }
            await (requestsFirst ? historyGate : seerrGate).resume()
            #expect(await task.value)
            #expect(model.preparing == nil && model.state == .report(report))
            let story = YearRecapStory(report, highlights: model.highlights, requestCount: model.requests?.count)
            #expect(story.slides.count == 10 && story.requestCount == 15)
            model.clear()
            #expect(model.highlights == nil && model.requests == nil && model.preparing == nil)
        }
    }

    @Test func yearRecapFirstPresentationIsLocalAndSurvivesReopening() async throws {
        let suite = "yearRecap.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = YearRecapLaunch(defaults: defaults)
        let http = StatisticsHTTPStub([try yearRecapJSON(serverID: profile.serverID)])
        let source = service(http)
        #expect(first.shouldCheck(profile))
        let report = try #require(await first.prepare(profile: profile, year: 2026, source: source, isCurrent: { true }))
        #expect(!first.shouldCheck(profile))
        // Preflight must not consume the one-time launch until the cover is visible.
        #expect(YearRecapLaunch(defaults: defaults).shouldCheck(profile))
        let model = YearRecapViewModel(source: source, isCurrent: { true })
        #expect(await model.refresh(year: 2026, initialReport: report))
        #expect(model.state == .report(report))
        #expect(http.paths == ["/Mediaflow/v1/statistics/self/analytics/year"])
        first.markPresented(profile, year: 2026)
        let next = YearRecapLaunch(defaults: defaults)
        #expect(!next.shouldCheck(profile))
        #expect(await next.prepare(profile: profile, year: 2026, source: source, isCurrent: { true }) == nil)
        #expect(http.paths.count == 1)
        #expect(next.shouldCheck(.init(serverID: profile.serverID, userID: "another")))
        #expect(next.shouldCheck(.init(serverID: "another", userID: profile.userID)))
        let manual = StatisticsHTTPStub([try yearRecapJSON(serverID: profile.serverID)])
        #expect(await YearRecapViewModel(source: service(manual), isCurrent: { true }).refresh(year: 2026))
    }

    @Test func yearRecapLaunchSkipsEmptyUnavailableAndObsoleteSessions() async throws {
        let suite = "yearRecap.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let empty = try yearRecapJSON(serverID: profile.serverID, hasPlayback: false, hasStarts: false)
        for status in [200, 401, 403, 404, 500] {
            let http = StatisticsHTTPStub([empty], statusCodes: [status])
            let launch = YearRecapLaunch(defaults: defaults)
            #expect(await launch.prepare(profile: profile, year: 2026, source: service(http), isCurrent: { true }) == nil)
            #expect(!launch.shouldCheck(profile) && http.paths.count == 1)
        }
        let http = StatisticsHTTPStub([try yearRecapJSON(serverID: profile.serverID)])
        let launch = YearRecapLaunch(defaults: defaults)
        #expect(await launch.prepare(profile: profile, year: 2026, source: service(http), isCurrent: { false }) == nil)
        #expect(launch.shouldCheck(profile) && http.paths.isEmpty)
        #expect(await launch.prepare(profile: profile, year: 2026, source: service(http), isCurrent: { http.paths.isEmpty }) == nil)
        #expect(YearRecapLaunch(defaults: defaults).shouldCheck(profile))
    }

    @Test(.timeLimit(.minutes(1))) func yearRecapDiscardsLateDetailsAndRequestsAfterClear() async {
        let report = YearRecapReport.yearFixture(year: 2025)
        let gate = RecapGate()
        let source = RecapTestSource(report: report) { nil }
        let model = YearRecapViewModel(source: source, isCurrent: { true })
        let task = Task {
            await model.refresh(year: 2025) { _ in
                await gate.hold()
                return YearRecapRequests(serverID: "seerr", userID: 1, sessionGeneration: 1, count: 7)
            }
        }
        await gate.waitForEntry()
        while model.preparing != nil { await Task.yield() }
        #expect(model.state == .report(report) && model.requests == nil)
        model.clear()
        await gate.resume()
        #expect(!(await task.value))
        #expect(model.state == .loading && model.preparing == nil && model.requests == nil)
    }

    @Test func yearRecapIsAOneRequestSelfReportWithAValidatedYearAndServer() async throws {
        let http = StatisticsHTTPStub([try yearRecapJSON(serverID: profile.serverID)])
        let report = try #require(try await service(http).yearRecap(year: 2026))
        #expect(YearRecapStory(report).slides == [.cover, .time, .format, .finale])
        #expect(report.isInProgress)
        #expect(http.paths == ["/Mediaflow/v1/statistics/self/analytics/year"])
        #expect(http.queries == [[URLQueryItem(name: "year", value: "2026"), .init(name: "includeHighlights", value: "true"), .init(name: "timeZone", value: YearRecapCalendar.deviceZone)]])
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
            #expect(YearRecapStory(report).slides.isEmpty)
        }
    }

    @Test func yearRecapKeepsConfirmedAndArchivedDurationsSeparate() async throws {
        let historical = #"{"sessions":3,"sessionsWithDuration":2,"reportedWatchMs":240000,"movies":1,"episodes":1}"#
        let archiveOnly = StatisticsHTTPStub([try yearRecapJSON(serverID: profile.serverID, coverage: 0, hasPlayback: false,
                                                               hasStarts: false, tracearr: historical)])
        let archiveReport = try #require(try await service(archiveOnly).yearRecap(year: 2026))
        #expect(YearRecapStory(archiveReport).slides == [.cover, .time, .format, .persona, .finale])
        #expect(archiveReport.recordedSessions == 3 && archiveReport.tracearr?.reportedWatchMs == 240_000)
        #expect(archiveReport.activeMs == 0 && archiveReport.coveredMs == 0)
        #expect(archiveOnly.paths == ["/Mediaflow/v1/statistics/self/analytics/year"])

        let mixed = StatisticsHTTPStub([try yearRecapJSON(serverID: profile.serverID, tracearr: historical)])
        let mixedReport = try #require(try await service(mixed).yearRecap(year: 2026))
        #expect(YearRecapStory(mixedReport).durationMs == 241_000)
        #expect(mixedReport.recordedSessions == 4 && mixedReport.tracearr?.reportedWatchMs == 240_000)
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

    @Test func yearRecapLoadsOnlyAnExactVisiblePortraitAndMatchingGenres() async throws {
        let id = String(repeating: "a", count: 32)
        let film = String(repeating: "b", count: 32)
        let item = #"{"Name":"Алексей Орлов","Type":"Person","Id":"\#(id)","ImageTags":{"Primary":"portrait"}}"#
        let match = #"{"Items":[\#(item)],"TotalRecordCount":1}"#
        let http = StatisticsHTTPStub([match, "portrait-bytes",
            #"{"Items":[{"Id":"\#(film)","Name":"Film","Type":"Movie","Genres":["Science Fiction"]},{"Id":"\#(id)","Name":"Unexpected","Type":"Movie","Genres":["Фантастика"]}]}"#])
        let source = service(http)
        let photo = try await source.yearRecapPortrait(actor: "Алексей Орлов")
        #expect(photo == Data("portrait-bytes".utf8))
        let titles = try await source.yearRecapGenrePosters([film], genre: "Фантастика")
        #expect(titles == [film])
        try #require(http.queries.count == 3)
        #expect(http.paths.prefix(2).elementsEqual(["/Persons", "/Items/\(id)/Images/Primary"]))
        #expect(http.queries[0].contains(.init(name: "UserId", value: profile.userID)))
        #expect(http.queries[0].contains(.init(name: "SearchTerm", value: "Алексей Орлов")))
        #expect(http.queries[1].contains(.init(name: "tag", value: "portrait")))
        #expect(http.queries[2].contains(.init(name: "Ids", value: film)))
        #expect(http.freshRequests.allSatisfy { $0 })
        let localized = StatisticsHTTPStub([#"{"Items":[]}"#, match, "localized"])
        let alternate = try await service(localized).yearRecapPortrait(actor: "Алексей Орлов")
        #expect(alternate == Data("localized".utf8))
        try #require(localized.paths.prefix(2).elementsEqual(["/Persons", "/Items"]))
        #expect(localized.queries[1].contains(.init(name: "IncludeItemTypes", value: "Person")))
        #expect(localized.queries[1].contains(.init(name: "UserId", value: profile.userID)))
        for payload in [
            #"{"Items":[\#(item),\#(item)]}"#, #"{"Items":[\#(item)],"TotalRecordCount":7}"#,
            match.replacingOccurrences(of: "Орлов", with: "Орлова"),
            match.replacingOccurrences(of: "Person", with: "Movie"),
            match.replacingOccurrences(of: "portrait", with: ""),
            match.replacingOccurrences(of: id, with: "../invalid")
        ] {
            let other = StatisticsHTTPStub([payload])
            let missing = try await service(other).yearRecapPortrait(actor: "Алексей Орлов")
            #expect(missing == nil)
            #expect(other.paths == ["/Persons"])
        }
    }

    @Test func yearRecapPortraitRespectsAccessAndCancellation() async throws {
        let id = String(repeating: "a", count: 32)
        let page = #"{"Items":[{"Name":"Алексей Орлов","Type":"Person","Id":"\#(id)","ImageTags":{"Primary":"portrait"}}]}"#
        let report = YearRecapReport.spotlightFixture()
        #expect(YearRecapStory(report).slides.contains(.actor))
        for status in [200, 401, 403, 404] {
            let http = StatisticsHTTPStub([page, "photo"], statusCodes: [200, status])
            let model = YearRecapViewModel(source: service(http), isCurrent: { true })
            await model.refresh(year: report.year, initialReport: report)
            await model.loadArtwork()
            #expect(model.actorPortrait == (status == 200 ? Data("photo".utf8) : nil))
            #expect(model.state == ([401, 403].contains(status) ? .denied : .report(report)))
            model.clear()
            #expect(model.actorPortrait == nil && model.genrePosterIDs.isEmpty)
        }
        let http = StatisticsHTTPStub([page, "photo"])
        let client = client(http)
        let source = JellyfinStatisticsService(client: client, profile: profile) { true }
        http.didRespond = { _ in client.accessToken = "next-session" }
        await #expect(throws: CancellationError.self) { try await source.yearRecapPortrait(actor: "Алексей Орлов") }
        #expect(http.paths == ["/Persons"])

        let gate = RecapGate()
        let delayed = RecapTestSource(report: report) { nil }
        delayed.portrait = { await gate.hold(); return Data("late".utf8) }
        let model = YearRecapViewModel(source: delayed, isCurrent: { true })
        await model.refresh(year: report.year)
        let pending = Task { await model.loadArtwork() }
        await gate.waitForEntry()
        model.clear()
        await gate.resume()
        await pending.value
        #expect(model.state == .loading && model.actorPortrait == nil)
    }

    @Test func yearRecapDoesNotBundleBackgroundMusic() {
        #expect(Bundle.main.url(forResource: "YearRecapTheme", withExtension: "m4a") == nil)
    }

    @Test func yearRecapSelectsAtMostFifteenAndRevealsTwoAnswersWithoutChangingTheDeck() throws {
        let report = YearRecapReport.spotlightFixture()
        let early = YearRecapStory(report, reserveRequests: true)
        let ready = YearRecapStory(report, requestCount: 37, availableCount: 31, watchedCount: 28)
        #expect(early.slides == ready.slides)
        #expect(ready.slides.count == 15)
        #expect(ready.slides.first == .cover && ready.slides.last == .finale)
        #expect(Set(ready.slides).count == 15)
        #expect(ready.slides.contains(.critic) && ready.slides.contains(.requests))
        #expect(!ready.slides.contains(.time) && !ready.slides.contains(.format))
        let first = try #require(ready.slides.firstIndex(of: .quizTime))
        let second = try #require(ready.slides.firstIndex(of: .quizMovies))
        #expect(second >= first + 3)
        #expect(ready.activeDays == ready.spotlight?.days.filter { $0 != 0 }.count)
        for slide in [YearRecapReport.Slide.quizTime, .quizMovies] {
            #expect(ready.slides.contains(slide))
            let quiz = try #require(ready.quiz(slide))
            #expect(Set(quiz.options).count == 3 && quiz.options.contains(quiz.answer))
            #expect(quiz.options.allSatisfy { $0 > 0 })
            #expect(quiz.answer == (slide == .quizTime ? Int((Double(report.activeMs) / 3_600_000).rounded(.toNearestOrEven)) : 36))
        }
        let invalid = YearRecapReport.spotlightFixture(days: 365)
        #expect(YearRecapStory(invalid).spotlight == nil)
        #expect(YearRecapStory(invalid).slides == YearRecapStory(.yearFixture(year: 2024)).slides)
    }

    @Test func yearRecapLocalCalendarHandlesBothDaylightSavingTransitions() throws {
        let zone = "America/New_York"
        let start = YearRecapCalendar.ms(year: 2024, zone: zone)
        #expect(start == YearRecapCalendar.ms(year: 2024) + 5 * 3_600_000)
        let calendar = YearRecapCalendar.calendar(zone)
        for (month, day, hours) in [(3, 10, 23), (11, 3, 25)] {
            let from = try #require(calendar.date(from: DateComponents(year: 2024, month: month, day: day)))
            let to = try #require(calendar.date(byAdding: .day, value: 1, to: from))
            #expect(to.timeIntervalSince(from) == Double(hours * 3_600))
        }
    }

    @Test func yearRecapFullStoryAndLeapYearBoundariesUseUtc() throws {
        let report = YearRecapReport.yearFixture(year: 2024)
        #expect(report.isValid(for: 2024))
        #expect(report.hasCompleteCollection && !report.isInProgress)
        #expect(report.untilUtcMs - report.fromUtcMs == 366 * 86_400_000)
        #expect(YearRecapStory(report, requestCount: 12).slides == [.cover, .time, .format, .genres, .rewatch, .rhythm, .marathon, .requests, .persona, .finale])
        #expect(report.peakMonth?.month == 10)
        let nearMidnight = try #require(ISODateParser.parse("2026-01-01T00:15:00+03:00"))
        #expect(YearRecapCalendar.utc.component(.year, from: nearMidnight) == 2025)
        #expect(YearRecapCalendar.calendar("Europe/Moscow").component(.year, from: nearMidnight) == 2026)
        #expect(YearRecapCalendar.ms(year: 2024, month: 13) == YearRecapCalendar.ms(year: 2025))
    }

    @Test func yearRecapArchiveAddsVisibleTitlesWithoutInventingCompletions() async throws {
        let film = "00000000000000000000000000000001", episode = "00000000000000000000000000000002"
        let series = "00000000000000000000000000000003"
        let archive = #"{"sessions":4,"sessionsWithDuration":0,"movies":1,"episodes":1}"#
        let annual = try yearRecapJSON(serverID: profile.serverID, coverage: 0, hasPlayback: false, hasStarts: false, tracearr: archive)
        let first = YearRecapCalendar.ms(year: 2026)
        func row(_ n: Int, _ id: String, _ stamp: Int64, source: String = "tracearr") -> String {
            """
            {"cursor":\(n),"userId":"fixture-viewer","itemId":"\(id)","source":"\(source)","startedUtcMs":\(stamp)}
            """
        }
        let rows = [row(7, film, first - 1), row(6, film, first + 86_400_000), row(5, film, first, source: "playbackReporting"),
                    row(4, film, first), row(3, episode, first + 1), row(2, episode, first + 2), row(1, film, first + 3)]
        let history = "{\"rows\":[\(rows.joined(separator: ","))]}"
        let items = """
        {"Items":[{"Id":"\(film)","Name":"Picture","Type":"Movie","Genres":["Drama","drama","Adventure"]},
         {"Id":"\(episode)","Name":"Spoiler","Type":"Episode","SeriesId":"\(series)","Genres":["Spoiler"]},
         {"Id":"00000000000000000000000000000004","Name":"Unrequested","Type":"Movie","Genres":["Other"]}],
         "TotalRecordCount":3}
        """
        let parents = """
        {"Items":[{"Id":"\(series)","Name":"Show","Type":"Series","Genres":["Drama"],"ImageTags":{"Primary":"art"}}],"TotalRecordCount":1}
        """
        let http = StatisticsHTTPStub([annual, history, items, parents])
        let model = YearRecapViewModel(source: service(http), isCurrent: { true })
        #expect(await model.refresh(year: 2026))
        guard case .report(let report) = model.state else { Issue.record("Missing report"); return }
        let highlights = try #require(model.highlights)
        let story = YearRecapStory(report, highlights: highlights, requestCount: 0)
        #expect(highlights.starts == 4)
        #expect(story.movie?.name == "Picture" && story.movie?.count == 2 && story.movie?.hasPoster == false)
        #expect(story.series?.name == "Show" && story.series?.count == 1 && story.series?.hasPoster == true)
        #expect(story.genres.map(\.titles) == [2, 1])
        #expect(highlights.peakWeekday == 3 && highlights.busyDay?.titles == 2)
        #expect(report.rewatch == nil && report.marathon == nil && report.peakMonth == nil && report.activeMs == 0)
        #expect(story.slides == [.cover, .time, .format, .genres, .rewatch, .rhythm, .marathon, .requests, .persona, .finale])
        #expect(http.paths.count == 4 && http.paths[1] == "/Mediaflow/v1/statistics/self/imported")
        #expect(http.freshRequests.allSatisfy { $0 })
        #expect(http.queries[1] == [.init(name: "from", value: String(first)), .init(name: "until", value: String(first + 86_400_000))])
        #expect(http.queries[2].contains { $0.name == "Fields" && $0.value == "Genres" })
        #expect(await model.poster(for: .init(itemId: episode, name: "Spoiler", count: 1, hasPoster: true)) == nil)
        #expect(http.paths.count == 4)
        model.clear()
        #expect(model.highlights == nil && model.state == .loading)

        let compressed = """
        {"version":1,"archiveSessions":4,"nativeStarts":0,"movies":1,"episodes":1,
         "months":[4,0,0,0,0,0,0,0,0,0,0,0],"weekdays":[0,0,0,4,0,0,0],"daysWithStarts":1,
         "busyDay":{"dateUtcMs":\(first),"titles":2},
         "movie":{"itemId":"\(film)","name":"Picture","count":2,"hasPoster":false},
         "series":{"itemId":"\(series)","name":"Show","count":1,"hasPoster":true},
         "genreGroups":[{"names":["Drama","drama","Adventure"],"titles":1},{"names":["Drama"],"titles":1}]}
        """
        let fastHTTP = StatisticsHTTPStub([try yearRecapJSON(serverID: profile.serverID, coverage: 0, hasPlayback: false,
                                                             hasStarts: false, tracearr: archive, highlights: compressed)])
        let fast = YearRecapViewModel(source: service(fastHTTP), isCurrent: { true })
        #expect(await fast.refresh(year: 2026))
        guard case .report(let fastReport) = fast.state else { Issue.record("Missing fast report"); return }
        let fastStory = YearRecapStory(fastReport, highlights: fast.highlights, requestCount: 0)
        #expect(fast.highlights == highlights)
        #expect(fastStory.slides == story.slides && fastStory.persona == story.persona)
        #expect(fastHTTP.paths == ["/Mediaflow/v1/statistics/self/analytics/year"])

        let missing = StatisticsHTTPStub([annual, history, items, #"{"Items":[],"TotalRecordCount":0}"#])
        let old = YearRecapViewModel(source: service(missing), isCurrent: { true })
        #expect(await old.refresh(year: 2026))
        #expect(old.highlights?.series == nil && old.highlights?.busyDay == nil)
        #expect(old.highlights?.starts == 2)
        #expect(old.highlights?.genres.allSatisfy { $0.titles == 1 } == true)
    }

    @Test func yearRecapLoadsAMillionStartsInOneRequestAndChecksTheSessionOnReuse() async throws {
        let archive = #"{"sessions":1000000,"sessionsWithDuration":0,"movies":20000,"episodes":0}"#
        let details = """
        {"version":1,"archiveSessions":1000000,"nativeStarts":1,"movies":20000,"episodes":0,
         "months":[1000001,0,0,0,0,0,0,0,0,0,0,0],"weekdays":[0,0,0,1000001,0,0,0],"daysWithStarts":1,
         "busyDay":{"dateUtcMs":\(YearRecapCalendar.ms(year: 2026)),"titles":20000},
         "movie":{"itemId":"00000000000000000000000000000001","name":"Film","count":980002,"hasPoster":false},
         "genreGroups":[{"names":["Science Fiction","Фантастика"],"titles":15000},
                        {"names":["Фантастика","Drama"],"titles":5000}]}
        """
        let http = StatisticsHTTPStub([try yearRecapJSON(serverID: profile.serverID, tracearr: archive, highlights: details)])
        let session = client(http)
        let source = JellyfinStatisticsService(client: session, profile: profile) { true }
        let model = YearRecapViewModel(source: source, isCurrent: { true })
        #expect(await model.refresh(year: 2026))
        guard case .report(let report) = model.state else { Issue.record("Missing report"); return }
        let highlights = try #require(model.highlights)
        #expect(highlights.starts == 1_000_001 && highlights.movie?.count == 980_002)
        #expect(highlights.genres == [.init(name: "Фантастика", titles: 20_000), .init(name: "Драма", titles: 5_000)])
        #expect(YearRecapStory(report, highlights: highlights).movies == 20_000)
        session.accessToken = nil
        await #expect(throws: CancellationError.self) { try await source.yearRecapHighlights(for: report) }
        #expect(http.paths == ["/Mediaflow/v1/statistics/self/analytics/year"])
    }

    @Test func yearRecapRejectsInvalidHighlightsWithoutLosingTheAnnualReport() async throws {
        let archive = #"{"sessions":2,"sessionsWithDuration":0,"movies":2,"episodes":0}"#
        let first = YearRecapCalendar.ms(year: 2026)
        let details = """
        {"version":1,"archiveSessions":2,"nativeStarts":0,"movies":2,"episodes":0,
         "months":[2,0,0,0,0,0,0,0,0,0,0,0],"weekdays":[0,0,0,2,0,0,0],"daysWithStarts":1,
         "busyDay":{"dateUtcMs":\(first),"titles":2},
         "movie":{"itemId":"00000000000000000000000000000001","name":"Film","count":1,"hasPoster":false},
         "genreGroups":[{"names":["Drama"],"titles":2}]}
        """
        let invalid = [
            "null", "[]", #"{"version":1}"#,
            details.replacingOccurrences(of: #""version":1"#, with: #""version":2"#),
            details.replacingOccurrences(of: #""archiveSessions":2"#, with: #""archiveSessions":3"#),
            details.replacingOccurrences(of: #""nativeStarts":0"#, with: #""nativeStarts":-1"#),
            details.replacingOccurrences(of: "[0,0,0,2,0,0,0]", with: "[0,0,0,2,0,0]"),
            details.replacingOccurrences(of: "[0,0,0,2,0,0,0]", with: "[0,0,0,1,0,0,0]"),
            details.replacingOccurrences(of: "[0,0,0,2,0,0,0]", with: "[\(Int.max),1,0,0,0,0,0]"),
            details.replacingOccurrences(of: "[2,0,0,", with: "[0,2,0,"),
            details.replacingOccurrences(of: String(first), with: String(first + 86_400_000)),
            details.replacingOccurrences(of: #""count":1"#, with: #""count":0"#),
            details.replacingOccurrences(of: "00000000000000000000000000000001", with: "../invalid"),
            details.replacingOccurrences(of: #"["Drama"],"titles":2"#, with: #"["Drama"],"titles":3"#)
        ]
        for sample in invalid {
            let annual = try yearRecapJSON(serverID: profile.serverID, hasPlayback: false, hasStarts: false,
                                           tracearr: archive, highlights: sample)
            let http = StatisticsHTTPStub([annual, #"{"rows":[]}"#])
            let model = YearRecapViewModel(source: service(http), isCurrent: { true })
            #expect(await model.refresh(year: 2026))
            guard case .report(let report) = model.state else { Issue.record("Lost annual report"); return }
            #expect(report.recordedSessions == 2 && model.highlights == nil)
            #expect(http.paths == ["/Mediaflow/v1/statistics/self/analytics/year", "/Mediaflow/v1/statistics/self/imported"])
        }
    }

    @Test func yearRecapSupplementIsOptionalAndInvalidatedWithTheProfile() async throws {
        let archive = #"{"sessions":2,"sessionsWithDuration":0,"movies":1,"episodes":0}"#
        let annual = try yearRecapJSON(serverID: profile.serverID, tracearr: archive)
        for status in [401, 403, 409, 404, 500] {
            let http = StatisticsHTTPStub([annual, ""], statusCodes: [200, status])
            let model = YearRecapViewModel(source: service(http), isCurrent: { true })
            let success = await model.refresh(year: 2026)
            #expect(model.highlights == nil)
            if status == 404 || status == 500 { #expect(success) }
            else { #expect(!success && model.state == .denied) }
        }
        let http = StatisticsHTTPStub([annual, #"{"rows":[]}"#])
        let model = YearRecapViewModel(source: service(http), isCurrent: { true })
        http.didRespond = { count in if count == 2 { model.clear() } }
        #expect(!(await model.refresh(year: 2026)))
        #expect(model.highlights == nil && model.state == .loading)
    }

    @Test func yearRecapNativeHighlightsUseOnlyActiveSelfRowsAndAdmitADoubleBill() async throws {
        let annual = try yearRecapJSON(serverID: profile.serverID)
            .replacingOccurrences(of: "\"sessions\":1", with: "\"sessions\":3")
        let first = "00000000000000000000000000000001", second = "00000000000000000000000000000002"
        let history = """
        {"rows":[{"id":"a","itemId":"\(first)","title":"A","itemType":"Movie","startedAt":"2026-01-01T04:30:00Z","activeSeconds":1,"isIncomplete":true},
                 {"id":"b","itemId":"\(second)","title":"B","itemType":"Movie","startedAt":"2026-01-01T12:15:00Z","activeSeconds":2,"isIncomplete":true},
                 {"id":"c","itemId":"\(second)","title":"B","itemType":"Movie","startedAt":"2026-01-01T15:15:00Z","activeSeconds":0,"isIncomplete":true}],
         "totalSessions":3,"activeSeconds":3,"coverage":\(observedCoverage)}
        """
        let items = """
        {"Items":[{"Id":"\(first)","Type":"Movie","Name":"A"},{"Id":"\(second)","Type":"Movie","Name":"B"}],"TotalRecordCount":2}
        """
        let http = StatisticsHTTPStub([annual, history, items])
        let model = YearRecapViewModel(source: service(http), isCurrent: { true })
        #expect(await model.refresh(year: 2026))
        guard case .report(let report) = model.state else { Issue.record("Missing report"); return }
        let story = YearRecapStory(report, highlights: model.highlights)
        #expect(story.highlights?.starts == 2)
        #expect(story.slides.contains(.doubleBill) && !story.slides.contains(.marathon) && !story.slides.contains(.requests))
        #expect(http.paths[1] == "/Mediaflow/v1/statistics/self/history/page")
        #expect(!http.queries[1].contains { $0.name == "combined" || $0.name == "userId" })
    }

    @Test func yearRecapExcludesAudioAndPersonalizesTheRequestAndRolePosters() {
        let start = YearRecapHighlights.Start(itemID: "audio", date: YearRecapCalendar.date(YearRecapCalendar.ms(year: 2026)))
        let audio = JellyfinItem(id: "audio", name: "Song", type: .audio, genres: ["Music"])
        let details = YearRecapHighlights(starts: [start, start], items: ["audio": audio])
        #expect(details.starts == 0 && details.peakWeekday == nil && details.genres.isEmpty)
        let report = YearRecapReport.yearFixture(year: 2025)
        let fullStory = YearRecapStory(report, requestCount: 12)
        // 92 episodes and a six-episode marathon outweigh four repeats in a library of 36 movies.
        #expect(fullStory.persona == .serial)
        #expect(YearRecapStory(report, requestCount: 150).persona == .curator)
        #expect(fullStory.note(for: .requests) != YearRecapStory(report, requestCount: 0).note(for: .requests))
        #expect(!YearRecapStory(report).slides.contains(.requests))
    }

    @Test func yearRecapGoesBeyondOnePageAndMergesMovieAndGenreIdentities() async throws {
        let first = "00000000000000000000000000000001", second = "00000000000000000000000000000002"
        let stamp = YearRecapCalendar.ms(year: 2026)
        let archive = #"{"sessions":101,"sessionsWithDuration":101,"reportedWatchMs":18000000,"movies":2,"episodes":0}"#
        let annual = try yearRecapJSON(serverID: profile.serverID, coverage: 0.1, tracearr: archive)
        func page(_ range: ClosedRange<Int>) -> String {
            let rows = range.reversed().map { cursor in
                """
                {"cursor":\(cursor),"userId":"fixture-viewer","itemId":"\(cursor == 1 ? second : first)",
                 "source":"tracearr","startedUtcMs":\(stamp + Int64(cursor))}
                """
            }.joined(separator: ",")
            return "{\"rows\":[\(rows)]}"
        }
        let native = """
        {"rows":[{"id":"7","itemId":"\(first)","title":"A","itemType":"Movie","startedAt":"2026-01-01T22:30:00Z","activeSeconds":1,"isIncomplete":true}],
         "totalSessions":1,"activeSeconds":1,"coverage":\(observedCoverage)}
        """
        let items = """
        {"Items":[{"Id":"\(first)","Type":"Movie","Name":"A","Genres":["Science Fiction","Фантастика"]},
                  {"Id":"\(second)","Type":"Movie","Name":"B","Genres":["Science Fiction","Drama"]}]}
        """
        let http = StatisticsHTTPStub([annual, page(2...101), page(1...1), native, items])
        let model = YearRecapViewModel(source: service(http), isCurrent: { true })
        #expect(await model.refresh(year: 2026))
        guard case .report(let report) = model.state else { Issue.record("Missing report"); return }
        let highlights = try #require(model.highlights)
        let story = YearRecapStory(report, highlights: highlights)
        #expect(highlights.starts == 102 && story.movies == 2 && story.episodes == 0)
        #expect(highlights.movie?.count == 101 && highlights.daysWithStarts == 1)
        #expect(story.genres == [.init(name: "Фантастика", titles: 2), .init(name: "Драма", titles: 1)])
        #expect(story.estimatedTime && story.durationMs == 18_001_000)
        #expect(report.activeMs == 1000 && report.facts.completedViews == 0 && report.marathon == nil)
        #expect(http.paths.count == 5 && http.queries[2].contains(.init(name: "before", value: "2")))
        #expect(!http.paths.contains { $0.contains("/admin/") })
        #expect(http.freshRequests.allSatisfy { $0 })
    }

    @Test func yearRecapFetchesAllMetadataInBoundedParallelBatches() async throws {
        let archive = #"{"sessions":301,"sessionsWithDuration":301,"reportedWatchMs":18000000,"movies":301,"episodes":0}"#
        let annual = try yearRecapJSON(serverID: profile.serverID, coverage: 0, hasPlayback: false, hasStarts: false, tracearr: archive)
        let stamp = YearRecapCalendar.ms(year: 2026)
        func id(_ cursor: Int) -> String { String(format: "%032x", cursor) }
        func page(_ range: ClosedRange<Int>) -> String {
            let rows = range.reversed().map { cursor in
                """
                {"cursor":\(cursor),"userId":"fixture-viewer","itemId":"\(id(cursor))",
                 "source":"tracearr","startedUtcMs":\(stamp + Int64(cursor))}
                """
            }
            return "{\"rows\":[\(rows.joined(separator: ","))]}"
        }
        let movies = (1...301).map { "{\"Id\":\"\(id($0))\",\"Type\":\"Movie\",\"Name\":\"Film \($0)\"}" }
        // The same reply can arrive in any order. Each batch must retain only its own requested IDs.
        let items = "{\"Items\":[\(movies.joined(separator: ","))]}"
        let http = StatisticsHTTPStub([annual, page(202...301), page(102...201), page(2...101), page(1...1)]
                                      + Array(repeating: items, count: 4))
        http.delay = .milliseconds(15)
        let model = YearRecapViewModel(source: service(http), isCurrent: { true })
        #expect(await model.refresh(year: 2026))
        #expect(model.highlights?.movies == 301)
        #expect(http.paths.count == 9 && http.peakInFlight == 3)
    }

    @Test func yearRecapUsesOnlyDeduplicatedTracearrStartsWithOtherImports() async throws {
        let movie = "00000000000000000000000000000001"
        let archive = #"{"sessions":1,"sessionsWithDuration":0,"movies":1,"episodes":0}"#
        let annual = try yearRecapJSON(serverID: profile.serverID, tracearr: archive)
        let stamp = YearRecapCalendar.ms(year: 2026)
        let raw = """
        {"rows":[{"cursor":3,"userId":"fixture-viewer","itemId":"\(movie)","source":"playbackReporting","startedUtcMs":\(stamp)},
                 {"cursor":2,"userId":"fixture-viewer","itemId":"\(movie)","source":"tracearr","startedUtcMs":\(stamp + 1)},
                 {"cursor":1,"userId":"fixture-viewer","itemId":"\(movie)","source":"tracearr","startedUtcMs":\(stamp)}]}
        """
        let history = """
        {"rows":[{"id":"-3","itemId":"\(movie)","title":"A","itemType":"Movie","startedAt":"2026-01-01T00:00:00Z","isIncomplete":true},
                 {"id":"-2","itemId":"\(movie)","title":"A","itemType":"Movie","startedAt":"2026-01-01T00:00:00.001Z","isIncomplete":true},
                 {"id":"1","itemId":"\(movie)","title":"A","itemType":"Movie","startedAt":"2026-01-01T00:00:00Z","activeSeconds":1,"isIncomplete":false}],
         "totalSessions":3,"activeSeconds":1,"nativeSessions":1,"coverage":\(observedCoverage)}
        """
        let http = StatisticsHTTPStub([annual, raw, history, "{\"Items\":[{\"Id\":\"\(movie)\",\"Type\":\"Movie\",\"Name\":\"A\"}]}"])
        let model = YearRecapViewModel(source: service(http), isCurrent: { true })
        #expect(await model.refresh(year: 2026))
        let highlights = try #require(model.highlights)
        #expect(highlights.movie?.count == 2 && highlights.movies == 1 && highlights.starts == 2)
        #expect(http.queries[2].contains(.init(name: "combined", value: "true")))
    }

    @Test func yearRecapRhythmIncludesMonthsBeforeCollectionAndOnlyRanksFilms() {
        let film = JellyfinItem(id: "film", name: "Film", type: .movie, genres: ["Comedy"])
        let dates = [3, 3, 4, 12].map { YearRecapCalendar.date(YearRecapCalendar.ms(year: 2026, month: $0)) }
        let starts = dates.map { YearRecapHighlights.Start(itemID: "film", date: $0) }
        let details = YearRecapHighlights(starts: starts, items: ["film": film])
        #expect(details.months[2] == 2 && details.peakMonth == 3 && details.daysWithStarts == 3)
        #expect(details.movies == 1 && details.genres.first?.name == "Комедия")
    }

    @Test func yearRecapNeverShowsPartialRankingsOrRequestsUnboundedHistory() async throws {
        for sessions in [2, 10_000] {
            let history = """
            {"sessions":\(sessions),"sessionsWithDuration":1,"reportedWatchMs":3600000,"movies":2,"episodes":0}
            """
            let annual = try yearRecapJSON(serverID: profile.serverID, hasPlayback: false, hasStarts: false, tracearr: history)
            let raw = """
            {"rows":[{"cursor":9,"userId":"fixture-viewer","itemId":"00000000000000000000000000000001",
                      "source":"tracearr","startedUtcMs":\(YearRecapCalendar.ms(year: 2026))}]}
            """
            let http = StatisticsHTTPStub([annual, raw])
            let model = YearRecapViewModel(source: service(http), isCurrent: { true })
            #expect(await model.refresh(year: 2026))
            guard case .report(let report) = model.state else { Issue.record("Missing report"); return }
            let story = YearRecapStory(report, highlights: model.highlights)
            #expect(model.highlights == nil && story.genres.isEmpty && story.movie == nil)
            #expect(story.report.recordedSessions == sessions && story.durationMs == 3_600_000 && story.movies == 2)
            #expect(http.paths.count == (sessions == 2 ? 2 : 1))
        }
    }

    @Test func yearRecapUsesThePluginGenreRankingWithoutTheArchive() {
        let report = YearRecapReport.yearFixture(year: 2024)
        let film = JellyfinItem(id: "film", name: "Film", type: .movie, genres: ["Comedy"])
        let details = YearRecapHighlights(starts: [.init(itemID: "film", date: YearRecapCalendar.date(report.fromUtcMs))],
                                          items: ["film": film])
        let story = YearRecapStory(report, highlights: details)
        #expect(story.genres.map(\.name) == ["Фантастика", "Драма", "Приключения"])
        #expect(story.genres.map(\.titles) == [19, 14, 9])
        #expect(!story.estimatedTime && story.durationMs == report.activeMs)
        #expect(StatisticsArchiveQuery(year: report).from == YearRecapCalendar.ms(year: 2024))
        #expect(StatisticsArchiveQuery(year: report).until == YearRecapCalendar.ms(year: 2025))
    }

    @Test func yearRecapHandlesTapsAndOnlyHorizontalSwipes() {
        #expect(YearRecapNavigation.tap(x: 10, width: 402) == -1)
        #expect(YearRecapNavigation.tap(x: 350, width: 402) == 1)
        #expect(YearRecapNavigation.swipe(CGSize(width: -70, height: 20)) == 1)
        #expect(YearRecapNavigation.swipe(CGSize(width: 56, height: -30)) == -1)
        #expect(YearRecapNavigation.swipe(CGSize(width: -20, height: 2)) == nil)
        #expect(YearRecapNavigation.swipe(CGSize(width: 42, height: 80)) == nil)
    }

    @Test func yearRecapSeerrRechecksFirstPageAndInvalidatesOnRequestChange() async throws {
        let head = seerrPage(total: 2, #"{"id":2,"requestedBy":{"id":7},"createdAt":"2026-03-01T00:00:00Z","type":"movie","status":2,"media":{"status":5,"tmdbId":14,"mediaType":"movie"}}"#)
        let tail = seerrPage(total: 2, #"{"id":1,"requestedBy":{"id":7},"createdAt":"2026-02-01T00:00:00Z","type":"tv","status":2,"media":{"status":3,"tmdbId":78,"mediaType":"tv"},"seasons":[{"id":4,"seasonNumber":2}]}"#)
        let http = StatisticsHTTPStub([head, tail, head, head, tail, head, tail])
        let source = SeerrRequestService(client: seerrClient(http))
        for index in 0..<4 {
            if index == 2 { source.invalidateYearRecap() }
            let profile = ProfileKey(serverID: "one", userID: index == 3 ? "next" : "first")
            let answer = try await source.yearRecapSummary(userID: 7, from: seerrYear.start,
                until: seerrYear.end, profile: profile, sessionIsCurrent: { true })
            let summary = try #require(answer)
            #expect(summary.count == 2 && summary.known && summary.available == 1)
            #expect(summary.matches.map { $0.tmdbId } == [14, 78])
            #expect(summary.matches.last?.seasons == [2])
        }
        #expect(http.paths.count == 7)
    }

    @Test func yearRecapRequestMatchesOnlyPostIdentifiersToPersonalRoute() async throws {
        let http = StatisticsHTTPStub([try yearRecapJSON(serverID: profile.serverID), #"{"watched":1}"#, #"{"watched":2}"#])
        let source = service(http)
        var report = try #require(try await source.yearRecap(year: 2026))
        report.spotlight = YearRecapReport.spotlightFixture(days: 365).spotlight
        let matches = [YearRecapMatch(tmdbId: 14, type: "movie", seasons: [], createdUtcMs: report.fromUtcMs)]
        let result = try await source.yearRecapWatched(matches, report: report)
        #expect(result == 1)
        let invalid = try await source.yearRecapWatched(matches, report: report)
        #expect(invalid == nil)
        #expect(http.paths.last == "/Mediaflow/v1/statistics/self/analytics/year/requests")
        #expect(http.queries.last?.map { $0.name } == ["year", "timeZone"])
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
                client.baseURL = URL(string: "http://192.168.1.100")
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

    fileprivate func yearRecapJSON(serverID: String, year: Int = 2026, coverage: Double = 1, hasPlayback: Bool = true,
                               hasStarts: Bool = true, tracearr: String? = nil, highlights: String? = nil) throws -> String {
        let from = YearRecapCalendar.ms(year: year), end = from + 86_400_000
        let coveredMs = Int64(Double(end - from) * coverage)
        let first = coveredMs > 0 ? end - coveredMs : nil
        let last = coveredMs > 0 ? end : nil
        let views = hasStarts ? 1 : 0
        let confirmed = hasPlayback ? 1 : 0
        let history = tracearr.map { #","tracearr": "# + $0 } ?? ""
        let details = highlights.map { #","highlights": "# + $0 } ?? ""
        return """
            {"serverId":"\(serverID)","year":\(year),"timeZone":"UTC","rulesVersion":1,"fromUtcMs":\(from),"untilUtcMs":\(end),
             "coverage":{"coveredFromUtcMs":\(first.map(String.init) ?? "null"),"coveredUntilUtcMs":\(last.map(String.init) ?? "null")},
             "facts":{"observedViews":\(views),"sessions":\(views),"confirmedViews":\(confirmed),
                 "completedViews":0,"movies":\(confirmed),"episodes":0},
             "months":[{"month":1,"activeMs":\(confirmed * 1000),"activeDays":\(confirmed),"unknownMs":0,"coveredMs":\(coveredMs)}],
             "genres":[],"rewatch":null,"marathon":null\(history)\(details)}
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
    var annualResponse: String?
    var didRespond: ((Int) -> Void)?
    var delay: Duration = .zero
    private var inFlight = 0
    private(set) var peakInFlight = 0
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
        inFlight += 1
        peakInFlight = max(peakInFlight, inFlight)
        defer { inFlight -= 1 }
        paths.append(endpoint.path)
        queries.append(endpoint.queryItems ?? [])
        if endpoint.path == "/Mediaflow/v1/statistics/self/analytics/year/requests" {
            #expect(endpoint.method == .post && !endpoint.followsRedirects && endpoint.bypassesResponseCache)
            let body = try #require(endpoint.body)
            let payload = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(body)) as? [String: [[String: Any]]])
            #expect(payload.keys.sorted() == ["requests"])
            let request = try #require(payload["requests"]?.first)
            #expect(request.keys.sorted() == ["createdUtcMs", "seasons", "tmdbId", "type"])
        }
        if endpoint.path == "/Mediaflow/v1/index/query" {
            #expect(endpoint.method == .post && !endpoint.followsRedirects && endpoint.bypassesResponseCache)
            #expect(endpoint.queryItems == nil)
            let body = try #require(endpoint.body)
            let fields = try JSONDecoder().decode([String: String].self, from: JSONEncoder().encode(body))
            #expect(fields.keys.sorted() == ["text"])
        }
        freshRequests.append(endpoint.bypassesResponseCache)
        if endpoint.path == "/Mediaflow/v1/statistics/admin/live/command", let body = endpoint.body {
            #expect(endpoint.method == .post)
            liveCommands.append(try JSONEncoder().encode(body))
        }
        if delay > .zero { try? await Task.sleep(for: delay) }
        let data: Data
        var status = 200
        if endpoint.path == "/Mediaflow/v1/statistics/self/analytics/year", let annualResponse {
            data = Data(annualResponse.utf8)
        } else if endpoint.path == "/user_usage_stats/submit_custom_query", let database, let body = endpoint.body {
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
        let image = endpoint.path.hasSuffix("/Images/Primary")
        if image {
            #expect(!endpoint.followsRedirects)
            #expect(headers["Authorization"] != nil && headers["Accept"] == "image/*")
        }
        let fields = image ? ["Content-Type": "image/jpeg"] : nil
        return (data, try #require(HTTPURLResponse(url: baseURL, statusCode: status, httpVersion: nil, headerFields: fields)))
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

@MainActor
private final class RecapTestSource: YearRecapProviding {
    let report: YearRecapReport
    let load: () async -> YearRecapHighlights?
    var portrait: (() async -> Data?)?
    func yearRecapPortrait(actor: String) async throws -> Data? { await portrait?() }
    init(report: YearRecapReport, load: @escaping () async -> YearRecapHighlights?) {
        self.report = report
        self.load = load
    }
    func yearRecap(year: Int) async throws -> YearRecapReport? { report }
    func yearRecapHighlights(for report: YearRecapReport) async throws -> YearRecapHighlights? { await load() }
    func yearRecapPoster(itemID: String) async throws -> Data? { nil }
}

/// Coordinate independent network responses without sleeps or a real server.
@MainActor
private final class RecapGate {
    private let entered = AsyncStream<Void>.makeStream()
    private let released = AsyncStream<Void>.makeStream()
    private let finished = AsyncStream<Void>.makeStream()

    func hold() async {
        entered.continuation.finish()
        for await _ in released.stream {}
        finished.continuation.finish()
    }

    func waitForEntry() async { for await _ in entered.stream {} }
    func resume() async {
        released.continuation.finish()
        for await _ in finished.stream {}
    }
}

private extension YearRecapReport {
    static func spotlightFixture(days: Int = 366, posters: [Title] = []) -> Self {
        var report = yearFixture(year: 2024)
        report.spotlight = .init(.init(firstMovie: report.rewatch, firstMovieUtcMs: report.fromUtcMs,
            nightStarts: 89, totalStarts: 217, streak: 7,
            days: (0..<days).map { $0 < 7 || $0.isMultiple(of: 5) ? ($0 + 1) * 10_000 : 0 },
            director: .init(name: "Анна Белова", titles: 9), actor: .init(name: "Алексей Орлов", titles: 11),
            ratings: 18, averageRating: 4.5, reviews: 3, posters: posters))
        return report
    }

    static func yearFixture(year: Int) -> Self {
        let activeMinutes = [320, 570, 740, 410, 580, 930, 390, 350, 520, 1110, 690, 540]
        let from = YearRecapCalendar.ms(year: year)
        let until = YearRecapCalendar.ms(year: year + 1)
        let months = activeMinutes.enumerated().map { index, minutes in
            let month = index + 1
            return Month(month: month, activeMs: Int64(minutes) * 60_000, activeDays: 4 + index % 8, unknownMs: 0,
                         coveredMs: YearRecapCalendar.ms(year: year, month: month + 1) - YearRecapCalendar.ms(year: year, month: month))
        }
        return Self(serverId: "", year: year, timeZone: "UTC", rulesVersion: 1, fromUtcMs: from, untilUtcMs: until,
                    coverage: .init(coveredFromUtcMs: from, coveredUntilUtcMs: until),
                    facts: .init(observedViews: 181, sessions: 217, confirmedViews: 162, completedViews: 112, movies: 36, episodes: 92),
                    months: months, genres: [
                        .init(name: "Science Fiction", titles: 19),
                        .init(name: "Drama", titles: 14),
                        .init(name: "Adventure", titles: 9)
                    ],
                    rewatch: .init(itemId: "00000000000000000000000000000001", name: "Тихая орбита",
                                   count: 4, hasPoster: false),
                    marathon: .init(itemId: "00000000000000000000000000000002", name: "После полярной ночи",
                                    count: 6, hasPoster: false), tracearr: nil, highlights: nil)
    }
}

#if os(iOS) || os(tvOS)
import SwiftUI
import XCTest

private nonisolated struct RecapFixtureKeychain: KeychainServiceProtocol {
    func save(_ data: Data, for key: String) throws {}
    func save(_ string: String, for key: String) throws {}
    func loadData(for key: String) throws -> Data? { nil }
    func loadString(for key: String) throws -> String? {
        if key == KeychainKeys.activeServerID { return "fixture-server" }
        if key == KeychainKeys.userID(serverID: "fixture-server") { return "fixture-viewer" }
        return nil
    }
    func delete(for key: String) throws {}
    func deleteAll() throws {}
}

#if os(iOS)
@MainActor
extension StatisticsTests {
    @Test func activityCanReturnToTheTopAfterShowingTheLastTitle() async throws {
        // Use the ordinary statistics destination with enough rows to move both pairs of
        // variable-height charts out of view. Invalid artwork IDs intentionally stay offline.
        let titles = (1...18).map { #"{"itemId":"item-\#($0)","name":"Title \#($0)","observed":1,"imported":0,"viewers":1}"# }
        let payload = """
        {"sessionTotals":\(dashboardSessionTotals),"starts":[{"key":"2026-12","observed":1,"imported":2}],
         "patterns":[{"weekday":3,"hour":22,"observed":1,"imported":2}],
         "clients":[{"key":"Web","observed":105,"imported":2},{"key":"TV","observed":7,"imported":0}],
         "methods":[{"key":"DirectPlay","observed":1,"imported":2}],"videoDecisions":[],"titles":[\(titles.joined(separator: ","))],
         "playback":{"activeStreamMs":3000,"peakConcurrentStreams":2,"observedViews":2,"partialViews":1,"completedViews":0}}
        """
        try await checkStatisticsScroll(.activity, payload: payload)
    }

    @Test func usersScrollWithThePageAndReturnToTheTop() async throws {
        // IDs intentionally don't resolve to a network avatar.
        let rows = (1...42).map { index in
            """
            {"userId":"person-\(index)","name":"Viewer with a long display name \(index)",
             "observedSessions":1,"importedSessions":0,"importedWithDuration":0,
             "activeProfileMs":120000,"observedDirectPlay":1,"observedTranscode":0}
            """
        }
        let payload = """
        {"sessionTotals":{"observedSessions":42,"importedSessions":0,"importedWithDuration":0,
         "undatedImportedSessions":0,"activeProfileMs":5040000},"rows":[\(rows.joined(separator: ","))]}
        """
        try await checkStatisticsScroll(.users, payload: payload)
    }

    private func checkStatisticsScroll(_ section: StatisticsSection, payload: String) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let suite = "statistics.scroll.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            defaults.removePersistentDomain(forName: suite)
        }

        let http = StatisticsHTTPStub([admin, dashboardCapabilities, try dashboardPage(payload)])
        let dependencies = DependencyContainer(keychainService: RecapFixtureKeychain(), httpClient: http, defaults: defaults)
        let state = AppState()
        let server = JellyfinServer(id: profile.serverID, name: "Test", url: try #require(URL(string: "https://statistics.example.invalid")))
        state.setAuthenticated(server: server, user: try JSONDecoder().decode(JellyfinUser.self, from: Data(admin.utf8)))
        state.isLoading = false
        dependencies.appState = state
        dependencies.jellyfinClient.baseURL = server.url
        dependencies.jellyfinClient.accessToken = "fixture-token"
        let controller = UIHostingController(rootView: NavigationStack { StatisticsView(initialSection: section) }
            .environment(\.appState, state).environment(\.dependencies, dependencies).environment(\.scenePhase, .active))
        window.rootViewController = controller
        window.isHidden = false

        func page(in view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView, scroll.contentSize.height > scroll.bounds.height * 2 { return scroll }
            for child in view.subviews { if let found = page(in: child) { return found } }
            return nil
        }
        for _ in 0..<100 where page(in: controller.view) == nil { try await Task.sleep(for: .milliseconds(50)) }
        let scroll = try #require(page(in: controller.view))
        #expect(scroll.contentSize.width <= scroll.bounds.width + 1)
        #expect(scroll.bounds.height > controller.view.bounds.height * 0.8)
        let bottom = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
        let top = -scroll.adjustedContentInset.top
        for offset in [bottom / 2, bottom, bottom / 2, top] {
            scroll.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
            scroll.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(abs(scroll.contentOffset.y + scroll.adjustedContentInset.top) < 1)
    }
}
#endif

nonisolated final class YearRecapLaunchUITests: XCTestCase {
    #if os(iOS)
    @MainActor
    func testRecapShareSwitchesInBothAppearances() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; window.rootViewController = nil }
        for dark in [true, false] {
            let options = RecapShareOptions(hasTitles: true, hasRequests: true,
                includeTitles: .constant(dark), includeRequests: .constant(!dark))
                .frame(width: 322).padding()
                .tint(.white).environment(\.locale, Locale(identifier: "ru_RU"))
            let host = UIHostingController(rootView: options)
            host.overrideUserInterfaceStyle = dark ? .dark : .light
            window.rootViewController = host
            window.isHidden = false
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            let bounds = host.view.bounds
            let rect = CGRect(x: bounds.midX - 175, y: bounds.midY - 61, width: 350, height: 122)
            let shot = UIGraphicsImageRenderer(bounds: rect).image { _ in
                host.view.drawHierarchy(in: bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: shot)
            attachment.name = dark ? "Recap-Controls-dark" : "Recap-Controls-light"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    @MainActor
    func testRecapPhoneAndLandscapeCompositions() throws {
        // Locally drawn covers keep test attachments independent of Jellyfin and real profiles.
        let symbols = ["sparkles", "moon.stars.fill", "mountain.2.fill", "sun.horizon.fill",
                       "globe.europe.africa.fill", "paperplane.fill", "bolt.fill", "person.fill"]
        func illustration(_ i: Int) throws -> Data {
            let art = ZStack {
                LinearGradient(colors: [.init(hue: Double(i) / 8, saturation: 0.8, brightness: 0.86), .black],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: symbols[i]).resizable().scaledToFit()
                    .frame(width: 147).foregroundStyle(.white.opacity(0.85))
            }.frame(width: 240, height: 360)
            return try XCTUnwrap(ImageRenderer(content: art).uiImage?.pngData())
        }
        let titles = (0..<7).map { i in
            YearRecapReport.Title(itemId: String(format: "%032x", i + 3), name: "Фильм \(i)", count: 3, hasPoster: true)
        }
        let story = YearRecapStory(.spotlightFixture(posters: titles), requestCount: 37, availableCount: 31, watchedCount: 28)
        let posters = try Dictionary(uniqueKeysWithValues: titles.enumerated().map { index, title in
            (title.id, try illustration(index))
        })
        let genreIDs = Set(titles.suffix(2).map(\.id))
        let locale = Locale(identifier: "ru_RU")
        func export(_ data: [String: Data], titles: Bool, genre: Set<String>) throws -> Data {
            try XCTUnwrap(RecapShareSheet.poster(story: story, posters: data, genrePosterIDs: genre,
                                                titles: titles, requests: true, locale: locale))
        }
        let bytes = try export(posters, titles: true, genre: genreIDs)
        let hidden = try export(posters, titles: false, genre: genreIDs)
        XCTAssertTrue(hidden == (try export([:], titles: false, genre: [])))
        XCTAssertTrue(bytes != (try export(posters, titles: true, genre: [])))
        XCTAssertTrue(bytes != (try export([:], titles: true, genre: genreIDs)))
        let masked = XCTAttachment(data: hidden, uniformTypeIdentifier: "public.png")
        masked.name = "Recap-Private"
        masked.lifetime = .keepAlways
        add(masked)
        let png = XCTAttachment(data: bytes, uniformTypeIdentifier: "public.png")
        png.name = "Recap-Share"
        png.lifetime = .keepAlways
        add(png)
        let board = RecapSummaryBoard(story: story, posters: posters, genrePosterIDs: genreIDs,
                                      wide: true, titles: true)
            .frame(width: 1040, height: 510).padding(20)
            .background { YearRecapBackdrop(slide: .finale) }
            .environment(\.colorScheme, .light).environment(\.locale, locale)
        let landscape = XCTAttachment(image: try XCTUnwrap(ImageRenderer(content: board).uiImage))
        landscape.name = "Recap-Wide"
        landscape.lifetime = .keepAlways
        add(landscape)
        let wide = UIDevice.current.userInterfaceIdiom == .pad
        let width: CGFloat = wide ? 1040 : 338
        let height: CGFloat = wide ? 605 : 610
        let question = try XCTUnwrap(story.quiz(.quizTime))
        let quiz = RecapQuizView(quiz: question, wide: wide, height: height, answer: { _ in })
            .frame(width: width, height: height).padding(22)
            .background { YearRecapBackdrop(slide: .quizTime) }
            .environment(\.colorScheme, wide ? .light : .dark)
            .environment(\.locale, Locale(identifier: "ru_RU"))
        let questionImage = try XCTUnwrap(ImageRenderer(content: quiz).uiImage)
        let preview = XCTAttachment(image: questionImage)
        preview.name = "Recap-Question"
        preview.lifetime = .keepAlways
        add(preview)
        let portrait = try illustration(7)
        for slide in [YearRecapReport.Slide.cover, .calendar, .firstMovie, .critic, .requests, .director, .actor] {
            let content = YearRecapSlideView(story: story, slide: slide, wide: wide, height: height,
                poster: { _ in nil }, posters: posters, actorPortrait: portrait, animateOnAppear: false)
                .frame(width: width, height: height)
                .padding(22)
                .background { YearRecapBackdrop(slide: slide) }
                .environment(\.colorScheme, wide ? .light : .dark)
                .environment(\.locale, Locale(identifier: "ru_RU"))
            let image = try XCTUnwrap(ImageRenderer(content: content).uiImage)
            XCTAssertEqual(image.size.width, width + 44, accuracy: 1)
            let attachment = XCTAttachment(image: image)
            attachment.name = "Recap-\(slide.rawValue)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
    #endif

    @MainActor
    func testHomePresentsOnceAfterLaunchAndDismissesOnProfileChange() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let suite = "yearRecap.ui.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            defaults.removePersistentDomain(forName: suite)
        }
        let http = StatisticsHTTPStub([])
        let server = JellyfinServer(id: "fixture-server", name: "Test", url: try XCTUnwrap(URL(string: "https://jellyfin.example")))
        let user = try JSONDecoder().decode(JellyfinUser.self, from: Data(
            #"{"Id":"fixture-viewer","ServerId":"fixture-server","Name":"Viewer","Policy":{"IsAdministrator":false}}"#.utf8))
        http.annualResponse = try StatisticsTests().yearRecapJSON(serverID: server.id, year: YearRecapCalendar.year(at: .now))
        let profile = ProfileRef(serverID: server.id, userID: user.id)
        let state = AppState()
        state.setAuthenticated(server: server, user: user)
        state.isLoading = false
        func container() -> DependencyContainer {
            let dependencies = DependencyContainer(keychainService: RecapFixtureKeychain(), httpClient: http, defaults: defaults)
            dependencies.appState = state
            dependencies.jellyfinClient.baseURL = server.url
            dependencies.jellyfinClient.accessToken = "fixture"
            return dependencies
        }
        func root(_ dependencies: DependencyContainer, ready: Bool) -> some View {
            TabRootView(canLaunchYearRecap: ready)
                .environment(\.appState, state)
                .environment(\.dependencies, dependencies)
                .environment(\.scenePhase, .active)
        }
        let dependencies = container()
        let controller = UIHostingController(rootView: root(dependencies, ready: false))
        window.rootViewController = controller
        window.isHidden = false
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(controller.presentedViewController)
        XCTAssertFalse(http.paths.contains { $0.hasSuffix("/self/analytics/year") })

        controller.rootView = root(dependencies, ready: true)
        for _ in 0..<100 {
            if !YearRecapLaunch(defaults: defaults).shouldCheck(profile),
               let cover = controller.presentedViewController, !cover.isBeingPresented { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(http.paths.filter { $0.hasSuffix("/self/analytics/year") }.count, 1)
        XCTAssertFalse(YearRecapLaunch(defaults: defaults).shouldCheck(profile))
        let cover = try XCTUnwrap(controller.presentedViewController)
        XCTAssertEqual(cover.view.bounds.size, window.bounds.size)
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.lifetime = .keepAlways
        add(attachment)

        state.activeUser = nil
        for _ in 0..<100 where controller.presentedViewController != nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNil(controller.presentedViewController)
        XCTAssertEqual(http.paths.filter { $0.hasSuffix("/self/analytics/year") }.count, 1, "dismissal")
        window.rootViewController = nil
        state.setAuthenticated(server: server, user: user)
        let restored = container()
        XCTAssertFalse(restored.yearRecapLaunch.shouldCheck(profile))
        let next = UIHostingController(rootView: root(restored, ready: true))
        window.rootViewController = next
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(next.presentedViewController)
        XCTAssertEqual(http.paths.filter { $0.hasSuffix("/self/analytics/year") }.count, 1)
    }
}
#endif

#if !os(tvOS)
import CoreTransferable
import ImageIO
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

@MainActor
struct YearRecapPosterTests {
    private func render(_ count: Int? = 27, titles: Bool = false, requests: Bool = false) throws -> Data {
        let report = YearRecapReport.yearFixture(year: 2025)
        let story = YearRecapStory(report, requestCount: count)
        return try #require(RecapShareSheet.poster(story: story, posters: [:], titles: titles, requests: requests,
                                                  locale: Locale(identifier: "ru_RU")))
    }

    @Test func exportIsAPortraitPNGRecognizedByTheSystemAsAnImage() async throws {
        let png = RecapPNG(data: try render(titles: true, requests: true), year: 2025)
        let provider = NSItemProvider()
        provider.register(png)
        #expect(provider.hasItemConformingToTypeIdentifier(UTType.png.identifier))
        #expect(provider.hasItemConformingToTypeIdentifier(UTType.image.identifier))
        #if os(iOS)
        #expect(provider.canLoadObject(ofClass: UIImage.self))
        #endif
        let exported: Data? = await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.png.identifier) { data, _ in
                continuation.resume(returning: data)
            }
        }
        let bytes = try #require(exported)
        let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(CGImageSourceGetType(source) as String? == UTType.png.identifier)
        #expect(image.width == 1080 && image.height == 1920)
    }

    @Test func titleAndRequestDisclosureAreIndependent() throws {
        let redacted = try render()
        // A different request count must result in the very same redacted picture.
        let samePrivateImage = try render(649) == redacted
        let titleVisible = try render(titles: true) != redacted
        let countVisible = try render(requests: true) != redacted
        #expect(samePrivateImage)
        #expect(titleVisible && countVisible)
    }
}
#endif
