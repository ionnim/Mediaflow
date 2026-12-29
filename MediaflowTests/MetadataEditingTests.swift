import Foundation
import Testing
@testable import Mediaflow

/// The metadata editor's rules: what counts as a change, what a write sends on each server, and
/// what the form refuses before anything goes out.
@Suite("Metadata editing")
@MainActor
struct MetadataEditingTests {
    // MARK: - Draft

    @Test func spacesBlanksAndDoublesAreNoChange() {
        var original = MetadataDraft()
        original.title = "Fixture Feature"
        original.genres = ["Crime", "Drama"]
        var edited = original
        edited.title = "  Fixture Feature "
        edited.genres = ["Crime", " ", "drama", "Drama"]
        #expect(edited.changedFields(from: original) == [.genres])
        edited.genres = ["Crime", "Drama", ""]
        #expect(edited.changedFields(from: original).isEmpty)
    }

    @Test func dayReadsTheHeadOfATimestampAndRefusesImpossibleDays() {
        #expect(MetadataDay(iso: "1995-12-15")?.isoString == "1995-12-15")
        #expect(MetadataDay(iso: "2010-07-16T00:00:00.0000000Z")?.isoString == "2010-07-16")
        #expect(MetadataDay(iso: "2024-02-29") != nil)
        #expect(MetadataDay(iso: "2023-02-29") == nil)
        #expect(MetadataDay(iso: "1995-13-01") == nil)
        #expect(MetadataDay(iso: "1995-2-001") == nil)
        #expect(MetadataDay(iso: "1995-01-+2") == nil)
        #expect(MetadataDay(iso: "15.12.1995") == nil)
        #expect(MetadataDay(iso: "") == nil)
    }

    // MARK: - Form

    @Test func formRefusesAnEmptyTitleABadYearAndABadDate() {
        let fields = MetadataField.allCases
        var texts = MetadataEditorModel.texts(from: MetadataDraft())
        texts[.title] = " "
        #expect(MetadataEditorModel.draft(from: texts, over: MetadataDraft(), fields: fields) == .failure(.title))
        texts[.title] = "Fixture Feature"
        texts[.year] = "95"
        #expect(MetadataEditorModel.draft(from: texts, over: MetadataDraft(), fields: fields) == .failure(.year))
        texts[.year] = "1995"
        texts[.releaseDate] = "1995-12-15T00:00"
        #expect(MetadataEditorModel.draft(from: texts, over: MetadataDraft(), fields: fields) == .failure(.date))
        texts[.releaseDate] = "1995-12-15"
        texts[.genres] = "Crime, Drama,,crime"
        guard case .success(let draft) = MetadataEditorModel.draft(from: texts, over: MetadataDraft(), fields: fields) else {
            Issue.record("valid form refused")
            return
        }
        #expect(draft.year == 1995)
        #expect(draft.releaseDate?.isoString == "1995-12-15")
        #expect(draft.genres == ["Crime", "Drama"])
    }

    /// A field the server does not list for this kind keeps its value, whatever its text says.
    @Test func formLeavesUnlistedFieldsAlone() {
        var original = MetadataDraft()
        original.title = "Pilot"
        original.genres = ["Drama"]
        var texts = MetadataEditorModel.texts(from: original)
        texts[.genres] = ""
        let draft = try? MetadataEditorModel.draft(from: texts, over: original, fields: [.title, .overview]).get()
        #expect(draft?.genres == ["Drama"])
    }

    /// A name with a comma in it survives a form nobody touched; only typed text is split.
    @Test func untouchedListKeepsNamesWithCommas() {
        var original = MetadataDraft()
        original.title = "Fixture Feature"
        original.studios = ["Foo Films, Inc.", "Example Studio"]
        var texts = MetadataEditorModel.texts(from: original)
        let untouched = try? MetadataEditorModel.draft(from: texts, over: original, fields: MetadataField.allCases).get()
        #expect(untouched?.studios == original.studios)
        #expect(untouched?.changedFields(from: original).isEmpty == true)
        texts[.studios] = "Foo Films, Example Studio"
        let typed = try? MetadataEditorModel.draft(from: texts, over: original, fields: MetadataField.allCases).get()
        #expect(typed?.studios == ["Foo Films", "Example Studio"])
    }

    // MARK: - Jellyfin

    private static func jellyfinItem() throws -> [String: JSONValue] {
        let json = """
        {"Name":"Fixture Feature","OriginalTitle":"Fixture Feature","ForcedSortName":null,"ProductionYear":1995,
         "PremiereDate":"1995-12-15T00:00:00.0000000Z","Overview":"A crew.","Taglines":["A synthetic feature"],
         "Genres":["Crime"],"Studios":[{"Name":"Fixture Films","Id":"s1"},{"Name":"Example Studio","Id":"s2"}],
         "OfficialRating":"R","ProviderIds":{"Tmdb":"123","imdb":"tt0000123"},"LockedFields":["Cast"],
         "LockData":false,"Type":"Movie","People":[{"Name":"Example Actor","Id":"p1"}],"RunTimeTicks":102000000000}
        """
        let value = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        return try #require(value.objectValue)
    }

    @Test func jellyfinDraftReadsEveryField() throws {
        let draft = JellyfinMetadataMapping.draft(from: try Self.jellyfinItem())
        #expect(draft.title == "Fixture Feature")
        #expect(draft.sortTitle == "")
        #expect(draft.year == 1995)
        #expect(draft.releaseDate?.isoString == "1995-12-15")
        #expect(draft.tagline == "A synthetic feature")
        #expect(draft.studios == ["Fixture Films", "Example Studio"])
        #expect(draft.tmdbID == "123")
        #expect(draft.imdbID == "tt0000123")
        #expect(draft.tvdbID == "")
    }

    @Test func jellyfinWriteWithoutChangesIsTheItemAsRead() throws {
        let item = try Self.jellyfinItem()
        let draft = JellyfinMetadataMapping.draft(from: item)
        #expect(JellyfinMetadataMapping.applying(draft, over: draft, to: item) == item)
    }

    /// The write replaces only what changed, keeps every field it does not model (cast, runtime),
    /// keeps a studio's id, keeps a provider key in the case the server wrote it, and locks the edit.
    @Test func jellyfinWriteChangesOnlyTheEditedFields() throws {
        let item = try Self.jellyfinItem()
        let original = JellyfinMetadataMapping.draft(from: item)
        var edited = original
        edited.title = "Fixture Feature (1995)"
        edited.studios = ["example studio", "Another Studio"]
        edited.imdbID = "tt0000124"
        edited.releaseDate = nil
        let written = JellyfinMetadataMapping.applying(edited, over: original, to: item)

        #expect(written["Name"] == .string("Fixture Feature (1995)"))
        #expect(written["PremiereDate"] == .null)
        #expect(written["Studios"] == .array([
            .object(["Name": .string("example studio"), "Id": .string("s2")]),
            .object(["Name": .string("Another Studio")]),
        ]))
        #expect(written["ProviderIds"] == .object(["Tmdb": .string("123"), "imdb": .string("tt0000124")]))
        #expect(written["LockedFields"] == .array([.string("Cast"), .string("Name"), .string("Studios")]))
        for key in ["People", "RunTimeTicks", "Overview", "Genres", "OfficialRating", "LockData", "Type"] {
            #expect(written[key] == item[key], "\(key)")
        }
    }

    @Test func jellyfinClearedProviderIDIsRemoved() throws {
        let item = try Self.jellyfinItem()
        let original = JellyfinMetadataMapping.draft(from: item)
        var edited = original
        edited.tmdbID = ""
        let written = JellyfinMetadataMapping.applying(edited, over: original, to: item)
        #expect(written["ProviderIds"] == .object(["imdb": .string("tt0000123")]))
        // An id has no lock of its own.
        #expect(written["LockedFields"] == item["LockedFields"])
    }

    @Test func jellyfinSearchAndApplyBodies() throws {
        #expect(JellyfinMetadataMapping.searchPayload(itemID: "i1", name: "Fixture Feature", year: 1995) == .object([
            "SearchInfo": .object(["Name": .string("Fixture Feature"), "Year": .number(1995), "ProviderIds": .object([:])]),
            "ItemId": .string("i1"),
            "IncludeDisabledProviders": .bool(true),
        ]))
        let results = try JSONDecoder().decode([JSONValue].self, from: Data("""
        [{"Name":"Fixture Feature","ProductionYear":1995,"ProviderIds":{"Tmdb":"123"},"SearchProviderName":"TheMovieDb",
          "ImageUrl":"https://image.example.invalid/t/p/original/a.jpg","Overview":""},
         {"Name":"Fixture Feature","PremiereDate":"1986-03-14T00:00:00Z","ProviderIds":{"Imdb":"tt0000125"},"ImageUrl":"file:///etc/passwd"},
         {"Name":"No ids","ProviderIds":{}}]
        """.utf8))
        let matches = JellyfinMetadataMapping.matches(from: results)
        #expect(matches.count == 2)
        #expect(matches[0].year == 1995)
        #expect(matches[0].overview == nil)
        #expect(matches[0].imageURL?.host() == "image.example.invalid")
        #expect(matches[1].year == 1986)
        #expect(matches[1].imageURL == nil)
        #expect(Set(matches.map(\.id)).count == 2)
        #expect(JellyfinMetadataMapping.applyPayload(matches[0]) == .object([
            "Name": .string("Fixture Feature"),
            "ProviderIds": .object(["Tmdb": .string("123")]),
            "ProductionYear": .number(1995),
            "SearchProviderName": .string("TheMovieDb"),
        ]))
    }

    @Test func jellyfinRoutes() {
        #expect(JellyfinMetadataEndpoint.item(userID: "u", itemID: "i").path == "/Users/u/Items/i")
        #expect(JellyfinMetadataEndpoint.item(userID: "u", itemID: "i").queryItems == nil)
        #expect(JellyfinMetadataEndpoint.update(itemID: "i", payload: .null).path == "/Items/i")
        #expect(JellyfinMetadataEndpoint.remoteSearch(type: "Series", payload: .null).path == "/Items/RemoteSearch/Series")
        #expect(JellyfinMetadataEndpoint.applyMatch(itemID: "i", replaceAllImages: false, payload: .null).queryItems
                == [URLQueryItem(name: "ReplaceAllImages", value: "false")])
        let refresh = JellyfinMetadataEndpoint.refresh(itemID: "i", replaceAllMetadata: true)
        #expect(refresh.path == "/Items/i/Refresh")
        #expect(refresh.queryItems?.contains(URLQueryItem(name: "ReplaceAllMetadata", value: "true")) == true)
        #expect(refresh.queryItems?.contains(URLQueryItem(name: "ReplaceAllImages", value: "false")) == true)
        #expect(refresh.bypassesResponseCache && !refresh.followsRedirects)
        #expect(JellyfinMetadataMapping.searchType(for: .episode) == nil)
        #expect(JellyfinMetadataMapping.searchType(for: .series) == "Series")
    }

    @Test func collectionWritesUseOnlyTheSelectedServerAndItem() async throws {
        let stub = MetadataHTTPStub()
        let service = stub.collectionService()
        stub.response = #"{"Items":[{"Id":"set-1","Name":"Box","Type":"BoxSet"},{"Id":"film","Name":"Film","Type":"Movie"}]}"#
        let sets = try await service.collections()
        #expect(sets.map(\.id) == ["set-1"])
        #expect(stub.query["IncludeItemTypes"] == "BoxSet")
        let choice = try #require(sets.first)
        try await service.add(itemID: "movie", to: choice)
        #expect(stub.paths.last == "/Collections/set-1/Items")
        #expect(stub.query == ["ids": "movie"])
        #expect(stub.isDirectWrite)
        stub.response = #"{"Id":"set-2"}"#
        let new = try await service.create(name: "  Фантастика & кино  ", including: "series")
        #expect(new.name == "Фантастика & кино" && new.id == "set-2" && new.type == .boxSet)
        #expect(stub.paths.last == "/Collections")
        #expect(stub.query == ["ids": "series", "name": "Фантастика & кино"])
        #expect(stub.isDirectWrite)
    }

    @Test func collectionWritesStopOnProfileSwitchOrInvalidSelection() async throws {
        let stub = MetadataHTTPStub()
        let service = stub.collectionService()
        await #expect(throws: APIError.self) {
            try await service.add(itemID: "movie", to: JellyfinItem(id: "film", name: "Film", type: .movie))
        }
        await #expect(throws: APIError.self) { try await service.create(name: "  ", including: "show") }
        #expect(stub.paths.isEmpty)
        stub.switchesProfileDuringRead = true
        stub.response = #"{"Items":[]}"#
        await #expect(throws: CancellationError.self) { try await service.collections() }
        await #expect(throws: CancellationError.self) {
            try await service.add(itemID: "film", to: JellyfinItem(id: "set", name: "A", type: .boxSet))
        }
        await #expect(throws: CancellationError.self) { try await service.create(name: "A", including: "show") }
        #expect(stub.paths.count == 1)
    }

    @Test func metadataNeedsAnEnabledAdministrator() throws {
        func permission(_ policy: String) throws -> Bool {
            let account = """
            {"Name":"Test","Id":"u","ServerId":"s","Policy":\(policy)}
            """
            return try JSONDecoder().decode(JellyfinUser.self, from: Data(account.utf8)).canEditMetadata
        }
        #expect(try permission(#"{"IsAdministrator":true}"#))
        #expect(try !permission(#"{"IsAdministrator":true,"IsDisabled":true}"#))
        #expect(try !permission(#"{"EnableContentDeletion":true}"#))
        #expect(try !permission("null"))
    }

    @Test func saveReadsAgainPreservingConcurrentChangesAndSkipsNoOpWrites() async throws {
        let http = MetadataHTTPStub()
        let service = http.service()
        let current = try await service.editableMetadata(userID: "u", itemID: "i")
        try await service.saveMetadata(userID: "u", itemID: "i", from: current.draft, to: current.draft)
        #expect(http.paths == ["/Users/u/Items/i"])

        http.item["Overview"] = .string("Corrected elsewhere")
        var edited = current.draft
        edited.title = "New name"
        try await service.saveMetadata(userID: "u", itemID: "i", from: current.draft, to: edited)
        #expect(http.paths == ["/Users/u/Items/i", "/Users/u/Items/i", "/Items/i"])
        #expect(http.written?["Overview"] == .string("Corrected elsewhere"))
        #expect(http.written?["Name"] == .string("New name"))
        #expect(http.written?["LockedFields"] == .array([.string("Name")]))
    }

    @Test func renamingMovieOmitsReadOnlyTrickplayAndPreservesCurrentMetadata() async throws {
        let http = MetadataHTTPStub()
        http.item = try Self.jellyfinItem()
        http.item["Id"] = .string("i")
        http.item["Name"] = .string("White.Chicks")
        http.item["OriginalTitle"] = .string("White Chicks")
        http.item["ProductionYear"] = .number(2004)
        http.item["PremiereDate"] = .string("2004-06-23T00:00:00.0000000Z")
        let model = MetadataEditorModel(itemID: "i", kind: .movie, displayTitle: "White.Chicks",
                                        backend: http.service(), userID: "u")
        await model.load()
        model.set(.title, "Белые цыпочки")

        // Previews can finish generating while the editor is open.
        http.item["Trickplay"] = .object(["source": .object(["320": .object([
            "Width": .number(320), "Height": .number(180), "ThumbnailCount": .number(150)
        ])])])
        http.item["Overview"] = .string("Updated elsewhere")
        let saved = await model.save()
        #expect(saved)
        #expect(http.isDirectWrite)
        #expect(http.paths == ["/Users/u/Items/i", "/Users/u/Items/i", "/Items/i"])
        var expected = http.item
        expected["Trickplay"] = nil
        expected["Name"] = .string("Белые цыпочки")
        expected["LockedFields"] = .array([.string("Cast"), .string("Name")])
        #expect(http.written == expected)
    }

    @Test func saveStopsForAChangedProfileOrMismatchedItem() async {
        for switchesProfile in [false, true] {
            let http = MetadataHTTPStub()
            let service = http.service()
            if switchesProfile {
                http.switchesProfileDuringRead = true
            } else {
                http.item["Id"] = .string("other")
            }
            do {
                try await service.saveMetadata(userID: "u", itemID: "i", from: MetadataDraft(title: "Old"),
                                               to: MetadataDraft(title: "New"))
                Issue.record("An invalidated edit must be rejected")
            } catch {
                #expect(http.paths == ["/Users/u/Items/i"])
                #expect(http.written == nil)
            }
        }
    }

    @Test func episodeEditUpdatesTheRowWithoutDiscardingViewerState() async {
        let client = JellyfinClient(httpClient: MetadataHTTPStub())
        let series = JellyfinItem(id: "show", name: "Show", type: .series)
        let vm = DetailViewModel(item: series, itemService: JellyfinItemService(client: client),
                                 imageService: JellyfinImageService(baseURLProvider: { nil }), userID: "u")
        let episode = JellyfinItem(id: "ep", name: "Old", type: .episode, seriesId: "show")
        vm.episodes = [episode]
        vm.nextUpEpisode = episode
        vm.currentEpisodeID = episode.id
        vm.favoriteOverrides[episode.id] = true
        vm.playedOverrides[episode.id] = true
        vm.ratingOverrides[episode.id] = 8
        let updated = JellyfinItem(id: "ep", name: "Pilot", type: .episode, seriesId: "show")
        vm.applyMetadataEdit(updated)

        #expect(vm.item.name == "Show")
        #expect(vm.episodes.first?.name == "Pilot")
        #expect(vm.nextUpEpisode?.name == "Pilot")
        #expect(vm.currentEpisodeID == episode.id)
        #expect(vm.isFavorite(updated))
        #expect(vm.playedOverrides[episode.id] == true)
        #expect(vm.rating(of: updated) == 8)
    }

    // MARK: - Identify

    @Test func identifyOpensWithANameOnlySearch() async {
        let backend = IdentifySearchRecorder()
        let model = MetadataEditorModel(itemID: "1", kind: .movie, displayTitle: "The Jungle Book_t01",
                                        backend: backend, userID: "u")
        await model.load()
        #expect(model.searchYear.isEmpty)

        await model.openIdentify()
        #expect(model.page == .identify)
        #expect(backend.searches.count == 1)
        #expect(backend.searches.first?.name == "The Jungle Book")
        #expect(backend.searches.first?.year == nil)
        #expect(model.matches?.count == 1)

        model.page = .fields
        await model.openIdentify()
        #expect(backend.searches.count == 1, "a second visit keeps the results it has")
    }
}

@MainActor
private final class MetadataHTTPStub: HTTPClientProtocol {
    var item: [String: JSONValue] = ["Id": .string("i"), "Name": .string("Old"), "Type": .string("Movie")]
    var switchesProfileDuringRead = false
    private(set) var paths: [String] = []
    private(set) var written: [String: JSONValue]?
    private var current = true
    var response: String?
    private(set) var query: [String: String] = [:]
    private(set) var isDirectWrite = false

    func collectionService() -> JellyfinCollectionService {
        let client = JellyfinClient(httpClient: self)
        client.baseURL = URL(string: "https://jellyfin.example")
        client.accessToken = "test-token"
        return JellyfinCollectionService(client: client, userID: "viewer", sessionIsCurrent: { self.current })
    }

    private func record(_ endpoint: APIEndpoint) {
        paths.append(endpoint.path)
        query = [:]
        for pair in endpoint.queryItems ?? [] { query[pair.name] = pair.value }
        isDirectWrite = endpoint.method == .post && !endpoint.followsRedirects
            && endpoint.requiresAuth && endpoint.bypassesResponseCache
    }

    func service() -> JellyfinMetadataService {
        let client = JellyfinClient(httpClient: self)
        client.baseURL = URL(string: "https://jellyfin.example")
        client.accessToken = "test-token"
        return JellyfinMetadataService(client: client) { self.current }
    }

    func request<T: Decodable>(
        baseURL: URL, endpoint: APIEndpoint, headers: [String: String], responseType: T.Type
    ) async throws -> T {
        record(endpoint)
        if switchesProfileDuringRead { current = false }
        if let response { return try JSONDecoder().decode(T.self, from: Data(response.utf8)) }
        return try JSONDecoder().decode(T.self, from: JSONEncoder().encode(item))
    }

    func request(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws {
        record(endpoint)
        written = (endpoint.body as? JSONValue)?.objectValue
    }

    func requestData(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws -> (Data, HTTPURLResponse) {
        throw APIError.httpError(statusCode: 404, data: nil)
    }
}

/// Answers one match per search and records what was asked.
@MainActor
private final class IdentifySearchRecorder: JellyfinMetadataServiceProtocol {
    private(set) var searches: [(name: String, year: Int?)] = []

    func editableMetadata(userID: String, itemID: String) async throws -> EditableMetadata {
        var draft = MetadataDraft()
        draft.title = "The Jungle Book"
        draft.year = 1994
        return EditableMetadata(itemID: itemID, kind: .movie, draft: draft, fields: [.title, .year])
    }

    func saveMetadata(userID: String, itemID: String, from original: MetadataDraft, to edited: MetadataDraft) async throws {}
    func canIdentify(_ kind: ItemType) -> Bool { true }

    func identifyCandidates(itemID: String, kind: ItemType, name: String, year: Int?) async throws -> [MetadataMatch] {
        searches.append((name, year))
        return [MetadataMatch(id: "m", name: name, year: 1967, overview: nil, imageURL: nil, source: nil, providerIDs: [:])]
    }

    func applyMatch(_ match: MetadataMatch, itemID: String, replacesImages: Bool) async throws -> String { itemID }
    func refreshMetadata(itemID: String, mode: MetadataRefreshMode) async throws {}
}
