import Foundation

protocol SharedTitleIndexQuerying: Sendable {
    func sharedTitleIDs(_ link: SharedTitleLink, profile: ProfileRef) async throws -> [String]
}

struct SharedTitleResolver {
    struct Source {
        let profile: ProfileRef
        let items: MovieCatalogQuerying
        var checkLibraryMembership = false
        let isCurrent: () -> Bool
    }

    struct Match {
        let item: JellyfinItem
        var version: String?
        var needsVersionChoice = false
        let isCurrent: () -> Bool

        var choiceKey: String { item.originKey + "|" + (version ?? "") }

        // If a sender's file has no proved match, offer each local edition
        // explicitly. Never treat a server's default selection as the same cut.
        var editions: [Self] {
            guard item.type == .movie, version == nil, !item.selectableMediaSources.isEmpty else { return [self] }
            return item.selectableMediaSources.map { source in
                Self(item: item, version: source.id, needsVersionChoice: true, isCurrent: isCurrent)
            }
        }
    }

    enum Failure: LocalizedError {
        case signInRequired, accessDenied

        var errorDescription: String? {
            switch self {
            case .signInRequired: String(localized: "error.unauthorized", defaultValue: "Authentication required")
            case .accessDenied: String(localized: "share.title.unavailable")
            }
        }
    }

    /// Sources are already authorized for the current profile, active first. The exact entry
    /// takes precedence if its origin is among them, including when it has no external IDs.
    static func resolve(_ link: SharedTitleLink, sources: [Source]) async throws -> Match? {
        do {
            let matches = try await options(link, sources: sources)
            return matches.count == 1 && !matches[0].needsVersionChoice ? matches[0] : nil
        } catch Failure.accessDenied {
            return nil
        }
    }

    /// The caller can present verified alternatives. Non-interactive clients never guess.
    static func options(_ link: SharedTitleLink, sources: [Source]) async throws -> [Match] {
        var lookups: [(source: Source, exactID: String?)] = []
        if let library = link.libraryItem,
           let origin = sources.first(where: { library.belongs(to: $0.profile.serverID) }) {
            lookups.append((origin, library.id))
        }
        if !link.providers.isEmpty { lookups.append(contentsOf: sources.map { ($0, nil) }) }

        var denied = false
        var failure: (any Error)?
        for (source, exactID) in lookups {
            do {
                try validate(source)
                let ids: [String]
                if let exactID {
                    // Jellyfin versions differ in how they apply folder restrictions to Ids=.
                    // Check membership independently of an ID supplied by the sender.
                    if source.checkLibraryMembership,
                       try await !visibleID(exactID, type: link.kind.itemType, in: source) { continue }
                    ids = [exactID]
                } else {
                    ids = try await providerIDs(for: link, in: source)
                }
                guard !ids.isEmpty else { continue }
                var matches = [Match]()
                let query = ItemQuery(ids: ids, includeItemTypes: [link.kind.itemType],
                                      limit: ids.count + 1, fields: JellyfinEndpoint.detailFields)
                let response = try await read(source, query: query)
                var visited = Set<String>()
                for var item in response.items where isLibraryTitle(item, of: link) {
                    guard let id = SharedTitleLink.jellyfinID(item.id), ids.contains(id),
                          visited.insert(id).inserted else { continue }
                    let providers = SharedTitleLink.ProviderIDs(item: item)
                    if exactID != nil, link.providers.conflicts(with: providers) { return [] }
                    guard exactID != nil || link.providers.matches(providers) else { continue }
                    item.serverID = source.profile.serverID
                    if let episode = link.episode {
                        matches += try await episodes(episode, in: item, source: source)
                    } else {
                        let version = item.selectableMediaSources.first {
                            exactID != nil && link.version != nil && SharedTitleLink.jellyfinID($0.id) == link.version
                        }?.id
                        matches.append(Match(item: item, version: version,
                                             needsVersionChoice: link.version != nil && version == nil,
                                             isCurrent: source.isCurrent))
                    }
                }
                try validate(source)
                if matches.count > 1 || matches.first?.needsVersionChoice == true {
                    return matches.flatMap(\.editions)
                }
                if !matches.isEmpty { return matches }
            } catch is CancellationError {
                throw CancellationError()
            } catch APIError.unauthorized where source.profile == sources.first?.profile {
                throw Failure.signInRequired
            } catch let error as APIError where error.isUnauthorized {
                denied = true
                continue
            } catch let error as APIError where error.isNotFound {
                continue
            } catch {
                failure = error
            }
        }
        if denied { throw Failure.accessDenied }
        if let failure { throw failure }
        return []
    }

    private static func providerIDs(for link: SharedTitleLink, in source: Source) async throws -> [String] {
        if let index = source.items as? SharedTitleIndexQuerying {
            do {
                let ids = try await index.sharedTitleIDs(link, profile: source.profile)
                try validate(source)
                return ids
            } catch is CancellationError { throw CancellationError() }
            catch let error as APIError where error.isUnauthorized { throw error }
            catch { /* Older plugin, stale revision, or offline index. Use the viewer's catalog. */ }
        }
        var ids: [String] = []
        try await scan(ItemQuery(includeItemTypes: [link.kind.itemType], sortBy: "SortName",
                                 enableUserData: false, fields: "ProviderIds"), in: source) { page in
            for item in page where isLibraryTitle(item, of: link) {
                guard link.providers.matches(.init(item: item)),
                      let id = SharedTitleLink.jellyfinID(item.id), !ids.contains(id) else { continue }
                ids.append(id)
            }
            return ids.count > 64
        }
        // Never truncate an ambiguous result and accidentally select a different edition.
        return ids.count > 64 ? [] : ids
    }

    private static func visibleID(_ id: String, type: ItemType, in source: Source) async throws -> Bool {
        var found = false
        try await scan(ItemQuery(includeItemTypes: [type], sortBy: "SortName",
                                 enableUserData: false, enableImages: false, fields: ""), in: source) { page in
            found = page.contains { $0.type == type && !$0.isVirtual && SharedTitleLink.jellyfinID($0.id) == id }
            return found
        }
        return found
    }

    private static func episodes(_ target: SharedTitleLink.Episode, in series: JellyfinItem,
                                 source: Source) async throws -> [Match] {
        var results = [Match]()
        var seen = Set<String>()
        try await scan(ItemQuery(parentID: series.id, includeItemTypes: [.episode], sortBy: "SortName",
                                 fields: JellyfinEndpoint.detailFields), in: source) { page in
            for var item in page {
                guard SharedTitleLink.Episode(item: item, seriesID: series.id) == target,
                      let id = SharedTitleLink.jellyfinID(item.id), seen.insert(id).inserted else { continue }
                item.serverID = source.profile.serverID
                results.append(Match(item: item, isCurrent: source.isCurrent))
            }
            return false
        }
        return results
    }

    private static func scan(_ base: ItemQuery, in source: Source,
                             stop: ([JellyfinItem]) -> Bool) async throws {
        var query = base
        query.limit = 500
        var start = 0
        repeat {
            query.startIndex = start
            let page = try await read(source, query: query)
            start += page.items.count
            if stop(page.items) || page.items.isEmpty || start >= page.totalRecordCount { return }
        } while true
    }

    private static func isLibraryTitle(_ item: JellyfinItem, of link: SharedTitleLink) -> Bool {
        item.type == link.kind.itemType && !item.isVirtual
    }

    private static func validate(_ source: Source) throws {
        try Task.checkCancellation()
        guard source.isCurrent() else { throw CancellationError() }
    }

    private static func read(_ source: Source, query: ItemQuery) async throws -> JellyfinItemsResponse {
        try validate(source)
        var query = query
        query.bypassesResponseCache = true
        let response = try await source.items.getCollectionItems(userID: source.profile.userID, query: query)
        try validate(source)
        return response
    }
}
