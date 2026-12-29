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
    let target: StatisticsLivePlaybackTarget
    var id: String { target.sessionId }
    var itemID: String? { target.itemId }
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
    let deviceType: String?
    let clientVersion: String?
    let productionYear: Int?
    let seasonNumber: Int?
    let episodeNumber: Int?
    var media: StatisticsLiveMedia
    var avatarURL: URL?

    var progress: Double? {
        guard let positionTicks, let runtimeTicks, runtimeTicks > 0 else { return nil }
        return min(1, max(0, Double(positionTicks) / Double(runtimeTicks)))
    }
}

struct StatisticsLivePlaybackTarget: Codable, Hashable, Identifiable, Sendable {
    let sessionId: String
    let userId: String?
    let itemId: String?
    let playlistItemId: String?
    let mediaSourceId: String?
    let liveStreamId: String?

    var id: String { sessionId }

    private static func key(_ value: String?) -> String? {
        guard let value else { return nil }
        if let uuid = UUID(uuidString: value) { return uuid.uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
        return value.count == 32 && value.allSatisfy(\.isHexDigit) ? value.lowercased() : value
    }

    var viewerKey: String? { Self.key(userId) }

    func matches(_ target: Self) -> Bool {
        sessionId == target.sessionId && viewerKey == target.viewerKey && Self.key(itemId) == Self.key(target.itemId)
            && playlistItemId == target.playlistItemId && Self.key(mediaSourceId) == Self.key(target.mediaSourceId)
            && liveStreamId == target.liveStreamId
    }
}

struct StatisticsLiveMedia: Equatable {
    nonisolated struct Track: Equatable, Decodable, Sendable {
        var codec: String?
        var width: Int?
        var height: Int?
        var bitrate: Int?
        var framesPerSecond: Double?
        var range: String?
        var profile: String?
        var colorSpace: String?
        var bitDepth: Int?
        var channels: Int?
        var language: String?
        var sampleRate: Int?
        var sampledBitrate: Bool?

        init(codec: String?, width: Int? = nil, height: Int? = nil, channels: Int? = nil) {
            self.codec = codec
            self.width = width
            self.height = height
            self.channels = channels
        }

        init(_ stream: MediaStream) {
            self.init(codec: stream.codec, width: stream.width, height: stream.height, channels: stream.channels)
            bitrate = stream.bitRate
            framesPerSecond = stream.averageFrameRate ?? stream.realFrameRate
            range = stream.videoRangeType ?? stream.videoRange
            profile = stream.profile
            colorSpace = stream.colorSpace
            bitDepth = stream.bitDepth
            language = stream.language
            sampleRate = stream.sampleRate
        }

        func conflicts(with other: Track?) -> Bool {
            guard let other else { return false }
            if let codec, let otherCodec = other.codec, codec.caseInsensitiveCompare(otherCodec) != .orderedSame { return true }
            if let width, let otherWidth = other.width, width != otherWidth { return true }
            if let height, let otherHeight = other.height, height != otherHeight { return true }
            if let channels, let otherChannels = other.channels, channels != otherChannels { return true }
            return false
        }

        func sampled(over reported: Track?) -> Track {
            var result = self
            result.sampledBitrate = bitrate != nil
            guard let reported, !conflicts(with: reported) else { return result }
            result.codec = codec ?? reported.codec
            result.width = width ?? reported.width
            result.height = height ?? reported.height
            result.framesPerSecond = framesPerSecond ?? reported.framesPerSecond
            result.range = reported.range ?? range
            result.profile = profile ?? reported.profile
            result.colorSpace = colorSpace ?? reported.colorSpace
            result.bitDepth = bitDepth ?? reported.bitDepth
            result.channels = channels ?? reported.channels
            result.sampleRate = sampleRate ?? reported.sampleRate
            result.language = language ?? reported.language
            result.bitrate = bitrate ?? reported.bitrate
            return result
        }
    }

    var sourceContainer: String?
    var outputContainer: String?
    let sourceVideo: Track?
    var outputVideo: Track?
    let sourceAudio: Track?
    var outputAudio: Track?
    let subtitle: Track?
    let subtitlesOff: Bool
}

struct StatisticsLiveSessionDetails {
    let stream: StatisticsLiveStream
    let access: StatisticsLiveSessionAccess?
}

nonisolated struct StatisticsLiveSessionAccess: Decodable {
    struct Sample: Decodable {
        let container: String
        let video: StatisticsLiveMedia.Track?
        let audio: StatisticsLiveMedia.Track?
    }

    struct Observation: Decodable {
        let id: Int64
        let observedSinceUtcMs: Int64
        let startedUtcMs: Int64?
        let activeMs: Int64?
        let advertisedBitrate: Int?
        let bitrateSource: String?
        let playbackMethod: String?

        var observedSince: Date { Date(timeIntervalSince1970: Double(observedSinceUtcMs) / 1000) }
        var startedAt: Date? { startedUtcMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
    }

    let target: StatisticsLivePlaybackTarget
    let observation: Observation?
    let sourceContainer: String?
    let sample: Sample?
    let area: StatisticsGeoArea?
    let canControlPlayback: Bool
    let canDisplayMessage: Bool
}

enum StatisticsLiveAction: Equatable, Sendable {
    case pause, resume, stop, message(String)

    var command: String {
        switch self {
        case .pause: "Pause"
        case .resume: "Unpause"
        case .stop: "Stop"
        case .message: "DisplayMessage"
        }
    }
}

enum StatisticsLiveCommandError: LocalizedError, Equatable {
    case sessionChanged, unsupported, forbidden, emptyMessage

    var message: LocalizedStringResource {
        switch self {
        case .sessionChanged: "stats.live.commandChanged"
        case .forbidden: "stats.live.commandDenied"
        case .unsupported: "stats.live.controlsLimited"
        case .emptyMessage: "stats.live.messagePlaceholder"
        }
    }

    var errorDescription: String? { String(localized: message) }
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

nonisolated struct StatisticsObservedCapabilities: Decodable {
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

struct StatisticsObservedHistoryRow: Decodable, Identifiable, Hashable {
    let id: String
    let userId: String?
    let userName: String?
    let itemId: String
    let title: String
    let itemType: String
    let client: String?
    let device: String?
    let playMethod: String?
    let startedAt: String?
    let endedAt: String?
    let activeSeconds: Int64?
    // Includes the confirmed portion. Never add this to active seconds or to dashboard totals.
    let estimatedSeconds: Int64?
    // Span between reports, including pauses. The last report need not be a stop.
    let observedSeconds: Int64?
    let lastReportPaused: Bool?
    let reportedSeconds: Int64?
    let originalDate: String?
    let positionTicks: Int64?
    let runtimeTicks: Int64?
    let isIncomplete: Bool
    let bitrate: Int?
    let pausedSeconds: Int64?
    let platform: String?
    let reportedComplete: Bool?
    let quality: String?
    let videoCodec: String?
    let audioCodec: String?

    var method: StatisticsPlaybackMethod { StatisticsPlaybackMethod(playMethod) }
    var progress: Double? {
        guard let positionTicks, positionTicks >= 0, let runtimeTicks, runtimeTicks > 0 else { return nil }
        return min(1, Double(positionTicks) / Double(runtimeTicks))
    }

    var isValid: Bool {
        let start = startedAt.flatMap(ISODateParser.parse)
        guard activeSeconds.map({ $0 >= 0 }) ?? true, reportedSeconds.map({ $0 >= 0 }) ?? true,
              estimatedSeconds.map({ $0 >= (activeSeconds ?? -1) && activeSeconds != nil }) ?? true,
              observedSeconds.map({ $0 >= 0 }) ?? true,
              start != nil || (startedAt == nil && activeSeconds == nil) else { return false }
        guard let endedAt else { return true }
        return ISODateParser.parse(endedAt).map { end in start.map { $0 <= end } ?? true } ?? false
    }
}

nonisolated struct StatisticsObservedHistoryPage: Decodable {
    var rows: [StatisticsObservedHistoryRow]
    let nextCursor: String?
    let totalSessions: Int
    let activeSeconds: Int64
    let historicalSeconds: Int64?
    let nativeSessions: Int?
    let coverage: StatisticsObservedCoverage
}

struct StatisticsObservedHistoryRequest: Equatable {
    let scope: StatisticsObservedHistoryScope
    let range: StatisticsRange
    let filters: StatisticsObservedHistoryFilters
    let window: StatisticsObservedHistoryWindow
    var combined = false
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

    init(year: YearRecapReport) {
        self.init(scope: .personal, earliest: year.fromUtcMs, until: year.untilUtcMs)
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
    let sourceStop: String?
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

/// Reuse the profile-scoped batch that already resolves posters. A current catalog
/// entry can identify an episode, but cannot describe the tracks of a past stream.
struct StatisticsSessionItem: Hashable {
    let poster: URL?
    let title: String
    let subtitle: String?
    let isEpisode: Bool
    let isMusic: Bool

    init(item: JellyfinItem, poster: URL?) {
        self.poster = poster
        isMusic = StatisticsMediaScope.excludes(item.type.rawValue)
        isEpisode = item.type == .episode
        if isEpisode {
            let series = item.seriesName.flatMap { $0.isEmpty ? nil : $0 }
            title = series ?? item.name
            let code = [item.parentIndexNumber.map { String(format: "S%02d", $0) },
                        item.indexNumber.map { String(format: "E%02d", $0) }].compactMap { $0 }.joined()
            let detail = [code, series == nil ? "" : item.name].filter { !$0.isEmpty }.joined(separator: " · ")
            subtitle = detail.isEmpty ? nil : detail
        } else {
            title = item.name
            subtitle = item.productionYear.flatMap { $0 > 0 ? String($0) : nil }
        }
    }
}

struct StatisticsSessionHistoryRow: Identifiable, Hashable {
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
    let observation: StatisticsObservedHistoryRow?
    let itemType: String?

    init(_ row: StatisticsObservedHistoryRow) {
        id = "recorded:\(row.id)"
        itemID = row.itemId
        title = row.title
        viewer = row.userName
        client = row.client
        device = row.device
        started = row.startedAt.flatMap(ISODateParser.parse)
        undatedStart = row.originalDate
        endedAt = row.endedAt
        method = row.method
        duration = (row.estimatedSeconds ?? row.activeSeconds).flatMap { $0 > 0 ? $0 : nil } ?? row.reportedSeconds
        progress = row.progress
        isIncomplete = row.isIncomplete
        observation = row
        itemType = row.itemType
    }

    init(_ row: StatisticsHistoryRow, viewer: String) {
        id = "report:\(row.id)"
        itemID = row.itemID
        title = row.title
        self.viewer = viewer
        client = row.client
        device = row.device
        // Playback Reporting gives a server-local date without a time zone.
        started = nil
        undatedStart = row.serverDate
        endedAt = nil
        method = row.method
        duration = row.duration
        progress = nil
        isIncomplete = false
        observation = nil
        itemType = row.itemType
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
        endedAt = row.sourceStop
        method = StatisticsPlaybackMethod(row.method)
        duration = row.reportedDurationMs.map { $0 / 1000 }
        progress = nil
        isIncomplete = false
        observation = nil
        itemType = nil
    }

    var isEstimated: Bool {
        guard let estimate = observation?.estimatedSeconds else { return false }
        return estimate > (observation?.activeSeconds ?? 0)
    }

    // Never count from the last heartbeat up to "now". A paused tab can stay open for days.
    var elapsedSeconds: Int64? {
        guard duration == nil else { return nil }
        if let observed = observation?.observedSeconds, observed > 0 { return observed }
        guard let started, let end = endedAt.flatMap(ISODateParser.parse) else { return nil }
        let seconds = end.timeIntervalSince(started)
        return seconds >= 1 ? Int64(seconds) : nil
    }

    var startedLabel: String {
        started?.formatted(date: .abbreviated, time: .shortened) ?? undatedStart ?? "—"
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

/// Keep the full list when no client reaches the threshold, including on small servers.
struct StatisticsClientGroups<Row> {
    let primary: [Row]
    let remaining: [Row]

    init(_ rows: [Row], sessions: KeyPath<Row, Int>) {
        let frequent = rows.filter { $0[keyPath: sessions] >= 100 }
        primary = frequent.isEmpty ? rows : frequent
        remaining = frequent.isEmpty ? [] : rows.filter { $0[keyPath: sessions] < 100 }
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

struct StatisticsDashboardPage<Report: Decodable & Sendable>: nonisolated Decodable, Sendable {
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
    let activeProfileMs: Int64?
    var sessions: Int { observedSessions + importedSessions }
    var viewingMs: Int64? { StatisticsFormatting.combine(activeProfileMs, importedDurationMs) }
}

nonisolated struct StatisticsDashboardActivity: Decodable {
    struct Count: Decodable, Identifiable {
        let key: String?
        let observed: Int
        let imported: Int
        var id: String { key ?? "" }
        var sessions: Int { observed + imported }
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
        let viewingMs: Int64?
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
    let qualities: [Count]?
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
    var directPlaySessions: Int? = nil
    var transcodeSessions: Int? = nil
    let measuredBytes: Int64?
    let estimatedBytes: Int64?
    let tracearrEstimatedBytes: Int64?
    var id: String { userId }

    var sessions: Int { observedSessions + importedSessions }
    var viewingMs: Int64? { StatisticsFormatting.combine(observedSessions > 0 ? activeProfileMs : nil, importedDurationMs) }
    var combinedEstimate: Int64? { StatisticsFormatting.combine(estimatedBytes, tracearrEstimatedBytes) }
    var directRate: Double? { rate(directPlaySessions, observed: observedDirectPlay) }
    var transcodeRate: Double? { rate(transcodeSessions, observed: observedTranscode) }

    private func rate(_ count: Int?, observed: Int) -> Double? {
        let denominator = count == nil ? observedSessions : sessions
        return denominator > 0 ? Double(count ?? observed) / Double(denominator) : nil
    }
}

nonisolated struct StatisticsDashboardUsers: Decodable {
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
    var combinedEstimate: Int64? { StatisticsFormatting.combine(estimatedBytes, tracearrEstimatedBytes) }
}

nonisolated struct StatisticsDashboardTraffic: Decodable {
    let meterEnabled: Bool
    let totals: StatisticsTrafficSample
    let days: [StatisticsTrafficSample]
    var users: [StatisticsTrafficSample]?
    var nextUser: String?
}

enum StatisticsTrafficSort: String, CaseIterable {
    case estimate, measured, name

    var title: String {
        switch self {
        case .estimate: String(localized: "stats.traffic.combinedEstimate")
        case .measured: String(localized: "stats.traffic.measuredBytes")
        case .name: String(localized: "stats.traffic.name")
        }
    }

    func sorted(_ rows: [StatisticsTrafficSample], ascending: Bool,
                name: (StatisticsTrafficSample) -> String) -> [StatisticsTrafficSample] {
        rows.sorted { a, b in
            if self != .name {
                let lhs = self == .estimate ? a.combinedEstimate : a.measuredBytes
                let rhs = self == .estimate ? b.combinedEstimate : b.measuredBytes
                if lhs != rhs {
                    guard let lhs else { return false }
                    guard let rhs else { return true }
                    return ascending ? lhs < rhs : lhs > rhs
                }
            }
            let order = name(a).localizedStandardCompare(name(b))
            if order == .orderedSame { return a.id < b.id }
            return self == .name && !ascending ? order == .orderedDescending : order == .orderedAscending
        }
    }
}

struct StatisticsDownloadEvent: Decodable, Identifiable {
    let id: Int
    let name: String?
    let shortOverview: String?
    let type: String
    let date: String
    let userID: String?
    let itemID: String?
    var requestCount: Int? = nil
    var deliveredBytes: Int64? = nil
    var client: String? = nil
    var device: String? = nil
    var sortDate: Date? { ISODateParser.parse(date) }
    enum CodingKeys: String, CodingKey {
        case id = "Id", name = "Name", shortOverview = "ShortOverview", type = "Type", date = "Date"
        case userID = "UserId", itemID = "ItemId"
    }
}

/// Group nearby requests for display only. Keep the two source cursors and raw events
/// independent, since loading an older page can extend an existing group.
struct StatisticsDownloadGroup: Identifiable {
    let latest: StatisticsDownloadEvent
    var id: Int { latest.id }
    private(set) var events: [StatisticsDownloadEvent]
    private var client: String?
    private var device: String?
    var requests: Int {
        events.reduce(0) { count, event in
            let sum = count.addingReportingOverflow(max(1, event.requestCount ?? 1))
            return sum.overflow ? .max : sum.partialValue
        }
    }

    var deliveredBytes: Int64? {
        var total: Int64 = 0
        for event in events {
            guard let bytes = event.deliveredBytes, bytes >= 0 else { return nil }
            let sum = total.addingReportingOverflow(bytes)
            guard !sum.overflow else { return nil }
            total = sum.partialValue
        }
        return total
    }

    private struct Key: Hashable {
        let user: String
        let item: String
        init?(_ event: StatisticsDownloadEvent) {
            func normalized(_ raw: String?) -> String {
                let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                return UUID(uuidString: value)?.uuidString.lowercased().replacingOccurrences(of: "-", with: "") ?? value
            }
            user = normalized(event.userID)
            item = normalized(event.itemID)
            guard !user.isEmpty, !item.isEmpty, user != String(repeating: "0", count: 32),
                  item != String(repeating: "0", count: 32) else { return nil }
        }
    }

    static func grouped(_ newestFirst: [StatisticsDownloadEvent]) -> [Self] {
        var groups = [Self]()
        var mostRecent = [Key: Int]()
        for event in newestFirst {
            let key = Key(event)
            if let key, let index = mostRecent[key],
               let date = event.sortDate, let first = groups[index].latest.sortDate,
               (0...900).contains(first.timeIntervalSince(date)),
               groups[index].client == nil || event.client == nil || groups[index].client == event.client,
               groups[index].device == nil || event.device == nil || groups[index].device == event.device {
                // Imported and native logs may describe exactly the same request.
                if let last = groups[index].events.last, (last.id < 0) != (event.id < 0),
                   let previous = last.sortDate, abs(previous.timeIntervalSince(date)) < 0.001 {
                    if last.id >= 0 { groups[index].events[groups[index].events.count - 1] = event }
                } else {
                    groups[index].events.append(event)
                }
                if let client = event.client { groups[index].client = client }
                if let device = event.device { groups[index].device = device }
            } else {
                if let key { mostRecent[key] = groups.count }
                groups.append(Self(latest: event, events: [event], client: event.client, device: event.device))
            }
        }
        return groups
    }
}

nonisolated struct StatisticsSavedDownloads: Decodable {
    struct Cursor: Decodable, Equatable, Sendable {
        let stamp: Int64
        let id: Int
    }

    struct Row: Decodable {
        let id: Int
        let stamp: Int64
        let userId: String?
        let itemId: String
        let title: String?
        let client: String?
        let device: String?
        let requestCount: Int?
        let deliveredBytes: Int64?

        var event: StatisticsDownloadEvent {
            let date = Date(timeIntervalSince1970: Double(stamp) / 1000)
                .formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            let details = [client, device].compactMap { $0 }.joined(separator: " · ")
            return StatisticsDownloadEvent(id: id, name: title, shortOverview: details.isEmpty ? nil : details,
                type: "UserDownloadingContent", date: date, userID: userId, itemID: itemId,
                requestCount: requestCount, deliveredBytes: deliveredBytes, client: client, device: device)
        }
    }

    let rows: [Row]
    let next: Cursor?
}

nonisolated struct StatisticsLibraryHistory: Decodable {
    struct Point: Decodable, Identifiable {
        var id: String { "\(libraryId):\(stamp)" }
        var date: Date { Date(timeIntervalSince1970: Double(stamp) / 1000) }
        let libraryId: String
        let name: String
        let stamp: Int64
        let items: Int?
        let versions: Int?
        let bytes: Int64?
    }

    let points: [Point]
}

enum StatisticsLeaderboardPeriod: String, CaseIterable, Identifiable, Decodable, Sendable {
    case week = "7d", month = "30d", year = "365d", all
    var id: String { rawValue }
    var title: String {
        switch self {
        case .week: StatisticsPeriod.week.title
        case .month: StatisticsPeriod.month.title
        case .year: StatisticsPeriod.year.title
        case .all: StatisticsPeriod.all.title
        }
    }
}

struct StatisticsLeaderboard: nonisolated Decodable {
    struct Row: Decodable {
        let rank: Int
        let hours: Double
        let isYou: Bool?
    }

    let period: StatisticsLeaderboardPeriod
    let coverage: String
    let rows: [Row]
}

enum StatisticsFormatting {
    nonisolated static func combine(_ first: Int64?, _ second: Int64?) -> Int64? {
        guard first != nil || second != nil else { return nil }
        let sum = (first ?? 0).addingReportingOverflow(second ?? 0)
        return sum.overflow ? nil : sum.partialValue
    }

    static func streamQuality(_ label: String) -> String {
        if let height = Int(label) {
            if height >= 4320 { return "8K" }
            return height >= 2160 ? "4K" : "\(height)p"
        }
        return ["4k", "8k"].contains(label.lowercased()) ? label.uppercased() : label
    }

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
