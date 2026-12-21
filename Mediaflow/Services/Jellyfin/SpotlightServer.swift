#if !os(tvOS)
import Foundation

/// A snapshot belongs to one local grant. It is never a source of permission:
/// a live matching page is required even if the server says nothing changed.
actor SpotlightSnapshots {
    nonisolated struct Snapshot: Codable, Sendable {
        let revision: String
        let items: [JellyfinItem]
        var groupedCast: Bool?
    }

    private let directory: URL
    init(directory: URL) { self.directory = directory }
    private func file(_ grant: UUID) -> URL { directory.appendingPathComponent(grant.uuidString) }

    func read(_ grant: UUID) -> Snapshot? {
        guard let data = try? Data(contentsOf: file(grant), options: .mappedIfSafe) else { return nil }
        return try? JSONDecoder().decode(Snapshot.self, from: data)
    }

    func save(_ value: Snapshot, grant: UUID) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(value)
            try Task.checkCancellation()
            #if os(iOS)
            try data.write(to: file(grant), options: [.atomic, .completeFileProtection])
            #else
            try data.write(to: file(grant), options: .atomic)
            #endif
        } catch {
            // A purge or full disk only costs a complete sync next time.
            try? FileManager.default.removeItem(at: file(grant))
        }
    }

    func remove(_ grant: UUID) { try? FileManager.default.removeItem(at: file(grant)) }

    // Same lifetime as the local grants, even on a server without the plugin.
    // Store only finished, metadata-free JPEGs. No URLs or names in filenames.
    private var artwork: URL { directory.appendingPathComponent("artwork", isDirectory: true) }

    func thumbnail(_ entry: SpotlightCatalog.Entry) -> Data? {
        guard !Task.isCancelled, let key = entry.artworkKey,
              let data = try? Data(contentsOf: artwork.appendingPathComponent(key), options: .mappedIfSafe),
              data.count <= (entry.route.kind == .person ? 4096 : SpotlightPoster.byteLimit),
              data.starts(with: [0xff, 0xd8]), ImagePayload.isComplete(data) else { return nil }
        return data
    }

    func store(_ entries: [SpotlightCatalog.Entry]) {
        let files = FileManager.default
        let folder = artwork
        guard !Task.isCancelled, entries.contains(where: { !$0.localThumbnail }) else { return }
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch { return }
        for entry in entries where !entry.localThumbnail {
            guard !Task.isCancelled else { return }
            guard let key = entry.artworkKey, let data = entry.thumbnail else { continue }
            do {
                #if os(iOS)
                try data.write(to: folder.appendingPathComponent(key), options: [.atomic, .completeFileProtection])
                #else
                try data.write(to: folder.appendingPathComponent(key), options: .atomic)
                #endif
            } catch { return } // Eviction or a full disk costs one more fetch at renewal.
        }
    }

    func pruneArtwork(keeping keys: Set<String>) throws {
        let files = FileManager.default
        do {
            for name in try files.contentsOfDirectory(atPath: artwork.path) where !keys.contains(name) {
                try Task.checkCancellation()
                do { try files.removeItem(at: artwork.appendingPathComponent(name)) }
                catch CocoaError.fileNoSuchFile { }
            }
        } catch CocoaError.fileReadNoSuchFile { }
    }

    func clear() throws {
        do { try FileManager.default.removeItem(at: directory) }
        catch CocoaError.fileNoSuchFile { }
    }
}

@MainActor
struct SpotlightServer {
    nonisolated struct Query: APIEndpoint {
        let since: String?
        let revision: String?
        let offset: Int
        let path = "/Mediaflow/v1/spotlight"
        let method = HTTPMethod.get
        let bypassesResponseCache = true
        let followsRedirects = false
        var timeoutInterval: TimeInterval? { offset == 0 ? 90 : 30 }
        var queryItems: [URLQueryItem]? {
            var fields = [URLQueryItem(name: "offset", value: String(offset))]
            if let since { fields.append(.init(name: "since", value: since)) }
            if let revision { fields.append(.init(name: "revision", value: revision)) }
            return fields
        }
    }

    nonisolated struct Page: Decodable, Sendable {
        let schema: Int
        let serverId: String
        let userId: String
        let revision: String
        let baseline: String?
        let offset: Int
        let total: Int
        let changeCount: Int
        let items: [JellyfinItem]
        let removed: [String]
        var groupedCast: Bool?
        var pluginVersion: String?
        var imageBatchLimit: Int?

        // Old releases expose only the protocol shape. Never present a lower
        // bound as an exact installed version or display arbitrary server text.
        var displayVersion: String {
            if let pluginVersion, pluginVersion.utf8.count <= 23,
               pluginVersion.range(of: #"\A[0-9]{1,5}(\.[0-9]{1,5}){2,3}\z"#,
                                   options: .regularExpression) != nil { return pluginVersion }
            return groupedCast == true ? "0.6.11.0+" : "0.6.10.0+"
        }
    }

    nonisolated struct Batch: APIEndpoint {
        static let legacyLimit = 24
        static let maximum = 96
        nonisolated struct Payload: Encodable, Sendable {
            let revision: String
            let ids: [String]
        }
        let revision: String
        let ids: [String]
        let path = "/Mediaflow/v1/spotlight/images"
        let method = HTTPMethod.post
        let bypassesResponseCache = true
        let followsRedirects = false
        var body: (any Encodable & Sendable)? { Payload(revision: revision, ids: ids) }

        /// MFS1 followed by exactly one frame per ID, in request order. No links,
        /// filenames, compression containers or unbounded allocation from a length field.
        nonisolated func frames(_ data: Data) throws -> [String: Data] {
            guard (1...Self.maximum).contains(ids.count), Set(ids).count == ids.count,
                  data.starts(with: "MFS1".utf8) else { throw Failure.invalid }
            var rest = data.dropFirst(4)
            var result: [String: Data] = [:]
            for id in ids {
                guard rest.count >= 36, id.utf8.count == 32, rest.starts(with: id.utf8) else { throw Failure.invalid }
                let length = rest.dropFirst(32).prefix(4).reduce(0) { $0 * 256 + Int($1) }
                rest = rest.dropFirst(36)
                guard length <= 65536, rest.count >= length else { throw Failure.invalid }
                if length > 0 { result[id] = Data(rest.prefix(length)) }
                rest = rest.dropFirst(length)
            }
            guard rest.isEmpty else { throw Failure.invalid }
            return result
        }
    }

    nonisolated enum Failure: Error { case invalid, wrongViewer }

    let supported: () async throws -> Bool
    let page: (Query) async throws -> Page
    let pictures: (Batch) async throws -> Data
    var cached: ((SpotlightPoster) async -> Data?)?

    /// Never apply an incomplete diff to the current index. The old snapshot remains
    /// valid until the last page, scope checks and exact resulting count all agree.
    func sync(profile: ProfileRef, grant: UUID, cache: SpotlightSnapshots?,
              usingPlugin: (Page?) -> Void,
              checkpoint: (Double) async throws -> Void) async throws -> SpotlightSnapshots.Snapshot? {
        try await checkpoint(0)
        guard try await supported() else { return nil }
        try Task.checkCancellation()
        usingPlugin(nil)
        let saved = await cache?.read(grant)
        try await checkpoint(0)
        var first: Page?
        var next = 0
        var touched = Set<String>()
        var items: [String: JellyfinItem] = [:]
        repeat {
            let query = Query(since: saved?.revision, revision: first?.revision, offset: next)
            let reply: Page
            do {
                reply = try await page(query)
            } catch APIError.httpError(409, _) where next == 0 {
                // A library event can invalidate a snapshot while Jellyfin builds
                // it. Retry only before accepting any rows or pinning a revision.
                try await Task.sleep(for: .milliseconds(250))
                try await checkpoint(0)
                reply = try await page(query)
            }
            try Task.checkCancellation()
            guard reply.serverId == profile.serverID, reply.userId == profile.userID else { throw Failure.wrongViewer }
            let size = reply.items.count + reply.removed.count
            guard reply.schema == 1, reply.revision.utf8.count == 64, reply.revision.allSatisfy(\.isHexDigit),
                  reply.offset == next, reply.total >= 0, reply.changeCount >= next + size,
                  size <= 120, size > 0 || reply.changeCount == 0 else { throw Failure.invalid }
            if let first {
                guard first.revision == reply.revision, first.baseline == reply.baseline, first.total == reply.total,
                      first.groupedCast == reply.groupedCast,
                      first.pluginVersion == reply.pluginVersion,
                      first.imageBatchLimit == reply.imageBatchLimit,
                      first.changeCount == reply.changeCount else { throw Failure.invalid }
            } else {
                first = reply
                usingPlugin(reply)
                if let baseline = reply.baseline {
                    guard let saved, saved.revision == baseline, saved.groupedCast == reply.groupedCast else { throw Failure.invalid }
                    if reply.changeCount == 0 {
                        guard saved.items.count == reply.total, baseline == reply.revision else { throw Failure.invalid }
                        try await checkpoint(1)
                        return saved
                    }
                    for row in saved.items {
                        guard items.updateValue(row, forKey: row.id) == nil else { throw Failure.invalid }
                    }
                } else if reply.changeCount != reply.total { throw Failure.invalid }
            }
            for id in reply.removed {
                guard touched.insert(id).inserted, items.removeValue(forKey: id) != nil else { throw Failure.invalid }
            }
            for item in reply.items {
                guard item.type == .movie || item.type == .series, !item.isVirtual, item.userData == nil,
                      SharedTitleLink.jellyfinID(item.id) == item.id, touched.insert(item.id).inserted,
                      !item.name.isEmpty, item.people != nil else { throw Failure.invalid }
                items[item.id] = item
            }
            next += size
            try await checkpoint(Double(next) / Double(max(1, reply.changeCount)))
        } while next < (first?.changeCount ?? 0)
        guard let first, items.count == first.total else { throw Failure.invalid }
        let ordered = await Self.ordered(items)
        let result = SpotlightSnapshots.Snapshot(revision: first.revision, items: ordered, groupedCast: first.groupedCast)
        try await checkpoint(1)
        await cache?.save(result, grant: grant)
        return result
    }

    @concurrent private static func ordered(_ items: [String: JellyfinItem]) async -> [JellyfinItem] {
        items.values.sorted {
            let a = $0.sortName ?? $0.name, b = $1.sortName ?? $1.name
            return a == b ? $0.id < $1.id : a < b
        }
    }
}
#endif
