import Foundation
import Testing
@testable import Mediaflow

#if os(tvOS)
import AVFoundation
import UIKit

@Suite("Top Shelf • premieres")
@MainActor
struct TopShelfReleasesTests {
    private let now = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01 UTC
    private let other = String(repeating: "b", count: 32)

    private func session(_ user: String = "alice") throws -> SharedSession {
        SharedSession(baseURL: try #require(URL(string: "https://example.invalid/jellyfin")),
                      userID: user, accessToken: "fixture-credential")
    }

    private func movie(_ number: Int, date: String = "2025-12-10T00:00:00.0000000Z",
                       type: String = "Movie", provider: Int? = nil, logo: String = "a") throws -> TopShelfItem {
        let id = String(format: "%032x", number)
        let json = """
        {"Id":"\(id)","Name":"Title \(number)","Type":"\(type)","PremiereDate":"\(date)",
         "ImageTags":{"Logo":"\(logo)","Thumb":"thumbnail","Primary":"portrait"},"BackdropImageTags":["backdrop"],
         "ProviderIds":{"TMDB":"\(provider ?? number)"},"LocalTrailerCount":1}
        """
        return try JSONDecoder().decode(TopShelfItem.self, from: Data(json.utf8))
    }

    @Test func queryUsesReleaseDateAndMovieFilter() throws {
        let api = TopShelfAPI(session: try session())
        let url = api.releasesURL(now: now)
        #expect(url.path == "/jellyfin/Users/alice/Items")
        let args = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        let query = Dictionary(uniqueKeysWithValues: args.map { ($0.name, $0.value ?? "") })
        #expect(query["IncludeItemTypes"] == "Movie")
        #expect(query["SortBy"]?.hasPrefix("PremiereDate") == true)
        #expect(query["MaxPremiereDate"] == "2026-01-01T00:00:00Z")
        #expect(query["EnableUserData"] == "false")
        #expect(query["IsVirtualItem"] == "false")
        #expect(!url.absoluteString.contains(api.session.accessToken))
        let image = api.imageURL(movie: try movie(1), kind: "Logo", tag: "test")
        #expect(!image.absoluteString.contains(api.session.accessToken))
    }

    @Test func newestReleasedMoviesOnly() throws {
        var virtual = try movie(5)
        virtual.locationType = "Virtual"
        var missing = try movie(6)
        missing.isPlaceHolder = true
        var undated = try movie(7)
        undated.premiereDate = nil
        let movies = try [movie(1), movie(2, date: "2026-01-01"), movie(3, date: "2026-01-02"),
                         movie(4, type: "Episode"), virtual, missing, undated,
                         movie(8, date: "bad"), movie(9, type: "Series"), movie(10, date: "2025-02-31")]
        let releases = TopShelfFeed.select(movies, now: now)
        #expect(releases.map(\.name) == ["Title 2", "Title 1"])
        #expect(releases.first?.releaseImage?.kind == "Backdrop")
    }

    @Test func eightUniqueMoviesKeepTheirServersAndActions() throws {
        let items = try (1...11).map { try movie($0) }
        let duplicate = try movie(777, provider: 1).stamped(serverID: other)
        let releases = TopShelfFeed.select([items[0], duplicate, items[1].stamped(serverID: other)] + items, now: now)
        #expect(releases.count == 8)
        #expect(releases.map(\.name) == (1...8).map { "Title \($0)" })
        #expect(releases[0].sourceServerID == nil)
        for play in [true, false] {
            let link = try #require(releases[1].releaseLink(play: play))
            #expect(DeepLinkRoute.parse(link) == DeepLinkRoute(itemID: items[1].id, autoPlay: play, serverID: other))
        }
        #expect(items[0].stamped(serverID: "../unsafe").releaseLink(play: false) == nil)
    }

    @Test func snapshotCannotCrossProfilesOrKeepAStaleLogo() throws {
        let alice = ShelfSessions(active: try session())
        let bob = ShelfSessions(active: try session("bob"))
        let combined = ShelfSessions(active: alice.active, secondaries: [bob.active])
        let first = try movie(1)
        let feed = TopShelfFeed(owner: TopShelfFeed.scope(alice), updated: now, movies: [first])
        #expect(feed.canReuse(for: alice, now: now))
        #expect(!feed.canReuse(for: bob, now: now))
        #expect(!feed.canReuse(for: combined, now: now))
        #expect(!feed.canReuse(for: alice, now: now.addingTimeInterval(86400)))
        let data = String(decoding: try JSONEncoder().encode(feed), as: UTF8.self)
        #expect(!data.contains(alice.active.accessToken))
        #expect(!data.contains("example.invalid"))
        let changed = try movie(1, logo: "new")
        if TopShelfFeed.directory != nil {
            #expect(feed.artwork(first) != feed.artwork(changed))
            #expect(feed.preview(first) == feed.preview(changed))
        }
    }

    @Test func previewRejectsFeatureFilmAndUnsafeID() throws {
        func candidate(_ type: String, _ id: String, _ ticks: Int64) throws -> Bool {
            let json = #"{"Type":"\#(type)","Id":"\#(id)","RunTimeTicks":\#(ticks)}"#
            return try JSONDecoder().decode(TopShelfAPI.Trailer.self, from: Data(json.utf8)).isCandidate
        }
        #expect(try candidate("Trailer", other, 900_000_000))
        #expect(try !candidate("Movie", other, 900_000_000))
        #expect(try !candidate("Trailer", "../movie", 900_000_000))
        #expect(try !candidate("Video", other, 72_000_000_000))
    }

    @Test func trailerRequestsUseMediaSourceAndKeepSecretsOutOfURLs() throws {
        let api = TopShelfAPI(session: try session())
        let json = """
        {"Type":"Trailer","Id":"\(other)","Container":"mp4,m4a","MediaSources":[{"Id":"variant","Container":"MKV"}]}
        """
        let trailer = try JSONDecoder().decode(TopShelfAPI.Trailer.self, from: Data(json.utf8))
        #expect(trailer.fileType == "mkv")
        #expect(trailer.sourceID == "variant")
        let request = api.previewRequest(trailer, original: false)
        let url = try #require(request.url)
        #expect(url.path == "/jellyfin/Videos/\(other)/stream.mp4")
        #expect(!url.absoluteString.contains(api.session.accessToken))
        #expect(request.value(forHTTPHeaderField: "Authorization") != nil)
        let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(query.contains(URLQueryItem(name: "MediaSourceId", value: "variant")))
        #expect(query.contains(URLQueryItem(name: "Static", value: "false")))
        #expect(query.contains(URLQueryItem(name: "SubtitleStreamIndex", value: "-1")))
    }

    @Test func compositedLogoIsInUpperLeft() throws {
        func jpeg(gray: CGFloat, height: CGFloat) -> Data {
            let size = CGSize(width: 160, height: height)
            return UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 1) { context in
                UIColor(white: gray, alpha: 1).setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
        }
        let plain = jpeg(gray: 0, height: 90)
        let data = try #require(TopShelfPrerender.artwork(background: plain, logo: jpeg(gray: 1, height: 60)))
        let image = try #require(TopShelfPrerender.decode(data, maxPixelSize: 1920))
        #expect(image.width == 1920 && image.height == 1080)
        let bitmap = try #require(CGContext(data: nil, width: 192, height: 108, bitsPerComponent: 8, bytesPerRow: 192,
                                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: 192, height: 108))
        let pixels = try #require(bitmap.data?.assumingMemoryBound(to: UInt8.self))
        #expect(pixels[192 * 16 + 24] > 230)
        #expect(pixels[192 * 84 + 24] < 16)
        #expect(pixels[192 * 24 + 154] < 16)
        let noLogo = try #require(TopShelfPrerender.artwork(background: plain, logo: nil))
        let fallback = try #require(TopShelfPrerender.artwork(background: plain, logo: nil, title: "Унабомбер"))
        #expect(fallback != noLogo)
        #expect(TopShelfPrerender.artwork(background: Data(), logo: nil) == nil)
    }

    @Test func hostExportsPlayableLocalVideo() async throws {
        let source = try #require(Bundle.main.url(forResource: "MediaflowSplashTV", withExtension: "mp4"))
        let destination = URL.cachesDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: destination) }
        try await TopShelfPrerender.exportPreview(from: source, to: destination)
        let asset = AVURLAsset(url: destination)
        let duration = try await asset.load(.duration)
        let playable = try await asset.load(.isPlayable)
        #expect(playable)
        #expect(duration.seconds > 0 && duration.seconds <= 35.1)
    }
}
#endif
