#if !os(tvOS)
import Foundation

/// A snapshot belongs to one local grant. It is never a source of permission:
/// a live matching page is required even if the server says nothing changed.
actor SpotlightSnapshots {
    nonisolated struct Snapshot: Codable, Sendable {
        let revision: String
        let items: [JellyfinItem]
        var groupedCast: Bool?
        var people: [PersonInfo]?
    }

    private let directory: URL
    private var spellings: (grant: UUID, names: [String: PersonInfo.SpotlightIdentity])?
    init(directory: URL) { self.directory = directory }
    private func file(_ grant: UUID) -> URL { directory.appendingPathComponent(grant.uuidString) }

    func read(_ grant: UUID) -> Snapshot? {
        guard let data = try? Data(contentsOf: file(grant), options: .mappedIfSafe) else { return nil }
        return try? JSONDecoder().decode(Snapshot.self, from: data)
    }

    /// Only a spelling for a person the caller already resolved in Jellyfin.
    /// Do not use the index's generated transliterations, credits or permissions.
    func russianName(for person: LibraryPerson, grant: UUID) -> String? {
        guard let id = SharedTitleLink.jellyfinID(person.id), !person.identity.keys.isEmpty else { return nil }
        if spellings?.grant != grant {
            var names: [String: PersonInfo.SpotlightIdentity] = [:]
            if let snapshot = read(grant) {
                for member in snapshot.people ?? snapshot.items.flatMap({ $0.people ?? [] }) where SpotlightCatalog.actor(member) {
                    guard let info = member.spotlightIdentity, let name = info.original,
                          SharedTitleLink.jellyfinID(info.group) != nil,
                          SpotlightCatalog.Entry.hasCyrillic(name),
                          let key = SharedTitleLink.jellyfinID(member.id) else { continue }
                    names[key] = info
                }
            }
            spellings = (grant, names)
        }
        guard let hint = spellings?.names[id],
              person.identity.identifies(PersonProviderIDs(["Tmdb": hint.tmdb ?? "", "Imdb": hint.imdb ?? ""])) else { return nil }
        if let birth = person.birthDate, let supplied = hint.birth, birth != supplied.prefix(10) { return nil }
        return hint.original
    }

    func save(_ value: Snapshot, grant: UUID) {
        if spellings?.grant == grant { spellings = nil }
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

    func remove(_ grant: UUID) {
        if spellings?.grant == grant { spellings = nil }
        try? FileManager.default.removeItem(at: file(grant))
        dropPages(grant)
    }

    private var storage: SpotlightStorage?
    private var artwork: URL { directory.appendingPathComponent("artwork", isDirectory: true) }

    private func database() throws -> SpotlightStorage {
        if let storage, FileManager.default.fileExists(atPath: directory.appendingPathComponent("spotlight.sqlite").path) {
            return storage
        }
        let result = try SpotlightStorage(directory)
        storage = result
        return result
    }

    // Never serve an unverified first page or reuse pages across revisions.
    func staged(_ grant: UUID, matching first: SpotlightServer.Page, offset: Int) -> SpotlightServer.Page? {
        guard let page = try? database().staged(grant, offset: offset),
              page.schema == first.schema, page.revision == first.revision, page.baseline == first.baseline, page.total == first.total,
              page.groupedCast == first.groupedCast, page.pluginVersion == first.pluginVersion,
              page.changeCount == first.changeCount, page.imageBatchLimit == first.imageBatchLimit else { return nil }
        return page
    }

    func stage(_ page: SpotlightServer.Page?, grant: UUID) {
        if let page { try? database().stage(page, grant: grant) }
    }
    func dropPages(_ grant: UUID) { try? database().dropPages(grant) }

    func checkpoint() -> SpotlightCheckpoint? { try? database().state() }
    func pending() -> [SpotlightCatalog.Entry]? { try? database().pending() }
    func invalidate() { try? database().invalidate() }

    func confirmed(firstOnly: Bool = false) -> [String: SpotlightCatalog.Record]? {
        try? database().confirmed(firstOnly: firstOnly)
    }

    func begin(_ value: SpotlightCheckpoint, queue: [SpotlightCatalog.Entry],
               records: [String: SpotlightCatalog.Record]) {
        do { try database().begin(value, queue: queue, records: records) }
        catch { invalidate() }
    }

    func commit(_ value: SpotlightCheckpoint, images: [SpotlightCatalog.Entry] = []) {
        do { try database().commit(value, images: images) }
        catch { invalidate() }
    }

    func thumbnail(_ entry: SpotlightCatalog.Entry) -> Data? {
        guard !Task.isCancelled, let key = entry.artworkKey else { return nil }
        let cached = try? database().image(key)
        let legacy = artwork.appendingPathComponent(key)
        guard let data = cached ?? (try? Data(contentsOf: legacy, options: .mappedIfSafe)),
              data.count <= (entry.route.kind == .person ? 4096 : SpotlightPoster.byteLimit),
              data.starts(with: [0xff, 0xd8]), ImagePayload.isComplete(data) else { return nil }
        if cached == nil {
            var copy = entry
            copy.thumbnail = data
            if (try? database().commit(nil, images: [copy])) != nil {
                try? FileManager.default.removeItem(at: legacy)
            }
        }
        return data
    }

    func store(_ entries: [SpotlightCatalog.Entry]) {
        try? database().commit(nil, images: entries)
    }

    func pruneArtwork(keeping keys: Set<String>) throws {
        do { try database().prune(keys) }
        catch is CancellationError { throw CancellationError() }
        catch {
            // Eviction, disk pressure or an incompatible cache must not take the text index down.
            storage = nil
            try clear()
        }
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
        spellings = nil
        storage = nil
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
            var fields = [URLQueryItem(name: "offset", value: String(offset)),
                          URLQueryItem(name: "separatePeople", value: "true")]
            if let since { fields.append(.init(name: "since", value: since)) }
            if let revision { fields.append(.init(name: "revision", value: revision)) }
            return fields
        }
    }

    nonisolated struct Page: Codable, Sendable {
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
        var people: [PersonInfo]?

        var validSchema: Bool { (schema == 1 && people == nil) || (schema == 2 && people != nil && groupedCast == true) }

        // Old releases expose only the protocol shape. Never present a lower
        // bound as an exact installed version or display arbitrary server text.
        var displayVersion: String {
            if let pluginVersion, pluginVersion.utf8.count <= 23,
               pluginVersion.range(of: #"\A[0-9]{1,5}(\.[0-9]{1,5}){2,3}\z"#,
                                   options: .regularExpression) != nil { return pluginVersion }
            return groupedCast == true ? "0.6.11.0+" : "0.6.10.0+"
        }
    }

    nonisolated struct PersonQuery: APIEndpoint {
        let id: String
        let path = "/Mediaflow/v1/spotlight/person"
        let method = HTTPMethod.get
        let bypassesResponseCache = true
        let followsRedirects = false
        var timeoutInterval: TimeInterval? { 1.5 }
        var queryItems: [URLQueryItem]? { [.init(name: "id", value: id)] }
    }

    nonisolated struct PersonReply: Decodable, Sendable {
        let serverId: String
        let userId: String
        let id: String
        let name: String
        let primaryImageTag: String?

        @MainActor func item(_ requested: String, for profile: ProfileRef) throws -> JellyfinItem {
            guard serverId == profile.serverID, userId == profile.userID else { throw Failure.wrongViewer }
            guard id == requested, SharedTitleLink.jellyfinID(id) == id,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.invalid }
            return JellyfinItem(id: id, name: name, type: .person, primaryImageTag: primaryImageTag, serverID: serverId)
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
    var person: ((PersonQuery) async throws -> PersonReply?)?

    /// Never apply an incomplete diff to the current index. The old snapshot remains
    /// valid until the last page, scope checks and exact resulting count all agree.
    func sync(profile: ProfileRef, grant: UUID, cache: SpotlightSnapshots?, prefetched: Page? = nil,
              usingPlugin: (Page?) -> Void,
              checkpoint: (Double) async throws -> Void) async throws -> SpotlightSnapshots.Snapshot? {
        try await checkpoint(0)
        guard try await supported() else { return nil }
        try Task.checkCancellation()
        usingPlugin(nil)
        let saved = await cache?.read(grant)
        try await checkpoint(0)
        var first: Page?
        var pendingSave: Page?
        var next = 0
        var touched = Set<String>()
        var items: [String: JellyfinItem] = [:]
        var people: [String: PersonInfo] = [:]
        repeat {
            let query = Query(since: saved?.revision, revision: first?.revision, offset: next)
            // Look up a possible hit before starting the write on the same actor.
            // Overlap one confirmed page with the next request. The scoped child
            // always finishes before returning, including cancellation or a 409.
            let local = if let first { await cache?.staged(grant, matching: first, offset: next) } else { nil as Page? }
            let previous = pendingSave
            async let persisted: Void? = cache?.stage(previous, grant: grant)
            if let first { try await checkpoint(Double(next) / Double(max(1, first.changeCount))) }
            let reply: Page
            var reused = false
            do {
                if next == 0, let prefetched, prefetched.baseline == nil || prefetched.baseline == saved?.revision {
                    // The cheap revision check already returned page zero. Still validate it
                    // below just like any other response from this viewer.
                    reply = prefetched
                } else if let local {
                    reused = true
                    reply = local
                } else {
                    reply = try await page(query)
                }
            } catch APIError.httpError(409, _) where next == 0 {
                // A library event can invalidate a snapshot while Jellyfin builds
                // it. Retry only before accepting any rows or pinning a revision.
                try await Task.sleep(for: .milliseconds(250))
                try await checkpoint(0)
                reply = try await page(query)
            }
            try Task.checkCancellation()
            guard reply.serverId == profile.serverID, reply.userId == profile.userID else { throw Failure.wrongViewer }
            let size = reply.items.count + reply.removed.count + (reply.people?.count ?? 0)
            let limit = reply.schema == 2 && reply.items.isEmpty ? 960 : 120
            guard reply.validSchema, reply.revision.utf8.count == 64, reply.revision.allSatisfy(\.isHexDigit),
                  reply.offset == next, reply.total >= 0, reply.changeCount >= next + size,
                  size <= limit, size > 0 || reply.changeCount == 0 else { throw Failure.invalid }
            if let first {
                guard first.schema == reply.schema, first.revision == reply.revision, first.baseline == reply.baseline, first.total == reply.total,
                      first.groupedCast == reply.groupedCast,
                      first.pluginVersion == reply.pluginVersion,
                      first.imageBatchLimit == reply.imageBatchLimit,
                      first.changeCount == reply.changeCount else { throw Failure.invalid }
            } else {
                first = reply
                usingPlugin(reply)
                if let baseline = reply.baseline {
                    guard let saved, saved.revision == baseline, saved.groupedCast == reply.groupedCast,
                          (saved.people != nil) == (reply.schema == 2) else { throw Failure.invalid }
                    if reply.changeCount == 0 {
                        guard saved.items.count + (saved.people?.count ?? 0) == reply.total, baseline == reply.revision else { throw Failure.invalid }
                        try await checkpoint(1)
                        await cache?.dropPages(grant)
                        return saved
                    }
                    for row in saved.items {
                        guard items.updateValue(row, forKey: row.id) == nil else { throw Failure.invalid }
                    }
                    for member in saved.people ?? [] {
                        guard items[member.id] == nil, people.updateValue(member, forKey: member.id) == nil else {
                            throw Failure.invalid
                        }
                    }
                } else if reply.changeCount != reply.total { throw Failure.invalid }
            }
            for id in reply.removed {
                guard touched.insert(id).inserted,
                      items.removeValue(forKey: id) != nil || people.removeValue(forKey: id) != nil else { throw Failure.invalid }
            }
            for item in reply.items {
                guard item.type == .movie || item.type == .series || (reply.schema == 2 && item.type == .boxSet),
                      !item.isVirtual, item.userData == nil, people[item.id] == nil,
                      SharedTitleLink.jellyfinID(item.id) == item.id, touched.insert(item.id).inserted,
                      !item.name.isEmpty, (reply.schema == 1 ? item.people != nil : item.people == nil) else { throw Failure.invalid }
                items[item.id] = item
            }
            for member in reply.people ?? [] {
                guard SharedTitleLink.jellyfinID(member.id) == member.id, SpotlightCatalog.actor(member),
                      !member.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      items[member.id] == nil, touched.insert(member.id).inserted else { throw Failure.invalid }
                people[member.id] = member
            }
            next += size
            _ = await persisted
            pendingSave = !reused && reply.offset > 0 && next < reply.changeCount ? reply : nil
        } while next < (first?.changeCount ?? 0)
        guard let first, items.count + people.count == first.total else { throw Failure.invalid }
        try await checkpoint(1)
        let ordered = await Self.ordered(items)
        let result = SpotlightSnapshots.Snapshot(revision: first.revision, items: ordered, groupedCast: first.groupedCast,
                                                 people: first.schema == 2 ? Array(people.values) : nil)
        try await checkpoint(1)
        await cache?.save(result, grant: grant)
        await cache?.dropPages(grant)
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
