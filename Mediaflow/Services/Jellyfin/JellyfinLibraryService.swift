import Foundation

nonisolated struct ETVGuide: Codable, Sendable {
    struct Channel: Codable, Sendable {
        let number: String
        let programs: [Program]
    }

    struct Program: Codable, Sendable {
        let startMs: Int64
        let endMs: Int64
        let itemId: String?
    }

    let serverId: String
    let viewerId: String
    let serverTimeMs: Int64
    let ready: Bool
    let channels: [Channel]

    static func key(_ value: String) -> String { value.replacingOccurrences(of: "-", with: "").lowercased() }

    func validate(for profile: ProfileKey) throws {
        guard Self.key(serverId) == Self.key(profile.serverID), Self.key(viewerId) == Self.key(profile.userID),
              (0...253_401_523_199_999).contains(serverTimeMs),
              ready || channels.isEmpty, channels.count <= 64,
              Set(channels.map(\.number)).count == channels.count else { throw APIError.invalidResponse }
        for channel in channels {
            guard !channel.number.isEmpty, let first = channel.programs.first,
                  first.startMs <= serverTimeMs, first.startMs >= serverTimeMs - 86_400_000,
                  channel.programs.count <= 10_082 else { throw APIError.invalidResponse }
            var start = first.startMs
            for slot in channel.programs {
                guard slot.startMs == start, slot.endMs > start, slot.endMs <= serverTimeMs + 8 * 86_400_000,
                      slot.itemId?.isEmpty != true else { throw APIError.invalidResponse }
                start = slot.endMs
            }
        }
    }

    /// Ask for current and next titles across all channels before looking up the rest of the week.
    var titleIDs: [String] {
        var seen = Set<String>()
        var ids: [String] = []
        func append(_ program: Program) {
            guard let id = program.itemId else { return }
            let key = Self.key(id)
            if seen.insert(key).inserted { ids.append(key) }
        }
        for channel in channels { channel.programs.prefix(2).forEach(append) }
        for channel in channels { channel.programs.dropFirst(2).forEach(append) }
        return ids
    }
}

protocol JellyfinLibraryServiceProtocol: Sendable {
    func etvGuide(for profile: ProfileKey) async throws -> ETVGuide?
    func getLibraries(userID: String) async throws -> [JellyfinLibrary]
    func getItems(userID: String, query: ItemQuery) async throws -> JellyfinItemsResponse
    func getResumeItems(userID: String, mediaType: String, limit: Int) async throws -> JellyfinItemsResponse
    func getNextUp(userID: String, seriesID: String?, limit: Int, rewatching: Bool) async throws -> JellyfinItemsResponse
    func getLatestMedia(userID: String, parentID: String?, includeItemTypes: [ItemType]?, limit: Int) async throws -> [JellyfinItem]
    func getMovieRecommendations(userID: String, parentID: String?, limit: Int, fields: String) async throws -> [[JellyfinItem]]
    func getFavoritePeople(userID: String) async throws -> [JellyfinItem]
    func getGenres(userID: String) async throws -> [NamedItem]
    func getGenreCatalogSource(userID: String) async throws -> GenreCatalogSource
    func getUpcoming(userID: String, limit: Int) async throws -> [JellyfinItem]
    /// What a library grid's filter menu lists for that grid's own library (upstream #252).
    func getFilterFacets(userID: String, scope: FacetScope) async throws -> ServerFacets
}

extension JellyfinLibraryServiceProtocol {
    func etvGuide(for profile: ProfileKey) async throws -> ETVGuide? { nil }

    /// Only resolve IDs that the authenticated ETV response disclosed to this viewer.
    func etvTitles(ids: [String], for profile: ProfileKey) async throws -> [String: JellyfinItem] {
        let requested = Set(ids)
        var items: [String: JellyfinItem] = [:]
        var offset = 0
        while offset < ids.count {
            try Task.checkCancellation()
            let query = ItemQuery(ids: ids, includeItemTypes: [.movie, .episode], limit: ids.count, startIndex: offset,
                                  enableUserData: false, fields: "Genres,Overview,ImageTags,BackdropImageTags,ParentBackdropImageTags,SeriesPrimaryImageTag",
                                  bypassesResponseCache: true)
            let page = try await getItems(userID: profile.userID, query: query)
            for item in page.items {
                let id = ETVGuide.key(item.id)
                guard requested.contains(id), item.type == .movie || item.type == .episode,
                      !item.isVirtual, (item.runTimeTicks ?? 0) > 0 else { continue }
                items[id] = item.stamped(serverID: profile.serverID)
            }
            offset += page.items.count
            if page.items.isEmpty || offset >= page.totalRecordCount { break }
        }
        return items
    }
    func getMovieRecommendations(userID: String, parentID: String?, limit: Int, fields: String) async throws -> [[JellyfinItem]] { [] }
    func getFavoritePeople(userID: String) async throws -> [JellyfinItem] { [] }

    func getGenreCatalogSource(userID: String) async throws -> GenreCatalogSource {
        async let originals = getGenres(userID: userID)
        async let taggedGenres = probeGenreTags(userID: userID)
        let (names, tags) = try await (originals, taggedGenres)
        return GenreCatalogSource(originals: names, taggedGenres: tags)
    }

    fileprivate func probeGenreTags(userID: String) async -> Set<GenreFilter.TaggedGenre>? {
        await withTaskGroup(of: (GenreFilter.TaggedGenre, Bool?).self) { group in
            for genre in GenreFilter.TaggedGenre.allCases {
                group.addTask {
                    let query = ItemQuery(includeItemTypes: [.movie, .series], limit: 1, enableTotalRecordCount: false,
                                          fields: "Tags", tags: genre.tagNames)
                    let items = try? await getItems(userID: userID, query: query).items
                    return (genre, items.map { $0.contains { genre.hasTag(in: $0.tags) } })
                }
            }
            var genres: Set<GenreFilter.TaggedGenre> = []
            for await (genre, present) in group {
                guard let present else { return nil }
                if present { genres.insert(genre) }
            }
            return genres
        }
    }

    /// Test doubles that never exercise the Upcoming row answer with nothing.
    func getUpcoming(userID: String, limit: Int) async throws -> [JellyfinItem] { [] }

    /// Test doubles that never open a filter menu list nothing, so the menu shows its fixed groups.
    func getFilterFacets(userID: String, scope: FacetScope) async throws -> ServerFacets { ServerFacets() }

    /// Ordinary Next Up (non-Home callers); rewatching is a Home-row-only opt-in, defaulted off here.
    func getNextUp(userID: String, seriesID: String?, limit: Int) async throws -> JellyfinItemsResponse {
        try await getNextUp(userID: userID, seriesID: seriesID, limit: limit, rewatching: false)
    }
}

final class JellyfinLibraryService: JellyfinLibraryServiceProtocol {
    private let client: JellyfinClient

    init(client: JellyfinClient) {
        self.client = client
    }

    private nonisolated struct ETVEndpoint: APIEndpoint {
        let path = "/Mediaflow/v1/etv"
        let method = HTTPMethod.get
        let bypassesResponseCache = true
        let followsRedirects = false
    }

    func etvGuide(for profile: ProfileKey) async throws -> ETVGuide? {
        guard let token = client.accessToken else { throw APIError.unauthorized(message: nil) }
        let base = client.baseURL
        let live = { self.client.accessToken == token && self.client.baseURL == base
            && (self.client.sessionIsStillCurrent?() ?? true) }
        guard try await client.mediaflowFeatures(viewerID: profile.userID, token: token, isCurrent: live)
            .contains("etv") else { return nil }
        let guide = try await client.request(endpoint: ETVEndpoint(), responseType: ETVGuide.self,
                                             sessionIsCurrent: live)
        try Task.checkCancellation()
        guard live() else { throw CancellationError() }
        try guide.validate(for: profile)
        return guide
    }

    #if os(iOS) || os(tvOS)
    func assistantIndexScope(for profile: ProfileKey) throws -> MobileAssistantServerIndex.Scope {
        try Task.checkCancellation()
        guard let token = client.accessToken else { throw APIError.unauthorized(message: nil) }
        guard client.sessionIsStillCurrent?() ?? true else { throw CancellationError() }
        return .init(profile: profile, token: token, base: client.baseURL)
    }

    private struct AssistantQuery: APIEndpoint {
        struct Payload: Encodable, Sendable { let text: String }
        nonisolated struct Reply: Decodable, Sendable { let sha256: String; let vector: Data }
        let text: String
        let path = "/Mediaflow/v1/index/query"
        let method = HTTPMethod.post
        let bypassesResponseCache = true
        let followsRedirects = false
        let timeoutInterval: TimeInterval? = 5
        var body: (any Encodable & Sendable)? { Payload(text: text) }
    }

    func assistantQueryVector(_ query: String, for profile: ProfileKey, matching encoder: String) async throws -> [Float]? {
        let text = query.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !text.isEmpty, text.utf16.count <= 512 else { return nil }
        let scope = try assistantIndexScope(for: profile)
        guard let token = client.accessToken else { throw APIError.unauthorized(message: nil) }
        let live = { (try? self.assistantIndexScope(for: profile)) == scope }
        guard try await client.mediaflowFeatures(viewerID: profile.userID, token: token, isCurrent: live)
            .contains("indexQuery") else { return nil }
        guard live() else { throw CancellationError() }
        let result = try await client.request(endpoint: AssistantQuery(text: text), responseType: AssistantQuery.Reply.self,
                                              sessionIsCurrent: live)
        guard live() else { throw CancellationError() }
        guard let vector = MobileAssistantServerIndex.vectorValues(result.vector, digest: result.sha256)
        else { throw APIError.invalidResponse }
        // A server upgrade can precede the background refresh of this profile's local snapshot.
        guard result.sha256 == encoder else { return nil }
        return vector
    }

    func assistantIndex(for scope: MobileAssistantServerIndex.Scope, vectors: Bool,
                        previous: MobileAssistantServerIndex? = nil) async throws -> MobileAssistantServerIndex? {
        let profile = scope.profile
        guard try assistantIndexScope(for: profile) == scope else { throw CancellationError() }
        guard let token = client.accessToken else { throw APIError.unauthorized(message: nil) }
        let base = client.baseURL
        let live = { self.client.accessToken == token && self.client.baseURL == base
            && (self.client.sessionIsStillCurrent?() ?? true) }
        guard try await client.mediaflowFeatures(viewerID: profile.userID, token: token, isCurrent: live)
            .contains("index") else { return nil }
        let snapshot = previous.flatMap { !vectors || $0.includesVectors ? $0 : nil }
        let cached = vectors ? snapshot : nil
        let covered = Set(cached?.items.map(\.id) ?? [])
        for attempt in 0...1 {
            var result = MobileAssistantServerIndex(includesVectors: vectors)
            var after: String?
            do {
                repeat {
                    try Task.checkCancellation()
                    let tryReuse = cached != nil && (result.revision == nil || result.revision == cached?.revision)
                    let path = MobileAssistantServerIndex.Endpoint(revision: result.revision, after: after,
                        vectors: vectors && !tryReuse, validation: after == nil ? snapshot?.validation : nil)
                    var page = try await client.request(endpoint: path, responseType: MobileAssistantServerIndex.Page.self,
                                                        sessionIsCurrent: live)
                    guard live() else { throw CancellationError() }
                    guard page.compatible else { return nil }
                    if page.unchanged == true {
                        guard after == nil, let snapshot, page.matches(profile), page.revision == snapshot.revision, page.sha256 == snapshot.digest,
                              page.validation == snapshot.validation, page.next == nil, page.rows.isEmpty
                        else { throw APIError.invalidResponse }
                        return snapshot
                    }
                    var reusable: [String: Data] = [:]
                    if tryReuse, let cached {
                        if cached.digest == page.sha256 && cached.revision == page.revision && page.rows.allSatisfy({ covered.contains($0.item.id) }) {
                            reusable = cached.vectorData
                        } else {
                            // New permissions can expose titles within an otherwise unchanged generation.
                            let full = MobileAssistantServerIndex.Endpoint(revision: page.revision, after: after, vectors: true)
                            page = try await client.request(endpoint: full, responseType: MobileAssistantServerIndex.Page.self,
                                                            sessionIsCurrent: live)
                            guard live() else { throw CancellationError() }
                        }
                    }
                    try result.append(page, profile: profile, after: after, reusable: reusable)
                    after = page.next
                } while after != nil
                return result
            } catch APIError.httpError(statusCode: 409, data: _) where attempt == 0 {
                continue
            } catch let error as APIError where error.isNotFound {
                return nil
            }
        }
        return nil
    }
    #endif

    func getLibraries(userID: String) async throws -> [JellyfinLibrary] {
        let response: JellyfinItemsResponse = try await client.request(
            endpoint: JellyfinEndpoint.userViews(userID: userID),
            responseType: JellyfinItemsResponse.self
        )
        return response.items.map { item in
            JellyfinLibrary(
                id: item.id,
                name: item.name,
                collectionType: item.collectionType,
                imageTags: item.imageTags
            )
        }
    }

    func getItems(userID: String, query: ItemQuery) async throws -> JellyfinItemsResponse {
        if let filter = query.genreTagFilter {
            return try await getGenreTagItems(userID: userID, query: query, filter: filter)
        }
        return try await requestItems(userID: userID, query: query)
    }

    func getFavoritePeople(userID: String) async throws -> [JellyfinItem] {
        let pageSize = 100
        var people: [JellyfinItem] = []
        var seen = Set<String>()
        var offset = 0
        while true {
            let response = try await client.request(
                endpoint: JellyfinEndpoint.persons(userID: userID, searchTerm: nil, startIndex: offset,
                                                   limit: pageSize, isFavorite: true),
                responseType: JellyfinItemsResponse.self
            )
            let unique = response.items.filter { seen.insert($0.id).inserted }
            people.append(contentsOf: unique.filter { $0.userData?.isFavorite == true })
            if unique.isEmpty || response.items.count < pageSize { return people }
            offset += response.items.count
        }
    }

    private func requestItems(userID: String, query: ItemQuery,
                              sessionIsCurrent: (() -> Bool)? = nil) async throws -> JellyfinItemsResponse {
        guard let studioNames = query.studioNames, !studioNames.isEmpty else {
            return try await client.request(
                endpoint: JellyfinEndpoint.items(userID: userID, query: query),
                responseType: JellyfinItemsResponse.self, sessionIsCurrent: sessionIsCurrent
            )
        }
        var checked = query
        checked.fields = StudioFilterCheck.fields(query.fields)
        let response = try await client.request(
            endpoint: JellyfinEndpoint.items(userID: userID, query: checked),
            responseType: JellyfinItemsResponse.self, sessionIsCurrent: sessionIsCurrent
        )
        let result = StudioFilterCheck.filter(response, studioNames: studioNames)
        if result.dropped > 0 {
            LogTap.shared.note("[jellyfin] Studios filter not applied by the server, dropped \(result.dropped) of \(response.items.count) items")
        }
        return result.response
    }

    /// Fetch genre and tag matches separately. Sending both in one request gives an intersection.
    private func getGenreTagItems(userID: String, query: ItemQuery, filter: GenreTagFilter) async throws -> JellyfinItemsResponse {
        let token = client.accessToken
        let start = max(0, query.startIndex ?? 0)
        let maximum = query.enableTotalRecordCount == false ? query.limit.map { start + max(0, $0) } : nil
        let branches = filter.branches(for: query)
        async let genres = collectGenreBranch(branches.genres, userID: userID, token: token, maximum: maximum)
        async let tags = collectGenreBranch(branches.tags, userID: userID, token: token, maximum: maximum)
        let (genreItems, tagItems) = try await (genres, tags)
        guard !Task.isCancelled, client.accessToken == token else { throw CancellationError() }

        var seen = Set<String>()
        var items = (genreItems + tagItems).filter { seen.insert($0.id).inserted }
        if query.sortBy == "Random" {
            items.shuffle()
        } else if let order = query.sortBy?.split(separator: ",").first,
                  let key = LibrarySortKey.allCases.first(where: { $0.jellyfinValue == String(order) }) {
            let sort = LibrarySort(key: key, descending: query.sortOrder == "Descending")
            items.sort { lhs, rhs in sort.orders(lhs, before: rhs) ?? (lhs.id < rhs.id) }
        }
        let page = items.dropFirst(start).prefix(max(0, query.limit ?? items.count))
        return JellyfinItemsResponse(items: Array(page), totalRecordCount: items.count)
    }

    private func collectGenreBranch(_ branch: GenreTagFilter.Branch, userID: String, token: String?,
                                    maximum: Int?) async throws -> [JellyfinItem] {
        var page = branch.query
        page.limit = min(200, max(1, maximum ?? 200))
        page.startIndex = 0
        page.enableTotalRecordCount = false
        var items: [JellyfinItem] = []
        var seen = Set<String>()
        while maximum.map({ items.count < $0 }) ?? true {
            try Task.checkCancellation()
            let response = try await requestItems(userID: userID, query: page,
                                                  sessionIsCurrent: { [client] in client.accessToken == token })
            guard !Task.isCancelled, client.accessToken == token else { throw CancellationError() }
            let unique = response.items.filter { seen.insert($0.id).inserted }
            guard !unique.isEmpty else { break }
            items += unique.filter(branch.includes)
            page.startIndex = (page.startIndex ?? 0) + response.items.count
        }
        return items
    }

    func getResumeItems(userID: String, mediaType: String, limit: Int) async throws -> JellyfinItemsResponse {
        try await client.request(
            endpoint: JellyfinEndpoint.resumeItems(userID: userID, mediaType: mediaType, limit: limit),
            responseType: JellyfinItemsResponse.self
        )
    }

    func getNextUp(userID: String, seriesID: String?, limit: Int, rewatching: Bool) async throws -> JellyfinItemsResponse {
        try await client.request(
            endpoint: JellyfinEndpoint.nextUp(userID: userID, seriesID: seriesID, limit: limit, rewatching: rewatching),
            responseType: JellyfinItemsResponse.self
        )
    }

    func getLatestMedia(userID: String, parentID: String?, includeItemTypes: [ItemType]?, limit: Int) async throws -> [JellyfinItem] {
        let response: LossyJellyfinItems = try await client.request(
            endpoint: JellyfinEndpoint.latestMedia(
                userID: userID,
                parentID: parentID,
                includeItemTypes: includeItemTypes,
                limit: limit
            ),
            responseType: LossyJellyfinItems.self
        )
        return response.elements
    }

    func getMovieRecommendations(userID: String, parentID: String?, limit: Int, fields: String) async throws -> [[JellyfinItem]] {
        try await client.request(
            endpoint: JellyfinEndpoint.movieRecommendations(userID: userID, parentID: parentID, limit: limit, fields: fields),
            responseType: [MovieRecommendationGroup].self
        ).map(\.items)
    }

    func getUpcoming(userID: String, limit: Int) async throws -> [JellyfinItem] {
        try await client.request(
            endpoint: JellyfinEndpoint.upcoming(userID: userID, limit: limit),
            responseType: JellyfinItemsResponse.self
        ).items
    }

    /// Three calls, the way Jellyfin web fills its menu: genres, ratings, tags and years from the
    /// legacy `/Items/Filters`, genre ids and the languages from `/Items/Filters2`, studios from
    /// `/Studios`. Only the first one has to answer; without `Filters2` the language groups stay
    /// hidden and genres go out by name.
    func getFilterFacets(userID: String, scope: FacetScope) async throws -> ServerFacets {
        let token = client.accessToken
        async let legacy = requestGenreMetadata(
            endpoint: JellyfinEndpoint.itemFilters(userID: userID, scope: scope),
            responseType: LegacyFiltersResponse.self, token: token
        )
        async let modern = try? requestGenreMetadata(
            endpoint: JellyfinEndpoint.itemFilters2(userID: userID, scope: scope),
            responseType: QueryFilters2Response.self, token: token
        )
        async let studios = try? requestGenreMetadata(
            endpoint: JellyfinEndpoint.studios(userID: userID, scope: scope),
            responseType: NamedItemsResponse.self, token: token
        )
        let base = try await legacy
        let extra = await modern
        let studioItems = await studios?.items ?? []
        guard client.accessToken == token, !Task.isCancelled else { throw CancellationError() }
        // The name-only list can include aliases missing from Filters2. Its recursive results
        // can only supplement a recursive grid, unless it is the only endpoint available.
        let genreSources = GenreCatalogSource(originals: extra?.genres ?? [],
                                              legacyNames: scope.recursive || extra?.genres == nil ? base.genres : nil)
        return ServerFacets(
            genres: genreSources.mergedItems.map(\.name),
            genreIDs: Dictionary((extra?.genres ?? []).map { ($0.name.lowercased(), $0.id) }, uniquingKeysWith: { first, _ in first }),
            officialRatings: base.officialRatings ?? [],
            tags: base.tags ?? [],
            years: (base.years ?? []).sorted(by: >),
            studios: studioItems.map(\.name),
            studioIDs: Dictionary(studioItems.map { ($0.name.lowercased(), $0.id) }, uniquingKeysWith: { first, _ in first }),
            audioLanguages: (extra?.audioLanguages ?? []).map { LanguageFacet(name: $0.name, value: $0.value) },
            subtitleLanguages: (extra?.subtitleLanguages ?? []).map { LanguageFacet(name: $0.name, value: $0.value) }
        )
    }

    func getGenres(userID: String) async throws -> [NamedItem] {
        try await requestGenreMetadata(
            endpoint: JellyfinEndpoint.genres(userID: userID),
            responseType: NamedItemsResponse.self, token: client.accessToken
        ).items
    }

    func getGenreCatalogSource(userID: String) async throws -> GenreCatalogSource {
        let token = client.accessToken
        let scope = FacetScope(parentID: nil, includeItemTypes: [.movie, .series])
        async let registered = getGenres(userID: userID)
        async let legacy = try? requestGenreMetadata(endpoint: JellyfinEndpoint.itemFilters(userID: userID, scope: scope),
                                                      responseType: LegacyFiltersResponse.self, token: token)
        let (originals, filters) = try await (registered, legacy)
        let taggedGenres: Set<GenreFilter.TaggedGenre>?
        if let tags = filters?.tags {
            taggedGenres = GenreFilter.taggedGenres(in: tags)
        } else {
            taggedGenres = await probeGenreTags(userID: userID)
        }
        guard client.accessToken == token, !Task.isCancelled else { throw CancellationError() }
        return GenreCatalogSource(originals: originals, legacyNames: filters?.genres, taggedGenres: taggedGenres)
    }

    /// Persistent genre metadata must belong to the profile that started the request.
    private func requestGenreMetadata<T: Decodable & Sendable>(
        endpoint: JellyfinEndpoint, responseType: T.Type, token: String?
    ) async throws -> T {
        let response = try await client.request(endpoint: endpoint, responseType: responseType,
                                                sessionIsCurrent: { [client] in client.accessToken == token })
        guard client.accessToken == token, !Task.isCancelled else { throw CancellationError() }
        return response
    }
}

extension GenreTagFilter {
    struct Branch: Sendable {
        var query: ItemQuery
        var genreMatches: Set<GenreFilter.TaggedGenre> = []
        var tagMatches: Set<GenreFilter.TaggedGenre> = []
        var selectedTags: Set<String> = []
        var narrowing: Narrowing?

        func includes(_ item: JellyfinItem) -> Bool {
            if !genreMatches.isEmpty || !tagMatches.isEmpty, item.type != .movie, item.type != .series { return false }
            if !genreMatches.isEmpty, item.genres?.contains(where: { name in genreMatches.contains { $0.matches(name) } }) != true {
                return false
            }
            if !tagMatches.isEmpty, !tagMatches.contains(where: { $0.hasTag(in: item.tags) }) { return false }
            if let narrowing, !narrowing.includes(item) { return false }
            return selectedTags.isEmpty || item.tags?.contains { selectedTags.contains($0.lowercased()) } == true
        }

        mutating func requestField(_ field: String) {
            guard !query.fields.split(separator: ",").contains(where: { $0.lowercased() == field.lowercased() }) else { return }
            query.fields = query.fields.isEmpty ? field : "\(query.fields),\(field)"
        }
    }

    func branches(for query: ItemQuery) -> (genres: Branch, tags: Branch) {
        var base = query
        base.genreTagFilter = nil
        let matches = GenreFilter.TaggedGenre.allCases.filter { taggedGenres.contains($0) }
        var genres = Branch(query: base, narrowing: narrowing)
        var tags = Branch(query: base, tagMatches: taggedGenres,
                          selectedTags: Set((base.tags ?? []).map { $0.lowercased() }), narrowing: narrowing)
        switch scope {
        case .standalone:
            // A name-scoped legacy filter already occupies Genres. Keep that constraint server-side.
            if genres.query.genres == nil { genres.query.genres = matches.flatMap(\.names) }
            genres.query.collapseBoxSetItems = false
            genres.genreMatches = taggedGenres
            genres.requestField("Genres")
        case .alongsideNames:
            tags.query.genres = nil
        case .alongsideIDs:
            tags.query.genreIDs = nil
        }
        tags.query.tags = matches.flatMap(\.tagNames)
        tags.query.collapseBoxSetItems = false
        tags.requestField("Tags")
        if narrowing != nil {
            for field in ["Genres", "Tags"] {
                genres.requestField(field)
                tags.requestField(field)
            }
        }
        return (genres, tags)
    }
}

private nonisolated struct MovieRecommendationGroup: Decodable, Sendable {
    let items: [JellyfinItem]

    enum CodingKeys: String, CodingKey {
        case items = "Items"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        items = try container.decodeIfPresent([FailableJellyfinItem].self, forKey: .items)?.compactMap(\.value) ?? []
    }
}

@MainActor
struct JellyfinPlaybackReporting {
    let client: JellyfinClient

    func monthlyPopularTitles(for profile: ProfileKey, isAdministrator: Bool = false,
                              isCurrent: @escaping () -> Bool) async throws -> [JellyfinItem] {
        let ranked: [String]
        do {
            ranked = try await client.request(endpoint: PopularTitlesEndpoint(),
                                               responseType: [String].self, sessionIsCurrent: isCurrent)
        } catch let error as APIError where error.isNotFound && isAdministrator {
            // Only older servers lack the shelf. Never retry a denied request as an admin report.
            return try await legacyPopularTitles(for: profile, isCurrent: isCurrent)
        }

        guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
        var seen = Set<String>()
        let ids = ranked.map(Self.itemID).filter { DeepLinkRoute.isItemID($0) && seen.insert($0).inserted }
        let visible = try await items(ids: ids, types: [.movie, .series], profile: profile, isCurrent: isCurrent)
        guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
        // Jellyfin may reorder results or omit a title that is no longer available.
        var titles: [String: JellyfinItem] = [:]
        for item in visible where item.type == .movie || item.type == .series {
            titles[Self.itemID(item.id)] = item
        }
        return ids.compactMap { titles[$0] }
    }

    private nonisolated struct PopularTitlesEndpoint: APIEndpoint {
        let path = "/Mediaflow/v1/statistics/popular"
        let method: HTTPMethod = .get
        let bypassesResponseCache = true
    }

    private func legacyPopularTitles(for profile: ProfileKey, isCurrent: @escaping () -> Bool) async throws -> [JellyfinItem] {
        let report = try await client.request(endpoint: ItemWatchTimeEndpoint(),
                                              responseType: [ItemWatchTime].self, sessionIsCurrent: isCurrent)
        var itemSeconds: [String: Int] = [:]
        for row in report where row.seconds > 0 {
            let id = Self.itemID(row.label)
            guard DeepLinkRoute.isItemID(id) else { continue }
            itemSeconds[id, default: 0] += row.seconds
        }

        let watched = try await items(ids: Array(itemSeconds.keys), types: [.movie, .series, .episode],
                                      profile: profile, isCurrent: isCurrent)
        // Sum before converting to minutes so short sessions and repeats keep their full weight.
        var titleSeconds: [String: Int] = [:]
        var titles: [String: JellyfinItem] = [:]
        for item in watched {
            let id = Self.itemID(item.id)
            guard let seconds = itemSeconds.removeValue(forKey: id) else { continue }
            switch item.type {
            case .movie, .series:
                titleSeconds[id, default: 0] += seconds
                titles[id] = item
            case .episode:
                if let seriesID = item.seriesId {
                    titleSeconds[Self.itemID(seriesID), default: 0] += seconds
                }
            default:
                break
            }
        }

        let seriesIDs = titleSeconds.keys.filter { titles[$0] == nil }
        let series = try await items(ids: seriesIDs, types: [.series], profile: profile, isCurrent: isCurrent)
        for item in series where item.type == .series {
            titles[Self.itemID(item.id)] = item
        }

        return titleSeconds.sorted { lhs, rhs in
            lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value > rhs.value
        }.compactMap { titles[$0.key] }
    }

    private func items(ids: [String], types: [ItemType], profile: ProfileKey,
                       isCurrent: @escaping () -> Bool) async throws -> [JellyfinItem] {
        let batchSize = 50
        var items: [JellyfinItem] = []
        for start in stride(from: 0, to: ids.count, by: batchSize) {
            try Task.checkCancellation()
            let batch = Array(ids[start..<min(start + batchSize, ids.count)])
            let query = ItemQuery(ids: batch, includeItemTypes: types, fields: JellyfinEndpoint.homeRowFields)
            let response = try await client.request(endpoint: JellyfinEndpoint.items(userID: profile.userID, query: query),
                                                    responseType: JellyfinItemsResponse.self, sessionIsCurrent: isCurrent)
            items += response.items.filter { !$0.isVirtual }.map { $0.stamped(serverID: profile.serverID) }
        }
        return items
    }

    private static func itemID(_ id: String) -> String {
        id.filter { $0 != "-" }.lowercased()
    }

    /// Playback Reporting's "time" is SUM(PlayDuration) in seconds, including repeat plays.
    private nonisolated struct ItemWatchTime: Decodable, Sendable {
        let label: String
        let seconds: Int

        enum CodingKeys: String, CodingKey {
            case label
            case seconds = "time"
        }
    }

    private nonisolated struct ItemWatchTimeEndpoint: APIEndpoint {
        let path = "/user_usage_stats/ItemId/BreakdownReport"
        let method: HTTPMethod = .get
        let queryItems: [URLQueryItem]? = [URLQueryItem(name: "days", value: "30")]
        let bypassesResponseCache = true
    }
}

/// `/Items/Filters`: plain name lists.
nonisolated struct LegacyFiltersResponse: Decodable, Sendable {
    let genres: [String]?
    let tags: [String]?
    let officialRatings: [String]?
    let years: [Int]?

    enum CodingKeys: String, CodingKey {
        case genres = "Genres"
        case tags = "Tags"
        case officialRatings = "OfficialRatings"
        case years = "Years"
    }
}

/// `/Items/Filters2`: genres with ids, and the languages as name and code.
nonisolated struct QueryFilters2Response: Decodable, Sendable {
    struct Language: Decodable, Sendable {
        let name: String
        let value: String

        enum CodingKeys: String, CodingKey {
            case name = "Name"
            case value = "Value"
        }
    }

    let genres: [NamedItem]?
    let audioLanguages: [Language]?
    let subtitleLanguages: [Language]?

    enum CodingKeys: String, CodingKey {
        case genres = "Genres"
        case audioLanguages = "AudioLanguages"
        case subtitleLanguages = "SubtitleLanguages"
    }
}
