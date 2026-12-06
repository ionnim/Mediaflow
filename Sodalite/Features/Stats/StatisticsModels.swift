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
