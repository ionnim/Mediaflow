import Foundation

/// `MovieCatalogQuerying` (getCollectionItems / findByProviderIDs) is inherited: resolving a replaced
/// movie needs those two and nothing else, and a narrow face keeps it testable.
protocol JellyfinItemServiceProtocol: MovieCatalogQuerying {
    func getItemDetail(userID: String, itemID: String) async throws -> JellyfinItem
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
    func peopleDirectory(userID: String, serverID: String, refresh: Bool) async -> PersonDirectory? { nil }
}

final class JellyfinItemService: JellyfinItemServiceProtocol {
    private let client: JellyfinClient
    private var peopleScope: CacheIdentity?
    private var peopleToken: String?
    private var peopleCache: Task<PersonDirectory?, Never>?
    private var peopleRefresh: Task<PersonDirectory?, Never>?
    private var retryPeopleAfter = Date.distantPast

    init(client: JellyfinClient) {
        self.client = client
    }

    func getItemDetail(userID: String, itemID: String) async throws -> JellyfinItem {
        try await client.request(
            endpoint: JellyfinEndpoint.itemDetail(userID: userID, itemID: itemID),
            responseType: JellyfinItem.self
        )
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
        let endpoint: JellyfinEndpoint = isPlayed
            ? .markPlayed(userID: userID, itemID: itemID)
            : .unmarkPlayed(userID: userID, itemID: itemID)
        try await client.request(endpoint: endpoint)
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
        let payload = try JSONValue(jsonObject: ["PlaybackPositionTicks": 0])
        try await client.request(endpoint: JellyfinEndpoint.updateUserItemData(itemID: itemID, userID: userID, payload: payload))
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
