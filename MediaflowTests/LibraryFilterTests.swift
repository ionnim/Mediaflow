import Foundation
import Testing
@testable import Mediaflow

/// The library grid's filter menu (upstream #252): how a choice becomes a query on each server.
@MainActor
struct LibraryFilterTests {
    private func value(_ name: String, in query: ItemQuery) -> String? {
        query.toQueryItems().first { $0.name == name }?.value
    }

    private var movies: ItemQuery {
        ItemQuery(parentID: "lib", includeItemTypes: [.movie], fields: JellyfinEndpoint.homeRowFields)
    }

    private var serverFacets: ServerFacets {
        ServerFacets(
            genres: ["Action", "Horror"],
            genreIDs: ["action": "g-action", "horror": "g-horror"],
            studios: ["A24"],
            studioIDs: ["a24": "s-a24"]
        )
    }

    // MARK: - Query mapping

    @Test func emptySelectionLeavesTheQueryAlone() throws {
        let narrowed = try #require(LibraryFilterSelection().applied(to: movies, facets: nil))
        #expect(narrowed.toQueryItems() == movies.toQueryItems())
    }

    @Test func menuFiltersJoinTheWatchChoice() throws {
        var query = movies
        query.filters = ["IsUnplayed"]
        var selection = LibraryFilterSelection()
        selection.states = [.favorites, .continueWatching]
        let narrowed = try #require(selection.applied(to: query, facets: nil))
        #expect(value("Filters", in: narrowed) == "IsUnplayed,IsFavorite,IsResumable")
    }

    @Test func eachGroupGoesOutUnderItsOwnParameterAndDelimiter() throws {
        var selection = LibraryFilterSelection()
        selection.features = [.subtitles, .themeSongs]
        selection.videoTypes = [.uhd, .threeD, .iso, .dvd]
        selection.officialRatings = ["FSK-6", "FSK-0"]
        selection.years = [1999, 1995]
        selection.audioLanguages = ["jpn", "deu"]
        selection.subtitleLanguages = ["eng"]
        selection.seriesStatus = [.ended, .continuing]
        let narrowed = try #require(selection.applied(to: movies, facets: nil))
        #expect(value("HasSubtitles", in: narrowed) == "true")
        #expect(value("HasThemeSong", in: narrowed) == "true")
        #expect(value("HasTrailer", in: narrowed) == nil)
        #expect(value("Is4K", in: narrowed) == "true")
        #expect(value("Is3D", in: narrowed) == "true")
        #expect(value("IsHd", in: narrowed) == nil)
        #expect(value("VideoTypes", in: narrowed) == "Dvd,Iso")
        #expect(value("OfficialRatings", in: narrowed) == "FSK-0|FSK-6")
        #expect(value("Tags", in: narrowed) == nil)
        #expect(value("Years", in: narrowed) == "1995,1999")
        #expect(value("AudioLanguages", in: narrowed) == "deu,jpn")
        #expect(value("SubtitleLanguages", in: narrowed) == "eng")
        #expect(value("SeriesStatus", in: narrowed) == "Continuing,Ended")
    }

    @Test func sdAndHdAreTheTwoValuesOfIsHd() throws {
        var selection = LibraryFilterSelection()
        selection.toggle(.sd)
        #expect(value("IsHd", in: try #require(selection.applied(to: movies, facets: nil))) == "false")
        selection.toggle(.hd)
        #expect(value("IsHd", in: try #require(selection.applied(to: movies, facets: nil))) == "true")
    }

    /// SD and HD share `IsHd`, so one replaces the other. `Is4K` is its own parameter, which the
    /// server ORs with `IsHd` (12.2: HD 9 movies, 4K 50, both 59), so 4K stays next to either.
    @Test func sdAndHdReplaceEachOtherAnd4KCombines() throws {
        var selection = LibraryFilterSelection()
        selection.toggle(.sd)
        selection.toggle(.threeD)
        selection.toggle(.uhd)
        #expect(selection.videoTypes == [.sd, .uhd, .threeD])
        selection.toggle(.hd)
        #expect(selection.videoTypes == [.hd, .uhd, .threeD])
        let narrowed = try #require(selection.applied(to: movies, facets: nil))
        #expect(value("IsHd", in: narrowed) == "true")
        #expect(value("Is4K", in: narrowed) == "true")
        selection.toggle(.uhd)
        #expect(selection.videoTypes == [.hd, .threeD])
    }

    // MARK: - Genres and studios by id, per server

    @Test func genresAndStudiosGoOutAsThisServersIds() throws {
        var selection = LibraryFilterSelection()
        selection.genres = ["Horror", "Action"]
        selection.studios = ["a24"]
        let narrowed = try #require(selection.applied(to: movies, facets: serverFacets))
        #expect(value("GenreIds", in: narrowed) == "g-action,g-horror")
        #expect(value("Genres", in: narrowed) == nil)
        #expect(value("StudioIds", in: narrowed) == "s-a24")
        #expect(value("Studios", in: narrowed) == nil)
    }

    /// Measured on Jellyfin 12.2: `Genres` and `GenreIds` are separate constraints, so a genre
    /// tile's own genre and the menu's narrow together.
    @Test func aGenreTileKeepsItsGenreAndAddsTheMenusById() throws {
        var tile = movies
        tile.genres = ["Horror"]
        var selection = LibraryFilterSelection()
        selection.genres = ["Action"]
        let narrowed = try #require(selection.applied(to: tile, facets: serverFacets))
        #expect(value("Genres", in: narrowed) == "Horror")
        #expect(value("GenreIds", in: narrowed) == "g-action")
    }

    /// Leaving the parameter off would widen the grid to everything.
    @Test func aServerWithoutAnyPickedGenreCannotMatch() {
        var selection = LibraryFilterSelection()
        selection.genres = ["Western"]
        #expect(selection.applied(to: movies, facets: serverFacets) == nil)
    }

    @Test func aServerThatDidNotAnswerFallsBackToNames() throws {
        var selection = LibraryFilterSelection()
        selection.genres = ["Horror"]
        selection.studios = ["A24"]
        let narrowed = try #require(selection.applied(to: movies, facets: nil))
        #expect(value("Genres", in: narrowed) == "Horror")
        #expect(value("Studios", in: narrowed) == "A24")
    }

    /// Names would OR with the tile's genre instead of narrowing it.
    @Test func aGenreTileWithoutIdsCannotNarrowByGenre() {
        var tile = movies
        tile.genres = ["Horror"]
        var selection = LibraryFilterSelection()
        selection.genres = ["Action"]
        #expect(selection.applied(to: tile, facets: nil) == nil)
    }

    @Test func russianGenreUsesEveryOriginalIdFromTheSameServer() throws {
        let originals = [NamedItem(id: "en", name: "Action"), NamedItem(id: "ru", name: "боевик"),
                         NamedItem(id: "tv", name: "TV Movie")]
        let catalog = GenreFilter.catalog(originals, russian: true)
        let facets = ServerFacets(genreCatalog: catalog)
        #expect(LibraryFacets.merge([("server", facets)]).genres == ["Боевик", "Телефильм"])

        var selection = LibraryFilterSelection()
        selection.genres = ["Боевик"]
        let narrowed = try #require(selection.applied(to: movies, facets: facets))
        #expect(value("GenreIds", in: narrowed) == "en,ru")
        #expect(value("Genres", in: narrowed) == nil)

        selection.genres = ["Телефильм"]
        let tvMovie = try #require(selection.applied(to: movies, facets: facets))
        #expect(value("GenreIds", in: tvMovie) == nil)
        #expect(tvMovie.genres?.contains("TV Movie") == true)
        #expect(tvMovie.genres?.contains("телевизионный фильм") == true)
        #expect(GenreFilter.catalog(originals, russian: false).map(\.name) == originals.map(\.name))
    }

    @Test func anIdScopedGenreGridAndAnOlderServerUseOriginalNames() throws {
        let originals = [NamedItem(id: "en", name: "Action"), NamedItem(id: "", name: "боевик")]
        let facets = ServerFacets(genreCatalog: GenreFilter.catalog(originals, russian: true))
        var tile = movies
        tile.genreIDs = ["genre-tile"]
        var selection = LibraryFilterSelection()
        selection.genres = ["Боевик"]
        let narrowed = try #require(selection.applied(to: tile, facets: facets))
        #expect(value("GenreIds", in: narrowed) == "genre-tile")
        #expect(value("Genres", in: narrowed) == "Action|боевик")
    }

    @Test func russianNamesDeduplicateMetadataAndMatchAnEnglishSearch() throws {
        #expect(GenreFilter.isRussian("ru-RU"))
        #expect(!GenreFilter.isRussian("en-RU"))
        #expect(GenreFilter.displayNames(["Action", "боевик", "Documentary"], russian: true) == ["Боевик", "Документальный"])
        let genre = try #require(GenreFilter.catalog([NamedItem(id: "en", name: "Sci-Fi")], russian: true).first)
        #expect(genre.name == "Фантастика")
        #expect(genre.matchesSearch("Sci"))
        #expect(genre.matchesSearch("фантастика"))
        let custom = GenreFilter.displayName("Space Opera", russian: true)
        #expect(custom.range(of: #"\p{Latin}"#, options: .regularExpression) == nil)
    }

    @Test func catalogCombinesBothJellyfinListsAndHidesSuspense() async throws {
        let http = RecordingHTTPClient()
        http.responses["/Genres"] = Data(#"""
        {"Items":[{"Id":"s","Name":"Suspense"},{"Id":"tv","Name":"TV Movie"},
                  {"Id":"music","Name":"Music"},{"Id":"doc","Name":"Documentary"}],"TotalRecordCount":4}
        """#.utf8)
        http.responses["/Items/Filters"] = Data(#"""
        {"Genres":["TV Movie","телевизионный фильм","вестерн","музыка","Суспенсе"],
         "Tags":["musical","anime adaptation"]}
        """#.utf8)
        let client = JellyfinClient(httpClient: http)
        client.baseURL = URL(string: "https://jellyfin.invalid")
        let service: any JellyfinLibraryServiceProtocol = JellyfinLibraryService(client: client)
        let catalog = try await service.getGenreCatalogSource(userID: "u").catalog(russian: true)
        #expect(catalog.map(\.name) == ["Вестерн", "Документальный", "Музыка", "Мюзикл", "Телефильм"])

        let cases = ["Вестерн": ["вестерн", "Western"], "Телефильм": ["TV Movie", "телевизионный фильм"],
                     "Музыка": ["Music", "музыка"]]
        for (name, names) in cases {
            let genre = try #require(catalog.first { $0.name == name })
            var query = movies
            genre.apply(to: &query, useIDs: true)
            let actual = Set(query.genres ?? [])
            #expect(Set(names).isSubset(of: actual))
            #expect(value("GenreIds", in: query) == nil)
        }
        let documentary = try #require(catalog.first { $0.name == "Документальный" })
        var query = movies
        documentary.apply(to: &query, useIDs: true)
        #expect(value("GenreIds", in: query) == "doc")
        #expect(GenreFilter.displayNames(["Suspense", "Саспенс", "Drama"], tags: ["musical"], russian: true)
            == ["Драма", "Мюзикл"])
        #expect(GenreFilter.catalog([NamedItem(id: "s", name: "Suspense")], russian: false).isEmpty)
    }

    @Test func searchUsesKnownAliasesWhenJellyfinOnlyListsOneEnglishID() throws {
        let inputs = [NamedItem(id: "w", name: "Western"), NamedItem(id: "m", name: "Music"),
                      NamedItem(id: "tv", name: "TV Movie"), NamedItem(id: "martial", name: "Martial Arts"),
                      NamedItem(id: "talk", name: "Talk Show")]
        let catalog = GenreFilter.catalog(inputs, russian: true)
        #expect(Set(catalog.map(\.name)) == ["Вестерн", "Музыка", "Телефильм", "Боевые искусства", "Ток-шоу"])

        for (title, rawName) in ["Вестерн": "вестерн", "Музыка": "музыка", "Телефильм": "телевизионный фильм"] {
            let genre = try #require(catalog.first { $0.name == title })
            var query = movies
            genre.apply(to: &query, useIDs: true)
            #expect(query.genreIDs == nil)
            #expect(query.genres?.contains(rawName) == true)
        }
        let martialArts = try #require(catalog.first { $0.name == "Боевые искусства" })
        let martialQuery = martialArts.browseQuery(limit: 50)
        let martialFilter = try #require(martialQuery.genreTagFilter)
        #expect(martialFilter.branches(for: martialQuery).tags.query.tags?.contains("martial arts") == true)
        #expect(GenreFilter.TaggedGenre.martialArts.hasTag(in: ["martial arts"]))
        #expect(!GenreFilter.TaggedGenre.martialArts.hasTag(in: ["martial arts parody"]))

        let talkShow = try #require(catalog.first { $0.name == "Ток-шоу" })
        let talkQuery = talkShow.browseQuery(limit: 50)
        let talkFilter = try #require(talkQuery.genreTagFilter)
        #expect(talkFilter.branches(for: talkQuery).genres.query.genres?.contains("Talk") == true)
        #expect(GenreFilter.TaggedGenre.talkShow.hasTag(in: ["talk show"]))
        #expect(!GenreFilter.TaggedGenre.talkShow.hasTag(in: ["talk"]))
    }

    // MARK: - Endpoint

    @Test func taggedAnimeIsANormalGenreChoiceAndPreservesOtherFilters() throws {
        let originals = [NamedItem(id: "drama-id", name: "Drama"), NamedItem(id: "anime-id", name: "Anime")]
        let catalog = GenreFilter.catalog(originals, taggedGenres: [.anime], russian: true)
        #expect(catalog.filter(\.isAnime).map(\.name) == ["Аниме"])
        #expect(GenreFilter.catalog([], taggedGenres: [.anime], russian: true).map(\.name) == ["Аниме"])
        #expect(GenreFilter.catalog([], russian: true).isEmpty)

        var query = movies
        query.tags = ["featured"]
        var selection = LibraryFilterSelection()
        selection.genres = ["Аниме", "Драма"]
        selection.years = [2024]
        let narrowed = try #require(selection.applied(to: query, facets: ServerFacets(genreCatalog: catalog)))
        let filter = try #require(narrowed.genreTagFilter)
        let alternatives = filter.branches(for: narrowed)
        #expect(alternatives.genres.query.genreIDs == ["anime-id", "drama-id"])
        #expect(alternatives.genres.query.tags == ["featured"])
        #expect(alternatives.tags.query.genreIDs == nil)
        #expect(alternatives.tags.query.tags == ["anime", "аниме"])
        #expect(alternatives.tags.query.parentID == movies.parentID)
        #expect(alternatives.tags.query.includeItemTypes == [.movie])
        #expect(alternatives.tags.query.years == [2024])
        let tagMatch = try JSONDecoder().decode(JellyfinItem.self, from: Data(
            #"{"Id":"t","Name":"T","Type":"Series","Tags":["аниме","featured"]}"#.utf8))
        let missingOtherTag = try JSONDecoder().decode(JellyfinItem.self, from: Data(
            #"{"Id":"m","Name":"M","Type":"Movie","Tags":["anime"]}"#.utf8))
        #expect(alternatives.tags.includes(tagMatch))
        #expect(!alternatives.tags.includes(missingOtherTag))
    }

    @Test func animeLibraryKeepsTheMovieAndSeriesScopeAndNarrowing() throws {
        var query = JellyfinGenre.anime(russian: true).browseQuery(limit: 50)
        #expect(query.includeItemTypes == [.movie, .series])
        query.genres = ["Horror"]
        let filter = try #require(query.genreTagFilter)
        let alternatives = filter.branches(for: query)
        #expect(alternatives.genres.query.genres == ["Horror"])
        #expect(alternatives.genres.genreMatches == [.anime])
        #expect(alternatives.tags.query.genres == ["Horror"])
        #expect(alternatives.tags.query.tags == ["anime", "аниме"])
        #expect(GenreFilter.displayNames(["Animation"], tags: ["anime"], russian: true) == ["Мультфильм", "Аниме"])
        #expect(GenreFilter.displayNames(["Anime"], tags: ["аниме"], russian: true) == ["Аниме"])
    }

    @Test func animeLibraryUnitesMoviesAndSeriesWithoutRepeatingATitle() async throws {
        // This stub ignores the wire filters, allowing the service's exact match checks and
        // its protection against a server repeating the first page to run together.
        let http = RecordingHTTPClient()
        http.responses["/Users/u/Items"] = Data(#"""
        {"Items":[
            {"Id":"tag","Name":"A","Type":"Movie","Genres":["Animation"],"Tags":["anime"]},
            {"Id":"genre","Name":"B","Type":"Series","Genres":["Аниме"]},
            {"Id":"both","Name":"C","Type":"Series","Genres":["Anime"],"Tags":["аниме"]},
            {"Id":"unrelated","Name":"D","Type":"Movie","Genres":["Animation"],"Tags":["anime adaptation"]}
        ],"TotalRecordCount":4}
        """#.utf8)
        let client = JellyfinClient(httpClient: http)
        client.baseURL = URL(string: "https://jellyfin.invalid")
        let service = JellyfinLibraryService(client: client)
        var query = JellyfinGenre.anime().browseQuery(limit: 2)
        query.startIndex = 1

        let response = try await service.getItems(userID: "u", query: query)

        #expect(response.items.map(\.id) == ["genre", "both"])
        #expect(response.totalRecordCount == 3)
    }

    @Test func musicalGenreIncludesExactTagsAndNativeGenresWithinTheRequestedScope() async throws {
        let http = RecordingHTTPClient()
        http.responses["/Users/u/Items"] = Data(#"""
        {"Items":[
            {"Id":"tag","Name":"A","Type":"Movie","Genres":["Music"],"Tags":["musical"]},
            {"Id":"genre","Name":"B","Type":"Series","Genres":["Мюзикл"]},
            {"Id":"both","Name":"C","Type":"Movie","Genres":["Musical"],"Tags":["мюзикл"]},
            {"Id":"music","Name":"D","Type":"Movie","Genres":["Music"],"Tags":["musical number"]}
        ],"TotalRecordCount":4}
        """#.utf8)
        let client = JellyfinClient(httpClient: http)
        client.baseURL = URL(string: "https://jellyfin.invalid")
        let service = JellyfinLibraryService(client: client)
        let genre = try #require(GenreFilter.catalog([], taggedGenres: [.musical], russian: true).first)
        var query = genre.browseQuery(limit: 50)
        query.parentID = "movies"
        let response = try await service.getItems(userID: "u", query: query)
        #expect(response.items.map(\.id) == ["tag", "genre", "both"])
        #expect(response.totalRecordCount == 3)

        var selection = LibraryFilterSelection()
        selection.genres = ["Мюзикл"]
        let facets = ServerFacets(genreCatalog: [genre])
        let narrowed = try #require(selection.applied(to: movies, facets: facets))
        let filter = try #require(narrowed.genreTagFilter)
        let branches = filter.branches(for: narrowed)
        #expect(branches.genres.query.parentID == movies.parentID)
        #expect(branches.tags.query.parentID == movies.parentID)
        #expect(branches.tags.query.includeItemTypes == [.movie])
        #expect(branches.tags.query.tags?.contains("musical") == true)
    }

    /// `/Users/{id}/Items` ignores the language parameters (Jellyfin 12.2), `/Items` honours them.
    @Test func languageFiltersMoveTheQueryToItemsWithUserId() {
        var query = movies
        #expect(JellyfinEndpoint.items(userID: "u", query: query).path == "/Users/u/Items")
        query.subtitleLanguages = ["eng"]
        let endpoint = JellyfinEndpoint.items(userID: "u", query: query)
        #expect(endpoint.path == "/Items")
        #expect(endpoint.queryItems?.first { $0.name == "UserId" }?.value == "u")
    }

    @Test func facetCallsAskForTheGridsOwnLibrary() {
        let scope = FacetScope(parentID: "lib", includeItemTypes: [.movie, .series], recursive: false)
        let filters2 = JellyfinEndpoint.itemFilters2(userID: "u", scope: scope)
        #expect(filters2.path == "/Items/Filters2")
        let items = filters2.queryItems ?? []
        #expect(items.contains(URLQueryItem(name: "ParentId", value: "lib")))
        #expect(items.contains(URLQueryItem(name: "IncludeItemTypes", value: "Movie,Series")))
        #expect(items.contains(URLQueryItem(name: "Recursive", value: "false")))
        let studios = JellyfinEndpoint.studios(userID: "u", scope: scope).queryItems ?? []
        #expect(!studios.contains { $0.name == "Recursive" })
    }

    // MARK: - Facets and groups

    @Test func facetsFromSeveralServersJoinCaseInsensitively() {
        var a = ServerFacets()
        a.genres = ["horror", "Drama"]
        a.years = [1999, 2001]
        a.audioLanguages = [LanguageFacet(name: "German (deu)", value: "deu")]
        var b = ServerFacets()
        b.genres = ["Action", "Horror"]
        b.years = [2001, 2024]
        b.audioLanguages = [LanguageFacet(name: "German", value: "DEU"), LanguageFacet(name: "English (eng)", value: "eng")]
        let merged = LibraryFacets.merge([("a", a), ("b", b)])
        #expect(merged.genres == ["Action", "Drama", "horror"])
        #expect(merged.years == [2024, 2001, 1999])
        #expect(merged.audioLanguages.map(\.value) == ["eng", "deu"])
        #expect(merged.byServer.keys.sorted() == ["a", "b"])
    }

    @Test func groupsTheServerAnsweredEmptyStayHiddenEvenWhenItReturnsTags() {
        let server = ServerFacets(genres: ["Drama"], genreIDs: ["drama": "g"], tags: ["noir"])
        let facets = LibraryFacets.merge([("s", server)])
        let groups = LibraryFilterGroups.visible(for: movies, facets: facets)
        #expect(facets.byServer["s"]?.tags == ["noir"])
        #expect(groups == [.filters, .features, .videoType, .genres])
        #expect(LibraryFilterGroups.visible(for: movies, facets: nil) == [.filters, .features, .videoType])
    }

    @Test func seriesStatusOnlyWhereTheGridHoldsSeries() {
        var shows = movies
        shows.includeItemTypes = [.series]
        #expect(LibraryFilterGroups.visible(for: shows, facets: nil).contains(.seriesStatus))
        #expect(!LibraryFilterGroups.visible(for: movies, facets: nil).contains(.seriesStatus))
    }

    /// Resolution and disc type describe files; a shows grid lists series rows.
    @Test func videoTypeIsHiddenOnAShowsGrid() {
        var shows = movies
        shows.includeItemTypes = [.series]
        #expect(!LibraryFilterGroups.visible(for: shows, facets: nil).contains(.videoType))
        var mixed = movies
        mixed.includeItemTypes = [.movie, .series]
        #expect(LibraryFilterGroups.visible(for: mixed, facets: nil).contains(.videoType))
        mixed.includeItemTypes = nil
        #expect(LibraryFilterGroups.visible(for: mixed, facets: nil).contains(.videoType))
    }

    /// The server takes a studio tile's `Studios` names and drops `StudioIds`.
    @Test func aStudioTileHidesTheStudioGroup() {
        var tile = movies
        tile.studioNames = ["Netflix"]
        var facets = LibraryFacets()
        facets.studios = ["A24"]
        #expect(!LibraryFilterGroups.visible(for: tile, facets: facets).contains(.studios))
        #expect(LibraryFilterGroups.visible(for: movies, facets: facets).contains(.studios))
    }

    // MARK: - Grids that ask several servers

    @Test func aServerThatCannotMatchDropsOutOfTheCombinedPager() {
        let library = CombinedGridTests.GridLibrary()
        let sources = [
            HomeSource(serverID: "a", serverName: "A", userID: "u", libraryService: library, isActive: true),
            HomeSource(serverID: "b", serverName: "B", userID: "u", libraryService: library, isActive: false),
        ]
        let pager = MergedPager.sources(from: sources) { $0.serverID == "b" ? nil : ItemQuery(fields: "") }
        #expect(pager.map(\.serverID) == ["a"])
    }

    @Test func theMenuJoinsThePhase2CacheKey() {
        var horror = LibraryFilterSelection()
        horror.genres = ["Horror"]
        let cached = FilteredGridView.Phase2Filter(watch: .all, menu: LibraryFilterSelection())
        #expect(!FilteredGridView.canReuseCachedPhase2(
            smartProviderID: 8, cacheFilter: cached,
            currentFilter: FilteredGridView.Phase2Filter(watch: .all, menu: horror)))
        #expect(FilteredGridView.canReuseCachedPhase2(
            smartProviderID: 8, cacheFilter: cached,
            currentFilter: FilteredGridView.Phase2Filter(watch: .all, menu: LibraryFilterSelection())))
    }

    // MARK: - Shuffle

    final class ShuffleLibrary: JellyfinLibraryServiceProtocol, @unchecked Sendable {
        var queries: [ItemQuery] = []
        func getItems(userID: String, query: ItemQuery) async throws -> JellyfinItemsResponse {
            queries.append(query)
            if query.includeItemTypes == [.series] {
                let shows = try ["s1", "s2"].map { id in
                    try JSONDecoder().decode(JellyfinItem.self, from: Data(#"{"Id":"\#(id)","Name":"x","Type":"Series"}"#.utf8))
                }
                return JellyfinItemsResponse(items: shows, totalRecordCount: 2)
            }
            let episode = try JSONDecoder().decode(
                JellyfinItem.self, from: Data(#"{"Id":"e-\#(query.parentID ?? "")","Name":"x","Type":"Episode"}"#.utf8))
            return JellyfinItemsResponse(items: [episode], totalRecordCount: 1)
        }
        func getLibraries(userID: String) async throws -> [JellyfinLibrary] { [] }
        func getResumeItems(userID: String, mediaType: String, limit: Int) async throws -> JellyfinItemsResponse { .init(items: [], totalRecordCount: 0) }
        func getNextUp(userID: String, seriesID: String?, limit: Int, rewatching: Bool) async throws -> JellyfinItemsResponse { .init(items: [], totalRecordCount: 0) }
        func getLatestMedia(userID: String, parentID: String?, includeItemTypes: [ItemType]?, limit: Int) async throws -> [JellyfinItem] { [] }
        func getGenres(userID: String) async throws -> [NamedItem] { [] }
    }

    /// Series filters do not carry onto episodes, so a filtered shows shuffle picks series first.
    @Test func aFilteredShowsShuffleDrawsEpisodesFromTheMatchingSeries() async throws {
        let library = ShuffleLibrary()
        var shows = movies
        shows.includeItemTypes = [.series]
        shows.filters = ["IsUnplayed", "IsFavorite"]
        shows.genreIDs = ["g-anim"]
        let queue = await VideoShuffleQueue.buildFromSeries(seriesQuery: shows, service: library, userID: "u")
        #expect(Set(queue.map(\.id)) == ["e-s1", "e-s2"])
        let seriesQuery = try #require(library.queries.first { $0.includeItemTypes == [.series] })
        #expect(seriesQuery.genreIDs == ["g-anim"])
        // Shuffle ignores the watch choice (upstream #17) and keeps the menu's favorites.
        #expect(seriesQuery.filters == ["IsFavorite"])
        let episodeQueries = library.queries.filter { $0.includeItemTypes == [.episode] }
        #expect(Set(episodeQueries.compactMap(\.parentID)) == ["s1", "s2"])
        #expect(episodeQueries.allSatisfy { $0.genreIDs == nil })
    }
}
