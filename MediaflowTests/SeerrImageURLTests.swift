import Foundation
import Testing
@testable import Mediaflow

struct SeerrImageURLTests {
    /// TMDB has no profile rendition between w185 and h632, so the picker has exactly one step.
    @Test func profileSizeCoversRequestedPixels() {
        #expect(SeerrImageURL.ProfileSize.covering(185) == .w185)
        #expect(SeerrImageURL.ProfileSize.covering(186) == .h632)
        #expect(SeerrImageURL.ProfileSize.covering(LayoutMetrics.tv.castImageWidth) == .h632)
        #expect(SeerrImageURL.ProfileSize.covering(LayoutMetrics.compact.castImageWidth) == .h632)
    }

    @Test func profileURLUsesChosenRendition() {
        let url = SeerrImageURL.direct.profile(path: "/abc.jpg", size: .h632)
        #expect(url?.absoluteString == "https://image.tmdb.org/t/p/h632/abc.jpg")
    }

    @Test func profileURLIsNilWithoutPath() {
        #expect(SeerrImageURL.direct.profile(path: nil) == nil)
        #expect(SeerrImageURL.direct.profile(path: "") == nil)
    }

    @Test(arguments: ["/still.jpg", "https://image.tmdb.org/t/p/original//still.jpg"])
    func episodeStillUsesConfiguredImageRoute(_ path: String) throws {
        let direct = SeerrImageURL.direct.episodeStill(path: path)
        #expect(direct?.absoluteString == "https://image.tmdb.org/t/p/original/still.jpg")
        let base = try #require(URL(string: "https://example.test/seerr"))
        let proxy = try #require(SeerrImageURL.proxy(base).episodeStill(path: path))
        #expect(proxy.absoluteString == "https://example.test/seerr/imageproxy/tmdb/t/p/original/still.jpg")
        #expect(SeerrImageURL.isProxyURL(proxy))
        #expect(SeerrImageURL.unavailable.episodeStill(path: path) == nil)
    }

    @Test func episodeStillRejectsUnrelatedURLs() {
        #expect(SeerrImageURL.direct.episodeStill(path: "https://example.test/t/p/original/still.jpg") == nil)
        #expect(SeerrImageURL.direct.episodeStill(path: "https://image.tmdb.org/elsewhere/still.jpg") == nil)
    }

    @Test(arguments: [#"{"cacheImages":true}"#, #"{"cacheImages":false}"#, "{}"])
    func publicSettingsDecodeImageCaching(_ json: String) throws {
        let settings = try JSONDecoder().decode(SeerrPublicSettings.self, from: Data(json.utf8))
        #expect(settings.imageCachingEnabled == (json == #"{"cacheImages":true}"#))
    }

    @Test func proxyPreservesServerPrefixAndRenditions() throws {
        let base = try #require(URL(string: "https://example.test:8443/home%20apps/seerr/?ignore=value#fragment"))
        let images = SeerrImageURL.proxy(base)
        let urls = [
            images.poster(path: "/poster.jpg", size: .w342),
            images.backdrop(path: "/backdrop.jpg", size: .original),
            images.profile(path: "/portrait.jpg", size: .h632),
            images.logo(path: "/logo.png"),
            images.duotoneLogo(path: "/logo.png")
        ]
        let prefix = "https://example.test:8443/home%20apps/seerr/imageproxy/tmdb/t/p/"
        #expect(urls.compactMap { $0?.absoluteString } == [
            prefix + "w342/poster.jpg",
            prefix + "original/backdrop.jpg",
            prefix + "h632/portrait.jpg",
            prefix + "w92/logo.png",
            prefix + "w780_filter(duotone,ffffff,bababa)/logo.png"
        ])
        #expect(urls.compactMap { $0 }.allSatisfy(SeerrImageURL.isProxyURL))
        #expect(images.poster(path: nil) == nil)
        #expect(SeerrImageURL.unavailable.poster(path: "/poster.jpg") == nil)
        #expect(images.poster(path: "/poster.jpg") != SeerrImageURL.proxy(
            URL(string: "https://example.test:8443/other-seerr")!
        ).poster(path: "/poster.jpg"))
    }

    @Test func proxyRequestsOmitJellyfinCredentialsAndRefuseCDNRedirects() throws {
        let base = try #require(URL(string: "https://example.test"))
        let url = try #require(SeerrImageURL.proxy(base).poster(path: "/poster.jpg"))
        let request = ImageCache.request(for: url, auth: ImageAuth(bases: [(base, "jellyfin-token")]))
        #expect(request.value(forHTTPHeaderField: "X-Emby-Token") == nil)
        #expect(!request.httpShouldHandleCookies)
        let cdn = try #require(SeerrImageURL.direct.poster(path: "/poster.jpg"))
        #expect(RedirectPolicy.refusal(URLRequest(url: cdn), from: request) == .seerrImageProxy)
    }
}

extension SeerrImageURLTests {

    /// TMDB's poster buckets, in pixels, so the assertions below read as widths rather than as
    /// case names.
    private static func pixels(_ size: SeerrImageURL.PosterSize) -> Int {
        switch size {
        case .w342: 342
        case .w500: 500
        case .w780: 780
        }
    }

    /// The 16:9 tiles grew with Large Cards, so w780 stopped covering them.
    @Test func backdropCoveringClearsTheWidestTile() {
        let m = LayoutMetrics.tv
        let rendered = m.landscapeSize.width * AppearancePreferences.largeCardScale * m.screenScale
        #expect(SeerrImageURL.BackdropSize.covering(ImageWidth.wideCard) == .w1280)
        #expect(CGFloat(1280) >= rendered)
        #expect(CGFloat(780) < rendered)
        #expect(SeerrImageURL.BackdropSize.covering(700) == .w780)
    }

    @Test func posterCoveringTakesTheSmallestRenditionThatFits() {
        #expect(SeerrImageURL.PosterSize.covering(300) == .w342)
        #expect(SeerrImageURL.PosterSize.covering(342) == .w342)
        #expect(SeerrImageURL.PosterSize.covering(343) == .w500)
        #expect(SeerrImageURL.PosterSize.covering(500) == .w500)
        #expect(SeerrImageURL.PosterSize.covering(501) == .w780)
    }

    /// The reason the card asks by width instead of taking the default: a Seerr poster at Large
    /// Cards on tvOS is 572px, which w500 does not reach.
    @Test func theSeerrCardRenditionCoversItsWidestRender() {
        let m = LayoutMetrics.tv
        let rendered = m.posterSize.width * AppearancePreferences.largeCardScale * m.screenScale
        let chosen = SeerrImageURL.PosterSize.covering(ImageWidth.card)
        #expect(CGFloat(Self.pixels(chosen)) >= rendered)
        #expect(Self.pixels(.w500) < Int(rendered))
    }
}
