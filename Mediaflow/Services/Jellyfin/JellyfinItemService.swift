import Foundation

/// `MovieCatalogQuerying` (getCollectionItems / findByProviderIDs) is inherited: resolving a replaced
/// movie needs those two and nothing else, and a narrow face keeps it testable.
protocol JellyfinItemServiceProtocol: MovieCatalogQuerying {
    func getItemDetail(userID: String, itemID: String) async throws -> JellyfinItem
    func collectionsContainingMovie(userID: String, itemID: String) async throws -> [JellyfinItem]
    func invalidateCollectionIndex()
    /// Local trailers; bare array response (not the {Items:[...]} envelope), possibly empty.
    func getLocalTrailers(userID: String, itemID: String) async throws -> [JellyfinItem]
    /// Extras (clips, featurettes, deleted scenes, ...); bare array response, possibly empty.
    func getSpecialFeatures(userID: String, itemID: String) async throws -> [JellyfinItem]
    func getSeasons(seriesID: String, userID: String) async throws -> JellyfinItemsResponse
    func getEpisodes(seriesID: String, seasonID: String, userID: String) async throws -> JellyfinItemsResponse
    func getSimilarItems(itemID: String, userID: String, limit: Int) async throws -> JellyfinItemsResponse
    /// One page of a playlist in its stored order.
    func getPlaylistItems(playlistID: String, userID: String, startIndex: Int, limit: Int) async throws -> JellyfinItemsResponse
    func setFavorite(userID: String, itemID: String, isFavorite: Bool) async throws
    func setPlayed(userID: String, itemID: String, isPlayed: Bool) async throws
    /// The viewer's own rating, 0 to 10; nil clears it.
    func setRating(userID: String, itemID: String, rating: Double?) async throws
    /// Forgets the resume position, which takes the item out of Continue Watching; played state stays.
    func clearPlaybackPosition(userID: String, itemID: String) async throws
    /// Resolves a library item by TMDB id; first verified match or nil. `searchTerm` narrows the candidate set (see findByProviderIDs).
    func findByTmdbID(userID: String, tmdbID: Int, searchTerm: String?) async throws -> JellyfinItem?
    /// People matching a name, including metadata-provider IDs for identity checks.
    func searchPersons(userID: String, name: String, limit: Int) async throws -> [JellyfinItem]
    func peopleDirectory(userID: String, serverID: String, refresh: Bool) async -> PersonDirectory?
    func deleteItem(itemID: String) async throws
}

extension JellyfinItemServiceProtocol {
    func invalidateCollectionIndex() {}
    func peopleDirectory(userID: String, serverID: String, refresh: Bool) async -> PersonDirectory? { nil }
    func collectionsContainingMovie(userID: String, itemID: String) async throws -> [JellyfinItem] { [] }
}

final class JellyfinItemService: JellyfinItemServiceProtocol {
    private let client: JellyfinClient
    var onExplicitProgressChange: ((String, String) -> Void)?
    private var peopleScope: CacheIdentity?
    private var peopleToken: String?
    private var peopleCache: Task<PersonDirectory?, Never>?
    private var peopleRefresh: Task<PersonDirectory?, Never>?
    private var retryPeopleAfter = Date.distantPast

    private struct CollectionScope: Equatable, Sendable {
        let userID: String
        let token: String
        let baseURL: URL?
    }

    private struct CollectionIndex: Sendable {
        let collections: [JellyfinItem]
        let memberships: [String: Set<String>]

        func collections(containing itemID: String) -> [JellyfinItem] {
            guard let ids = memberships[itemID] else { return [] }
            return collections.filter { ids.contains($0.id) }
        }
    }

    private struct CollectionIndexLoad {
        let scope: CollectionScope
        let id = UUID()
        let createdAt = Date.now
        let task: Task<CollectionIndex, Error>
    }

    private var legacyCollectionIndex: CollectionIndexLoad?
    func invalidateCollectionIndex() {
        legacyCollectionIndex?.task.cancel()
        legacyCollectionIndex = nil
    }


    init(client: JellyfinClient) {
        self.client = client
    }

    func getItemDetail(userID: String, itemID: String) async throws -> JellyfinItem {
        try await client.request(
            endpoint: JellyfinEndpoint.itemDetail(userID: userID, itemID: itemID),
            responseType: JellyfinItem.self
        )
    }

    func collectionsContainingMovie(userID: String, itemID: String) async throws -> [JellyfinItem] {
        guard let token = client.accessToken else { throw APIError.unauthorized(message: nil) }
        let scope = CollectionScope(userID: userID, token: token, baseURL: client.baseURL)
        do {
            let response = try await client.request(
                endpoint: JellyfinEndpoint.itemCollections(userID: userID, itemID: itemID),
                responseType: JellyfinItemsResponse.self,
                sessionIsCurrent: { self.isCurrent(scope) }
            )
            try checkCurrent(scope)
            return response.items.filter { $0.type == .boxSet }
        } catch APIError.httpError(let status, _) where status == 404 || status == 405 {
            // Jellyfin 10.x has no reverse lookup. Share one brief, per-session index across movie pages.
            let index = try await collectionIndex(scope: scope)
            return index.collections(containing: itemID)
        }
    }

    private func isCurrent(_ scope: CollectionScope) -> Bool {
        client.accessToken == scope.token && client.baseURL == scope.baseURL
    }

    private func checkCurrent(_ scope: CollectionScope) throws {
        try Task.checkCancellation()
        guard isCurrent(scope) else { throw CancellationError() }
    }

    private func collectionIndex(scope: CollectionScope) async throws -> CollectionIndex {
        try checkCurrent(scope)

        let load: CollectionIndexLoad
        if let cached = legacyCollectionIndex, cached.scope == scope,
           Date.now.timeIntervalSince(cached.createdAt) < 300 {
            load = cached
        } else {
            legacyCollectionIndex?.task.cancel()
            load = CollectionIndexLoad(scope: scope, task: Task(priority: .utility) {
                try await buildCollectionIndex(scope: scope)
            })
            legacyCollectionIndex = load
        }

        let result = await load.task.result
        if case .failure = result, legacyCollectionIndex?.id == load.id {
            legacyCollectionIndex = nil
        }
        try checkCurrent(scope)
        return try result.get()
    }

    private func buildCollectionIndex(scope: CollectionScope) async throws -> CollectionIndex {
        let query = ItemQuery(includeItemTypes: [.boxSet], sortBy: "SortName", sortOrder: "Ascending",
                              fields: JellyfinEndpoint.homeRowFields, bypassesResponseCache: true)
        let response = try await client.request(
            endpoint: JellyfinEndpoint.items(userID: scope.userID, query: query),
            responseType: JellyfinItemsResponse.self,
            sessionIsCurrent: { self.isCurrent(scope) }
        )
        let collections = response.items.filter { $0.type == .boxSet }
        let ids = collections.map(\.id)
        var memberships: [String: Set<String>] = [:]

        for start in stride(from: 0, to: ids.count, by: 6) {
            try checkCurrent(scope)
            try await withThrowingTaskGroup(of: (String, [String]).self) { group in
                for id in ids[start..<min(start + 6, ids.count)] {
                    group.addTask { [self] in
                        (id, try await collectionMovieIDs(scope: scope, collectionID: id))
                    }
                }
                for try await (id, movieIDs) in group {
                    for movieID in movieIDs {
                        memberships[movieID, default: []].insert(id)
                    }
                }
            }
        }
        return CollectionIndex(collections: collections, memberships: memberships)
    }

    private func collectionMovieIDs(scope: CollectionScope, collectionID: String) async throws -> [String] {
        let query = ItemQuery(parentID: collectionID, includeItemTypes: [.movie], enableUserData: false, fields: "",
                              bypassesResponseCache: true)
        do {
            let response = try await client.request(
                endpoint: JellyfinEndpoint.items(userID: scope.userID, query: query),
                responseType: JellyfinItemsResponse.self,
                sessionIsCurrent: { self.isCurrent(scope) }
            )
            return response.items.filter { $0.type == .movie }.map(\.id)
        } catch APIError.httpError(let status, _) where status == 403 || status == 404 {
            // A collection can become unavailable between fetching the collection and its movies.
            return []
        }
    }

    func getLocalTrailers(userID: String, itemID: String) async throws -> [JellyfinItem] {
        let response: LossyJellyfinItems = try await client.request(
            endpoint: JellyfinEndpoint.localTrailers(userID: userID, itemID: itemID),
            responseType: LossyJellyfinItems.self
        )
        return response.elements
    }

    func getSpecialFeatures(userID: String, itemID: String) async throws -> [JellyfinItem] {
        let response: LossyJellyfinItems = try await client.request(
            endpoint: JellyfinEndpoint.specialFeatures(userID: userID, itemID: itemID),
            responseType: LossyJellyfinItems.self
        )
        return response.elements
    }

    func getSeasons(seriesID: String, userID: String) async throws -> JellyfinItemsResponse {
        try await client.request(
            endpoint: JellyfinEndpoint.seasons(seriesID: seriesID, userID: userID),
            responseType: JellyfinItemsResponse.self
        )
    }

    func getEpisodes(seriesID: String, seasonID: String, userID: String) async throws -> JellyfinItemsResponse {
        try await client.request(
            endpoint: JellyfinEndpoint.episodes(seriesID: seriesID, seasonID: seasonID, userID: userID),
            responseType: JellyfinItemsResponse.self
        )
    }

    func getSimilarItems(itemID: String, userID: String, limit: Int) async throws -> JellyfinItemsResponse {
        try await client.request(
            endpoint: JellyfinEndpoint.similarItems(itemID: itemID, userID: userID, limit: limit),
            responseType: JellyfinItemsResponse.self
        )
    }

    func getPlaylistItems(playlistID: String, userID: String, startIndex: Int, limit: Int) async throws -> JellyfinItemsResponse {
        try await client.request(
            endpoint: JellyfinEndpoint.playlistItems(
                playlistID: playlistID, userID: userID, startIndex: startIndex, limit: limit),
            responseType: JellyfinItemsResponse.self
        )
    }

    func getCollectionItems(userID: String, query: ItemQuery) async throws -> JellyfinItemsResponse {
        try await client.request(
            endpoint: JellyfinEndpoint.items(userID: userID, query: query),
            responseType: JellyfinItemsResponse.self
        )
    }

    func findByTmdbID(userID: String, tmdbID: Int, searchTerm: String?) async throws -> JellyfinItem? {
        try await findByProviderIDs(
            userID: userID,
            tmdbID: tmdbID,
            tvdbID: nil,
            imdbID: nil,
            includeItemTypes: [.movie, .series],
            searchTerm: searchTerm
        )
    }

    func findByProviderIDs(
        userID: String,
        tmdbID: Int?,
        tvdbID: Int?,
        imdbID: String?,
        includeItemTypes: [ItemType],
        searchTerm: String?
    ) async throws -> JellyfinItem? {
        var values: [String] = []
        if let tmdbID { values.append("tmdb.\(tmdbID)") }
        if let tvdbID { values.append("tvdb.\(tvdbID)") }
        if let imdbID, !imdbID.isEmpty { values.append("imdb.\(imdbID)") }
        guard !values.isEmpty else { return nil }

        // Jellyfin has NO server-side provider-id filter (AnyProviderIdEquals is an Emby parameter; Jellyfin drops unknown query items silently). A narrow title search is the only way to get the right item into the candidate set, and every candidate is verified against the ids below, so a miss returns nil instead of an arbitrary item.
        let query = ItemQuery(
            includeItemTypes: includeItemTypes,
            limit: searchTerm == nil ? nil : candidateLimit,
            searchTerm: searchTerm,
            fields: "ProviderIds"
        )
        let candidates = try await getCollectionItems(userID: userID, query: query).items
        for value in values {
            if let hit = candidates.first(where: { $0.carriesProviderID(value) }) {
                return hit
            }
        }
        return nil
    }

    func searchPersons(userID: String, name: String, limit: Int) async throws -> [JellyfinItem] {
        let token = client.accessToken
        let current = { [client] in client.accessToken == token }
        if let result = try? await client.request(
            endpoint: JellyfinEndpoint.persons(userID: userID, searchTerm: name, limit: limit, useItems: true),
            responseType: JellyfinItemsResponse.self, sessionIsCurrent: current
        ) {
            let people = result.items.filter { $0.type == .person }
            guard current(), !Task.isCancelled else { throw CancellationError() }
            if !people.isEmpty { return people }
        }
        let response: JellyfinItemsResponse = try await client.request(
            endpoint: JellyfinEndpoint.persons(userID: userID, searchTerm: name, limit: limit),
            responseType: JellyfinItemsResponse.self, sessionIsCurrent: current
        )
        guard current(), !Task.isCancelled else { throw CancellationError() }
        return response.items
    }

    /// Alias lookup needs provider IDs, which `/Persons` can return but can't filter by. Refresh the
    /// scoped directory in pages, off the first paint, with one job shared by search and detail pages.
    func peopleDirectory(userID: String, serverID: String, refresh: Bool) async -> PersonDirectory? {
        guard !serverID.isEmpty, !userID.isEmpty, let token = client.accessToken else { return nil }
        let scope = CacheIdentity(serverID: serverID, userID: userID)
        if peopleScope != scope || peopleToken != token || peopleCache == nil {
            peopleRefresh?.cancel()
            peopleRefresh = nil
            peopleScope = scope
            peopleToken = token
            retryPeopleAfter = .distantPast
            peopleCache = Task(priority: .utility) { await Self.readPeopleSnapshot(scope) }
        }
        let cached = await peopleCache?.value
        guard peopleScope == scope, client.accessToken == token, !Task.isCancelled else { return nil }
        guard refresh, cached?.isFresh != true, Date.now >= retryPeopleAfter else { return cached }
        if let peopleRefresh { return await peopleRefresh.value ?? cached }

        let task = Task(priority: .utility) { await fetchPeopleDirectory(scope, token: token) }
        peopleRefresh = task
        let directory = await task.value
        if peopleScope == scope, client.accessToken == token {
            peopleRefresh = nil
            if let directory {
                peopleCache = Task { directory }
                FilterCache.shared.setPeopleSnapshot(directory.snapshot, identity: scope)
            } else {
                retryPeopleAfter = Date.now.addingTimeInterval(60)
            }
        }
        return directory ?? cached
    }

    @concurrent private static func readPeopleSnapshot(_ scope: CacheIdentity) async -> PersonDirectory? {
        FilterCache.shared.peopleSnapshot(identity: scope).map(PersonDirectory.init)
    }

    private func fetchPeopleDirectory(_ scope: CacheIdentity, token: String) async -> PersonDirectory? {
        var people: [LibraryPerson] = []
        var seen = Set<String>()
        var startIndex = 0
        var useItems = true
        while !Task.isCancelled, client.accessToken == token {
            let endpoint = JellyfinEndpoint.persons(userID: scope.userID, searchTerm: nil,
                                                     startIndex: startIndex, limit: 2_500, useItems: useItems)
            let response = try? await client.request(endpoint: endpoint, responseType: JellyfinItemsResponse.self,
                                                      sessionIsCurrent: { [client] in client.accessToken == token })
            guard !Task.isCancelled, client.accessToken == token else { return nil }
            if useItems, startIndex == 0, response?.items.contains(where: { $0.type == .person }) != true {
                useItems = false
                continue
            }
            guard let page = response else { return nil }
            let newPeople = page.items.filter { seen.insert($0.id).inserted }
            startIndex += page.items.count
            people += newPeople.filter { !useItems || $0.type == .person }.map(LibraryPerson.init)
            if startIndex >= page.totalRecordCount {
                return await PersonDirectory.prepare(.init(fetchedAt: .now, people: people))
            }
            guard !newPeople.isEmpty else { return nil }
        }
        return nil
    }

    /// Title search only narrows, it never decides: the provider-id check does. Wide enough to survive
    /// a library with several same-named entries, small enough to stay one cheap round-trip. Callers
    /// that pass no title get the full typed list instead, correct but a much heavier response.
    private var candidateLimit: Int { 25 }

    func setFavorite(userID: String, itemID: String, isFavorite: Bool) async throws {
        let endpoint: JellyfinEndpoint = isFavorite
            ? .markFavorite(userID: userID, itemID: itemID)
            : .unmarkFavorite(userID: userID, itemID: itemID)
        try await client.request(endpoint: endpoint)
    }

    func setPlayed(userID: String, itemID: String, isPlayed: Bool) async throws {
        let changed = onExplicitProgressChange
        let endpoint: JellyfinEndpoint = isPlayed
            ? .markPlayed(userID: userID, itemID: itemID)
            : .unmarkPlayed(userID: userID, itemID: itemID)
        try await client.request(endpoint: endpoint)
        changed?(userID, itemID)
    }

    func setRating(userID: String, itemID: String, rating: Double?) async throws {
        guard let rating else {
            try await client.request(endpoint: JellyfinEndpoint.clearUserRating(itemID: itemID, userID: userID))
            return
        }
        // Rating alone: the server writes only the fields present, so played state, position and
        // favorite stay as they are. Not `/Rating?likes=`, which stores a like as a 10 and a dislike as a 1.
        let payload = try JSONValue(jsonObject: ["Rating": min(10, max(0, rating))])
        try await client.request(endpoint: JellyfinEndpoint.updateUserItemData(itemID: itemID, userID: userID, payload: payload))
    }

    func clearPlaybackPosition(userID: String, itemID: String) async throws {
        let changed = onExplicitProgressChange
        let payload = try JSONValue(jsonObject: ["PlaybackPositionTicks": 0])
        try await client.request(endpoint: JellyfinEndpoint.updateUserItemData(itemID: itemID, userID: userID, payload: payload))
        changed?(userID, itemID)
    }

    func deleteItem(itemID: String) async throws {
        try await client.request(endpoint: JellyfinEndpoint.deleteItem(itemID: itemID))
    }
}

extension JellyfinItemService: UserItemDataServing {
    func userData(itemID: String, userID: String) async throws -> UserItemData {
        try await client.request(endpoint: JellyfinEndpoint.userItemData(itemID: itemID, userID: userID), responseType: UserItemData.self)
    }

    func updateUserData(itemID: String, userID: String, positionTicks: Int64, played: Bool, lastPlayed: Date) async throws {
        let payload = try JSONValue(jsonObject: [
            "PlaybackPositionTicks": positionTicks,
            "Played": played,
            "LastPlayedDate": JellyfinDate.format(lastPlayed),
        ])
        try await client.request(endpoint: JellyfinEndpoint.updateUserItemData(itemID: itemID, userID: userID, payload: payload))
    }
}

extension JellyfinItemService: SharedTitleIndexQuerying {
    private nonisolated struct Lookup: APIEndpoint {
        let path = "/Mediaflow/v1/spotlight/resolve"
        let method = HTTPMethod.get
        let bypassesResponseCache = true
        let followsRedirects = false
        let timeoutInterval: TimeInterval? = 10
        let queryItems: [URLQueryItem]?
    }

    private nonisolated struct Candidates: Decodable, Sendable {
        let schema: Int
        let serverId: String
        let userId: String
        let ids: [String]
    }

    func sharedTitleIDs(_ link: SharedTitleLink, profile: ProfileRef) async throws -> [String] {
        var fields = [URLQueryItem(name: "kind", value: link.kind.rawValue)]
        if let tmdb = link.providers.tmdb { fields.append(.init(name: "tmdb", value: String(tmdb))) }
        if let imdb = link.providers.imdb { fields.append(.init(name: "imdb", value: imdb)) }
        if let tvdb = link.providers.tvdb { fields.append(.init(name: "tvdb", value: String(tvdb))) }
        let result = try await client.request(endpoint: Lookup(queryItems: fields), responseType: Candidates.self)
        guard result.serverId == profile.serverID, result.userId == profile.userID else { throw CancellationError() }
        guard result.schema == 1, result.ids.count <= 64,
              result.ids.allSatisfy({ SharedTitleLink.jellyfinID($0) == $0 }),
              Set(result.ids).count == result.ids.count else { throw URLError(.cannotParseResponse) }
        return result.ids
    }
}
