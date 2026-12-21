import Testing
import Foundation
@testable import Mediaflow

/// The person page has two independent halves. It must stay useful when either one is missing:
/// without Seerr it falls back to Jellyfin's own person item plus the library rows, and a Seerr
/// outage must never cost the rows (upstream #57).
@MainActor
struct PersonDetailViewModelTests {
    private func makeViewModel(
        items: PersonLibraryTests.ItemsSpy,
        media: MediaSpy = MediaSpy(),
        search: SearchSpy = SearchSpy(),
        seerrConnected: Bool = true,
        userID: String? = "u"
    ) -> PersonDetailViewModel {
        PersonDetailViewModel(
            itemService: items,
            mediaService: media,
            searchService: search,
            isSeerrConnected: seerrConnected,
            userID: userID,
            russian: false
        )
    }

    private func item(_ id: String, name: String, type: String, overview: String? = nil, tmdbID: Int? = nil,
                      imdbID: String? = nil, birthday: String? = nil) throws -> JellyfinItem {
        var object: [String: Any] = ["Id": id, "Name": name, "Type": type]
        if let overview { object["Overview"] = overview }
        if let birthday { object["PremiereDate"] = birthday }
        var providers: [String: String] = [:]
        if let tmdbID { providers["Tmdb"] = String(tmdbID) }
        if let imdbID { providers["Imdb"] = imdbID }
        if !providers.isEmpty { object["ProviderIds"] = providers }
        return try JSONDecoder().decode(
            JellyfinItem.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
    }

    @Test func withoutSeerrTheProfileComesFromJellyfin() async throws {
        let spy = PersonLibraryTests.ItemsSpy()
        spy.details = ["p1": try item("p1", name: "Mindy Kaling", type: "Person", overview: "An actress.")]
        spy.itemsByType = [.movie: [try item("m1", name: "Late Night", type: "Movie")]]

        let vm = makeViewModel(items: spy, seerrConnected: false)
        await vm.load(tmdbID: nil, jellyfinPersonID: "p1", name: "Mindy Kaling")

        #expect(vm.profile?.name == "Mindy Kaling")
        #expect(vm.profile?.biography == "An actress.")
        #expect(vm.profile?.jellyfinPersonID == "p1")
        #expect(vm.library.movies.map(\.id) == ["m1"])
        #expect(vm.errorMessage == nil)
        // No Seerr means no filmography to report as empty, so the section goes without a word.
        #expect(vm.filmographyState == .hidden)
        #expect(vm.filmography.isEmpty)
    }

    @Test func exactJellyfinPersonAndTitlesAreVisibleBeforeSeerrResponds() async throws {
        let spy = PersonLibraryTests.ItemsSpy()
        spy.details = ["p1": try item("p1", name: "Matt Damon", type: "Person", overview: "Local", tmdbID: 1892)]
        spy.itemsByType = [.movie: [try item("m1", name: "Interstellar", type: "Movie")]]
        let media = MediaSpy()
        let gate = AsyncStream<Void>.makeStream()
        media.personGate = gate.stream
        media.detail = try JSONDecoder().decode(SeerrPersonDetail.self, from: Data(
            #"{"id":1892,"name":"Matt Damon","biography":"Catalog","profilePath":"/actor.jpg"}"#.utf8))
        let vm = makeViewModel(items: spy, media: media)
        let work = Task { await vm.load(tmdbID: nil, jellyfinPersonID: "p1", name: "Matt Damon") }
        defer { gate.continuation.finish(); work.cancel() }
        for _ in 0..<400 where vm.library.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.isLoading)
        #expect(vm.profile?.jellyfinPersonID == "p1")
        #expect(vm.profile?.biography == "Local")
        #expect(vm.library.movies.map(\.id) == ["m1"])
        gate.continuation.finish()
        await work.value
        #expect(!vm.isLoading)
        #expect(vm.profile?.biography == "Catalog")
        #expect(vm.profile?.tmdbProfilePath == "/actor.jpg")
        #expect(vm.library.movies.map(\.id) == ["m1"])
        #expect(spy.queries.count == 3)
    }

    @Test func bothLocalizedCreditsOpenTheSameWorksWithoutSeerr() async throws {
        let spy = PersonLibraryTests.ItemsSpy()
        let english = try item("p-en", name: "Johnny Depp", type: "Person", tmdbID: 85)
        let russian = try item("p-ru", name: "Джонни Депп", type: "Person", tmdbID: 85)
        spy.details = [english.id: english, russian.id: russian]
        spy.directory = PersonDirectory(.init(fetchedAt: .now, people: [english, russian].map(LibraryPerson.init)))
        spy.itemsByPerson = [
            english.id: [.movie: [try item("m-en", name: "Film from the English credit", type: "Movie")]],
            russian.id: [.series: [try item("s-ru", name: "Series from the Russian credit", type: "Series")]],
        ]
        for credit in [english, russian] {
            let vm = PersonDetailViewModel(itemService: spy, mediaService: MediaSpy(), searchService: SearchSpy(),
                                           isSeerrConnected: false, userID: "u", serverID: "s", russian: true)
            await vm.load(tmdbID: nil, jellyfinPersonID: credit.id, name: credit.name)
            #expect(vm.profile?.name == "Джонни Депп")
            #expect(vm.library.movies.map(\.id) == ["m-en"])
            #expect(vm.library.series.map(\.id) == ["s-ru"])
        }
    }

    @Test(arguments: [false, true])
    func bothChrisEvansCreditsLoadTheSameLibraryAndVerifiedFilmography(coldDirectory: Bool) async throws {
        let spy = PersonLibraryTests.ItemsSpy()
        let english = try item("p-en", name: "Chris Evans", type: "Person", tmdbID: 1212362,
                               imdbID: "nm0262635", birthday: "1981-06-12T21:00:00Z")
        let russian = try item("p-ru", name: "Крис Эванс", type: "Person", tmdbID: 16828,
                               imdbID: "nm0262635", birthday: "1981-06-12T21:00:00Z")
        spy.details = [english.id: english, russian.id: russian]
        let directory = PersonDirectory(.init(fetchedAt: .now, people: [english, russian].map(LibraryPerson.init)))
        if coldDirectory { spy.directoryOnRefresh = directory } else { spy.directory = directory }
        spy.itemsByPerson = [
            english.id: [.movie: [try item("m-en", name: "Достать ножи", type: "Movie", tmdbID: 546554)]],
            russian.id: [.movie: [try item("m-ru", name: "Сотовый", type: "Movie", tmdbID: 9759)]],
        ]
        let media = MediaSpy()
        let decoder = JSONDecoder()
        media.detailsByID = [
            1212362: try decoder.decode(SeerrPersonDetail.self, from: Data(
                #"{"id":1212362,"name":"Крис Эванс","imdbId":"nm0262632","biography":"Namesake"}"#.utf8)),
            16828: try decoder.decode(SeerrPersonDetail.self, from: Data(
                #"{"id":16828,"name":"Крис Эванс","imdbId":"nm0262635","birthday":"1981-06-13","biography":"Actor"}"#.utf8)),
        ]
        media.credits = try decoder.decode(SeerrPersonCredits.self, from: Data(
            #"{"cast":[{"id":546554,"mediaType":"movie","title":"Knives Out"}]}"#.utf8))

        for credit in [english, russian] {
            let vm = PersonDetailViewModel(itemService: spy, mediaService: media, searchService: SearchSpy(),
                                           isSeerrConnected: true, userID: "u", serverID: "s", russian: true)
            await vm.load(tmdbID: nil, jellyfinPersonID: credit.id, name: credit.name)
            #expect(vm.profile?.name == "Крис Эванс")
            #expect(vm.profile?.biography == "Actor")
            #expect(vm.profile?.jellyfinPersonID == russian.id)
            #expect(Set(vm.library.movies.map(\.id)) == ["m-en", "m-ru"])
            #expect(Set(vm.filmography) == Set(vm.library.movies.map(PersonFilmographyEntry.library)))
            #expect(vm.filmographyState == .loaded)
        }
    }

    @Test func mattRossProfileCollectsBothCreditsAndLeavesOutMatthewBrandon() async throws {
        let spy = PersonLibraryTests.ItemsSpy()
        let english = try item("p-en", name: "Matt Ross", type: "Person", tmdbID: 1540621,
                               imdbID: "nm0743671", birthday: "1970-01-02")
        let russian = try item("p-ru", name: "Мэтт Росс", type: "Person", tmdbID: 11154,
                               imdbID: "nm0743671", birthday: "1970-01-02")
        let brandon = try item("p-other", name: "Matthew Brandon", type: "Person", tmdbID: 1454290,
                               imdbID: "nm0743671", birthday: "1970-01-02")
        let people = [english, russian, brandon]
        spy.details = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0) })
        spy.directory = PersonDirectory(.init(fetchedAt: .now, people: people.map(LibraryPerson.init)))
        spy.itemsByPerson = [
            english.id: [.movie: [try item("m-psycho", name: "Американский психопат", type: "Movie")]],
            russian.id: [.movie: [try item("m-aviator", name: "Авиатор", type: "Movie")]],
            brandon.id: [.movie: [try item("m-eagle", name: "Эдди «Орёл»", type: "Movie")]],
        ]
        let decoder = JSONDecoder()
        let media = MediaSpy()
        media.detailsByID = [
            1540621: try decoder.decode(SeerrPersonDetail.self, from: Data(
                #"{"id":1540621,"name":"Matt Ross","imdbId":"nm5350406"}"#.utf8)),
            11154: try decoder.decode(SeerrPersonDetail.self, from: Data(
                #"{"id":11154,"name":"Мэтт Росс","imdbId":"nm0743671","biography":"Ross","alsoKnownAs":["Matthew Ross","Matthew Brandon Ross"]}"#.utf8)),
            1454290: try decoder.decode(SeerrPersonDetail.self, from: Data(
                #"{"id":1454290,"name":"Matthew Brandon","imdbId":"nm7141912","biography":"Brandon"}"#.utf8)),
        ]

        for credit in [english, russian] {
            let vm = PersonDetailViewModel(itemService: spy, mediaService: media, searchService: SearchSpy(),
                                           isSeerrConnected: true, userID: "u", serverID: "s", russian: true)
            await vm.load(tmdbID: nil, jellyfinPersonID: credit.id, name: credit.name)
            #expect(vm.profile?.name == "Мэтт Росс")
            #expect(vm.profile?.biography == "Ross")
            #expect(vm.profile?.jellyfinPersonID == russian.id)
            #expect(Set(vm.library.movies.map(\.id)) == ["m-aviator", "m-psycho"])
        }

        let separate = makeViewModel(items: spy, media: media)
        await separate.load(tmdbID: 1454290, jellyfinPersonID: brandon.id, name: brandon.name)
        #expect(separate.profile?.biography == "Brandon")
        #expect(separate.library.movies.map(\.id) == ["m-eagle"])
    }

    @Test(arguments: [false, true])
    func copiedRyanReynoldsIMDbKeepsBothPeopleAndTheirFilmographiesSeparate(coldDirectory: Bool) async throws {
        let spy = PersonLibraryTests.ItemsSpy()
        let ryan = try item("ryan", name: "Ryan Reynolds", type: "Person", tmdbID: 10859,
                            imdbID: "nm0005351", birthday: "1976-08-22")
        let sydney = try item("sydney", name: "Sydney Ryan", type: "Person", tmdbID: 1869299,
                              imdbID: "nm0005351", birthday: "1976-08-22")
        spy.details = [ryan.id: ryan, sydney.id: sydney]
        let directory = PersonDirectory(.init(fetchedAt: .now, people: [ryan, sydney].map(LibraryPerson.init)))
        if coldDirectory { spy.directoryOnRefresh = directory } else { spy.directory = directory }
        spy.itemsByPerson = [
            ryan.id: [.movie: [try item("ryan-work", name: "Главный герой", type: "Movie")]],
            sydney.id: [.episode: [try item("sydney-work", name: "Sydney's credit", type: "Episode")]],
        ]
        let decoder = JSONDecoder()
        let media = MediaSpy()
        media.detailsByID = [
            10859: try decoder.decode(SeerrPersonDetail.self, from: Data(
                #"{"id":10859,"name":"Райан Рейнольдс","imdbId":"nm0005351","biography":"Reynolds","alsoKnownAs":["Ryan Rodney Reynolds"]}"#.utf8)),
            1869299: try decoder.decode(SeerrPersonDetail.self, from: Data(
                #"{"id":1869299,"name":"Sydney Ryan","imdbId":"nm4012139","biography":"Ryan"}"#.utf8)),
        ]

        let reynolds = makeViewModel(items: spy, media: media)
        await reynolds.load(tmdbID: nil, jellyfinPersonID: ryan.id, name: ryan.name)
        #expect(reynolds.profile?.jellyfinPersonID == ryan.id)
        #expect(reynolds.profile?.biography == "Reynolds")
        #expect(reynolds.library.movies.map(\.id) == ["ryan-work"])
        #expect(reynolds.library.episodes.isEmpty)

        let separate = makeViewModel(items: spy, media: media)
        await separate.load(tmdbID: 1869299, jellyfinPersonID: sydney.id, name: sydney.name)
        #expect(separate.profile?.jellyfinPersonID == sydney.id)
        #expect(separate.profile?.biography == "Ryan")
        #expect(separate.library.movies.isEmpty)
        #expect(separate.library.episodes.map(\.id) == ["sydney-work"])
        #expect(separate.filmographyState == .loaded)
    }

    /// Nothing from either side is the only case that still deserves the error screen.
    @Test func withoutSeerrAndWithoutAnyJellyfinDataTheErrorRemains() async throws {
        let spy = PersonLibraryTests.ItemsSpy()

        let vm = makeViewModel(items: spy, seerrConnected: false)
        await vm.load(tmdbID: nil, jellyfinPersonID: "missing", name: "Nobody")

        #expect(vm.profile == nil)
        #expect(vm.library.isEmpty)
        #expect(vm.errorMessage != nil)
    }

    @Test func aSeerrOutageStillLeavesTheLibraryRows() async throws {
        let spy = PersonLibraryTests.ItemsSpy()
        spy.details = ["p1": try item("p1", name: "Mindy Kaling", type: "Person")]
        spy.itemsByType = [.episode: [try item("e1", name: "Pilot", type: "Episode")]]
        let media = MediaSpy()
        media.throwOnPerson = true

        let vm = makeViewModel(items: spy, media: media)
        await vm.load(tmdbID: 55638, jellyfinPersonID: "p1", name: "Mindy Kaling")

        #expect(vm.library.episodes.map(\.id) == ["e1"])
        #expect(vm.errorMessage == nil)
        #expect(vm.profile?.jellyfinPersonID == "p1")
        // Seerr was asked and failed, which the page says rather than hides.
        #expect(vm.filmographyState != .hidden)
        #expect(vm.filmographyState != .loaded)
    }

    @Test func withSeerrTheProfileAndFilmographyComeFromTMDB() async throws {
        let spy = PersonLibraryTests.ItemsSpy()
        spy.itemsByType = [.movie: [try item("m1", name: "Late Night", type: "Movie", tmdbID: 1)]]
        spy.persons = [try JSONDecoder().decode(
            JellyfinItem.self,
            from: Data(#"{"Id":"p1","Name":"Mindy Kaling","Type":"Person","ProviderIds":{"Tmdb":"55638"}}"#.utf8)
        )]
        let media = MediaSpy()
        media.detail = try JSONDecoder().decode(
            SeerrPersonDetail.self,
            from: Data(#"{"id":55638,"name":"Mindy Kaling","biography":"From TMDB","profilePath":"/mk.jpg"}"#.utf8)
        )
        media.credits = try JSONDecoder().decode(
            SeerrPersonCredits.self,
            from: Data(#"{"cast":[{"id":1,"mediaType":"movie","title":"Late Night","posterPath":"/a.jpg"}]}"#.utf8)
        )

        let vm = makeViewModel(items: spy, media: media)
        await vm.load(tmdbID: 55638, jellyfinPersonID: nil, name: "Mindy Kaling")

        #expect(vm.profile?.biography == "From TMDB")
        #expect(vm.profile?.tmdbProfilePath == "/mk.jpg")
        #expect(vm.filmography.map(\.id) == ["movie-1"])
        guard case .library(let localTitle) = vm.filmography.first else {
            Issue.record("The filmography should open the Jellyfin copy of an available credit")
            return
        }
        #expect(localTitle.id == "m1")
        #expect(vm.filmographyState == .loaded)
        // The page came from Seerr, so the library rows had to resolve the person by name.
        #expect(vm.library.movies.map(\.id) == ["m1"])
    }

    /// Credits are decoration; losing them must not lose the profile that did load.
    @Test func failedCreditsKeepTheProfile() async throws {
        let spy = PersonLibraryTests.ItemsSpy()
        let media = MediaSpy()
        media.detail = try JSONDecoder().decode(
            SeerrPersonDetail.self,
            from: Data(#"{"id":55638,"name":"Mindy Kaling"}"#.utf8)
        )
        media.throwOnCredits = true

        let vm = makeViewModel(items: spy, media: media)
        await vm.load(tmdbID: 55638, jellyfinPersonID: nil, name: "Mindy Kaling")

        #expect(vm.profile?.name == "Mindy Kaling")
        #expect(vm.filmography.isEmpty)
        #expect(vm.errorMessage == nil)
    }

    @Test func filmographyDedupesCastAndCrewAndKeepsPosterlessCredits() throws {
        let credits = try JSONDecoder().decode(
            SeerrPersonCredits.self,
            from: Data(#"""
            {"cast":[{"id":1,"mediaType":"movie","title":"B","posterPath":"/b.jpg","releaseDate":"2019-01-01"},
                     {"id":2,"mediaType":"movie","title":"No Poster"}],
             "crew":[{"id":1,"mediaType":"movie","title":"B","posterPath":"/b.jpg","releaseDate":"2019-01-01"},
                     {"id":1,"mediaType":"tv","name":"A","posterPath":"/a.jpg","firstAirDate":"2021-01-01"}]}
            """#.utf8)
        )

        let result = PersonDetailViewModel.computeFilmography(from: credits)

        #expect(result.map(\.id) == ["tv-1", "movie-1", "movie-2"])
    }

    /// A library built from local metadata holds people with no provider id at all. Before
    /// upstream #143 that ended the page at the library rows: no filmography, no reason given.
    @Test func aPersonWithoutAProviderIDIsResolvedByName() async throws {
        let spy = PersonLibraryTests.ItemsSpy()
        spy.details = ["p1": try item("p1", name: "Mindy Kaling", type: "Person")]
        let search = SearchSpy()
        search.people = [SeerrPersonSearchResult(id: 55638, name: "Mindy Kaling")]
        let media = MediaSpy()
        media.detail = try JSONDecoder().decode(
            SeerrPersonDetail.self,
            from: Data(#"{"id":55638,"name":"Mindy Kaling","biography":"From TMDB"}"#.utf8)
        )
        media.credits = try JSONDecoder().decode(
            SeerrPersonCredits.self,
            from: Data(#"{"cast":[{"id":1,"mediaType":"movie","title":"Late Night","posterPath":"/a.jpg"}]}"#.utf8)
        )

        let vm = makeViewModel(items: spy, media: media, search: search)
        await vm.load(tmdbID: nil, jellyfinPersonID: "p1", name: "Mindy Kaling")

        #expect(search.queries == ["Mindy Kaling"])
        #expect(vm.filmography.map(\.id) == ["movie-1"])
        #expect(vm.filmographyState == .loaded)
    }

    /// The name search is the fallback, not the first move: a person the server did identify must
    /// not cost a search request.
    @Test func aProviderIDOnTheServerSkipsTheNameSearch() async throws {
        let spy = PersonLibraryTests.ItemsSpy()
        spy.details = ["p1": try JSONDecoder().decode(
            JellyfinItem.self,
            from: Data(#"{"Id":"p1","Name":"Mindy Kaling","Type":"Person","ProviderIds":{"Tmdb":"55638"}}"#.utf8)
        )]
        let search = SearchSpy()
        let media = MediaSpy()
        media.detail = try JSONDecoder().decode(
            SeerrPersonDetail.self,
            from: Data(#"{"id":55638,"name":"Mindy Kaling"}"#.utf8)
        )
        media.credits = try JSONDecoder().decode(SeerrPersonCredits.self, from: Data("{}".utf8))

        let vm = makeViewModel(items: spy, media: media, search: search)
        await vm.load(tmdbID: nil, jellyfinPersonID: "p1", name: "Mindy Kaling")

        #expect(search.queries.isEmpty)
        #expect(vm.filmographyState == .loaded)
    }

    /// Unresolvable with Seerr switched on is a different thing from Seerr switched off, and the
    /// page owes the viewer the difference rather than a silently missing section.
    @Test func anUnresolvablePersonExplainsTheMissingFilmography() async throws {
        let spy = PersonLibraryTests.ItemsSpy()
        spy.details = ["p1": try item("p1", name: "Mindy Kaling", type: "Person")]
        spy.itemsByType = [.movie: [try item("m1", name: "Late Night", type: "Movie")]]

        let vm = makeViewModel(items: spy, search: SearchSpy())
        await vm.load(tmdbID: nil, jellyfinPersonID: "p1", name: "Mindy Kaling")

        #expect(vm.filmographyState != .hidden)
        #expect(vm.filmographyState != .loaded)
        #expect(vm.library.movies.map(\.id) == ["m1"])
        // The library half carried the page, so nothing escalates to the error screen.
        #expect(vm.errorMessage == nil)
    }

    final class SearchSpy: SeerrSearchServiceProtocol, @unchecked Sendable {
        var people: [SeerrPersonSearchResult] = []
        private(set) var queries: [String] = []

        func search(query: String, page: Int) async throws -> SeerrSearchResults {
            queries.append(query)
            return SeerrSearchResults(people: people)
        }
    }

    final class MediaSpy: SeerrMediaServiceProtocol, @unchecked Sendable {
        var detail: SeerrPersonDetail?
        var personGate: AsyncStream<Void>?
        var detailsByID: [Int: SeerrPersonDetail] = [:]
        var credits: SeerrPersonCredits?
        var throwOnPerson = false
        var throwOnCredits = false

        func movieDetail(tmdbID: Int) async throws -> SeerrMovieDetail { throw Boom() }
        func tvDetail(tmdbID: Int) async throws -> SeerrTVDetail { throw Boom() }
        func tvSeasonDetail(tmdbID: Int, seasonNumber: Int) async throws -> SeerrSeasonDetail { throw Boom() }
        func collection(collectionID: Int) async throws -> SeerrCollection { throw Boom() }
        func recommendations(mediaType: SeerrMediaType, tmdbID: Int) async throws -> [SeerrMedia] { [] }
        func similar(mediaType: SeerrMediaType, tmdbID: Int) async throws -> [SeerrMedia] { [] }
        func ratings(mediaType: SeerrMediaType, tmdbID: Int) async throws -> SeerrRatings { throw Boom() }
        func personDetail(tmdbID: Int) async throws -> SeerrPersonDetail {
            if let personGate {
                for await _ in personGate {}
            }
            if throwOnPerson { throw Boom() }
            guard let detail = detailsByID[tmdbID] ?? detail else { throw Boom() }
            return detail
        }
        func personCredits(tmdbID: Int) async throws -> SeerrPersonCredits {
            if throwOnCredits || throwOnPerson { throw Boom() }
            guard let credits else { throw Boom() }
            return credits
        }
        func removeMovieFromRadarr(tmdbID: Int) async throws -> Bool { false }
        func removeSeriesFromSonarr(tmdbID: Int) async throws -> Bool { false }

        private struct Boom: Error {}
    }
}
