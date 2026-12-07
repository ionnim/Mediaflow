import Foundation

enum StatisticsRole: Equatable {
    case checking, viewer, administrator, denied
}

enum StatisticsSection: String, CaseIterable, Identifiable {
    case live, history, activity, users, traffic, downloads, library, personal
    var id: String { rawValue }
    var title: String {
        switch self {
        case .live: String(localized: "stats.server.live", defaultValue: "Watching now")
        case .history: String(localized: "stats.server.history", defaultValue: "History")
        case .activity: String(localized: "stats.server.activity", defaultValue: "Activity")
        case .users: String(localized: "stats.server.users", defaultValue: "Users")
        case .traffic: String(localized: "stats.server.traffic", defaultValue: "Traffic")
        case .downloads: String(localized: "stats.server.downloads", defaultValue: "Downloads")
        case .library: String(localized: "stats.server.library", defaultValue: "Library")
        case .personal: String(localized: "stats.server.personal", defaultValue: "Your statistics")
        }
    }
}

enum StatisticsPeriod: String, CaseIterable, Identifiable {
    case week, month, year, all, custom
    var id: String { rawValue }
    var title: String {
        switch self {
        case .week: String(localized: "stats.period.week", defaultValue: "7 days")
        case .month: String(localized: "stats.period.month", defaultValue: "30 days")
        case .year: String(localized: "stats.period.year", defaultValue: "Year")
        case .all: String(localized: "stats.period.all", defaultValue: "All available")
        case .custom: String(localized: "stats.period.custom", defaultValue: "Date range")
        }
    }
}

/// Playback Reporting stores a server-local clock without an offset. Never infer UTC or the
/// device's time zone from it. Date-only custom bounds refer to the server's calendar.
struct StatisticsRange: Equatable, Hashable {
    var period: StatisticsPeriod = .month
    var start = Calendar.current.date(byAdding: .day, value: -29, to: .now) ?? .now
    var end = Date.now

    var sqlPredicate: String {
        switch period {
        case .week: "DateCreated >= date('now','localtime','-6 days') AND DateCreated <= datetime('now','localtime')"
        case .month: "DateCreated >= date('now','localtime','-29 days') AND DateCreated <= datetime('now','localtime')"
        case .year: "DateCreated >= date('now','localtime','-1 year') AND DateCreated <= datetime('now','localtime')"
        case .all: "1 = 1"
        case .custom: "DateCreated >= '\(Self.day(start))' AND DateCreated < date('\(Self.day(max(start, end)))','+1 day')"
        }
    }

    static func day(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}

enum StatisticsPlaybackMethod: String, CaseIterable, Identifiable {
    case directPlay, directStream, transcode, unknown
    var id: String { rawValue }
    init(_ raw: String?) {
        let value = (raw ?? "").lowercased()
        if value.hasPrefix("directplay") { self = .directPlay }
        else if value.hasPrefix("directstream") { self = .directStream }
        else if value.hasPrefix("transcode") { self = .transcode }
        else { self = .unknown }
    }
    var title: String {
        switch self {
        case .directPlay: "Direct Play"
        case .directStream: "Direct Stream"
        case .transcode: "Transcode"
        case .unknown: String(localized: "stats.value.unavailable", defaultValue: "Not reported")
        }
    }
}

/// Only decoded by the administrator service. Remote addresses never leave this service's
/// in-memory mapping; the UI receives a coarse network state, with no external geocoding.
struct StatisticsLiveStream: Identifiable, Equatable {
    let id: String
    let itemID: String?
    let userName: String?
    let title: String
    let subtitle: String?
    let client: String?
    let device: String?
    let paused: Bool?
    let positionTicks: Int64?
    let runtimeTicks: Int64?
    let method: StatisticsPlaybackMethod
    let bitrate: Int?
    let bitrateIsSource: Bool
    let network: StatisticsNetwork
    let lastCheckIn: Date?

    var progress: Double? {
        guard let positionTicks, let runtimeTicks, runtimeTicks > 0 else { return nil }
        return min(1, max(0, Double(positionTicks) / Double(runtimeTicks)))
    }
}

enum StatisticsNetwork: Equatable {
    case local, locationUnavailable, unknown

    static func classify(_ endpoint: String?) -> Self {
        guard var host = endpoint?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else { return .unknown }
        // Jellyfin can report a bare address, an IPv4:port, or a bracketed IPv6:port.
        if host.contains("://"), let parsed = URL(string: host)?.host { host = parsed }
        if host.hasPrefix("["), let end = host.firstIndex(of: "]") {
            host = String(host[host.index(after: host.startIndex)..<end])
        } else if host.filter({ $0 == ":" }).count == 1, let colon = host.lastIndex(of: ":") {
            host = String(host[..<colon])
        }
        host = host.lowercased().components(separatedBy: "%")[0]
        if host.hasPrefix("::ffff:") { host = String(host.dropFirst(7)) }
        if host == "localhost" || host == "::1" { return .local }
        let octets = host.split(separator: ".").compactMap { Int($0) }
        if octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) {
            if octets[0] == 10 || octets[0] == 127
                || (octets[0] == 172 && (16...31).contains(octets[1]))
                || (octets[0] == 192 && octets[1] == 168)
                || (octets[0] == 169 && octets[1] == 254) { return .local }
            return .locationUnavailable
        }
        if host.contains(":"), host.hasPrefix("fc") || host.hasPrefix("fd") || host.hasPrefix("fe8")
            || host.hasPrefix("fe9") || host.hasPrefix("fea") || host.hasPrefix("feb") { return .local }
        return .locationUnavailable
    }

    var title: String {
        switch self {
        case .local: String(localized: "stats.network.local", defaultValue: "Local connection")
        case .locationUnavailable: String(localized: "stats.network.noLocation", defaultValue: "Location unavailable")
        case .unknown: String(localized: "stats.network.unknown", defaultValue: "Connection not reported")
        }
    }
}

struct StatisticsHistoryRow: Identifiable, Equatable {
    let id: Int64
    let serverDate: String
    let userID: String
    let itemID: String
    let itemType: String
    let title: String
    let client: String
    let device: String
    let rawMethod: String
    /// Source duration, not position, completion, bytes, or deduplicated person-time.
    let duration: Int64?
    var method: StatisticsPlaybackMethod { StatisticsPlaybackMethod(rawMethod) }
}

struct StatisticsHistoryPage {
    var rows: [StatisticsHistoryRow]
    let hasMore: Bool
}

enum StatisticsHistorySource: String, CaseIterable, Identifiable {
    case observed, playbackReporting

    var id: String { rawValue }
    var title: String {
        switch self {
        case .observed: String(localized: "stats.observed.source", defaultValue: "Mediaflow Statistics")
        case .playbackReporting: "Playback Reporting"
        }
    }
}

enum StatisticsObservedHistoryScope: String {
    case admin, personal = "self"
}

enum StatisticsHistorySort: String, CaseIterable, Identifiable {
    case newest, oldest, duration, title
    var id: String { rawValue }
    var title: String {
        switch self {
        case .newest: String(localized: "stats.sort.newest", defaultValue: "Newest first")
        case .oldest: String(localized: "stats.sort.oldest", defaultValue: "Oldest first")
        case .duration: String(localized: "stats.sort.duration", defaultValue: "Duration, descending")
        case .title: String(localized: "stats.sort.title", defaultValue: "Title")
        }
    }
}

struct StatisticsObservedHistoryFilters: Hashable {
    var search = ""
    var client = ""
    var userID = ""
    var method = ""
    var sort: StatisticsHistorySort = .newest
}

/// Keep the boundaries stable in every request made with the same cursor.
struct StatisticsObservedHistoryWindow: Equatable {
    let from: Date?
    let to: Date

    init(range: StatisticsRange, asOf: Date, calendar: Calendar = .current) {
        let today = calendar.startOfDay(for: asOf)
        switch range.period {
        case .week:
            from = calendar.date(byAdding: .day, value: -6, to: today)
            to = asOf
        case .month:
            from = calendar.date(byAdding: .day, value: -29, to: today)
            to = asOf
        case .year:
            from = calendar.date(byAdding: .year, value: -1, to: asOf)
            to = asOf
        case .all:
            from = nil
            to = asOf
        case .custom:
            let firstDay = calendar.startOfDay(for: range.start)
            let lastDay = calendar.startOfDay(for: max(range.start, range.end))
            from = firstDay
            let dayAfter = calendar.date(byAdding: .day, value: 1, to: lastDay) ?? lastDay
            to = min(dayAfter, asOf)
        }
    }
}

struct StatisticsObservedCapabilities: Decodable {
    let apiVersion: Int
    let serverId: String
    let coverage: StatisticsObservedCoverage
    let statisticsVersion: Int?
    let features: [String]?

    func supports(_ feature: String) -> Bool { features?.contains(feature) == true }
}

struct StatisticsObservedCoverage: Decodable, Equatable {
    struct Gap: Decodable, Equatable {
        let start: String
        let end: String?

        var isValid: Bool {
            guard let start = ISODateParser.parse(start) else { return false }
            guard let end else { return true }
            return ISODateParser.parse(end).map { $0 >= start } ?? false
        }
    }

    let collectionStartedAt: String?
    let earliestRecordedAt: String?
    let latestRecordedAt: String?
    let retainedSince: String?
    let gaps: [Gap]
    let gapsTruncated: Bool?
    let asOf: String

    var snapshotDate: Date? { ISODateParser.parse(asOf) }
    var isValid: Bool {
        snapshotDate != nil && [collectionStartedAt, earliestRecordedAt, latestRecordedAt, retainedSince]
            .compactMap { $0 }.allSatisfy { ISODateParser.parse($0) != nil }
            && gaps.allSatisfy(\.isValid)
    }

    var retentionBoundary: String? {
        guard let retainedSince else { return nil }
        guard let cutoff = ISODateParser.parse(retainedSince),
              let collectionStart = collectionStartedAt.flatMap(ISODateParser.parse) else { return retainedSince }
        return cutoff > collectionStart ? retainedSince : nil
    }
}

struct StatisticsObservedHistoryRow: Decodable, Identifiable, Equatable {
    let id: String
    let userId: String?
    let userName: String?
    let itemId: String
    let title: String
    let itemType: String
    let client: String?
    let device: String?
    let playMethod: String?
    let startedAt: String
    let endedAt: String?
    let activeSeconds: Int64
    let positionTicks: Int64?
    let runtimeTicks: Int64?
    let isIncomplete: Bool

    var method: StatisticsPlaybackMethod { StatisticsPlaybackMethod(playMethod) }
    var progress: Double? {
        guard let positionTicks, positionTicks >= 0, let runtimeTicks, runtimeTicks > 0 else { return nil }
        return min(1, Double(positionTicks) / Double(runtimeTicks))
    }

    var isValid: Bool {
        guard activeSeconds >= 0, let start = ISODateParser.parse(startedAt) else { return false }
        guard let endedAt else { return true }
        return ISODateParser.parse(endedAt).map { $0 >= start } ?? false
    }
}

struct StatisticsObservedHistoryPage: Decodable {
    var rows: [StatisticsObservedHistoryRow]
    let nextCursor: String?
    let totalSessions: Int
    let activeSeconds: Int64
    let coverage: StatisticsObservedCoverage
}

struct StatisticsObservedHistoryRequest: Equatable {
    let scope: StatisticsObservedHistoryScope
    let range: StatisticsRange
    let filters: StatisticsObservedHistoryFilters
    let window: StatisticsObservedHistoryWindow
}

struct StatisticsObservedHistory {
    let request: StatisticsObservedHistoryRequest
    var page: StatisticsObservedHistoryPage
}

struct StatisticsArchiveQuery: Equatable {
    // The existing Jellyfin plugin accepts at most 366 days in a request.
    private static let maximumSpan: Int64 = 366 * 86_400_000
    let scope: StatisticsObservedHistoryScope
    let earliest: Int64
    let until: Int64
    let includeUndated: Bool
    var from: Int64 { max(earliest, until - Self.maximumSpan) }

    init(_ selection: StatisticsObservedHistoryRequest) {
        scope = selection.scope
        earliest = max(0, selection.window.from.map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0)
        until = Int64(selection.window.to.timeIntervalSince1970 * 1000)
        includeUndated = selection.range.period == .all
    }

    private init(scope: StatisticsObservedHistoryScope, earliest: Int64, until: Int64) {
        self.scope = scope
        self.earliest = earliest
        self.until = until
        includeUndated = false
    }

    var earlier: Self? {
        guard from > earliest else { return nil }
        return Self(scope: scope, earliest: earliest, until: from)
    }
}

struct StatisticsArchivedSession: Decodable, Equatable, Identifiable {
    let cursor: Int64
    let itemId: String
    let userId: String
    let source: String?
    let sourceStart: String?
    let startedUtcMs: Int64?
    let reportedDurationMs: Int64?
    let client: String?
    let method: String?
    var id: Int64 { cursor }
    var titleKey: String { itemId.replacingOccurrences(of: "-", with: "").lowercased() }
    var date: Date? { startedUtcMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
}

struct StatisticsArchivePage {
    let rows: [StatisticsArchivedSession]
    let titles: [String: String]
    var posters: [String: URL] = [:]
    let nextCursor: Int64?
}

struct StatisticsArchiveHistory {
    var query: StatisticsArchiveQuery
    var rows: [StatisticsArchivedSession] = []
    var titles: [String: String] = [:]
    var posters: [String: URL] = [:]
    var cursor: Int64?
    var canLoadMore: Bool { cursor != nil || query.earlier != nil }
}

struct StatisticsSessionHistoryRow: Identifiable {
    let id: String
    let itemID: String
    let title: String?
    let viewer: String?
    let client: String?
    let device: String?
    let started: Date?
    let undatedStart: String?
    let endedAt: String?
    let method: StatisticsPlaybackMethod
    let duration: Int64?
    let progress: Double?
    let isIncomplete: Bool
    let importedSource: String?

    init(_ row: StatisticsObservedHistoryRow) {
        id = "recorded:\(row.id)"
        itemID = row.itemId
        title = row.title
        viewer = row.userName
        client = row.client
        device = row.device
        started = ISODateParser.parse(row.startedAt)
        undatedStart = nil
        endedAt = row.endedAt
        method = row.method
        duration = row.activeSeconds
        progress = row.progress
        isIncomplete = row.isIncomplete
        importedSource = nil
    }

    init(_ row: StatisticsArchivedSession, title: String?, viewer: String?) {
        id = "imported:\(row.cursor)"
        itemID = row.titleKey
        self.title = title
        self.viewer = viewer
        client = row.client
        device = nil
        started = row.date
        undatedStart = row.sourceStart
        endedAt = nil
        method = StatisticsPlaybackMethod(row.method)
        duration = row.reportedDurationMs.map { $0 / 1000 }
        progress = nil
        isIncomplete = false
        importedSource = row.source ?? ""
    }

    var startedLabel: String {
        started?.formatted(date: .abbreviated, time: .shortened) ?? undatedStart ?? "—"
    }

    var sourceLabel: String? {
        switch importedSource {
        case nil: nil
        case "tracearr": "Tracearr"
        case "playbackReporting": "Playback Reporting"
        default: String(localized: "stats.history.imported", defaultValue: "Imported session")
        }
    }

    var durationLabel: LocalizedStringResource {
        importedSource != nil ? .init("stats.history.reportedDuration", defaultValue: "Reported duration")
                              : .init("stats.observed.activeTime", defaultValue: "Observed active time")
    }

    func sortedBefore(_ other: Self, by sort: StatisticsHistorySort) -> Bool {
        switch sort {
        case .duration:
            if duration != other.duration { return (duration ?? -1) > (other.duration ?? -1) }
        case .title:
            let order = (title ?? "").localizedStandardCompare(other.title ?? "")
            if order != .orderedSame { return order == .orderedAscending }
        case .newest, .oldest: break
        }
        if started != other.started {
            guard let started else { return false }
            guard let otherStart = other.started else { return true }
            return sort == .oldest ? started < otherStart : started > otherStart
        }
        return id < other.id
    }
}

struct StatisticsBreakdown: Identifiable, Equatable {
    let kind: String
    let key: String
    let label: String
    let sessions: Int
    let seconds: Int64
    let direct: Int
    let transcoded: Int
    let lastActivity: String
    let viewers: Int
    var id: String { kind + ":" + key }
    var directRate: Double? { sessions > 0 ? Double(direct) / Double(sessions) : nil }
}

struct StatisticsPlaybackReport {
    let earliest: String?
    let latest: String?
    let retainedSessions: Int
    let invalidDurations: Int
    let breakdowns: [StatisticsBreakdown]
    func rows(_ kind: String) -> [StatisticsBreakdown] { breakdowns.filter { $0.kind == kind } }
    var total: StatisticsBreakdown? { rows("total").first }
}

struct StatisticsDashboardWindow: Equatable {
    let from: Int64
    let until: Int64
    let includeUndated: Bool

    init(range: StatisticsRange, asOf: Date, legacy: Bool = false) {
        let selection = StatisticsObservedHistoryWindow(range: range, asOf: asOf)
        until = Int64(selection.to.timeIntervalSince1970 * 1000)
        let start = selection.from.map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0
        from = max(0, start, legacy ? until - 366 * 86_400_000 : 0)
        includeUndated = range.period == .all && !legacy
    }

    var isValid: Bool { from < until }
}

struct StatisticsDashboardPage<Report: Decodable>: Decodable {
    let fromUtcMs: Int64
    let untilUtcMs: Int64
    let collectionCoveredMs: Int64?
    let timeZone: String
    let bucket: Bucket
    var data: Report

    enum Bucket: String, Decodable { case day, month }

    func matches(_ window: StatisticsDashboardWindow) -> Bool {
        fromUtcMs == window.from && untilUtcMs == window.until && timeZone == "UTC"
            && (collectionCoveredMs.map { 0...max(0, untilUtcMs - fromUtcMs) ~= $0 } ?? true)
    }
}

struct StatisticsDashboardSessionTotals: Decodable {
    let observedSessions: Int
    let importedSessions: Int
    let importedWithDuration: Int
    let importedDurationMs: Int64?
    let undatedImportedSessions: Int
}

struct StatisticsDashboardActivity: Decodable {
    struct Count: Decodable, Identifiable {
        let key: String?
        let observed: Int
        let imported: Int
        var id: String { key ?? "" }
    }

    struct Pattern: Decodable {
        let weekday: Int
        let hour: Int
        let observed: Int
        let imported: Int
    }

    struct Title: Decodable, Identifiable {
        let itemId: String
        let name: String?
        let observed: Int
        let imported: Int
        let viewers: Int
        var id: String { itemId }
    }

    struct VideoDecision: Decodable, Identifiable {
        let key: String
        let imported: Int
        var id: String { key }
    }

    struct Playback: Decodable {
        let activeStreamMs: Int64
        let peakConcurrentStreams: Int
        let observedViews: Int
        let partialViews: Int
        let completedViews: Int
    }

    let sessionTotals: StatisticsDashboardSessionTotals
    let starts: [Count]
    let patterns: [Pattern]
    let clients: [Count]
    let methods: [Count]
    let videoDecisions: [VideoDecision]
    let titles: [Title]
    let playback: Playback
}

struct StatisticsDashboardUser: Decodable, Identifiable {
    let userId: String
    let name: String?
    let lastActivityUtcMs: Int64?
    let observedSessions: Int
    let importedSessions: Int
    let importedWithDuration: Int
    let importedDurationMs: Int64?
    let activeProfileMs: Int64
    let observedDirectPlay: Int
    let observedTranscode: Int
    let measuredBytes: Int64?
    let estimatedBytes: Int64?
    let tracearrEstimatedBytes: Int64?
    var id: String { userId }

    var directRate: Double? { rate(observedDirectPlay) }
    var transcodeRate: Double? { rate(observedTranscode) }

    private func rate(_ count: Int) -> Double? {
        observedSessions > 0 ? Double(count) / Double(observedSessions) : nil
    }
}

struct StatisticsDashboardUsers: Decodable {
    let sessionTotals: StatisticsDashboardSessionTotals
    var rows: [StatisticsDashboardUser]
    var nextUser: String?
}

struct StatisticsTrafficSample: Decodable, Identifiable {
    let key: String?
    let utcDay: String?
    let userId: String?
    let name: String?
    let activeStreamMs: Int64?
    let activeSessions: Int?
    let bitrateCoveredMs: Int64?
    let estimatedBytes: Int64?
    let tracearrEstimatedBytes: Int64?
    let tracearrSessionsWithEstimate: Int?
    let tracearrSessions: Int?
    let weightedAdvertisedBps: Double?
    let peakAdvertisedBps: Int?
    let measuredBytes: Int64?
    let eligibleRequests: Int?
    let measuredRequests: Int?
    var id: String { key ?? utcDay ?? userId ?? "" }
}

struct StatisticsDashboardTraffic: Decodable {
    let meterEnabled: Bool
    let totals: StatisticsTrafficSample
    let days: [StatisticsTrafficSample]
    var users: [StatisticsTrafficSample]?
    var nextUser: String?
}

struct StatisticsDownloadEvent: Decodable, Identifiable {
    let id: Int
    let name: String?
    let shortOverview: String?
    let type: String
    let date: String
    let userID: String?
    let itemID: String?
    enum CodingKeys: String, CodingKey {
        case id = "Id", name = "Name", shortOverview = "ShortOverview", type = "Type", date = "Date"
        case userID = "UserId", itemID = "ItemId"
    }
}

enum StatisticsFormatting {
    static func dateTime(_ stamp: String?) -> String {
        stamp.flatMap(ISODateParser.parse)?.formatted(date: .abbreviated, time: .shortened) ?? "—"
    }

    static func dateTime(milliseconds: Int64?) -> String {
        milliseconds.map { Date(timeIntervalSince1970: Double($0) / 1000)
            .formatted(date: .abbreviated, time: .shortened) } ?? "—"
    }

    static func bytes(_ count: Int64?) -> String {
        guard let count, count >= 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: count, countStyle: .decimal)
    }

    static func duration(_ seconds: Int64?) -> String {
        guard let seconds, seconds >= 0 else { return "—" }
        let hours = seconds / 3600, minutes = (seconds % 3600) / 60
        return hours > 0 ? "\(hours):\(String(format: "%02lld", minutes)):\(String(format: "%02lld", seconds % 60))"
            : "\(minutes):\(String(format: "%02lld", seconds % 60))"
    }
    static func hours(_ seconds: Int64) -> String {
        (Double(seconds) / 3600).formatted(.number.precision(.fractionLength(1)))
    }
    static func bitrate(_ bits: Int?) -> String {
        guard let bits, bits > 0 else { return "—" }
        return (Double(bits) / 1_000_000).formatted(.number.precision(.fractionLength(1))) + " Mbps"
    }
    static func percent(_ value: Double?) -> String {
        value.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "—"
    }
}
