import Foundation

struct SharedTitleResolver {
    struct Source {
        let profile: ProfileRef
        let items: MovieCatalogQuerying
        let isCurrent: () -> Bool
    }

    struct Match {
        let item: JellyfinItem
        let isCurrent: () -> Bool
    }

    enum Failure: LocalizedError {
        case signInRequired

        var errorDescription: String? {
            String(localized: "error.unauthorized", defaultValue: "Authentication required")
        }
    }

    /// Sources are already authorized for the current profile, active first. The exact entry
    /// takes precedence if its origin is among them, including when it has no external IDs.
    static func resolve(_ link: SharedTitleLink, sources: [Source]) async throws -> Match? {
        let exactSource = link.libraryItem.flatMap { item in
            sources.first { item.belongs(to: $0.profile.serverID) }
        }
        var lookups: [(source: Source, exactID: String?)] = []
        if let exactSource, let id = link.libraryItem?.id { lookups.append((exactSource, id)) }
        if !link.providers.isEmpty { lookups.append(contentsOf: sources.map { ($0, nil) }) }

        var failure: (any Error)?
        for (source, exactID) in lookups {
            do {
                let id: String?
                if let exactID {
                    id = exactID
                } else {
                    id = try await uniqueProviderMatch(for: link, in: source)
                }
                guard let id else { continue }
                var query = ItemQuery(ids: [id], includeItemTypes: [link.kind.itemType],
                                      limit: 2, fields: JellyfinEndpoint.detailFields)
                query.bypassesResponseCache = true
                let response = try await read(source, query: query)
                guard var item = response.items.first(where: {
                    isLibraryTitle($0, of: link) && SharedTitleLink.jellyfinID($0.id) == id
                }) else { continue }
                let providers = SharedTitleLink.ProviderIDs(item: item)
                if exactID != nil, link.providers.conflicts(with: providers) { return nil }
                guard exactID != nil || link.providers.matches(providers) else { continue }
                item.serverID = source.profile.serverID
                return Match(item: item, isCurrent: source.isCurrent)
            } catch is CancellationError {
                throw CancellationError()
            } catch APIError.unauthorized where source.profile == sources.first?.profile {
                throw Failure.signInRequired
            } catch let error as APIError where error.isNotFound || error.isUnauthorized {
                // Access refused and an absent title have the same visible result.
                continue
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
        return nil
    }

    private static func uniqueProviderMatch(for link: SharedTitleLink, in source: Source) async throws -> String? {
        // Jellyfin's item list does not filter by provider value. Walk the viewer's catalog
        // with small DTOs, checking the same IDs used by the catalog, regardless of title language.
        // A second distinct entry may be another edition, so leave that source unresolved.
        var query = ItemQuery(includeItemTypes: [link.kind.itemType], sortBy: "SortName",
                              limit: 500, startIndex: 0, enableUserData: false, fields: "ProviderIds")
        query.bypassesResponseCache = true
        var start = 0
        var match: String?
        repeat {
            query.startIndex = start
            let page = try await read(source, query: query)
            for item in page.items where isLibraryTitle(item, of: link) {
                guard link.providers.matches(.init(item: item)),
                      let id = SharedTitleLink.jellyfinID(item.id) else { continue }
                if let match, match != id { return nil }
                match = id
            }
            start += page.items.count
            if page.items.isEmpty || start >= page.totalRecordCount { return match }
        } while true
    }

    private static func isLibraryTitle(_ item: JellyfinItem, of link: SharedTitleLink) -> Bool {
        item.type == link.kind.itemType && !item.isVirtual
    }

    private static func read(_ source: Source, query: ItemQuery) async throws -> JellyfinItemsResponse {
        try Task.checkCancellation()
        guard source.isCurrent() else { throw CancellationError() }
        let response = try await source.items.getCollectionItems(userID: source.profile.userID, query: query)
        try Task.checkCancellation()
        guard source.isCurrent() else { throw CancellationError() }
        return response
    }
}
