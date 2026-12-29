import Foundation
import Testing
@testable import Mediaflow

@MainActor
struct SharedTitleLinkTests {
    private let host = "share.mediaflow.test"
    private let origin = "22222222222222222222222222222222"
    private let otherServer = "33333333333333333333333333333333"
    private let itemID = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
    private let differentID = "dddddddddddddddddddddddddddddddd"

    #if os(tvOS)
    @Test(arguments: [ItemType.movie, .series])
    func televisionCodesUseTheAppRouterAndNoServerAddress(type: ItemType) throws {
        let media = try item(id: itemID, type: type, providers: ["Tmdb": "42"])
        let share = TitleDetailShare(item: media, serverID: origin, hasFullDetail: true, displayName: "Private")
        let link = try #require(SharedTitleLink(item: media, serverID: origin))
        let url = try #require(share.televisionURL)
        #expect(url.scheme == AppBrand.urlScheme)
        #expect(url.host == "share")
        #expect(!url.absoluteString.contains(origin))
        #expect(!url.absoluteString.contains("Private"))
        #expect(DeepLinkRequest.Destination.parse(url) == .sharedTitle(link))
        #expect(PlatformImage.qrCode(for: url) != nil)

        let calendar = try #require(SharedTitleLink(catalog: link.kind, tmdbID: 42))
        let calendarURL = try #require(calendar.url(host: nil))
        #expect(calendarURL.absoluteString == "mediaflow://catalog/v1/\(link.kind.rawValue)?tmdb=42")
        #expect(DeepLinkRequest.Destination.parse(calendarURL) == .sharedTitle(calendar))
        #expect(PlatformImage.qrCode(for: calendarURL) != nil)
        #expect(TitleDetailShare.text("Private").televisionURL == nil)
    }
    #endif

    @Test(arguments: [ItemType.movie, .series])
    func roundTrip(type: ItemType) throws {
        let item = try item(id: itemID, type: type, providers: ["Tmdb": "42", "Imdb": "TT0000400", "Tvdb": "56"])
        let link = try #require(SharedTitleLink(item: item, serverID: origin))
        let url = try #require(link.url(host: host))
        #expect(url.scheme == "https")
        #expect(url.host == host)
        #expect(url.path == (type == .movie ? "/share/v1/movie" : "/share/v1/series"))
        #expect(SharedTitleLink.parse(url, host: host) == link)
        #expect(SharedTitleLink.parse(url, host: nil) == nil)
        #expect(SharedTitleLink.parse(url, host: "different.example") == nil)
        #expect(!url.absoluteString.contains(origin))
        #expect(!url.absoluteString.contains("Private"))
    }

    @Test(arguments: [ItemType.movie, .series])
    func sharesViaAppSchemeWithoutAnHTTPSHost(type: ItemType) throws {
        let item = try item(id: itemID, type: type, providers: ["Tmdb": "42"])
        let link = try #require(SharedTitleLink(item: item, serverID: origin))
        let url = try #require(link.url(host: nil))
        #expect(url.scheme == AppBrand.urlScheme)
        #expect(url.host == "share")
        #expect(url.path == (type == .movie ? "/v1/movie" : "/v1/series"))
        #expect(link.url(host: "https://invalid.example") == url)
        #expect(SharedTitleLink.parse(url, host: nil) == link)
        #expect(SharedTitleLink.parse(url, host: host) == link)
        #expect(DeepLinkRequest.Destination.parse(url) == .sharedTitle(link))
        #expect(DeepLinkRoute.parse(url) == nil)
    }

    @Test(arguments: [
        "http://share.mediaflow.test/share/v1/movie?tmdb=42",
        "https://share.mediaflow.test:443/share/v1/movie?tmdb=42",
        "https://someone@share.mediaflow.test/share/v1/movie?tmdb=42",
        "https://share.mediaflow.test.evil.test/share/v1/movie?tmdb=42",
        "https://share.mediaflow.test/share/v1/movie?tmdb=42#fragment",
        "https://share.mediaflow.test/share/v1/episode?tmdb=42",
        "https://share.mediaflow.test/share/v1/movie/extra?tmdb=42",
        "https://share.mediaflow.test/share/v1/%6dovie?tmdb=42",
        "https://share.mediaflow.test/share/v1/movie",
        "https://share.mediaflow.test/share/v1/movie?tmdb=42&tmdb=43",
        "https://share.mediaflow.test/share/v1/movie?tmdb=42&autoplay=true",
        "https://share.mediaflow.test/share/v1/movie?tmdb=0",
        "https://share.mediaflow.test/share/v1/movie?tmdb=9223372036854775808",
        "https://share.mediaflow.test/share/v1/movie?tmdb=%34%32",
        "https://share.mediaflow.test/share/v1/movie?imdb=nm1234567",
        "https://share.mediaflow.test/share/v1/series?item=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
        "https://share.mediaflow.test/share/v1/movie?scope=bad&tmdb=42",
        "sodalite://share/v1/movie?tmdb=42",
        "mediaflow://unrelated/v1/movie?tmdb=42",
        "mediaflow://share:443/v1/movie?tmdb=42",
        "mediaflow://someone@share/v1/movie?tmdb=42",
        "mediaflow://share/v1/movie?tmdb=42#fragment",
        "mediaflow://share/share/v1/movie?tmdb=42",
        "mediaflow://share/v1/%6dovie?tmdb=42",
        "mediaflow://share/v1/series?tmdb=0",
        "mediaflow://share/v1/movie?tmdb=42&autoplay=true",
        "mediaflow://share/v1/series?item=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
    ])
    func rejectsNoncanonicalURLs(raw: String) throws {
        #expect(SharedTitleLink.parse(try #require(URL(string: raw)), host: host) == nil)
    }

    @Test
    func exactMovieWithoutProviderIDsOnlyUsesItsOwnServer() async throws {
        var movie = try item(id: itemID, type: .movie)
        #expect(SharedTitleLink(item: movie, serverID: nil) == nil)
        movie.serverID = origin
        let link = try #require(SharedTitleLink(item: movie, serverID: otherServer))
        let url = try #require(link.url(host: nil))
        #expect(SharedTitleLink.parse(url, host: nil) == link)

        let similarlyNamed = Catalog(items: [movie])
        let ownCatalog = Catalog(items: [movie])
        let result = try await SharedTitleResolver.resolve(link, sources: [
            source(otherServer, similarlyNamed), source(origin, ownCatalog),
        ])
        #expect(result?.item.id == itemID)
        #expect(result?.item.serverID == origin)
        #expect(similarlyNamed.queries.isEmpty)
        #expect(ownCatalog.queries.map(\.ids) == [[itemID]])
        #expect(try await SharedTitleResolver.resolve(link, sources: [source(otherServer, similarlyNamed)]) == nil)
    }

    @Test
    func alternateGUIDRequiresVerifiedProviderAndType() async throws {
        let sender = try item(id: itemID, type: .series, providers: ["Tmdb": "42", "Imdb": "tt0000042"])
        let link = try #require(SharedTitleLink(item: sender, serverID: origin))
        let sameIDMovie = try item(id: itemID, type: .movie, providers: ["Tmdb": "42"])
        let conflicting = try item(id: "12345678123456781234567812345678", type: .series,
                                   providers: ["Tmdb": "42", "Imdb": "tt0000099"])
        let series = try item(id: differentID, type: .series, providers: ["tmdb": "42"], name: "Translated")
        let catalog = Catalog(items: [sameIDMovie, conflicting, series])
        let result = try await SharedTitleResolver.resolve(link, sources: [source(otherServer, catalog)])
        #expect(result?.item.id == differentID)
        #expect(result?.item.serverID == otherServer)
        #expect(catalog.queries.map(\.ids) == [nil, [differentID]])
        #expect(catalog.queries.allSatisfy { $0.bypassesResponseCache && $0.includeItemTypes == [.series] })
    }

    @Test
    func sharedMovieDoesNotChooseAnEditionOnAnotherServer() async throws {
        let movie = try item(id: itemID, type: .movie, providers: ["Imdb": "tt0000042"])
        let edition = try item(id: differentID, type: .movie, providers: ["Imdb": "tt0000042"])
        let link = try #require(SharedTitleLink(item: movie, serverID: origin))
        let other = source(otherServer, Catalog(items: [movie, edition]))
        #expect(try await SharedTitleResolver.resolve(link, sources: [other]) == nil)
        let options = try await SharedTitleResolver.options(link, sources: [other])
        #expect(Set(options.map { $0.item.id }) == [itemID, differentID])
        let exact = try await SharedTitleResolver.resolve(link, sources: [other, source(origin, Catalog(items: [movie, edition]))])
        #expect(exact?.item.id == itemID)
        #expect(exact?.item.serverID == origin)
    }

    @Test
    func conflictingExactEntryDoesNotOpenAnotherTitle() async throws {
        let sender = try item(id: itemID, type: .movie, providers: ["Tmdb": "42"])
        let link = try #require(SharedTitleLink(item: sender, serverID: origin))
        let original = try item(id: itemID, type: .movie, providers: ["Tmdb": "43"])
        let another = try item(id: differentID, type: .movie, providers: ["Tmdb": "42"])
        let catalog = Catalog(items: [original, another])
        #expect(try await SharedTitleResolver.resolve(link, sources: [source(origin, catalog)]) == nil)
        #expect(catalog.queries.map(\.ids) == [[itemID]])
    }

    @Test
    func absentAndForbiddenBothLeaveTheTitleUnavailable() async throws {
        let link = try #require(SharedTitleLink(kind: .movie, providers: .init(tmdb: 42, imdb: nil, tvdb: nil)))
        let similar = try item(id: differentID, type: .movie, providers: ["Tmdb": "43"])
        let absent = Catalog(items: [similar])
        let denied = Catalog(items: [], error: .httpError(statusCode: 403, data: nil))
        #expect(try await SharedTitleResolver.resolve(link, sources: [source(origin, absent)]) == nil)
        #expect(try await SharedTitleResolver.resolve(link, sources: [source(origin, denied)]) == nil)
        #expect(absent.queries.count == 1)
    }

    @Test
    func inFlightQueryCannotReturnAfterProfileChanges() async throws {
        let movie = try item(id: itemID, type: .movie, providers: ["Tmdb": "42"])
        let link = try #require(SharedTitleLink(item: movie, serverID: origin))
        let catalog = Catalog(items: [movie])
        var current = true
        catalog.onRead = { current = false }
        let source = source(origin, catalog, isCurrent: { current })
        await #expect(throws: CancellationError.self) {
            try await SharedTitleResolver.resolve(link, sources: [source])
        }
    }

    @Test
    func pendingLinkSurvivesSignInAndCanBeReplacedOrCancelled() throws {
        let link = try #require(SharedTitleLink(kind: .series, providers: .init(tmdb: 42, imdb: nil, tvdb: nil)))
        let state = AppState()
        #expect(state.openDeepLink(.sharedTitle(link)))
        let queued = try #require(state.pendingSharedTitle)
        #expect(queued.profile == nil)
        #expect(!state.isResolvingDeepLink)

        let server = JellyfinServer(id: origin, name: "Library", internalURL: nil,
                                    externalURL: URL(string: "https://library.test"))
        let user = JellyfinUser(id: "viewer", name: "Viewer", serverID: origin,
                               hasPassword: nil, primaryImageTag: nil, policy: nil)
        state.setAuthenticated(server: server, user: user)
        #expect(state.pendingSharedTitle?.id == queued.id)
        #expect(state.pendingSharedTitle?.profile?.userID == "viewer")
        #expect(!state.openDeepLink(.sharedTitle(link)))
        state.completeDeepLink(queued.id)
        #expect(state.openDeepLink(.sharedTitle(link)))
        #expect(state.pendingSharedTitle?.id != queued.id)
        state.completeDeepLink(queued.id)
        #expect(state.pendingSharedTitle != nil)
        let differentUser = JellyfinUser(id: "second-viewer", name: "Viewer", serverID: origin,
                                        hasPassword: nil, primaryImageTag: nil, policy: nil)
        state.setAuthenticated(server: server, user: differentUser)
        #expect(state.pendingSharedTitle == nil)
    }

    @Test
    func compactLinksAndMomentsUseOnePublicIdentity() throws {
        let series = try item(id: itemID, type: .series, providers: ["Tmdb": "1396"])
        let episode = try makeEpisode(id: differentID, parent: itemID, season: 2, number: 5)
        let link = try #require(SharedTitleLink(item: series, serverID: origin, episode: episode, seconds: 754))
        let url = try #require(link.shareURL(host: host))
        #expect(url.absoluteString == "https://\(host)/series/1396/season/2/episode/5?t=754")
        let parsed = try #require(SharedTitleLink.parse(url, host: host))
        #expect(parsed.libraryItem == nil && parsed.kind == .series)
        #expect(parsed.episode == .init(season: 2, number: 5))
        #expect(parsed.seconds == 754 && parsed.catalogFallback?.id == 1396)
        #expect(SharedTitleLink.parse(url, host: "other.example") == nil)
        #expect(!DeepLinkRequest.Destination.sharedTitle(parsed).startsPlayback)
        let local = try #require(link.url(host: nil))
        #expect(SharedTitleLink.parse(local) == link)
        #expect(SharedTitleLink.pasted(" \n\(local)\t") == link)
        #expect(SharedTitleLink.pasted("mediaflow://play/\(itemID)") == nil)
        #expect(SharedTitleLink.pasted("mediaflow://invite/\(itemID)") == nil)
        let film = try item(id: itemID, type: .movie, providers: ["Tmdb": "157336"])
        let movie = try #require(SharedTitleLink(item: film, serverID: origin))
        #expect(movie.shareURL(host: host)?.absoluteString == "https://\(host)/movie/157336")
        #expect(SharedTitleLink(item: film, serverID: origin, episode: episode) == nil)
        #expect(SharedTitleLink(item: series, serverID: origin, seconds: 50) == nil)
        #expect(SharedTitleLink(item: series, serverID: origin,
                                episode: try makeEpisode(id: differentID, parent: differentID, season: 2, number: 5)) == nil)
        #expect(TitleSharePreview.timestamp(754) == "12:34")
        #expect(TitleSharePreview.timestamp(4000) == "1:06:40")
        let preview = TitleSharePreview(name: "Title", poster: URL(string: "https://private.invalid/art"),
                                        year: "2008", genres: ["Drama"], duration: "48 min", rating: 8.7)
        let caption = preview.caption(for: link)
        for field in ["Title", "2008", "Drama", "48 min", "★", "Mediaflow", "12:34"] {
            #expect(caption.contains(field))
        }
        #expect(!caption.contains("private.invalid"))
    }

    @Test(arguments: [
        "/movie/1/season/1/episode/2", "/movie/0001", "/series/-1", "/series/10?t=0",
        "/series/1/season/2/episode/0", "/series/1/season/3/episode/2/", "/series/42?episode=2",
        "/movie/1?tmdb=2", "/movie/1?t=-1", "/movie/1?t=604800", "/movie/1?t=0&t=1",
        "/movie/%31", "/movie/1?version=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee", "/movie/1?url=example",
        "/share/v1/series?tmdb=1&season=1", "/share/v1/movie?t=10", "/share/v1/series?tmdb=1&t=10",
    ])
    func rejectsInvalidPublicCoordinates(path: String) throws {
        let url = try #require(URL(string: "https://\(host)\(path)"))
        #expect(SharedTitleLink.parse(url, host: host) == nil)
    }

    @Test
    func episodeRequiresExactParentSeasonAndNumberAcrossLibraries() async throws {
        let sender = try item(id: itemID, type: .series, providers: ["Tmdb": "100"])
        let target = try makeEpisode(id: itemID, parent: itemID, season: 0, number: 2)
        let link = try #require(SharedTitleLink(item: sender, serverID: origin, episode: target, seconds: 10))
        let recipient = try item(id: differentID, type: .series, providers: ["Tmdb": "100"])
        let copy = try makeEpisode(id: "11111111111111111111111111111111", parent: differentID, season: 0, number: 2)
        let wrongSeason = try makeEpisode(id: "44444444444444444444444444444444", parent: differentID, season: 1, number: 2)
        let missing = Catalog(items: [recipient, wrongSeason, target])
        #expect(try await SharedTitleResolver.resolve(link, sources: [source(otherServer, missing)]) == nil)
        let catalog = Catalog(items: [recipient, wrongSeason, target, copy])
        let found = try await SharedTitleResolver.resolve(link, sources: [source(otherServer, catalog)])
        #expect(found?.item.id == copy.id && found?.item.serverID == otherServer)
        #expect(catalog.queries.last?.parentID == differentID)
        #expect(catalog.queries.last?.includeItemTypes == [.episode])
    }

    @Test
    func indexedCandidatesAreFreshlyCheckedAndDeniedAccessIsNotRetried() async throws {
        let movie = try item(id: itemID, type: .movie, providers: ["Tmdb": "42"])
        let other = try item(id: differentID, type: .movie, providers: ["Tmdb": "55"])
        let link = try #require(SharedTitleLink(kind: .movie, providers: .init(tmdb: 42, imdb: nil, tvdb: nil)))
        let catalog = Catalog(items: [movie, other])
        catalog.indexedIDs = [itemID, differentID]
        let sources = [source(origin, catalog)]
        let result = try await SharedTitleResolver.resolve(link, sources: sources)
        #expect(result?.item.id == itemID)
        #expect(catalog.queries.count == 1 && catalog.queries.first?.ids == catalog.indexedIDs)
        #expect(catalog.queries.allSatisfy { $0.bypassesResponseCache })
        catalog.indexedIDs = [differentID]
        #expect(try await SharedTitleResolver.resolve(link, sources: sources) == nil)
        catalog.indexError = .httpError(statusCode: 403, data: nil)
        #expect(try await SharedTitleResolver.resolve(link, sources: sources) == nil)
        #expect(catalog.queries.count == 2)
        await #expect(throws: SharedTitleResolver.Failure.accessDenied) {
            _ = try await SharedTitleResolver.options(link, sources: sources)
        }
        catalog.indexError = .httpError(statusCode: 404, data: nil)
        #expect(try await SharedTitleResolver.resolve(link, sources: sources)?.item.id == itemID)
        #expect(catalog.queries.count == 4)
    }

    @Test
    func restrictedMembershipDoesNotTrustSuppliedGUID() async throws {
        let movie = try item(id: itemID, type: .movie)
        let link = try #require(SharedTitleLink(item: movie, serverID: origin))
        let catalog = Catalog(items: [movie])
        catalog.hideFromLists = true
        var restricted = source(origin, catalog)
        restricted.checkLibraryMembership = true
        #expect(try await SharedTitleResolver.resolve(link, sources: [restricted]) == nil)
        #expect(catalog.queries.count == 1 && catalog.queries[0].ids == nil)
    }

    @Test
    func sourceEditionIsScopedAndVerified() async throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "Id": itemID, "Name": "Title", "Type": "Movie", "ProviderIds": ["Tmdb": "42"],
            "MediaSources": [["Id": differentID, "Name": "Edit A"], ["Id": itemID, "Name": "Edit B"]],
        ])
        let movie = try JSONDecoder().decode(JellyfinItem.self, from: data)
        #expect(SharedTitleLink(item: movie, serverID: nil, version: differentID) == nil)
        #expect(SharedTitleLink(item: movie, serverID: origin, version: "Edit A") == nil)
        let link = try #require(SharedTitleLink(item: movie, serverID: origin, version: differentID))
        let url = try #require(link.shareURL(host: host))
        #expect(SharedTitleLink.parse(url, host: host) == link)
        #expect(!url.absoluteString.contains("Edit"))
        let own = try await SharedTitleResolver.resolve(link, sources: [source(origin, Catalog(items: [movie]))])
        #expect(own?.version == differentID)
        let options = try await SharedTitleResolver.options(link, sources: [source(otherServer, Catalog(items: [movie]))])
        #expect(options.count == 2 && options.allSatisfy { $0.needsVersionChoice })
        #expect(Set(options.compactMap(\.version)) == [itemID, differentID])
        #expect(Set(options.map(\.choiceKey)).count == 2)
    }

    private func makeEpisode(id: String, parent: String, season: Int, number: Int) throws -> JellyfinItem {
        let data = try JSONSerialization.data(withJSONObject: [
            "Id": id, "Name": "Episode", "Type": "Episode", "SeriesId": parent,
            "ParentIndexNumber": season, "IndexNumber": number, "RunTimeTicks": 56_000_000_000,
        ])
        return try JSONDecoder().decode(JellyfinItem.self, from: data)
    }

    private func item(id: String, type: ItemType, providers: [String: String] = [:],
                      name: String = "Private title") throws -> JellyfinItem {
        let data = try JSONSerialization.data(withJSONObject: [
            "Id": id, "Name": name, "Type": type.rawValue, "ProviderIds": providers,
        ])
        return try JSONDecoder().decode(JellyfinItem.self, from: data)
    }

    private func source(_ server: String, _ catalog: Catalog,
                        isCurrent: @escaping () -> Bool = { true }) -> SharedTitleResolver.Source {
        .init(profile: ProfileRef(serverID: server, userID: "viewer"), items: catalog, isCurrent: isCurrent)
    }

    @MainActor
    private final class Catalog: MovieCatalogQuerying, SharedTitleIndexQuerying {
        var indexedIDs: [String]?
        var indexError: APIError?
        var hideFromLists = false

        func sharedTitleIDs(_ link: SharedTitleLink, profile: ProfileRef) async throws -> [String] {
            if let indexError { throw indexError }
            guard let indexedIDs else { throw APIError.httpError(statusCode: 404, data: nil) }
            return indexedIDs
        }

        let items: [JellyfinItem]
        let error: APIError?
        private(set) var queries: [ItemQuery] = []
        var onRead: (() -> Void)?

        init(items: [JellyfinItem], error: APIError? = nil) {
            self.items = items
            self.error = error
        }

        func getCollectionItems(userID: String, query: ItemQuery) async throws -> JellyfinItemsResponse {
            #expect(userID == "viewer")
            queries.append(query)
            onRead?()
            if let error { throw error }
            let result = query.ids.map { ids in items.filter { ids.contains($0.id) } } ?? (hideFromLists ? [] : items)
            return .init(items: result, totalRecordCount: result.count)
        }

        func findByProviderIDs(userID: String, tmdbID: Int?, tvdbID: Int?, imdbID: String?,
                               includeItemTypes: [ItemType], searchTerm: String?) async throws -> JellyfinItem? {
            Issue.record("Sharing should check all possible matches before choosing an entry")
            return nil
        }
    }
}
