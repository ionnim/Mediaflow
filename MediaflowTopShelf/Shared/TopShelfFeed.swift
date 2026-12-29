#if os(tvOS)
import CryptoKit
import Foundation

/// A snapshot belongs to exactly one set of permitted sessions. An image or trailer is
/// discoverable only by the same profile and the same release metadata that produced it.
nonisolated struct TopShelfFeed: Codable, Sendable {
    let owner: String
    let updated: Date
    let movies: [TopShelfItem]

    static let limit = 8
    static let refreshInterval: TimeInterval = 5 * 60
    static var directory: URL? { TopShelfCachePolicy.directory()?.appendingPathComponent("Releases", isDirectory: true) }
    private static var manifest: URL? { directory?.appendingPathComponent("movies.json") }

    static func clear() {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private static func key(_ parts: [String]) -> String {
        let data = Data(parts.joined(separator: "\u{0}").utf8)
        return SHA256.hash(data: data).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    static func scope(_ sessions: ShelfSessions) -> String {
        key(sessions.all.flatMap { [$0.baseURL.absoluteString, $0.userID, $0.serverID ?? "", $0.accessToken] })
    }

    static func current(_ sessions: ShelfSessions) -> Bool {
        !Task.isCancelled && TopShelfEnabled.read() && ShelfSessions.read() == sessions
    }

    /// Same title on two servers: type plus the first provider id it carries, as on Home.
    private static func dedupeKey(_ item: TopShelfItem) -> String? {
        for provider in ["Tmdb", "Imdb", "Tvdb"] {
            if let value = item.providerIds?.first(where: { $0.key.caseInsensitiveCompare(provider) == .orderedSame })?.value,
               !value.isEmpty {
                return "\(item.type.rawValue):\(provider.lowercased()):\(value)"
            }
        }
        return nil
    }

    static func select(_ items: [TopShelfItem], now: Date) -> [TopShelfItem] {
        let eligible = items.filter { movie in
            guard movie.type == .movie, movie.locationType?.caseInsensitiveCompare("Virtual") != .orderedSame,
                  movie.isPlaceHolder != true,
                  TopShelfAPI.validID(movie.id), movie.sourceServerID.map(TopShelfAPI.validID) ?? true,
                  movie.releaseImage != nil, let date = movie.premiereDate?.prefix(10),
                  let day = try? Date(String(date) + "T00:00:00Z", strategy: .iso8601) else { return false }
            return day <= now && day.ISO8601Format().prefix(10) == date
        }
        // Stable ties keep the active server first. Different releases of the same movie
        // should not consume two of the eight slots even on a combined Home.
        let sorted = eligible.sorted { ($0.premiereDate ?? "").prefix(10) > ($1.premiereDate ?? "").prefix(10) }
        var keys = Set<String>(), titles = Set<String>()
        var result: [TopShelfItem] = []
        for movie in sorted where keys.insert(movie.shelfKey).inserted {
            if let title = dedupeKey(movie), !titles.insert(title).inserted { continue }
            result.append(movie)
            if result.count == limit { break }
        }
        return result
    }

    static func cached(for sessions: ShelfSessions, now: Date) -> Self? {
        guard let url = manifest, let data = try? Data(contentsOf: url),
              let feed = try? JSONDecoder().decode(Self.self, from: data),
              feed.canReuse(for: sessions, now: now) else { return nil }
        return feed
    }

    func canReuse(for sessions: ShelfSessions, now: Date) -> Bool {
        owner == Self.scope(sessions) && (0..<86400).contains(now.timeIntervalSince(updated))
    }

    static func load(sessions: ShelfSessions, now: Date = .now) async -> Self? {
        let cached = cached(for: sessions, now: now)
        if let cached, now.timeIntervalSince(cached.updated) < refreshInterval { return cached }

        let all = sessions.all
        let results = await withTaskGroup(of: (Int, [TopShelfItem]?).self) { group in
            for (index, session) in all.enumerated() {
                group.addTask {
                    do {
                        let items = try await TopShelfAPI(session: session).releases(now: now)
                        return (index, items.map { $0.stamped(serverID: session.serverID) })
                    } catch let error as TopShelfHTTPError where [401, 403].contains(error.status) {
                        // Never fall back to protected items after a permissions change.
                        return (index, [])
                    } catch {
                        return (index, nil)
                    }
                }
            }
            var lists = Array<[TopShelfItem]?>(repeating: nil, count: all.count)
            for await (index, items) in group { lists[index] = items }
            return lists
        }
        guard current(sessions) else { return nil }
        let items = results.enumerated().flatMap { index, result in
            result ?? cached?.movies.filter { $0.sourceServerID == all[index].serverID } ?? []
        }
        let feed = Self(owner: scope(sessions), updated: now, movies: select(items, now: now))
        // Do not renew an offline snapshot indefinitely. A partial failure must not
        // discard the good rows, or revive a row explicitly rejected by its server.
        if results.contains(where: { $0 != nil }), let directory, let url = manifest {
            let timestamp = results.contains(where: { $0 == nil }) ? cached?.updated ?? now : now
            let snapshot = Self(owner: feed.owner, updated: timestamp, movies: feed.movies)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
        }
        return feed
    }

    func artwork(_ item: TopShelfItem) -> URL? {
        guard let art = item.releaseImage else { return nil }
        let name = Self.key(["v2", owner, item.shelfKey, art.kind, art.tag, item.imageTags?.logo ?? "", item.name])
        return Self.directory?.appendingPathComponent(name + ".jpg")
    }

    func preview(_ item: TopShelfItem) -> URL? {
        let name = Self.key(["v1", owner, item.shelfKey, item.etag ?? "", String(item.localTrailerCount ?? -1)])
        return Self.directory?.appendingPathComponent(name + ".mp4")
    }

    /// The app is the only media writer. Sweep its own generated files, never other group data.
    func prune(trailers: Bool) {
        guard let directory = Self.directory, let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil) else { return }
        var keep = Set(movies.compactMap { artwork($0)?.lastPathComponent })
        if trailers { keep.formUnion(movies.compactMap { preview($0)?.lastPathComponent }) }
        for file in files where ["jpg", "mp4"].contains(file.pathExtension) && !keep.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }
}

nonisolated extension TopShelfItem {
    var releaseImage: (kind: String, tag: String)? {
        if let tag = backdropImageTags?.first, !tag.isEmpty { return ("Backdrop", tag) }
        if let tag = imageTags?.thumb, !tag.isEmpty { return ("Thumb", tag) }
        if let tag = imageTags?.primary, !tag.isEmpty { return ("Primary", tag) }
        return nil
    }

    func releaseLink(play: Bool) -> URL? {
        guard TopShelfAPI.validID(id), sourceServerID.map(TopShelfAPI.validID) ?? true else { return nil }
        let server = sourceServerID.map { "?server=\($0)" } ?? ""
        return URL(string: "\(AppBrand.urlScheme)://\(play ? "play" : "item")/\(id)\(server)")
    }
}
#endif
