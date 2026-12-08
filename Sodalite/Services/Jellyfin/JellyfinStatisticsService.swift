import Foundation

enum StatisticsServiceError: Error {
    case accessDenied, libraryAccessDenied, sourceUnavailable, invalidReport
}

@MainActor
protocol JellyfinStatisticsProviding: AnyObject {
    func viewer() async throws -> JellyfinUser
    func liveStreams(for viewer: JellyfinUser?) async throws -> [StatisticsLiveStream]
    func history(range: StatisticsRange, before: StatisticsHistoryRow?) async throws -> StatisticsHistoryPage
    func observedCapabilities() async throws -> StatisticsObservedCapabilities?
    func observedHistory(_ request: StatisticsObservedHistoryRequest, cursor: String?) async throws -> StatisticsObservedHistoryPage
    func archivedHistory(_ query: StatisticsArchiveQuery, before: Int64?) async throws -> StatisticsArchivePage?
    func sessionPosters(itemIDs: [String]) async throws -> [String: URL]
    func dashboardActivity(_ window: StatisticsDashboardWindow) async throws -> StatisticsDashboardPage<StatisticsDashboardActivity>
    func dashboardUsers(_ window: StatisticsDashboardWindow, after: String?) async throws -> StatisticsDashboardPage<StatisticsDashboardUsers>
    func dashboardTraffic(_ window: StatisticsDashboardWindow, scope: StatisticsObservedHistoryScope,
                          legacy: Bool, after: String?) async throws -> StatisticsDashboardPage<StatisticsDashboardTraffic>
    func playbackReport(range: StatisticsRange) async throws -> StatisticsPlaybackReport
    func users() async throws -> [JellyfinUser]
    func downloads(startIndex: Int) async throws -> StatisticsDownloadPage
    func librarySnapshot() async throws -> StatisticsLibrarySnapshot
}

extension JellyfinStatisticsProviding {
    func liveStreams() async throws -> [StatisticsLiveStream] {
        try await liveStreams(for: nil)
    }
}

struct StatisticsDownloadPage {
    let events: [StatisticsDownloadEvent]
    let scannedCount: Int
    let totalCount: Int
}

/// Bound to the token AND profile which opened Statistics. No saved admin credential and no
/// privileged fallback. Jellyfin/Playback Reporting still enforce their own authorization.
@MainActor
final class JellyfinStatisticsService: JellyfinStatisticsProviding {
    private let client: JellyfinClient
    private let profile: ProfileRef
    private let token: String?
    private let isCurrent: @MainActor () -> Bool

    init(client: JellyfinClient, profile: ProfileRef, isCurrent: @escaping @MainActor () -> Bool) {
        self.client = client
        self.profile = profile
        self.token = client.accessToken
        self.isCurrent = isCurrent
    }

    private func checkContext() throws {
        try Task.checkCancellation()
        guard let token, !token.isEmpty, client.accessToken == token, isCurrent() else { throw CancellationError() }
    }

    private func request<T: Decodable>(_ endpoint: any APIEndpoint, as type: T.Type) async throws -> T {
        try checkContext()
        do {
            let value = try await client.request(endpoint: FreshStatisticsEndpoint(base: endpoint), responseType: type,
                                                 sessionIsCurrent: { [self] in
                client.accessToken == token && isCurrent() && !Task.isCancelled
            })
            try checkContext()
            return value
        } catch {
            try checkContext()
            throw error
        }
    }

    func viewer() async throws -> JellyfinUser {
        let user = try await request(JellyfinEndpoint.currentUser, as: JellyfinUser.self)
        guard Self.sameID(user.id, profile.userID), Self.sameID(user.serverID, profile.serverID) else {
            throw StatisticsServiceError.accessDenied
        }
        return user
    }

    private func requireAdministrator() async throws {
        guard try await viewer().policy?.isAdministrator == true else { throw StatisticsServiceError.accessDenied }
    }

    func liveStreams(for viewer: JellyfinUser?) async throws -> [StatisticsLiveStream] {
        try checkContext()
        let currentViewer: JellyfinUser
        if let viewer { currentViewer = viewer }
        else { currentViewer = try await self.viewer() }
        guard currentViewer.policy?.isAdministrator == true, Self.sameID(currentViewer.id, profile.userID),
              Self.sameID(currentViewer.serverID, profile.serverID) else { throw StatisticsServiceError.accessDenied }
        let sessions = try await request(JellyfinEndpoint.sessions, as: [StatisticsSessionDTO].self)
        return sessions.compactMap { $0.stream }
            .sorted { ($0.userName ?? "", $0.id) < ($1.userName ?? "", $1.id) }
    }

    func users() async throws -> [JellyfinUser] {
        try await requireAdministrator()
        return try await request(JellyfinEndpoint.allUsers, as: [JellyfinUser].self)
    }

    func history(range: StatisticsRange, before: StatisticsHistoryRow?) async throws -> StatisticsHistoryPage {
        try await requireAdministrator()
        let cursor = before.map {
            " AND (DateCreated < \(Self.literal($0.serverDate)) OR (DateCreated = \(Self.literal($0.serverDate)) AND rowid < \($0.id)))"
        } ?? ""
        let table = try await query("""
            SELECT rowid AS RowId, DateCreated, UserId, ItemId, ItemType, ItemName,
                   ClientName, DeviceName, PlaybackMethod, PlayDuration
            FROM PlaybackActivity WHERE (\(range.sqlPredicate))\(cursor)
            ORDER BY DateCreated DESC, rowid DESC LIMIT 101
            """)
        let rows = try table.rows.map { row -> StatisticsHistoryRow in
            guard let id = table.integer(row, "RowId"), let date = table.string(row, "DateCreated") else {
                throw StatisticsServiceError.invalidReport
            }
            let seconds = table.integer(row, "PlayDuration")
            return StatisticsHistoryRow(id: id, serverDate: date, userID: table.string(row, "UserId") ?? "",
                itemID: table.string(row, "ItemId") ?? "", itemType: table.string(row, "ItemType") ?? "",
                title: table.string(row, "ItemName") ?? "—", client: table.string(row, "ClientName") ?? "—",
                device: table.string(row, "DeviceName") ?? "—", rawMethod: table.string(row, "PlaybackMethod") ?? "",
                duration: seconds.flatMap { $0 >= 0 ? $0 : nil })
        }
        return StatisticsHistoryPage(rows: Array(rows.prefix(100)), hasMore: rows.count > 100)
    }

    func observedCapabilities() async throws -> StatisticsObservedCapabilities? {
        do {
            let capabilities = try await request(StatisticsEndpoint.observedCapabilities, as: StatisticsObservedCapabilities.self)
            guard Self.sameID(capabilities.serverId, profile.serverID) else { throw StatisticsServiceError.accessDenied }
            guard capabilities.apiVersion == 1, capabilities.coverage.isValid else { throw StatisticsServiceError.invalidReport }
            return capabilities
        } catch let error as APIError where error.isNotFound {
            // Only a missing capabilities route means the server lacks this version of the plugin.
            return nil
        }
    }

    func observedHistory(_ selection: StatisticsObservedHistoryRequest, cursor: String?) async throws -> StatisticsObservedHistoryPage {
        if selection.scope == .admin { try await requireAdministrator() }
        do {
            let page = try await request(StatisticsEndpoint.observedHistory(selection, cursor: cursor), as: StatisticsObservedHistoryPage.self)
            guard page.totalSessions >= page.rows.count, page.activeSeconds >= 0, page.coverage.isValid,
                  page.rows.allSatisfy(\.isValid), page.nextCursor == nil || page.nextCursor != cursor,
                  selection.scope == .admin || page.rows.allSatisfy({ $0.userId == nil && $0.userName == nil }) else {
                throw StatisticsServiceError.invalidReport
            }
            return page
        } catch let error as APIError where error.isNotFound {
            // Capabilities have already confirmed v1. A missing history route is inconsistent.
            throw StatisticsServiceError.invalidReport
        }
    }

    func archivedHistory(_ query: StatisticsArchiveQuery, before: Int64?) async throws -> StatisticsArchivePage? {
        if query.scope == .admin { try await requireAdministrator() }
        let response: StatisticsArchiveResponse
        do {
            response = try await request(StatisticsEndpoint.archivedHistory(query, before: before), as: StatisticsArchiveResponse.self)
        } catch let error as APIError where error.isNotFound {
            return nil
        }
        var bound = before ?? Int64.max
        for row in response.rows {
            guard row.cursor > 0, row.cursor < bound, row.titleKey.count == 32, row.titleKey.allSatisfy(\.isHexDigit),
                  row.reportedDurationMs.map({ $0 >= 0 }) ?? true,
                  query.scope == .admin || Self.sameID(row.userId, profile.userID) else {
                throw StatisticsServiceError.invalidReport
            }
            bound = row.cursor
        }
        guard response.rows.count <= 100 else { throw StatisticsServiceError.invalidReport }
        let items: [String: JellyfinItem]
        do {
            items = try await sessionItems(itemIDs: response.rows.map(\.titleKey))
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as APIError where error.isUnauthorized {
            throw error
        } catch {
            items = [:]
        }
        return StatisticsArchivePage(rows: response.rows, titles: items.mapValues(\.name), posters: posters(for: items),
            nextCursor: response.rows.count == 100 ? response.rows.last?.cursor : nil)
    }

    static func posterItemKey(_ id: String) -> String? {
        guard DeepLinkRoute.isItemID(id) else { return nil }
        return id.replacingOccurrences(of: "-", with: "").lowercased()
    }

    func sessionPosters(itemIDs: [String]) async throws -> [String: URL] {
        let items = try await sessionItems(itemIDs: itemIDs)
        try checkContext()
        return posters(for: items)
    }

    private func sessionItems(itemIDs: [String]) async throws -> [String: JellyfinItem] {
        let ids = Array(Set(itemIDs.compactMap(Self.posterItemKey))).sorted()
        var items: [String: JellyfinItem] = [:]
        // Only use returned items. Old sessions can refer to removed or now-restricted catalog entries.
        for start in stride(from: 0, to: ids.count, by: 100) {
            let batch = ids[start..<min(start + 100, ids.count)]
            let result = try await request(JellyfinEndpoint.items(userID: profile.userID,
                query: ItemQuery(ids: Array(batch), enableTotalRecordCount: false, enableUserData: false, fields: "")),
                as: JellyfinItemsResponse.self)
            let requested = Set(batch)
            for item in result.items {
                if let id = Self.posterItemKey(item.id), requested.contains(id) { items[id] = item }
            }
        }
        return items
    }

    private func posters(for items: [String: JellyfinItem]) -> [String: URL] {
        guard isCurrent(), let baseURL = client.verifiedBaseURL, let token, client.accessToken == token else { return [:] }
        let images = JellyfinImageService(baseURLProvider: { baseURL }, accessTokenProvider: { token })
        return items.compactMapValues { item in
            // A series poster gives episodes portrait artwork without revealing an episode still.
            if item.type == .episode {
                guard let series = item.seriesId.flatMap(Self.posterItemKey), let tag = item.seriesPrimaryImageTag else { return nil }
                return images.imageURL(itemID: series, tag: tag, maxWidth: ImageWidth.thumbnail)
            }
            return images.posterURL(for: item, maxWidth: ImageWidth.thumbnail)
        }
    }

    func dashboardActivity(_ window: StatisticsDashboardWindow) async throws -> StatisticsDashboardPage<StatisticsDashboardActivity> {
        try await requireAdministrator()
        return try await dashboard(.dashboard(.admin, "activity", window, nil), window: window)
    }

    func dashboardUsers(_ window: StatisticsDashboardWindow, after: String?) async throws -> StatisticsDashboardPage<StatisticsDashboardUsers> {
        try await requireAdministrator()
        let page: StatisticsDashboardPage<StatisticsDashboardUsers> = try await dashboard(
            .dashboard(.admin, "users", window, after), window: window)
        guard page.data.rows.count <= 100,
              page.data.nextUser == nil || page.data.nextUser != after && page.data.nextUser == page.data.rows.last?.userId else {
            throw StatisticsServiceError.invalidReport
        }
        return page
    }

    func dashboardTraffic(_ window: StatisticsDashboardWindow, scope: StatisticsObservedHistoryScope,
                          legacy: Bool, after: String?) async throws -> StatisticsDashboardPage<StatisticsDashboardTraffic> {
        if scope == .admin { try await requireAdministrator() }
        let page: StatisticsDashboardPage<StatisticsDashboardTraffic>
        if legacy {
            let summary = try await request(StatisticsEndpoint.legacyTraffic(scope, "summary", window, nil),
                                            as: StatisticsLegacyTrafficSummary.self)
            let delivery = try await request(StatisticsEndpoint.legacyTraffic(scope, "delivery", window, after),
                                             as: StatisticsLegacyDeliveryReport.self)
            guard [summary.fromUtcMs, delivery.fromUtcMs].allSatisfy({ $0 == window.from }),
                  [summary.untilUtcMs, delivery.untilUtcMs].allSatisfy({ $0 == window.until }) else {
                throw StatisticsServiceError.invalidReport
            }
            let stream = summary.stream, received = delivery.totals
            let total = StatisticsTrafficSample(key: nil, utcDay: nil, userId: nil, name: nil,
                activeStreamMs: stream.activeStreamMs, activeSessions: nil, bitrateCoveredMs: stream.bitrateCoveredMs,
                estimatedBytes: stream.estimatedBytes, tracearrEstimatedBytes: nil, tracearrSessionsWithEstimate: nil,
                tracearrSessions: nil, weightedAdvertisedBps: stream.weightedAdvertisedBps,
                peakAdvertisedBps: stream.peakAdvertisedBps, measuredBytes: received.measuredBytes,
                eligibleRequests: received.eligibleRequests, measuredRequests: received.measuredRequests)
            page = .init(fromUtcMs: window.from, untilUtcMs: window.until, collectionCoveredMs: nil, timeZone: "UTC",
                         bucket: .day, data: .init(meterEnabled: delivery.enabled, totals: total, days: delivery.days,
                                                   users: delivery.users, nextUser: delivery.nextUser))
        } else {
            page = try await dashboard(.dashboard(scope, "traffic", window, after), window: window)
        }
        let data = page.data
        guard data.totals.userId == nil, data.days.allSatisfy({ $0.userId == nil }),
              scope == .admin || (data.users == nil && data.nextUser == nil),
              (data.users?.count ?? 0) <= 100,
              data.nextUser == nil || data.nextUser != after && data.nextUser == data.users?.last?.userId else {
            throw StatisticsServiceError.invalidReport
        }
        return page
    }

    private func dashboard<T: Decodable>(_ endpoint: StatisticsEndpoint, window: StatisticsDashboardWindow)
        async throws -> StatisticsDashboardPage<T> {
        do {
            let page = try await request(endpoint, as: StatisticsDashboardPage<T>.self)
            guard page.matches(window) else { throw StatisticsServiceError.invalidReport }
            return page
        } catch let error as APIError where error.isNotFound {
            throw StatisticsServiceError.invalidReport
        }
    }

    func playbackReport(range: StatisticsRange) async throws -> StatisticsPlaybackReport {
        try await requireAdministrator()
        let bounds = try await query("""
            SELECT MIN(DateCreated) AS Earliest, MAX(DateCreated) AS Latest, COUNT(*) AS Retained
            FROM PlaybackActivity
            """)
        // Every statement is a fixed SELECT. Counts are recording rows (sessions), never inferred
        // completions. Invalid durations remain visible in coverage instead of becoming watch time.
        let columns = """
            COUNT(*) AS Sessions,
            COALESCE(SUM(CASE WHEN PlayDuration >= 0 THEN PlayDuration ELSE 0 END),0) AS Seconds,
            SUM(CASE WHEN PlaybackMethod = 'DirectPlay' THEN 1 ELSE 0 END) AS Direct,
            SUM(CASE WHEN PlaybackMethod LIKE 'Transcode%' THEN 1 ELSE 0 END) AS Transcoded,
            MAX(DateCreated) AS LastActivity, COUNT(DISTINCT NULLIF(UserId,'')) AS Viewers
            """
        let groups: [(String, String, String)] = [
            ("day", "substr(DateCreated,1,10)", "substr(DateCreated,1,10)"),
            ("weekday", "strftime('%w',DateCreated)", "strftime('%w',DateCreated)"),
            ("hour", "strftime('%H',DateCreated)", "strftime('%H',DateCreated)"),
            ("client", "COALESCE(ClientName,'—')", "COALESCE(ClientName,'—')"),
            ("method", "COALESCE(PlaybackMethod,'—')", "COALESCE(PlaybackMethod,'—')"),
            ("user", "COALESCE(UserId,'')", "COALESCE(UserId,'')"),
            ("content", "COALESCE(ItemId,'')", "MAX(COALESCE(ItemName,'—'))"),
            ("invalid", "'invalid'", "'invalid'")
        ]
        var selects = ["SELECT 'total' AS Kind, 'total' AS Key, 'total' AS Label, \(columns) FROM filtered"]
        for (kind, key, label) in groups {
            let condition = kind == "invalid" ? " WHERE PlayDuration IS NULL OR PlayDuration < 0" : ""
            selects.append("SELECT '\(kind)' AS Kind, \(key) AS Key, \(label) AS Label, \(columns) FROM filtered\(condition) GROUP BY \(key)")
        }
        let table = try await query("WITH filtered AS (SELECT * FROM PlaybackActivity WHERE \(range.sqlPredicate)) "
                                    + selects.joined(separator: " UNION ALL "))
        let breakdowns = try table.rows.map { row -> StatisticsBreakdown in
            guard let kind = table.string(row, "Kind"), let key = table.string(row, "Key"),
                  let count = table.integer(row, "Sessions"), let seconds = table.integer(row, "Seconds") else {
                throw StatisticsServiceError.invalidReport
            }
            return StatisticsBreakdown(kind: kind, key: key, label: table.string(row, "Label") ?? "—",
                sessions: Int(clamping: count), seconds: max(0, seconds),
                direct: Int(clamping: table.integer(row, "Direct") ?? 0),
                transcoded: Int(clamping: table.integer(row, "Transcoded") ?? 0),
                lastActivity: table.string(row, "LastActivity") ?? "—",
                viewers: Int(clamping: table.integer(row, "Viewers") ?? 0))
        }
        guard let row = bounds.rows.first else { throw StatisticsServiceError.invalidReport }
        return StatisticsPlaybackReport(earliest: bounds.string(row, "Earliest"), latest: bounds.string(row, "Latest"),
            retainedSessions: Int(clamping: bounds.integer(row, "Retained") ?? 0),
            invalidDurations: breakdowns.first(where: { $0.kind == "invalid" })?.sessions ?? 0, breakdowns: breakdowns)
    }

    func downloads(startIndex: Int) async throws -> StatisticsDownloadPage {
        try await requireAdministrator()
        let result = try await request(StatisticsEndpoint.activity(start: max(0, startIndex)), as: StatisticsActivityDTO.self)
        return StatisticsDownloadPage(events: result.items.filter { $0.type == "UserDownloadingContent" },
                                      scannedCount: result.items.count, totalCount: result.totalRecordCount)
    }

    func librarySnapshot() async throws -> StatisticsLibrarySnapshot {
        try await requireAdministrator()
        let snapshot: StatisticsLibrarySnapshot
        do {
            snapshot = try await scanVisibleLibraries()
        } catch let error as APIError where error.isUnauthorized {
            // Items can return 401 for a restricted library even when the session is valid.
            try await requireAdministrator()
            throw StatisticsServiceError.libraryAccessDenied
        }
        // A catalog scan can take several requests. Recheck the role before publishing it.
        try await requireAdministrator()
        return snapshot
    }

    private func scanVisibleLibraries() async throws -> StatisticsLibrarySnapshot {
        // The non-recursive user root lists the collection folders visible to this profile.
        // The management endpoint lists every folder, including those this admin cannot browse.
        let root = try await request(JellyfinEndpoint.items(userID: profile.userID,
            query: ItemQuery(enableUserData: false, fields: "", collapseBoxSetItems: nil, recursive: false)),
            as: JellyfinItemsResponse.self)
        let folders = root.items.filter { $0.type == .collectionFolder }
            .map { StatisticsLibraryFolder(name: $0.name, itemID: $0.id, collectionType: $0.collectionType) }
            .sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        var accumulator = StatisticsLibraryAccumulator()
        var budget = 20_000
        for folder in folders {
            var items: [JellyfinItem] = []
            var total = 0
            repeat {
                try checkContext()
                let limit = min(250, budget)
                let page = try await request(StatisticsEndpoint.libraryItems(userID: profile.userID,
                    parent: folder.id, start: items.count, limit: limit), as: JellyfinItemsResponse.self)
                total = page.totalRecordCount
                items.append(contentsOf: page.items)
                budget -= page.items.count
                if page.items.isEmpty || items.count >= total || budget <= 0 { break }
            } while true
            accumulator.add(folder: folder, items: items, total: total, complete: items.count >= total)
        }
        return accumulator.snapshot()
    }

    private func query(_ sql: String) async throws -> StatisticsQueryTable {
        do {
            let table = try await request(StatisticsEndpoint.report(sql: sql), as: StatisticsQueryTable.self)
            // The plugin returns SQL errors in a 200 response. Never treat one as an empty server.
            guard !table.columns.isEmpty else { throw StatisticsServiceError.invalidReport }
            return table
        } catch let error as APIError where error.isNotFound {
            throw StatisticsServiceError.sourceUnavailable
        }
    }

    static func sameID(_ lhs: String, _ rhs: String) -> Bool {
        lhs.replacingOccurrences(of: "-", with: "").lowercased()
            == rhs.replacingOccurrences(of: "-", with: "").lowercased()
    }
    private static func literal(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "''") + "'" }
}

private struct FreshStatisticsEndpoint: APIEndpoint {
    let base: any APIEndpoint
    var path: String { base.path }
    var method: HTTPMethod { base.method }
    var queryItems: [URLQueryItem]? { base.queryItems }
    var body: (any Encodable & Sendable)? { base.body }
    var bypassesResponseCache: Bool { true }
}

private enum StatisticsEndpoint: APIEndpoint {
    case report(sql: String), activity(start: Int), libraryItems(userID: String, parent: String, start: Int, limit: Int)
    case observedCapabilities, observedHistory(StatisticsObservedHistoryRequest, cursor: String?)
    case archivedHistory(StatisticsArchiveQuery, before: Int64?)
    case dashboard(StatisticsObservedHistoryScope, String, StatisticsDashboardWindow, String?)
    case legacyTraffic(StatisticsObservedHistoryScope, String, StatisticsDashboardWindow, String?)
    var path: String {
        switch self {
        case .report: "/user_usage_stats/submit_custom_query"
        case .activity: "/System/ActivityLog/Entries"
        case .libraryItems: "/Items"
        case .observedCapabilities: "/Mediaflow/v1/statistics/capabilities"
        case .observedHistory(let selection, _): "/Mediaflow/v1/statistics/\(selection.scope.rawValue)/history/page"
        case .archivedHistory(let selection, _): "/Mediaflow/v1/statistics/\(selection.scope.rawValue)/imported"
        case .dashboard(let scope, let report, _, _): "/Mediaflow/v1/statistics/\(scope.rawValue)/dashboard/\(report)"
        case .legacyTraffic(let scope, let report, _, _): "/Mediaflow/v1/statistics/\(scope.rawValue)/\(report)"
        }
    }
    var method: HTTPMethod { if case .report = self { .post } else { .get } }
    var body: (any Encodable & Sendable)? {
        if case .report(let sql) = self { StatisticsQueryBody(CustomQueryString: sql, ReplaceUserId: false) } else { nil }
    }
    var queryItems: [URLQueryItem]? {
        switch self {
        case .dashboard(_, let report, let window, let after):
            var items = dashboardDates(window, after: after)
            if window.includeUndated && report != "traffic" { items.append(.init(name: "includeUndated", value: "true")) }
            return items
        case .legacyTraffic(_, _, let window, let after):
            return dashboardDates(window, after: after)
        default: break
        }
        if case .archivedHistory(let query, let before) = self {
            var items = [URLQueryItem(name: "from", value: String(query.from)),
                         URLQueryItem(name: "until", value: String(query.until))]
            if query.includeUndated { items.append(.init(name: "includeUndated", value: "true")) }
            if let before { items.append(.init(name: "before", value: String(before))) }
            return items
        }
        if case .observedHistory(let selection, let cursor) = self {
            let dates = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
            let filters = selection.filters
            let values: [(String, String?)] = [
                ("from", selection.window.from.map(dates.format)),
                ("to", dates.format(selection.window.to)),
                ("limit", "100"),
                ("cursor", cursor),
                ("search", filters.search),
                ("userId", selection.scope == .admin ? filters.userID : nil),
                ("client", filters.client),
                ("method", filters.method),
                ("sort", filters.sort.rawValue)
            ]
            return values.compactMap { name, value in
                guard let value, !value.isEmpty else { return nil }
                return URLQueryItem(name: name, value: value)
            }
        }
        if case .libraryItems(let userID, let parent, let start, let limit) = self {
            return [.init(name: "UserId", value: userID), .init(name: "ParentId", value: parent), .init(name: "StartIndex", value: String(start)),
                    .init(name: "Limit", value: String(limit)), .init(name: "Recursive", value: "true"),
                    .init(name: "Filters", value: "IsNotFolder"), .init(name: "IsMissing", value: "false"),
                    .init(name: "IsVirtualItem", value: "false"), .init(name: "EnableUserData", value: "false"),
                    .init(name: "CollapseBoxSetItems", value: "false"), .init(name: "SortBy", value: "SortName"),
                    .init(name: "SortOrder", value: "Ascending"),
                    .init(name: "Fields", value: "MediaSources,MediaStreams,Genres,DateCreated")]
        }
        guard case .activity(let start) = self else { return nil }
        // Older Jellyfin versions ignore Type. Filter each returned page again, keeping the raw
        // cursor/count, so a page without downloads never falsely means no download history.
        return [.init(name: "StartIndex", value: String(start)), .init(name: "Limit", value: "100"),
                .init(name: "Type", value: "UserDownloadingContent")]
    }

    private func dashboardDates(_ window: StatisticsDashboardWindow, after: String?) -> [URLQueryItem] {
        var dates = [URLQueryItem(name: "from", value: String(window.from)),
                     URLQueryItem(name: "until", value: String(window.until))]
        if let after { dates.append(.init(name: "afterUser", value: after)) }
        return dates
    }
}

private struct StatisticsLegacyTrafficSummary: Decodable {
    let fromUtcMs: Int64
    let untilUtcMs: Int64
    let stream: StatisticsTrafficSample
}

private struct StatisticsLegacyDeliveryReport: Decodable {
    let fromUtcMs: Int64
    let untilUtcMs: Int64
    let enabled: Bool
    let totals: StatisticsTrafficSample
    let days: [StatisticsTrafficSample]
    let users: [StatisticsTrafficSample]?
    let nextUser: String?
}

private struct StatisticsArchiveResponse: Decodable {
    let rows: [StatisticsArchivedSession]
}

private struct StatisticsQueryBody: Encodable, Sendable {
    let CustomQueryString: String
    let ReplaceUserId: Bool
}

private struct StatisticsActivityDTO: Decodable {
    let items: [StatisticsDownloadEvent]
    let totalRecordCount: Int
    enum CodingKeys: String, CodingKey { case items = "Items", totalRecordCount = "TotalRecordCount" }
}

/// Playback Reporting's actual wire spelling is `colums`. Some builds return numeric cells as
/// strings. Decode both explicitly; do not silently coerce malformed records to zero.
struct StatisticsQueryTable: Decodable {
    let columns: [String]
    let rows: [[StatisticsQueryCell]]
    enum CodingKeys: String, CodingKey { case columns = "colums", rows = "results" }
    func string(_ row: [StatisticsQueryCell], _ name: String) -> String? {
        guard let index = columns.firstIndex(of: name), row.indices.contains(index) else { return nil }
        return row[index].string
    }
    func integer(_ row: [StatisticsQueryCell], _ name: String) -> Int64? {
        string(row, name).flatMap(Int64.init)
    }
}

enum StatisticsQueryCell: Decodable {
    case value(String), null
    init(from decoder: Decoder) throws {
        let cell = try decoder.singleValueContainer()
        if cell.decodeNil() { self = .null }
        else if let value = try? cell.decode(String.self) { self = .value(value) }
        else { self = .value(String(try cell.decode(Int64.self))) }
    }
    var string: String? { if case .value(let value) = self { value } else { nil } }
}

private struct StatisticsSessionDTO: Decodable {
    let id: String?
    let userName: String?
    let client: String?
    let deviceName: String?
    let remoteEndPoint: String?
    let lastPlaybackCheckIn: String?
    let nowPlayingItem: Item?
    let playState: State?
    let transcodingInfo: Transcode?
    enum CodingKeys: String, CodingKey {
        case id = "Id", userName = "UserName", client = "Client", deviceName = "DeviceName"
        case remoteEndPoint = "RemoteEndPoint", lastPlaybackCheckIn = "LastPlaybackCheckIn"
        case nowPlayingItem = "NowPlayingItem", playState = "PlayState", transcodingInfo = "TranscodingInfo"
    }
    struct Item: Decodable {
        let id: String?
        let name: String?
        let seriesName: String?
        let runTimeTicks: Int64?
        let mediaSources: [MediaSource]?
        enum CodingKeys: String, CodingKey {
            case id = "Id", name = "Name", seriesName = "SeriesName", runTimeTicks = "RunTimeTicks", mediaSources = "MediaSources"
        }
    }
    struct State: Decodable {
        let isPaused: Bool?
        let positionTicks: Int64?
        let playMethod: String?
        let mediaSourceID: String?
        enum CodingKeys: String, CodingKey {
            case isPaused = "IsPaused", positionTicks = "PositionTicks", playMethod = "PlayMethod", mediaSourceID = "MediaSourceId"
        }
    }
    struct Transcode: Decodable {
        let bitrate: Int?
        enum CodingKeys: String, CodingKey { case bitrate = "Bitrate" }
    }
    var stream: StatisticsLiveStream? {
        guard let item = nowPlayingItem, let id else { return nil }
        let method = StatisticsPlaybackMethod(playState?.playMethod)
        // Never substitute a movie's original bitrate for the bitrate of its transcode. A
        // multi-version item needs an exact source match before its bitrate is usable.
        let source = item.mediaSources?.first { $0.id == playState?.mediaSourceID }
            ?? (item.mediaSources?.count == 1 ? item.mediaSources?.first : nil)
        let bitrate = method == .transcode ? transcodingInfo?.bitrate : source?.bitrate
        return StatisticsLiveStream(id: id, itemID: item.id, userName: userName, title: item.seriesName ?? item.name ?? "—",
            subtitle: item.seriesName == nil ? nil : item.name, client: client, device: deviceName,
            paused: playState?.isPaused, positionTicks: playState?.positionTicks, runtimeTicks: item.runTimeTicks,
            method: method, bitrate: bitrate.flatMap { $0 > 0 ? $0 : nil }, bitrateIsSource: method != .transcode,
            network: StatisticsNetwork.classify(remoteEndPoint), lastCheckIn: lastPlaybackCheckIn.flatMap(ISODateParser.parse))
    }
}
