#if !os(tvOS)
import CoreGraphics
import Foundation
#if os(macOS)
import Security
#endif

nonisolated enum ShelfKind: String, CaseIterable, Codable, Sendable {
    case resume, shortcuts, streams, storage, libraries, requests, premieres, watchlist
    var identifier: String { "Mediaflow." + rawValue }
    var source: Self { self == .shortcuts ? .resume : self }
    var staleAfter: TimeInterval { self == .streams ? 300 : 3600 }
    var expiresAfter: TimeInterval {
        switch self {
        case .streams: 24 * 3600
        case .requests: 48 * 3600
        default: 7 * 24 * 3600
        }
    }
}

/// No URLs, credentials, profile identifiers, playback positions or server DTOs in the group.
/// The app resolves each opaque reference against the current profile when a link is used.
nonisolated struct ShelfSnapshot: Codable, Sendable, Equatable {
    enum Status: String, Codable { case ready, unavailable, emptyLibrary, disabled, restricted, signedOut, expired }
    struct Card: Codable, Equatable, Identifiable {
        let id: String
        var title: String
        var detail: String? = nil
        var progress: Double? = nil
        var artwork: Data? = nil
        // Optional for snapshots written before artwork reuse. Neither field identifies the server.
        var artworkKey: String? = nil
        var artworkDate: Date? = nil
        var day: String? = nil
        var requestedAt: Date? = nil
    }

    let owner: UUID
    let kind: ShelfKind
    var date: Date = .now
    var status: Status = .ready
    var cards: [Card] = []
    struct Library: Codable, Equatable {
        var movies: Int?
        var series: Int?
        var episodes: Int?
        var bytes: Int64?
        var partial = false
        var titles: Int? {
            guard let movies, let series else { return nil }
            let (total, overflow) = movies.addingReportingOverflow(series)
            return overflow ? nil : total
        }
        var hasCounts: Bool { [movies, series, episodes].contains { $0 != nil } }
        var volume: String? {
            bytes.map { (partial ? "≥ " : "") + ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        }

        func matchesVideoCounts(_ other: Self) -> Bool {
            movies == other.movies && series == other.series && episodes == other.episodes
        }
    }
    struct Streams: Codable, Equatable {
        let count: Int
        let directPlay: Int
        let directStream: Int
        let transcode: Int
        let mbps: Double?
        let includesSource: Bool
        var reportedCount: Int?

        var bitrateLabel: String {
            if count == 0 { return "0 Мбит/с" }
            guard let mbps, mbps > 0 else { return "Мбит/с · нет данных" }
            let rate = mbps < 0.1 ? "<0,1" : mbps.formatted(.number.precision(.fractionLength(0...1)))
            let prefix = includesSource && mbps >= 0.1 ? "≈ " : ""
            let coverage = reportedCount.flatMap { $0 < count ? " · \($0)/\(count)" : nil } ?? ""
            return prefix + rate + " Мбит/с" + coverage
        }
    }

    var streams: Streams?
    var library: Library?
    var pending: Int?
    // With only Quick Access installed, a Boolean suffices. Never invent a playable card.
    var resumeAvailable: Bool?
    // Optional for snapshots from older builds. A failed refresh never advances date.
    var refreshFailed: Bool?
    var canResume: Bool { status == .ready && (resumeAvailable ?? !cards.isEmpty) }
    var expires: Date { date.addingTimeInterval(kind.expiresAfter) }
    var stale: Date { refreshFailed == true ? date : date.addingTimeInterval(kind.staleAfter) }
    private var streamTitlesExpire: Date { date.addingTimeInterval(15 * 60) }
    var hasSnapshot: Bool { status == .ready || status == .emptyLibrary }

    func valid(at now: Date) -> Self {
        guard now < expires, date <= now.addingTimeInterval(60) else {
            return Self(owner: owner, kind: kind, date: date, status: .expired)
        }
        // Keep only the aggregate after the original privacy window for session titles.
        if kind == .streams, now >= streamTitlesExpire, !cards.isEmpty {
            var aggregate = self
            aggregate.cards.removeAll()
            return aggregate
        }
        return self
    }

    /// Encode changes in the timeline itself so they work while the app is suspended.
    /// A release stops being selectable at the end of its local calendar day.
    func timelineDates(from now: Date, calendar: Calendar = .current) -> [Date] {
        guard hasSnapshot, now < expires else { return [now] }
        var dates: Set<Date> = [now, expires]
        if stale > now { dates.insert(stale) }
        if kind == .streams, !cards.isEmpty, streamTitlesExpire > now {
            dates.insert(streamTitlesExpire)
        }
        if kind == .premieres {
            let days = ShelfCalendar(calendar: calendar)
            for key in Set(cards.compactMap(\.day)) {
                guard let day = days.date(key), let end = calendar.dateInterval(of: .day, for: day)?.end,
                      end > now, end < expires else { continue }
                dates.insert(end)
            }
        }
        return dates.sorted()
    }
}

extension ShelfSnapshot.Streams {
    nonisolated init(directPlay: Int, directStream: Int, transcode: Int, rates: [(bps: Int?, source: Bool)]) {
        var sum = 0.0, known = 0
        var source = false
        for rate in rates {
            guard let bps = rate.bps, bps > 0 else { continue }
            sum += Double(bps)
            known += 1
            source = source || rate.source
        }
        self.init(count: rates.count, directPlay: directPlay, directStream: directStream, transcode: transcode,
                  mbps: known > 0 ? sum / 1_000_000 : nil, includesSource: source, reportedCount: known)
    }
}

nonisolated struct ShelfLink: Equatable, Sendable {
    enum Action: String {
        case home, search, catalog, latest, play, streams, storage, libraries, requests, request, premieres, release, watchlist, saved
        var requiresCard: Bool { self == .play || self == .request || self == .release || self == .saved }
        var isShortcut: Bool { self == .home || self == .search || self == .catalog }
    }
    let action: Action
    let owner: UUID?
    let reference: String?

    static func url(_ action: Action, owner: UUID? = nil, reference: String? = nil) -> URL {
        var url = URL(string: "mediaflow://widget")!.appending(path: action.rawValue)
        if let owner, !action.isShortcut { url.append(path: owner.uuidString) }
        if let reference { url.append(path: reference) }
        return url
    }

    init?(_ url: URL) {
        let path = url.pathComponents.dropFirst()
        guard let first = path.first, let action = Action(rawValue: first) else { return nil }
        let owner = path.dropFirst().first.flatMap(UUID.init(uuidString:))
        let reference = path.dropFirst(2).first
        guard action.isShortcut == (owner == nil), action.requiresCard == (reference != nil),
              reference.map({ $0.count == 32 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }) ?? true,
              url.absoluteString == Self.url(action, owner: owner, reference: reference).absoluteString else { return nil }
        self.action = action
        self.owner = owner
        self.reference = reference
    }
}

/// One writer (the app) replaces a whole shelf atomically. Revocation removes the grant first.
/// An intent can write only its own cursor, never a copy of the old shelf.
nonisolated struct ShelfStore: Sendable {
    let directory: URL
    static var shared: Self? {
        guard let bundle = Bundle.main.bundleIdentifier else { return nil }
        let host = Bundle.main.bundleURL.pathExtension == "appex" ? String(bundle.split(separator: ".").dropLast().joined(separator: ".")) : bundle
        let identifier = "group." + host
        #if os(macOS)
        // The local ad-hoc build cannot be a member of a provisioned App Group.
        // FileManager alone can supply a URL even if the caller lacks that entitlement.
        guard let task = SecTaskCreateFromSelf(nil),
              let groups = SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil) as? [String],
              groups.contains(identifier) else { return nil }
        #endif
        guard let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier) else { return nil }
        return Self(directory: group.appending(path: "Library/Caches/MediaflowWidgets-v1", directoryHint: .isDirectory))
    }

    private var grant: URL { directory.appending(path: "owner") }
    var owner: UUID? { (try? String(contentsOf: grant, encoding: .utf8)).flatMap(UUID.init(uuidString:)) }

    func activate(_ id: UUID) throws {
        if owner == id { return }
        revoke()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try save(Data(id.uuidString.utf8), at: grant)
    }

    func revoke() {
        try? FileManager.default.removeItem(at: grant)
        try? FileManager.default.removeItem(at: directory)
    }

    private func save(_ data: Data, at url: URL) throws {
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }

    func write(_ value: ShelfSnapshot) throws {
        guard value.owner == owner else { throw CancellationError() }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try save(encoder.encode(value), at: directory.appending(path: value.kind.rawValue))
    }

    func keepOnly(_ kinds: Set<ShelfKind>, for id: UUID) {
        guard owner == id else { return }
        let retained = Set(kinds.map(\.source))
        for kind in ShelfKind.allCases where !retained.contains(kind) {
            try? FileManager.default.removeItem(at: directory.appending(path: kind.rawValue))
        }
        // Removing the poster widget must also discard its artwork when Quick
        // Access remains installed and the next request happens to be offline.
        if kinds.contains(.shortcuts), !kinds.contains(.resume),
           var value = read(.resume), value.owner == id, !value.cards.isEmpty {
            value.resumeAvailable = value.canResume
            value.cards.removeAll()
            try? write(value)
        }
    }

    func read(_ kind: ShelfKind, at now: Date = .now) -> ShelfSnapshot? {
        guard let grant = owner,
              let data = try? Data(contentsOf: directory.appending(path: kind.source.rawValue)),
              let value = try? PropertyListDecoder().decode(ShelfSnapshot.self, from: data),
              value.kind == kind.source, value.owner == grant, owner == grant else { return nil }
        return value.valid(at: now)
    }

    func cursor(_ page: ShelfPage) -> Int {
        guard owner == page.owner, let value = try? String(contentsOf: directory.appending(path: page.key), encoding: .utf8)
        else { return 0 }
        return Int(value) ?? 0
    }

    func move(_ page: ShelfPage, to value: Int) throws {
        guard owner == page.owner else { return }
        switch page.kind {
        case .premieres: guard ShelfCalendar().date(value) != nil else { return }
        case .resume: guard (0...32).contains(value) else { return }
        default: return
        }
        try save(Data(String(value).utf8), at: directory.appending(path: page.key))
    }
}

nonisolated struct ShelfPage: Sendable {
    let owner: UUID
    let kind: ShelfKind
    let family: Int
    let copy: Int
    var key: String { "\(owner)-\(kind.rawValue)-\(family)-\(copy)" }

    static func page(start: Int, delta: Int, count: Int, capacity: Int) -> Int {
        guard count > 0, capacity > 0 else { return 0 }
        let pages = (count + capacity - 1) / capacity
        return ((max(0, start) / capacity % pages + delta + pages) % pages) * capacity
    }
}

/// Coordinates relative to the poster area below the heading. Gaps belong to the list.
nonisolated struct ShelfPosterGrid {
    let width: CGFloat
    let height: CGFloat
    let columns: Int
    let rows: Int

    func frame(at index: Int) -> CGRect {
        let w = max(0, width - CGFloat(columns - 1) * 6) / CGFloat(columns)
        let h = max(0, height - CGFloat(rows - 1) * 8) / CGFloat(rows)
        return CGRect(x: CGFloat(index % columns) * (w + 6), y: CGFloat(index / columns) * (h + 8),
                      width: w, height: h)
    }
}
#endif
