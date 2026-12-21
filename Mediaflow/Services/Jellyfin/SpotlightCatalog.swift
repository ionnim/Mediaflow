#if !os(tvOS)
import CoreSpotlight
import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// The two random grants name the active profile and the actual source on a combined shelf.
/// No user name, server address, access token or playback instruction crosses this boundary.
nonisolated struct SpotlightRoute: Equatable, Sendable {
    enum Kind: String, Sendable { case movie, series, person }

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

    nonisolated struct Entry: Equatable, Sendable {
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
        var mergedActors = 0
        var duplicatePhotos = 0
        var localThumbnail = false
        var reusedThumbnail = false

        private static func digest(_ value: String) -> String {
            Data(SHA256.hash(data: Data(value.utf8)).prefix(12)).base64EncodedString()
        }

        // A stable version survives cold starts. Track artwork separately so a rating
        // change or renewal can preserve the thumbnail without reading it back.
        var posterVersion: String? { posterTag.map { "." + Self.digest($0) } }

        var artworkKey: String? {
            guard let posterTag else { return nil }
            return Self.digest("jpeg1.\(route.identifier).\(posterTag)").replacingOccurrences(of: "/", with: "_")
        }

        var version: String {
            let values = names + [genre ?? "", String(year ?? 0), String(rating ?? -1), Locale.current.identifier,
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
                return (names.prefix(2).joined(separator: " · "), String(localized: "settings.spotlight.actor"), keywords)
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
            let attributes = CSSearchableItemAttributeSet(contentType: route.kind == .person ? .content : .movie)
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
            item.expirationDate = Date().addingTimeInterval(3 * 24 * 3600)
            return item
        }
    }

    nonisolated enum Failure: LocalizedError {
        case incomplete

        var errorDescription: String? { String(localized: "settings.spotlight.failed") }
    }

    private(set) var entries: [String: Entry] = [:]
    private var providerKeys = Set<String>()

    /// Only actual cast members of visible titles are eligible. A directory can supply an
    /// alternate spelling for a matching ID, but never expands the set of people.
    nonisolated static func actor(_ person: PersonInfo) -> Bool {
        switch person.type?.lowercased() {
        case "actor", "gueststar": true
        default: false
        }
    }

    /// A global person record can outlive every accessible credit. Require an actual
    /// matching cast entry on this server before handing the ID to the person page.
    static func resolveActor(_ id: String, in source: SharedTitleResolver.Source) async throws -> SharedTitleResolver.Match? {
        guard SharedTitleLink.jellyfinID(id) == id else { return nil }
        // Jellyfin expands the entire cast for each result. Usually the first credit is
        // enough. Keep stable paging for directors who also acted in a later title.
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
    }

    @concurrent private static func cast(in items: [JellyfinItem], directory: PersonDirectory?,
                                         existing: [String: Member]) async throws -> [String: Member] {
        var cast: [String: Member] = [:]
        for item in items where (item.type == .movie || item.type == .series) && !item.isVirtual {
            try Task.checkCancellation()
            for person in item.people ?? [] where actor(person) {
                guard let id = SharedTitleLink.jellyfinID(person.id) else { continue }
                let previous = cast[id] ?? existing[id]
                if previous?.person.imageTag != nil { continue }
                let details = directory?.byID[person.id] ?? directory?.byID[id]
                let name = person.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let hint = person.spotlightIdentity
                let tag = [person.primaryImageTag, hint == nil ? details?.imageTag : nil].compactMap { $0 }.first { !$0.isEmpty }
                if tag == nil && previous != nil { continue }
                let providers = hint.map { ["Tmdb": $0.tmdb ?? "", "Imdb": $0.imdb ?? ""] } ?? details?.providers
                let actor = LibraryPerson(id: id, name: name,
                                          originalName: hint == nil ? details?.originalName : hint?.original,
                                          birthDate: hint == nil ? details?.birthDate : hint?.birth,
                                          providers: providers, imageTag: tag)
                cast[id] = Member(person: actor, group: hint.flatMap { SharedTitleLink.jellyfinID($0.group) })
            }
        }
        return cast
    }

    // One source at a time, after the last page. A group never grants access to
    // an ID absent from this cast. Run the same matcher as the person page even
    // for server groups (including the conflicting TMDB / shared IMDb case).
    @concurrent private static func actorEntries(_ members: [String: Member], owner: UUID, source: UUID,
                                                 directory: PersonDirectory?) async throws -> [String: Entry] {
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
            } else if let directory, directory.isFresh, directory.byID[id] != nil {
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
            let raw = matches.flatMap(\.names).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            let localized = PersonName.display(raw, russian: true)
            var names = [localized]
            var keys: Set<String> = [localized.lowercased()]
            if let original = raw.first(where: { !PersonName.isRussian($0) }),
               keys.insert(original.lowercased()).inserted { names.append(original) }
            for name in raw where keys.insert(name.lowercased()).inserted { names.append(name) }
            let route = SpotlightRoute(owner: owner, source: source, kind: .person, itemID: chosen.id)
            var entry = Entry(route: route, names: names, year: nil, rating: nil, posterTag: chosen.imageTag)
            entry.mergedActors = matches.count - 1
            entry.duplicatePhotos = max(0, photos.count - 1)
            result[route.identifier] = entry
        }
        return result
    }

    mutating func collect(owner: UUID, source: UUID, directory: PersonDirectory? = nil, groupedCast: Bool = false,
                          page: (ItemQuery) async throws -> Page) async throws {
        var query = ItemQuery(includeItemTypes: [.movie, .series], sortBy: "SortName", sortOrder: "Ascending",
                              limit: 120, startIndex: 0, enableTotalRecordCount: true, enableUserData: false,
                              enableImages: true, enableImageTypes: [.primary], fields: "OriginalTitle,ProviderIds,Genres,People",
                              bypassesResponseCache: true)
        var seen = Set<String>()
        var members: [String: Member] = [:]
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
                guard let titleKind = SharedTitleLink.Kind(itemType: item.type), !item.isVirtual else { continue }
                let kind: SpotlightRoute.Kind = titleKind == .movie ? .movie : .series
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
                if let key = providers.tmdb.map({ "tmdb.\($0)" }) ?? providers.imdb ?? providers.tvdb.map({ "tvdb.\($0)" }),
                   !providerKeys.insert("\(kind.rawValue).\(key)").inserted { continue }
                let route = SpotlightRoute(owner: owner, source: source, kind: kind, itemID: id)
                entries[route.identifier] = Entry(route: route, names: names,
                                                  year: item.productionYear.flatMap { $0 > 0 ? $0 : nil },
                                                  rating: item.communityRating.flatMap { (0...10).contains($0) ? $0 : nil },
                                                  posterTag: item.imageTags?.primary.flatMap { $0.isEmpty ? nil : $0 },
                                                  genre: item.displayGenres.first(where: { !$0.isEmpty }))
            }
            let actors = try await Self.cast(in: response.items, directory: directory, existing: members)
            members.merge(actors) { prior, next in prior.person.imageTag == nil ? next : prior }
            if seen.count == total { break }
        } while true
        // A fresh server split supersedes even a recently cached directory.
        let actors = try await Self.actorEntries(members, owner: owner, source: source,
                                                 directory: groupedCast ? nil : directory)
        entries.merge(actors) { _, next in next }
    }
}

nonisolated protocol SpotlightIndexing: Sendable {
    func records() async throws -> [String: SpotlightCatalog.Record]
    func clear() async throws
    func remove(_ identifiers: [String]) async throws
    func write(_ entries: [SpotlightCatalog.Entry]) async throws
}

actor SpotlightIndex: SpotlightIndexing {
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
        let context = CSSearchQueryContext()
        context.fetchAttributes = ["version", "expirationDate"]
        let query = CSSearchQuery(queryString: "domainIdentifier == '\(domain)'", queryContext: context)
        #if os(iOS)
        query.protectionClasses = [.complete]
        #endif
        var result: [String: SpotlightCatalog.Record] = [:]
        var originals: [String: SpotlightCatalog.Record] = [:]
        for try await match in query.results {
            try Task.checkCancellation()
            let item = match.item
            let record = SpotlightCatalog.Record(version: item.attributeSet.version, expiration: item.expirationDate)
            let id = item.uniqueIdentifier
            if id.hasPrefix(SpotlightRoute.originalPrefix) {
                originals[String(id.dropFirst(SpotlightRoute.originalPrefix.count))] = record
            } else {
                result[id] = record
            }
        }
        for (id, original) in originals {
            let primary = result[id]
            result[id] = .init(version: primary?.version == original.version ? original.version : nil,
                               expiration: min(primary?.expiration ?? .distantPast, original.expiration), hasOriginal: true)
        }
        return result
    }

    func clear() async throws {
        try await index.deleteSearchableItems(withDomainIdentifiers: [domain])
    }

    func remove(_ identifiers: [String]) async throws {
        try await index.deleteSearchableItems(withIdentifiers: identifiers.flatMap { [$0, SpotlightRoute.originalPrefix + $0] })
    }

    func write(_ entries: [SpotlightCatalog.Entry]) async throws {
        var items: [CSSearchableItem] = []
        for entry in entries {
            items.append(entry.searchableItem(domain: domain))
            if entry.hasOriginal { items.append(entry.searchableItem(domain: domain, original: true)) }
        }
        try await index.indexSearchableItems(items)
    }
}
#endif
