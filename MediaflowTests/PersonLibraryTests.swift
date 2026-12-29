import Testing
import Foundation
@testable import Mediaflow

/// Attaching the wrong person's library to a page is silent and looks plausible, so the matching
/// rules get their own tests (upstream #57).
@MainActor
struct PersonLibraryTests {
    private func person(_ id: String, _ name: String, tmdb: Int? = nil, imdb: String? = nil,
                        birthday: String? = nil) throws -> JellyfinItem {
        var object: [String: Any] = ["Id": id, "Name": name, "Type": "Person"]
        var providers: [String: String] = [:]
        if let tmdb { providers["Tmdb"] = String(tmdb) }
        if let imdb { providers["Imdb"] = imdb }
        if !providers.isEmpty { object["ProviderIds"] = providers }
        if let birthday { object["PremiereDate"] = birthday }
        return try JSONDecoder().decode(
            JellyfinItem.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
    }

    // MARK: - matchPerson

    @Test func tmdbIDPicksTheRightPersonAmongSameNamedCandidates() throws {
        let candidates = [
            try person("a", "Chris Evans", tmdb: 9999),
            try person("b", "Chris Evans", tmdb: 16828),
        ]
        #expect(PersonLibrary.matchPerson(in: candidates, name: "Chris Evans", tmdbID: 16828)?.id == "b")
    }

    /// The id proves identity; punctuation and spelling of the name do not.
    @Test func tmdbIDWinsOverADifferentlySpelledName() throws {
        let candidates = [try person("a", "Robert Downey, Jr.", tmdb: 3223)]
        #expect(PersonLibrary.matchPerson(in: candidates, name: "Robert Downey Jr.", tmdbID: 3223)?.id == "a")
    }

    /// Someone else's id is a different person, not a weak match.
    @Test func candidateWithAForeignTmdbIDIsRejected() throws {
        let candidates = [try person("a", "Chris Evans", tmdb: 9999)]
        #expect(PersonLibrary.matchPerson(in: candidates, name: "Chris Evans", tmdbID: 16828) == nil)
    }

    /// Libraries routinely carry cast with no provider ids at all; a single unambiguous name is
    /// the only case where that is safe.
    @Test func singleUnidentifiedNameMatchIsAccepted() throws {
        let candidates = [try person("a", "Mindy Kaling")]
        #expect(PersonLibrary.matchPerson(in: candidates, name: "Mindy Kaling", tmdbID: 55638)?.id == "a")
    }

    @Test func twoUnidentifiedSameNamedPeopleAreRejected() throws {
        let candidates = [try person("a", "John Smith"), try person("b", "John Smith")]
        #expect(PersonLibrary.matchPerson(in: candidates, name: "John Smith", tmdbID: 42) == nil)
    }

    @Test func nameComparisonIgnoresCaseAndDiacritics() throws {
        let candidates = [try person("a", "penelope cruz")]
        #expect(PersonLibrary.matchPerson(in: candidates, name: "Penélope Cruz", tmdbID: 1289)?.id == "a")
    }

    @Test func unrelatedCandidatesAreRejected() throws {
        let candidates = [try person("a", "Someone Else", tmdb: 1)]
        #expect(PersonLibrary.matchPerson(in: candidates, name: "Mindy Kaling", tmdbID: 55638) == nil)
    }

    @Test func emptyNameWithoutIDMatchesNothing() throws {
        let candidates = [try person("a", "Mindy Kaling")]
        #expect(PersonLibrary.matchPerson(in: candidates, name: "   ", tmdbID: nil) == nil)
    }

    @Test func searchPresentsOneLocalizedCardAndKeepsTheNamesakeSeparate() throws {
        let english = LibraryPerson(try person("en", "Robert Pattinson", tmdb: 11288))
        let russian = LibraryPerson(try person("ru", "Роберт Паттинсон", tmdb: 11288))
        let namesake = LibraryPerson(try person("other", "Роберт Паттинсон", tmdb: 12345))
        let snapshot = PersonDirectory.Snapshot(fetchedAt: .now, people: [english, russian, namesake])
        let directory = PersonDirectory(snapshot)
        let catalog = [SeerrPersonSearchResult(id: 11288, name: "Robert Pattinson")]

        let latin = PersonSearchHit.merge(local: [english], catalog: catalog, directory: directory, russian: true)
        let cyrillic = PersonSearchHit.merge(local: [russian, namesake], catalog: catalog, directory: directory, russian: true)

        #expect(latin.count == 1)
        #expect(latin.first?.name == "Роберт Паттинсон")
        #expect(latin.first?.person?.id == "ru")
        #expect(latin.first?.catalog?.id == 11288)
        #expect(Set(latin.first?.people.map(\.id) ?? []) == ["en", "ru"])
        #expect(cyrillic.count == 2)
        #expect(cyrillic.first?.id == latin.first?.id)
    }

    @Test func localAliasesWithDistinctIdentitiesAreNotJoinedByPublishedNames() throws {
        let english = LibraryPerson(try person("en", "Tom Hanks", tmdb: 31))
        let russian = LibraryPerson(try person("ru", "Том Хэнкс", tmdb: 999))
        let matches = PersonLibrary.aliases(of: english, in: [russian], catalogID: english.identity,
                                             names: ["Том Хэнкс"])
        #expect(matches.map(\.id) == ["en"])
    }

    @Test func anIMDbLinkJoinsConflictingTMDBRecordsAndKeepsTheNamesakeSeparate() throws {
        let english = LibraryPerson(try person("en", "Chris Evans", tmdb: 1212362, imdb: "nm0262635",
                                               birthday: "1981-06-12T21:00:00Z"))
        let russian = LibraryPerson(try person("ru", "Крис Эванс", tmdb: 16828, imdb: "nm0262635",
                                               birthday: "1981-06-12T21:00:00Z"))
        let namesake = LibraryPerson(try person("other", "Крис Эванс", tmdb: 1212362, imdb: "nm0262632",
                                                birthday: "1966-04-01T00:00:00Z"))
        let directory = PersonDirectory(.init(fetchedAt: .now, people: [english, russian, namesake]))
        let catalog = [SeerrPersonSearchResult(id: 16828, name: "Крис Эванс")]

        let fromLibrary = PersonSearchHit.merge(local: [english, russian, namesake], catalog: catalog,
                                                directory: directory, russian: true)
        let fromCatalog = PersonSearchHit.merge(local: [], catalog: catalog, directory: directory, russian: true)

        #expect(fromLibrary.count == 2)
        #expect(fromCatalog.count == 1)
        for hits in [fromLibrary, fromCatalog] {
            #expect(hits.first?.name == "Крис Эванс")
            #expect(hits.first?.person?.id == "ru")
            #expect(hits.first?.tmdbID == 16828)
            #expect(Set(hits.first?.people.map(\.id) ?? []) == ["en", "ru"])
        }
        #expect(fromLibrary.last?.people.map(\.id) == ["other"])

        let unrelatedCatalog = [SeerrPersonSearchResult(id: 999, name: "Крис Эванс")]
        let unmatched = PersonSearchHit.merge(local: [english, russian], catalog: unrelatedCatalog,
                                               directory: directory, russian: true)
        #expect(unmatched.count == 2)
        #expect(unmatched.first?.catalog == nil)
    }

    @Test func conflictingLocalBirthdaysPreventUsingAnIMDbLinkToOverrideTMDB() throws {
        let first = LibraryPerson(try person("first", "Chris Evans", tmdb: 16828, imdb: "nm0262635",
                                             birthday: "1981-06-12T21:00:00Z"))
        let second = LibraryPerson(try person("second", "Крис Эванс", tmdb: 1212362, imdb: "nm0262635",
                                              birthday: "1966-04-01T00:00:00Z"))
        let matches = PersonLibrary.aliases(of: first, in: [second], catalogID: first.identity, names: [])
        #expect(matches.map(\.id) == ["first"])
    }

    @Test func searchJoinsMadsenAndRossTranslationsWithoutJoiningOtherPeople() throws {
        let rows = try [
            person("madsen-ru", "Майкл Медсен", tmdb: 147, imdb: "nm0000514", birthday: "1957-09-24"),
            person("madsen-en", "Michael Madsen", tmdb: 224610, imdb: "nm0000514", birthday: "1957-09-24"),
            person("ross-ru", "Мэтт Росс", tmdb: 11154, imdb: "nm0743671", birthday: "1970-01-02"),
            person("ross-en", "Matt Ross", tmdb: 1540621, imdb: "nm0743671", birthday: "1970-01-02"),
            person("brandon", "Matthew Brandon", tmdb: 1454290, imdb: "nm0743671", birthday: "1970-01-02"),
            person("reynolds", "Ryan Reynolds", tmdb: 10859, imdb: "nm0005351", birthday: "1976-08-22"),
            person("sydney", "Sydney Ryan", tmdb: 1869299, imdb: "nm0005351", birthday: "1976-08-22"),
        ].map(LibraryPerson.init)
        let directory = PersonDirectory(.init(fetchedAt: .now, people: rows))
        let catalog = [SeerrPersonSearchResult(id: 147, name: "Майкл Медсен"),
                       SeerrPersonSearchResult(id: 11154, name: "Мэтт Росс"),
                       SeerrPersonSearchResult(id: 1869299, name: "Sydney Ryan")]
        let hits = PersonSearchHit.merge(local: Array(rows.reversed()), catalog: catalog,
                                         directory: directory, russian: true)
        let groups = Set(hits.map { Set($0.people.map(\.id)) })

        #expect(groups == [["madsen-ru", "madsen-en"], ["ross-ru", "ross-en"],
                           ["brandon"], ["reynolds"], ["sydney"]])
        #expect(hits.first { $0.tmdbID == 147 }?.name == "Майкл Медсен")
        #expect(hits.first { $0.tmdbID == 11154 }?.name == "Мэтт Росс")
        #expect(hits.first { $0.tmdbID == 1869299 }?.person?.id == "sydney")

        let fromCatalog = PersonSearchHit.merge(local: [], catalog: catalog, directory: directory, russian: true)
        #expect(Set(fromCatalog.map { Set($0.people.map(\.id)) }) == [
            ["madsen-ru", "madsen-en"], ["ross-ru", "ross-en"], ["sydney"],
        ])
    }

    @Test func anUnverifiedIMDBDoesNotMergeDifferentNamesOrIdenticalNamesakes() throws {
        let reynolds = LibraryPerson(try person("ryan", "Ryan Reynolds", tmdb: 10859, imdb: "nm0005351",
                                                birthday: "1976-08-22"))
        let sydney = LibraryPerson(try person("sydney", "Sydney Ryan", imdb: "nm0005351",
                                              birthday: "1976-08-22"))
        let first = LibraryPerson(try person("first", "Raúl Castillo", tmdb: 17857, imdb: "nm1950004",
                                             birthday: "1977-08-29"))
        let second = LibraryPerson(try person("second", "Raúl Castillo", tmdb: 557579, imdb: "nm1950004",
                                              birthday: "1977-08-29"))

        #expect(PersonLibrary.aliases(of: reynolds, in: [sydney], catalogID: reynolds.identity,
                                      names: []).map(\.id) == ["ryan"])
        #expect(PersonLibrary.aliases(of: first, in: [second], catalogID: first.identity,
                                      names: []).map(\.id) == ["first"])
    }

    @Test func articlesComeFromBothPersonIDsWithEpisodesBeyondTheFirstPage() async throws {
        let spy = ItemsSpy()
        let englishFilm = try item("english", type: "Movie")
        let russianFilm = try item("russian", type: "Movie")
        let episodes = try (0...PersonLibrary.pageSize).map { try item("e\($0)", type: "Episode") }
        spy.itemsByPerson = [
            "en": [.movie: [englishFilm], .episode: Array(episodes.dropLast())],
            "ru": [.movie: [russianFilm, englishFilm], .episode: Array(episodes.suffix(1))],
        ]
        let results = await PersonLibrary.load(itemService: spy, userID: "u", personIDs: ["ru", "en", "ru"])
        #expect(results.movies.map(\.id) == ["english", "russian"])
        #expect(results.episodes.map(\.id) == episodes.map(\.id))
        #expect(spy.queries.filter { $0.ids == nil }.allSatisfy { $0.personIDs == ["en", "ru"] })
        #expect(spy.queries.contains { $0.includeItemTypes == [.episode] && $0.startIndex == PersonLibrary.pageSize })
    }

    // MARK: - resolvePersonID

    @Test func knownJellyfinIDSkipsTheNameSearch() async throws {
        let spy = ItemsSpy()
        let resolved = await PersonLibrary.resolvePersonID(
            itemService: spy, userID: "u", jellyfinPersonID: "person-7", name: "Mindy Kaling", tmdbID: 55638
        )
        #expect(resolved == "person-7")
        #expect(spy.personSearches.isEmpty)
    }

    @Test func seerrSourcedPageResolvesThroughTheNameSearch() async throws {
        let spy = ItemsSpy()
        spy.persons = [try person("p1", "Mindy Kaling", tmdb: 55638)]
        let resolved = await PersonLibrary.resolvePersonID(
            itemService: spy, userID: "u", jellyfinPersonID: nil, name: "Mindy Kaling", tmdbID: 55638
        )
        #expect(resolved == "p1")
        #expect(spy.personSearches == ["Mindy Kaling"])
    }

    @Test func failedPersonSearchResolvesToNothing() async throws {
        let spy = ItemsSpy()
        spy.throwOnPersonSearch = true
        let resolved = await PersonLibrary.resolvePersonID(
            itemService: spy, userID: "u", jellyfinPersonID: nil, name: "Mindy Kaling", tmdbID: 55638
        )
        #expect(resolved == nil)
    }

    // MARK: - load

    @Test func loadSplitsTheThreeTypesAndScopesEachQueryToThePerson() async throws {
        let spy = ItemsSpy()
        spy.itemsByType = [
            .movie: [try item("m1", type: "Movie")],
            .series: [try item("s1", type: "Series")],
            .episode: [try item("e1", type: "Episode"), try item("e2", type: "Episode")],
        ]

        let results = await PersonLibrary.load(itemService: spy, userID: "u", personID: "p1")

        #expect(results.movies.map(\.id) == ["m1"])
        #expect(results.series.map(\.id) == ["s1"])
        #expect(results.episodes.map(\.id) == ["e1", "e2"])
        #expect(!results.isEmpty)
        #expect(spy.queries.count == 3)
        #expect(spy.queries.allSatisfy { $0.personIDs == ["p1"] })
        #expect(spy.queries.allSatisfy { $0.limit == PersonLibrary.pageSize })
    }

    @Test func expandedShelvesKeepGuestEpisodeInsteadOfAddingItsSeries() async throws {
        let spy = ItemsSpy()
        let films = try (0...PersonLibrary.pageSize).map { try item("m\($0)", type: "Movie") }
        let guestEpisode = try JSONDecoder().decode(
            JellyfinItem.self,
            from: Data(#"{"Id":"e1","Name":"Guest episode","Type":"Episode","SeriesId":"guest-show","SeasonId":"s2","ParentIndexNumber":2,"IndexNumber":4}"#.utf8)
        )
        spy.itemsByType = [.movie: films, .episode: [guestEpisode]]
        spy.itemsByID = ["guest-show": try item("guest-show", type: "Series")]

        let results = await PersonLibrary.load(itemService: spy, userID: "u", personID: "p1")

        #expect(results.movies.map(\.id) == films.map(\.id))
        #expect(results.series.isEmpty)
        #expect(results.episodes.map(\.id) == ["e1"])
        #expect(results.episodes.first?.seasonId == "s2")
        #expect(results.episodes.first?.indexNumber == 4)
        #expect(spy.queries.allSatisfy { $0.ids == nil })
        #expect(spy.queries.contains { $0.includeItemTypes == [.movie] && $0.startIndex == PersonLibrary.pageSize })
    }

    @Test func guestCreditsAcrossAliasesKeepEachEpisodeAndSeparateRegularSeries() async throws {
        let spy = ItemsSpy()
        let guest = try JSONDecoder().decode(JellyfinItem.self, from: Data(
            #"{"Id":"g","Name":"Guest","Type":"Series","People":[{"Id":"ru","Name":"Гость","Type":"GuestStar"}]}"#.utf8))
        let episode = JellyfinItem(id: "e1", name: "One", type: .episode, seriesId: "g", seasonId: "s1")
        spy.itemsByPerson = [
            "en": [.series: [try item("regular", type: "Series")],
                   .episode: [episode, JellyfinItem(id: "r1", name: "Pilot", type: .episode, seriesId: "regular")]],
            "ru": [.series: [guest],
                   .episode: [episode, JellyfinItem(id: "e2", name: "Two", type: .episode, seriesId: "g", seasonId: "s2")]]
        ]
        let results = await PersonLibrary.load(itemService: spy, userID: "u", personIDs: ["ru", "en"])
        #expect(results.series.map(\.id) == ["regular"])
        #expect(results.episodes.map(\.id) == ["e1", "e2"])
        #expect(results.episodes.map(\.seasonId) == ["s1", "s2"])
        #expect(spy.queries.count == 3)

        let selected = try #require(results.episodes.last)
        let service = DetailViewModelRefreshSeasonsTests.MockItemService()
        service.seasons = ["s1", "s2"].map { JellyfinItem(id: $0, name: $0, type: .season) }
        service.episodesBySeason = ["s1": [episode], "s2": [selected]]
        let detail = DetailViewModel(
            item: JellyfinItem(seriesStub: try #require(selected.seriesId), name: "Guest"),
            itemService: service, imageService: JellyfinImageService(baseURLProvider: { nil }),
            userID: "u", initialEpisode: selected
        )
        await detail.loadSeasons()
        #expect(detail.selectedSeasonID == "s2")
        #expect(detail.currentEpisodeID == "e2")
    }

    /// One failing row must not take the other two with it.
    @Test func aFailingRowLeavesTheOthersStanding() async throws {
        let spy = ItemsSpy()
        spy.itemsByType = [.movie: [try item("m1", type: "Movie")]]
        spy.throwForTypes = [.episode]

        let results = await PersonLibrary.load(itemService: spy, userID: "u", personID: "p1")

        #expect(results.movies.map(\.id) == ["m1"])
        #expect(results.episodes.isEmpty)
    }

    @Test func emptyLibraryReportsEmpty() async throws {
        let results = await PersonLibrary.load(itemService: ItemsSpy(), userID: "u", personID: "p1")
        #expect(results.isEmpty)
    }

    // MARK: - Missing entries

    /// A server with "display missing episodes" on returns episodes it holds no file for. They
    /// cannot be opened or played, so a row headed "in Your Library" must not carry them.
    @Test func virtualEpisodesAreKeptOutOfTheRows() async throws {
        let spy = ItemsSpy()
        spy.itemsByType = [
            .episode: [
                try item("real", type: "Episode", locationType: "FileSystem"),
                try item("missing", type: "Episode", locationType: "Virtual"),
            ],
        ]

        let results = await PersonLibrary.load(itemService: spy, userID: "u", personID: "p1")

        #expect(results.episodes.map(\.id) == ["real"])
    }

    /// The row is gone rather than showing a title that isn't there, which is what the reporter saw.
    @Test func aRowOfNothingButMissingEpisodesDisappears() async throws {
        let spy = ItemsSpy()
        spy.itemsByType = [.episode: [try item("missing", type: "Episode", locationType: "Virtual")]]

        let results = await PersonLibrary.load(itemService: spy, userID: "u", personID: "p1")

        #expect(results.episodes.isEmpty)
        #expect(results.isEmpty)
    }

    /// Cheaper than filtering a full row away afterwards; the row limit gets spent on real titles.
    @Test func theEpisodeQueryAsksTheServerToDropMissingOnes() async throws {
        let spy = ItemsSpy()
        _ = await PersonLibrary.load(itemService: spy, userID: "u", personID: "p1")

        let episodeQuery = spy.queries.first { $0.includeItemTypes == [.episode] }
        #expect(episodeQuery?.isMissing == false)
        // IsMissing is an episode filter; sending it on the other two would be noise.
        #expect(spy.queries.filter { $0.includeItemTypes != [.episode] }.allSatisfy { $0.isMissing == nil })
    }

    @Test func locationTypeDecodesFromTheServerField() throws {
        #expect(try item("a", type: "Episode", locationType: "Virtual").isVirtual)
        #expect(try !item("b", type: "Episode", locationType: "FileSystem").isVirtual)
        #expect(try !item("c", type: "Episode").isVirtual)
    }

    private func item(_ id: String, type: String, locationType: String? = nil) throws -> JellyfinItem {
        let location = locationType.map { #","LocationType":"\#($0)""# } ?? ""
        return try JSONDecoder().decode(
            JellyfinItem.self,
            from: Data(#"{"Id":"\#(id)","Name":"\#(id)","Type":"\#(type)"\#(location)}"#.utf8)
        )
    }

    final class ItemsSpy: JellyfinItemServiceProtocol, @unchecked Sendable {
        var directoryGate: AsyncStream<Void>?
        var directoryRefreshGate: AsyncStream<Void>?
        var episodesGate: AsyncStream<Void>?
        var persons: [JellyfinItem] = []
        var throwOnPersonSearch = false
        var personSearches: [String] = []
        var itemsByType: [ItemType: [JellyfinItem]] = [:]
        var itemsByID: [String: JellyfinItem] = [:]
        var throwForTypes: Set<ItemType> = []
        var queries: [ItemQuery] = []
        var details: [String: JellyfinItem] = [:]
        var itemsByPerson: [String: [ItemType: [JellyfinItem]]] = [:]
        var directory: PersonDirectory?
        var directoryOnRefresh: PersonDirectory?
        private(set) var favoriteWrites: [(itemID: String, isFavorite: Bool)] = []

        func getItemDetail(userID: String, itemID: String) async throws -> JellyfinItem {
            guard let item = details[itemID] else { throw Boom() }
            return item
        }
        func getLocalTrailers(userID: String, itemID: String) async throws -> [JellyfinItem] { [] }
        func getSpecialFeatures(userID: String, itemID: String) async throws -> [JellyfinItem] { [] }
        func getSeasons(seriesID: String, userID: String) async throws -> JellyfinItemsResponse { throw Boom() }
        func getEpisodes(seriesID: String, seasonID: String, userID: String) async throws -> JellyfinItemsResponse { throw Boom() }
        func getSimilarItems(itemID: String, userID: String, limit: Int) async throws -> JellyfinItemsResponse { throw Boom() }
        func getPlaylistItems(playlistID: String, userID: String, startIndex: Int, limit: Int) async throws -> JellyfinItemsResponse { throw Boom() }
        func setFavorite(userID: String, itemID: String, isFavorite: Bool) async throws {
            favoriteWrites.append((itemID, isFavorite))
        }
        func setPlayed(userID: String, itemID: String, isPlayed: Bool) async throws {}
        func setRating(userID: String, itemID: String, rating: Double?) async throws {}
        func clearPlaybackPosition(userID: String, itemID: String) async throws {}
        func getCollectionItems(userID: String, query: ItemQuery) async throws -> JellyfinItemsResponse {
            queries.append(query)
            let type = query.includeItemTypes?.first
            if type == .episode, let episodesGate { for await _ in episodesGate {} }
            if let type, throwForTypes.contains(type) { throw Boom() }
            let personItems = type.map { type in
                (query.personIDs ?? []).flatMap { itemsByPerson[$0]?[type] ?? [] }
            } ?? []
            let items = query.ids.map { ids in ids.compactMap { itemsByID[$0] } }
                ?? (!itemsByPerson.isEmpty ? personItems : type.flatMap { itemsByType[$0] } ?? [])
            let page = items.dropFirst(query.startIndex ?? 0).prefix(query.limit ?? items.count)
            return JellyfinItemsResponse(items: Array(page), totalRecordCount: items.count)
        }
        func findByTmdbID(userID: String, tmdbID: Int, searchTerm: String?) async throws -> JellyfinItem? { nil }
        func findByProviderIDs(userID: String, tmdbID: Int?, tvdbID: Int?, imdbID: String?, includeItemTypes: [ItemType], searchTerm: String?) async throws -> JellyfinItem? { nil }
        func searchPersons(userID: String, name: String, limit: Int) async throws -> [JellyfinItem] {
            personSearches.append(name)
            if throwOnPersonSearch { throw Boom() }
            return persons
        }
        func peopleDirectory(userID: String, serverID: String, refresh: Bool) async -> PersonDirectory? {
            if let gate = refresh ? directoryRefreshGate : directoryGate { for await _ in gate {} }
            return refresh ? directoryOnRefresh ?? directory : directory
        }
        func deleteItem(itemID: String) async throws {}

        private struct Boom: Error {}
    }
}
