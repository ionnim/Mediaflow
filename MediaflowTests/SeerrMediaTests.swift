import Testing
import Foundation
@testable import Mediaflow

/// Display fallbacks and the mediaType-prefixed stable key that prevents movie/tv TMDB-id collisions in ForEach/merging.
@MainActor
struct SeerrMediaTests {
    private func media(
        id: Int = 1,
        mediaType: SeerrMediaType = .movie,
        title: String? = nil,
        name: String? = nil,
        originalTitle: String? = nil,
        originalName: String? = nil,
        releaseDate: String? = nil,
        firstAirDate: String? = nil
    ) -> SeerrMedia {
        SeerrMedia(
            id: id, mediaType: mediaType,
            title: title, name: name,
            originalTitle: originalTitle, originalName: originalName,
            overview: nil, posterPath: nil, backdropPath: nil,
            releaseDate: releaseDate, firstAirDate: firstAirDate,
            voteAverage: nil, mediaInfo: nil
        )
    }

    @Test func displayTitleFollowsFallbackChain() {
        #expect(media(title: "T", name: "N").displayTitle == "T")
        #expect(media(name: "N").displayTitle == "N")
        #expect(media(originalTitle: "OT").displayTitle == "OT")
        #expect(media(originalName: "ON").displayTitle == "ON")
        #expect(media().displayTitle == "")
    }

    @Test func displayYearPrefersReleaseDateThenFirstAir() {
        #expect(media(releaseDate: "2021-05-04").displayYear == "2021")
        #expect(media(firstAirDate: "2019-01-01").displayYear == "2019")
        #expect(media(releaseDate: "2021-05-04", firstAirDate: "2019-01-01").displayYear == "2021")
    }

    @Test func displayYearIsNilForShortOrMissingDates() {
        #expect(media(releaseDate: "20").displayYear == nil)
        #expect(media().displayYear == nil)
    }

    @Test func stableKeyPrefixesMediaTypeToAvoidCollisions() {
        #expect(media(id: 603, mediaType: .movie).stableKey == "movie-603")
        #expect(media(id: 603, mediaType: .tv).stableKey == "tv-603")
        #expect(media(id: 603, mediaType: .movie).stableKey != media(id: 603, mediaType: .tv).stableKey)
    }

    #if os(tvOS)
    @Test func networkDirectoryUsesNetworkArtworkAndResultsEvenForStreamingProviders() throws {
        let network = try #require(CatalogProviders.networks.first { $0.tmdbWatchProviderID != nil })
        let studio = try #require(CatalogProviders.studios.first)
        let filter = TVCatalogDirectory.providerFilter(network, isStudio: false)
        #expect(filter == .tvNetwork(id: network.id, name: network.name))
        #expect(filter.cacheKey == FilterCacheKey.Catalog.tvNetwork(id: network.id))
        #expect(TVCatalogDirectory.providerFilter(studio, isStudio: true) == .movieStudio(id: studio.id, name: studio.name))
    }

    @Test func onlyThreeCatalogShelvesOpenAPosterCarousel() {
        let movie = media(id: 1)
        func opens(_ filter: CatalogFilter) -> Bool {
            TVCatalogSelection(filter: filter, items: [movie], selected: movie) != nil
        }
        #expect(opens(.browse(.trending)))
        #expect(opens(.browse(.upcomingMovies)))
        #expect(opens(.browse(.upcomingTV)))
        #expect(!opens(.browse(.hiddenGems)))
        #expect(!opens(.browse(.audienceFavoritesTV)))
        #expect(!opens(.browse(.popularMovies)))
        #expect(!opens(.movieGenre(id: 18, name: "Drama")))
    }

    @Test func catalogPreviewStartsAtTappedTitleAndKeepsFilteredOrder() throws {
        let film = media(id: 5)
        let series = media(id: 5, mediaType: .tv)
        let last = media(id: 2)
        let entries = [last, series, media(id: 6, mediaType: .person), film]
        let selection = try #require(TVCatalogSelection(filter: .browse(.trending), items: entries, selected: series))
        var pages = TVPosterPages(items: selection.items, selected: selection.selected, key: \.stableKey)
        #expect(pages.current == series)
        #expect(pages.pageNumber == 2)
        #expect(pages.slots.compactMap { pages.movie(at: $0) } == [last, series, film])
        pages.move(by: 1)
        #expect(pages.current == film)
        pages.move(by: 1)
        #expect(pages.current == last)
    }

    @Test func previewDetailsStayWithTheirMediaTypeAndViewer() {
        let profile = ProfileKey(serverID: "one", userID: "user")
        let film = media(id: 5)
        let preview = TVCatalogPreview(key: film.stableKey, profile: profile)
        #expect(preview.matches(film, profile: profile))
        #expect(!preview.matches(media(id: 5, mediaType: .tv), profile: profile))
        #expect(!preview.matches(film, profile: ProfileKey(serverID: "one", userID: "different")))
        #expect(!preview.matches(film, profile: nil))
    }

    @Test func upcomingArtworkUsesTheBackdropAndOnlyItsOwnPreviewDetails() throws {
        let decoder = JSONDecoder()
        let feed = #"{"mediaType":"tv","id":5,"backdropPath":"/feed.jpg"}"#
        let series = try decoder.decode(SeerrMedia.self, from: Data(feed.utf8))
        let sources = SeerrMediaCard(media: series, showsReleaseDetails: true).posterSources(using: .direct)
        #expect(sources.primary == SeerrImageURL.direct.backdrop(path: "/feed.jpg", size: .w780))
        #expect(sources.fallback == nil)

        let json = #"{"id":5,"name":"Series","posterPath":"/poster.jpg","backdropPath":"/fresh.jpg"}"#
        let detail = try decoder.decode(SeerrTVDetail.self, from: Data(json.utf8))
        let preview = TVCatalogPreview(key: series.stableKey, profile: ProfileKey(serverID: "one", userID: "user"),
                                       series: detail)
        let artwork = series.previewArtwork(using: .direct, details: preview)
        #expect(artwork.backdrop?.lastPathComponent == "fresh.jpg")
        #expect(artwork.poster?.lastPathComponent == "poster.jpg")
        let neighbour = media(id: 5, mediaType: .movie).previewArtwork(using: .direct, details: preview)
        #expect(neighbour.backdrop == nil && neighbour.poster == nil)
    }

    @Test func trailerLookupRequiresAPlayableCopyAndMatchingProviderID() throws {
        let film = media(id: 5, title: "Same name")
        let preview = TVCatalogPreview(key: film.stableKey, profile: ProfileKey(serverID: "one", userID: "user"))
        func candidate(_ extra: String) throws -> JellyfinItem {
            let json = """
            {"Id":"copy","Name":"Same name","Type":"Movie","ProviderIds":{"Tmdb":"5"},\(extra)}
            """
            return try JSONDecoder().decode(JellyfinItem.self, from: Data(json.utf8))
        }
        let movie = try candidate(#""MediaSources":[{"Id":"source","Container":"mp4"}],"LocalTrailerCount":0"#)
        #expect(preview.accepts(movie, for: film))
        #expect(!preview.accepts(movie, for: media(id: 5, mediaType: .tv)))
        let missing = try candidate(#""MediaSources":[]"#)
        #expect(!preview.accepts(missing, for: film))
        let virtual = try candidate(#""MediaSources":[{"Id":"s"}],"LocationType":"Virtual""#)
        #expect(!preview.accepts(virtual, for: film))
        let other = media(id: 6, title: "Same name")
        let otherPreview = TVCatalogPreview(key: other.stableKey, profile: preview.profile)
        #expect(!otherPreview.accepts(movie, for: other))
    }

    @Test func onlyAnExactLinkAllowsAnUnidentifiedTrailerSource() throws {
        let series = media(id: 7, mediaType: .tv, name: "Series")
        let preview = TVCatalogPreview(key: series.stableKey, profile: ProfileKey(serverID: "one", userID: "user"))
        let link = SeerrMediaInfo(id: 1, tmdbId: 7, status: .available, requests: nil,
                                  seasons: nil, jellyfinMediaId: "linked")
        let linked = SeerrMedia.stub(tmdbID: 7, mediaType: .tv, mediaInfo: link)
        let candidate = JellyfinItem(seriesStub: "linked", name: "Series")
        #expect(!preview.accepts(candidate, for: series))
        #expect(preview.accepts(candidate, for: linked))
        #expect(!preview.accepts(JellyfinItem(seriesStub: "other", name: "Series"), for: linked))
        let json = #"{"Id":"linked","Name":"Series","Type":"Series","ProviderIds":{"Tmdb":"8"}}"#
        let mismatch = try JSONDecoder().decode(JellyfinItem.self, from: Data(json.utf8))
        #expect(!preview.accepts(mismatch, for: linked))
    }
    #endif
}
