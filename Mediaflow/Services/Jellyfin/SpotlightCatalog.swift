#if !os(tvOS)
import CoreSpotlight
import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// The two random grants name the active profile and the actual source on a combined shelf.
/// No user name, server address, access token or playback instruction crosses this boundary.
nonisolated struct SpotlightRoute: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case movie, series, person, collection }

    let owner: UUID
    let source: UUID
    let kind: Kind
    let itemID: String

    var identifier: String { "mf1.\(owner).\(source).\(kind.rawValue).\(itemID)" }

    // Both language variants open the same, profile-bound destination.
    static let originalPrefix = "original."

    init(owner: UUID, source: UUID, kind: Kind, itemID: String) {
        self.owner = owner
        self.source = source
        self.kind = kind
        self.itemID = itemID
    }

    init?(identifier: String) {
        let original = identifier.hasPrefix(Self.originalPrefix)
        let key = identifier.dropFirst(original ? Self.originalPrefix.count : 0)
        let parts = key.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 5, parts[0] == "mf1",
              let owner = UUID(uuidString: parts[1]), let source = UUID(uuidString: parts[2]),
              let kind = Kind(rawValue: parts[3]), !original || kind != .person,
              let id = SharedTitleLink.jellyfinID(parts[4]), id == parts[4] else { return nil }
        self.init(owner: owner, source: source, kind: kind, itemID: id)
    }

    static func continuedQuery(_ activity: NSUserActivity) -> String? {
        guard activity.activityType == CSQueryContinuationActionType,
              let value = activity.userInfo?[CSSearchQueryString] as? String else { return nil }
        let query = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.count <= 256, !query.contains(where: { $0.isNewline }) else { return nil }
        return query
    }

    init?(activity: NSUserActivity) {
        guard activity.activityType == CSSearchableItemActionType,
              let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String else { return nil }
        self.init(identifier: id)
    }
}

struct SpotlightCatalog {
    // Unlike UI grids, never interpret a failed decode or missing count as a shorter library.
    nonisolated struct Page: Decodable, Sendable {
        let items: [JellyfinItem]
        let total: Int

        enum CodingKeys: String, CodingKey {
            case items = "Items", total = "TotalRecordCount"
        }
    }

    /// Read back only the version and expiration. The index owns the names and JPEGs.
    nonisolated struct Record: Equatable, Sendable {
        let version: String?
        let expiration: Date
        var hasOriginal = false

        // Version 3 from older builds has a poster fingerprint but no byte count.
        // Keep those thumbnails until normal renewal rather than downloading them all.
        var imageBytes: Int? {
            guard let version, let marker = version.lastIndex(of: ":") else { return nil }
            return Int(version[version.index(after: marker)...])
        }

        func containsPoster(_ fingerprint: String) -> Bool {
            guard let version else { return false }
            return version.prefix(while: { $0 != ":" }).hasSuffix(fingerprint)
        }
    }

    nonisolated struct Entry: Codable, Equatable, Sendable {
        let route: SpotlightRoute
        let names: [String]
        let year: Int?
        let rating: Double?
        let posterTag: String?
        var genre: String?
        var thumbnail: Data?
        var isUpdate = false
        var keepPoster = false
        var retainedBytes: Int?
        enum Credits: String, Codable, Sendable { case directing, actingAndDirecting }
        // nil is an acting credit, including entries saved by earlier versions.
        var credits: Credits?
        var mergedActors = 0
        var duplicatePhotos = 0
        var localThumbnail = false
        var reusedThumbnail = false

        private static func digest(_ value: String) -> String {
            Data(SHA256.hash(data: Data(value.utf8)).prefix(12)).base64EncodedString()
        }

        static let lifetime: TimeInterval = 3 * 24 * 3600

        // A stable version survives cold starts. Track artwork separately so a rating
        // change or renewal can preserve the thumbnail without reading it back.
        var posterVersion: String? { posterTag.map { "." + Self.digest($0) } }

        var artworkKey: String? {
            guard let posterTag else { return nil }
            return Self.digest("jpeg1.\(route.identifier).\(posterTag)").replacingOccurrences(of: "/", with: "_")
        }

        var version: String {
            let values = names + (credits.map { [$0.rawValue] } ?? []) + [genre ?? "", String(year ?? 0), String(rating ?? -1), Locale.current.identifier,
                                  Bundle.main.preferredLocalizations.first ?? ""]
            let base = "3." + Self.digest(values.joined(separator: "\u{0}"))
            guard keepPoster || thumbnail != nil, let posterVersion else { return base }
            return base + posterVersion + ((thumbnail?.count ?? retainedBytes).map { ":\($0)" } ?? "")
        }

        // A localized title can include Latin letters (e.g. a Roman numeral).
        static func hasCyrillic(_ name: String) -> Bool {
            name.range(of: #"\p{Cyrillic}"#, options: .regularExpression) != nil
        }

        // On iOS system search can ignore alternateNames even when CSUserQuery finds them.
        // Give distinct scripts their own heading, sharing one route and one thumbnail fetch.
        var hasOriginal: Bool {
            #if os(iOS)
            route.kind != .person && names.count == 2 && Self.hasCyrillic(names[0]) && !Self.hasCyrillic(names[1])
            #else
            false
            #endif
        }

        /// Preserve the real titles first. Bound the number of short, word-initial matches
        /// for each language so a long localized name can't crowd out the original.
        static func keywords(for names: [String]) -> [String] {
            var result = names
            var seen = Set(names.map { $0.lowercased() })
            for name in names {
                let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }
                let limit = result.count + 24
                for word in words where word.count >= 3 {
                    let normalized = word.replacingOccurrences(of: "ё", with: "е")
                    for length in 3...min(12, normalized.count) {
                        let prefix = String(normalized.prefix(length))
                        if seen.insert(prefix).inserted { result.append(prefix) }
                        if result.count == limit { break }
                    }
                    if result.count == limit { break }
                }
            }
            return result
        }

        private func fields(original: Bool) -> (title: String, subtitle: String, keywords: [String]) {
            let indexedNames = hasOriginal ? [names[original ? 1 : 0]] : names
            let keywords = Self.keywords(for: indexedNames)
            if route.kind == .person {
                let label = switch credits {
                case .directing: String(localized: "settings.spotlight.director")
                case .actingAndDirecting: String(localized: "settings.spotlight.actorDirector")
                case nil: String(localized: "settings.spotlight.actor")
                }
                return (names.prefix(2).joined(separator: " · "), label, keywords)
            }
            if route.kind == .collection {
                return (indexedNames[0], String(localized: "settings.spotlight.collection"), keywords)
            }
            let title = indexedNames[0] + (year.map { " (\($0))" } ?? "")
            var subtitle = route.kind == .movie ? String(localized: "catalog.mobile.movie")
                                                : String(localized: "catalog.mobile.series")
            if let genre { subtitle += " — \(genre)" }
            if let rating { subtitle += " · ★ \(rating.formatted(.number.precision(.fractionLength(1))))" }
            return (title, subtitle, keywords)
        }

        // Estimate the text submitted, including both title fields and bilingual records.
        // The size of Spotlight's on-disk database is private to the system.
        var textBytes: Int {
            func bytes(_ original: Bool) -> Int {
                let info = fields(original: original)
                return 2 * info.title.utf8.count + info.subtitle.utf8.count
                    + info.keywords.reduce(0) { $0 + $1.utf8.count } + route.identifier.utf8.count
            }
            return bytes(false) + (hasOriginal ? bytes(true) + SpotlightRoute.originalPrefix.utf8.count : 0)
        }

        func searchableItem(domain: String, original: Bool = false) -> CSSearchableItem {
            let attributes = CSSearchableItemAttributeSet(contentType: route.kind == .person || route.kind == .collection ? .content : .movie)
            let info = fields(original: original)
            attributes.title = info.title
            attributes.displayName = info.title
            attributes.alternateNames = nil
            attributes.keywords = info.keywords
            attributes.version = version
            if !keepPoster || thumbnail != nil { attributes.thumbnailData = thumbnail }
            attributes.contentDescription = info.subtitle
            let identifier = (original ? SpotlightRoute.originalPrefix : "") + route.identifier
            let item = CSSearchableItem(uniqueIdentifier: identifier, domainIdentifier: domain, attributeSet: attributes)
            item.isUpdate = isUpdate
            // Bound the lifetime of a forgotten, offline copy even if the app stops running.
            item.expirationDate = Date().addingTimeInterval(Self.lifetime)
            return item
        }
    }

    nonisolated enum Failure: LocalizedError {
        case incomplete

        var errorDescription: String? { String(localized: "settings.spotlight.failed") }
    }

    private(set) var entries: [String: Entry] = [:]
    private(set) var missingDirectories = Set<UUID>()
    private var providerKeys = Set<String>()

    /// Only actual cast members of visible titles are eligible. A directory can supply an
    /// alternate spelling for a matching ID, but never expands the set of people.
    nonisolated static func actor(_ person: PersonInfo) -> Bool {
        switch person.type?.lowercased() {
        case "actor", "gueststar", "director": true
        default: false
        }
    }

    // An ID-only Jellyfin lookup may bypass library folder filtering. Page the
    // profile's actual BoxSets before opening a Spotlight collection.
    static func resolveCollection(_ id: String, in source: SharedTitleResolver.Source) async throws -> SharedTitleResolver.Match? {
        guard SharedTitleLink.jellyfinID(id) == id else { return nil }
        var query = ItemQuery(includeItemTypes: [.boxSet], sortBy: "SortName", sortOrder: "Ascending",
                              limit: 120, startIndex: 0, enableTotalRecordCount: true, enableUserData: false,
                              fields: "OriginalTitle,ProviderIds", bypassesResponseCache: true)
        var seen = Set<String>()
        while source.isCurrent() && !Task.isCancelled {
            let page = try await source.items.getCollectionItems(userID: source.profile.userID, query: query)
            guard source.isCurrent(), !Task.isCancelled else { throw CancellationError() }
            let previous = seen.count
            for item in page.items where seen.insert(item.id).inserted {
                if item.id == id, item.type == .boxSet, !item.isVirtual {
                    return .init(item: item, isCurrent: source.isCurrent)
                }
            }
            guard seen.count > previous, seen.count < page.totalRecordCount else { return nil }
            query.startIndex = seen.count
        }
        throw CancellationError()
    }

    /// A global person record can outlive every accessible credit. Require an actual
    /// matching cast entry on this server before handing the ID to the person page.
    static func resolveActor(_ id: String, in source: SharedTitleResolver.Source,
                             plugin: SpotlightServer? = nil) async throws -> SharedTitleResolver.Match? {
        guard SharedTitleLink.jellyfinID(id) == id else { return nil }
        guard source.isCurrent(), !Task.isCancelled else { throw CancellationError() }
        if let resolve = plugin?.person {
            do {
                if let response = try await resolve(.init(id: id)) {
                    guard source.isCurrent(), !Task.isCancelled else { throw CancellationError() }
                    return .init(item: try response.item(id, for: source.profile), isCurrent: source.isCurrent)
                }
            } catch is CancellationError { throw CancellationError() }
            catch SpotlightServer.Failure.wrongViewer { throw SpotlightServer.Failure.wrongViewer }
            catch let error as APIError where error.isUnauthorized { throw error }
            catch { /* Older plugin, cache miss or timeout. Verify a current role via Jellyfin. */ }
        }
        // Jellyfin expands the entire cast for each result. Usually the first credit is
        // enough. Page past credits in other roles such as producer.
        var query = ItemQuery(includeItemTypes: [.movie, .series], sortBy: "SortName", limit: 1, startIndex: 0,
                              enableTotalRecordCount: true, enableUserData: false, enableImages: false,
                              personIDs: [id], isVirtualItem: false, fields: "People", bypassesResponseCache: true)
        var seen = Set<String>()
        do {
            repeat {
                guard source.isCurrent(), !Task.isCancelled else { throw CancellationError() }
                let page = try await source.items.getCollectionItems(userID: source.profile.userID, query: query)
                guard source.isCurrent(), !Task.isCancelled else { throw CancellationError() }
                let before = seen.count
                for item in page.items where seen.insert(item.id).inserted {
                    guard item.type == .movie || item.type == .series, !item.isVirtual,
                          let member = item.people?.first(where: { actor($0) && SharedTitleLink.jellyfinID($0.id) == id })
                    else { continue }
                    let person = JellyfinItem(id: id, name: member.name, type: .person,
                                              primaryImageTag: member.primaryImageTag, serverID: source.profile.serverID)
                    return .init(item: person, isCurrent: source.isCurrent)
                }
                if seen.count == before || seen.count >= page.totalRecordCount { return nil }
                query.startIndex = seen.count
                query.limit = 30
            } while true
        } catch let error as APIError where error.isUnauthorized {
            throw SharedTitleResolver.Failure.signInRequired
        } catch let error as APIError where error.isNotFound {
            return nil
        }
    }

    nonisolated private struct Member: Sendable {
        let person: LibraryPerson
        let group: String?
        var acts: Bool
        var directs: Bool
    }

    @concurrent private static func cast(in people: [PersonInfo], directory: PersonDirectory?,
                                         existing: [String: Member]) async throws -> [String: Member] {
        var cast: [String: Member] = [:]
        for person in people where actor(person) {
            try Task.checkCancellation()
            guard let id = SharedTitleLink.jellyfinID(person.id) else { continue }
            let previous = cast[id] ?? existing[id]
            let director = person.type?.lowercased() == "director"
            let acts = !director || previous?.acts == true
            let directs = director || person.spotlightDirector == true || previous?.directs == true
            let details = directory?.byID[person.id] ?? directory?.byID[id]
            let name = person.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let hint = person.spotlightIdentity
            let tag = [person.primaryImageTag, hint == nil ? details?.imageTag : nil].compactMap { $0 }.first { !$0.isEmpty }
            if var previous, previous.person.imageTag != nil || tag == nil {
                previous.acts = acts
                previous.directs = directs
                cast[id] = previous
                continue
            }
            let providers = hint.map { ["Tmdb": $0.tmdb ?? "", "Imdb": $0.imdb ?? ""] } ?? details?.providers
            let actor = LibraryPerson(id: id, name: name,
                                      originalName: hint == nil ? details?.originalName : hint?.original,
                                      birthDate: hint == nil ? details?.birthDate : hint?.birth,
                                      providers: providers, imageTag: tag)
            cast[id] = Member(person: actor, group: hint.flatMap { SharedTitleLink.jellyfinID($0.group) },
                              acts: acts, directs: directs)
        }
        return cast
    }

    // A translated person can exist only in the directory, with all credits on
    // the original ID. Borrow spellings only, never routes, photos or credits.
    // A second credited ID stays subject to the server's split and alias rules.
    private nonisolated static func directoryNames(for actor: LibraryPerson, in directory: PersonDirectory,
                                                  members: [String: Member]) -> [String] {
        guard let local = directory.byID[actor.id],
              !actor.identity.conflicts(with: local.identity) else { return [] }
        let identity = local.identity
        guard !identity.keys.isEmpty else { return [] }
        let peers = directory.candidates(ids: identity, names: []).filter { peer in
            guard members[peer.id] == nil, identity.identifies(peer.identity),
                  !actor.identity.conflicts(with: peer.identity) else { return false }
            if let birth = actor.birthDate ?? local.birthDate, let other = peer.birthDate, birth != other { return false }
            return true
        }
        guard !peers.isEmpty else { return [] }
        return PersonLibrary.aliases(of: local, in: peers, catalogID: identity, names: [])
            .dropFirst().flatMap(\.names)
    }

    // One source at a time, after the last page. A group never grants access to
    // an ID absent from this cast. Run the same matcher as the person page even
    // for server groups (including the conflicting TMDB / shared IMDb case).
    @concurrent private static func actorEntries(_ members: [String: Member], owner: UUID, source: UUID,
                                                 directory: PersonDirectory?, groupedCast: Bool) async throws -> [String: Entry] {
        var grouped: [String: [LibraryPerson]] = [:]
        for member in members.values {
            if let group = member.group { grouped[group, default: []].append(member.person) }
        }
        var result: [String: Entry] = [:]
        var covered = Set<String>()
        // Process the server's chosen anchor first, independent of title/page ordering.
        let order = grouped.keys.sorted() + members.keys.sorted()
        for id in order where !covered.contains(id) {
            try Task.checkCancellation()
            guard let member = members[id] else { continue }
            let seed = member.person
            var candidates: [LibraryPerson] = []
            if let group = member.group {
                if group == id { candidates = grouped[id] ?? [] }
            } else if !groupedCast, let directory, directory.isFresh, directory.byID[id] != nil {
                candidates = directory.candidates(ids: seed.identity, names: seed.names).compactMap {
                    guard let peer = members[$0.id], peer.group == nil else { return nil }
                    return peer.person
                }
            }
            let matches: [LibraryPerson]
            if candidates.count > 1 {
                // Keep all candidates for name-uniqueness checks, even previously claimed ones.
                matches = PersonLibrary.aliases(of: seed, in: candidates.sorted { $0.id < $1.id },
                                                catalogID: seed.identity, names: seed.originalName.map { [$0] } ?? [])
                    .filter { !covered.contains($0.id) }
            } else { matches = [seed] }
            covered.formUnion(matches.map(\.id))
            let photos = matches.filter { $0.imageTag != nil }
            let chosen = PersonLibrary.preferred(photos, russian: true) ?? seed
            var spellings = matches.flatMap(\.names)
            let needsRussian = !PersonName.isRussian(seed.name)
            if let directory, !spellings.contains(where: { !$0.isEmpty && PersonName.isRussian($0) == needsRussian }) {
                for actor in matches {
                    spellings += directoryNames(for: actor, in: directory, members: members)
                        .filter { PersonName.isRussian($0) == needsRussian }
                }
            }
            let raw = spellings.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            // The server can supply a checked Russian spelling with DJ or a Roman
            // numeral. Use it for display without changing identity comparisons.
            let supplied = member.group == nil ? nil : matches.lazy.compactMap(\.originalName).first(where: Entry.hasCyrillic)
            let localized = raw.first(where: PersonName.isRussian) ?? supplied ?? PersonName.display(raw, russian: true)
            var names = [localized]
            var keys: Set<String> = [localized.lowercased()]
            if let original = raw.first(where: { !PersonName.isRussian($0) }),
               keys.insert(original.lowercased()).inserted { names.append(original) }
            for name in raw where keys.insert(name.lowercased()).inserted { names.append(name) }
            let route = SpotlightRoute(owner: owner, source: source, kind: .person, itemID: chosen.id)
            var entry = Entry(route: route, names: names, year: nil, rating: nil, posterTag: chosen.imageTag)
            if matches.contains(where: { members[$0.id]?.directs == true }) {
                entry.credits = matches.contains(where: { members[$0.id]?.acts == true }) ? .actingAndDirecting : .directing
            }
            entry.mergedActors = matches.count - 1
            entry.duplicatePhotos = max(0, photos.count - 1)
            result[route.identifier] = entry
        }
        return result
    }

    mutating func collect(owner: UUID, source: UUID, directory: PersonDirectory? = nil, groupedCast: Bool = false,
                          separatePeople: [PersonInfo]? = nil,
                          page: (ItemQuery) async throws -> Page) async throws {
        var query = ItemQuery(includeItemTypes: [.movie, .series, .boxSet], sortBy: "SortName", sortOrder: "Ascending",
                              limit: 120, startIndex: 0, enableTotalRecordCount: true, enableUserData: false,
                              enableImages: true, enableImageTypes: [.primary], fields: "OriginalTitle,ProviderIds,Genres,People",
                              bypassesResponseCache: true)
        var seen = Set<String>()
        query.collapseBoxSetItems = false
        var members = try await Self.cast(in: separatePeople ?? [], directory: directory, existing: [:])
        var count: Int?
        repeat {
            try Task.checkCancellation()
            query.startIndex = seen.count
            let response = try await page(query)
            try Task.checkCancellation()
            let total = response.total
            guard count == nil || count == total, seen.count + response.items.count <= total,
                  !response.items.isEmpty || total == 0 else { throw Failure.incomplete }
            count = total
            for item in response.items {
                guard let id = SharedTitleLink.jellyfinID(item.id), seen.insert(id).inserted else {
                    throw Failure.incomplete
                }
                guard !item.isVirtual else { continue }
                let kind: SpotlightRoute.Kind
                switch item.type {
                case .movie: kind = .movie
                case .series: kind = .series
                case .boxSet: kind = .collection
                default: continue
                }
                var names: [String] = []
                for value in [item.name, item.originalTitle].compactMap({ $0 }) {
                    let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !name.isEmpty, !names.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                        names.append(name)
                    }
                }
                guard !names.isEmpty else { continue }
                if names.count == 2, !Entry.hasCyrillic(names[0]), Entry.hasCyrillic(names[1]) {
                    names.swapAt(0, 1)
                }
                // Follow the combined library's provider identity. Never merge by display name.
                let providers = SharedTitleLink.ProviderIDs(item: item)
                if kind != .collection, let key = providers.tmdb.map({ "tmdb.\($0)" }) ?? providers.imdb ?? providers.tvdb.map({ "tvdb.\($0)" }),
                   !providerKeys.insert("\(kind.rawValue).\(key)").inserted { continue }
                let route = SpotlightRoute(owner: owner, source: source, kind: kind, itemID: id)
                entries[route.identifier] = Entry(route: route, names: names,
                                                  year: item.productionYear.flatMap { $0 > 0 ? $0 : nil },
                                                  rating: item.communityRating.flatMap { (0...10).contains($0) ? $0 : nil },
                                                  posterTag: item.imageTags?.primary.flatMap { $0.isEmpty ? nil : $0 },
                                                  genre: item.displayGenres.first(where: { !$0.isEmpty }))
            }
            if separatePeople == nil {
                let credits = response.items.filter { ($0.type == .movie || $0.type == .series) && !$0.isVirtual }
                    .flatMap { $0.people ?? [] }
                let actors = try await Self.cast(in: credits, directory: directory, existing: members)
                members.merge(actors) { _, next in next }
            }
            if seen.count == total { break }
        } while true
        if !members.isEmpty && directory?.isFresh != true { missingDirectories.insert(source) }
        // Server groups decide which credited IDs can merge. A directory can
        // still supply another language for one confirmed actor.
        let actors = try await Self.actorEntries(members, owner: owner, source: source,
                                                 directory: directory, groupedCast: groupedCast)
        entries.merge(actors) { _, next in next }
    }
}

nonisolated protocol SpotlightIndexing: Sendable {
    func lastCommit() async -> Data?
    func currentCommit() async -> Data?
    func records() async throws -> [String: SpotlightCatalog.Record]
    func visible(_ id: String, version: String, original: Bool, within: Duration) async throws -> Bool
    func clear() async throws
    func remove(_ identifiers: [String]) async throws
    func write(_ entries: [SpotlightCatalog.Entry]) async throws
}

extension SpotlightIndexing {
    nonisolated func lastCommit() async -> Data? { nil }
    nonisolated func currentCommit() async -> Data? { nil }

    // A client state acknowledges the batch, not its visibility in a search.
    // Probe the last change once per text pass, never once per title or JPEG.
    nonisolated func confirm(_ entry: SpotlightCatalog.Entry) async throws {
        if let sent = await lastCommit(), await currentCommit() != sent { throw APIError.timeout }
        let version = entry.version
        // A cold daemon may drop the first query entirely. Cancel it and start
        // a fresh read of the same version, without resubmitting any writes.
        for attempt in 0..<3 {
            let deadline = ContinuousClock.now + .seconds(12)
            var delay = Duration.milliseconds(100)
            do {
                while ContinuousClock.now < deadline {
                    try Task.checkCancellation()
                    if try await visible(entry.route.identifier, version: version, original: entry.hasOriginal,
                                         within: ContinuousClock.now.duration(to: deadline)) { return }
                    try await Task.sleep(until: min(deadline, .now + delay), clock: .continuous)
                    delay = min(delay * 2, .seconds(1))
                }
                // A responsive but empty index needs reconciliation, not another wait.
                break
            } catch APIError.timeout where attempt < 2 {
                try await Task.sleep(for: .milliseconds(300 * (attempt + 1)))
            }
        }
        throw APIError.timeout
    }
}

actor SpotlightIndex: SpotlightIndexing {
    private var committed: Data?

    func lastCommit() async -> Data? { committed }

    // Prepare lazily on the index actor, once per process. Do not warm search
    // during launch for accounts that have no permission to use Spotlight.
    private static let prepareSearch: Void = {
        #if os(iOS)
        CSUserQuery.prepareProtectionClasses([.complete])
        #else
        CSUserQuery.prepare()
        #endif
    }()

    private func requestCommit(_ sender: AsyncStream<Data?>.Continuation) {
        index.fetchLastClientState { value, error in
            sender.yield(error == nil ? value : nil)
            sender.finish()
        }
    }

    func currentCommit() async -> Data? {
        guard !Task.isCancelled else { return nil }
        _ = Self.prepareSearch
        let (values, sender) = AsyncStream<Data?>.makeStream()
        requestCommit(sender)
        // Keep listening to the first callback after retrying. On a busy device
        // it can still arrive before the second request reaches the daemon.
        let deadline = ContinuousClock.now + .seconds(12)
        let timeout = Task {
            try await Task.sleep(for: .seconds(3))
            try Task.checkCancellation()
            requestCommit(sender)
            try await Task.sleep(until: deadline, clock: .continuous)
            sender.finish()
        }
        defer { timeout.cancel(); sender.finish() }
        for await value in values { return value }
        return nil
    }

    private let domain: String
    private let index: CSSearchableIndex

    init(domain: String = "mediaflow.library") {
        self.domain = domain
        #if os(macOS)
        // On macOS an explicit iOS protection class can report indexUnavailable even
        // when indexing is enabled. Keep the named index with the Mac's default protection.
        index = CSSearchableIndex(name: domain)
        #else
        index = CSSearchableIndex(name: domain, protectionClass: .complete)
        #endif
    }

    func records() async throws -> [String: SpotlightCatalog.Record] {
        try await records(filter: "", within: .seconds(12))
    }

    func visible(_ id: String, version: String, original: Bool, within: Duration) async throws -> Bool {
        // Versions are generated by Entry, never interpolate a title or a server identifier.
        guard version.range(of: #"^[A-Za-z0-9+/:.=]+$"#, options: .regularExpression) != nil else { return false }
        let rows = try await records(filter: " && version == '\(version)'", within: within)
        guard let row = rows[id] else { return false }
        return row.version == version && row.hasOriginal == original && row.expiration > .now
    }

    private func records(filter: String, within budget: Duration) async throws -> [String: SpotlightCatalog.Record] {
        try Task.checkCancellation()
        _ = Self.prepareSearch
        let context = CSSearchQueryContext()
        context.fetchAttributes = ["version", "expirationDate"]
        let query = CSSearchQuery(queryString: "domainIdentifier == '\(domain)'\(filter)", queryContext: context)
        #if os(iOS)
        query.protectionClasses = [.complete]
        #endif
        var result: [String: SpotlightCatalog.Record] = [:]
        var originals: [String: SpotlightCatalog.Record] = [:]
        // Finish the stream ourselves even if the daemon never acknowledges cancellation.
        // Partial results may not be used to infer deletions or a successful sync.
        typealias Row = (String, SpotlightCatalog.Record)
        let (pages, sender) = AsyncThrowingStream<[Row], Error>.makeStream()
        query.foundItemsHandler = { items in
            sender.yield(items.map { ($0.uniqueIdentifier,
                .init(version: $0.attributeSet.version, expiration: $0.expirationDate)) })
        }
        query.completionHandler = { error in sender.finish(throwing: error) }
        let timeout = Task {
            try await Task.sleep(for: budget)
            sender.finish(throwing: APIError.timeout)
        }
        query.start()
        defer { timeout.cancel(); query.cancel() }
        for try await page in pages {
            try Task.checkCancellation()
            for (id, record) in page {
                if id.hasPrefix(SpotlightRoute.originalPrefix) {
                    originals[String(id.dropFirst(SpotlightRoute.originalPrefix.count))] = record
                } else {
                    result[id] = record
                }
            }
        }
        try Task.checkCancellation()
        for (id, original) in originals {
            let primary = result[id]
            result[id] = .init(version: primary?.version == original.version ? original.version : nil,
                               expiration: min(primary?.expiration ?? .distantPast, original.expiration), hasOriginal: true)
        }
        return result
    }

    // Do not wait between beginBatch and endBatch. Either callback may be
    // deferred until the batch closes, and either can report an error.
    private func submit(callbacks: Int = 1,
                        _ send: (@escaping @Sendable (Error?) -> Void) -> Void) async throws {
        try Task.checkCancellation()
        let (events, sender) = AsyncThrowingStream<Void, Error>.makeStream()
        send { error in
            if let error { sender.finish(throwing: error) }
            else { sender.yield(()) }
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(12))
            sender.finish(throwing: APIError.timeout)
        }
        defer { timeout.cancel(); sender.finish() }
        var remaining = callbacks
        for try await _ in events {
            try Task.checkCancellation()
            remaining -= 1
            if remaining == 0 { return }
        }
        // Cancellation ends stream iteration without throwing.
        throw CancellationError()
    }

    func clear() async throws {
        committed = nil
        try await submit { index.deleteSearchableItems(withDomainIdentifiers: [domain], completionHandler: $0) }
    }

    func remove(_ identifiers: [String]) async throws {
        let ids = identifiers.flatMap { [$0, SpotlightRoute.originalPrefix + $0] }
        try await submit { index.deleteSearchableItems(withIdentifiers: ids, completionHandler: $0) }
    }

    func write(_ entries: [SpotlightCatalog.Entry]) async throws {
        // A new index has no client state. Submit the first batch immediately,
        // then verify its actual marker and visibility before saving progress.
        try Task.checkCancellation()
        _ = Self.prepareSearch
        var items: [CSSearchableItem] = []
        for entry in entries {
            items.append(entry.searchableItem(domain: domain))
            if entry.hasOriginal { items.append(entry.searchableItem(domain: domain, original: true)) }
        }
        let marker = Data(UUID().uuidString.utf8)
        committed = nil
        try await submit(callbacks: 2) { completion in
            index.beginBatch()
            index.indexSearchableItems(items, completionHandler: completion)
            index.endBatch(withClientState: marker, completionHandler: completion)
        }
        committed = marker
    }
}
#endif
