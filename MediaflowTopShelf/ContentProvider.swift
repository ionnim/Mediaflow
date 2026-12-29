import Foundation
@preconcurrency import TVServices

private let log = ShelfLog(category: "ContentProvider")

/// Top Shelf provider; tvOS calls loadTopShelfContent on icon focus + background refresh. No session or a transient API error both return nil (shelf falls back to the static brand asset).
///
/// `@objc(MediaflowTopShelfContentProvider)` pins an explicit Obj-C name so PluginKit's NSClassFromString lookup against NSExtensionPrincipalClass survives Swift name-mangling. The target also needs `OTHER_LDFLAGS = -e _NSExtensionMain` (Xcode sets it automatically, hand-rolled pbxproj targets do not).
@objc(MediaflowTopShelfContentProvider)
final class ContentProvider: TVTopShelfContentProvider {
    override func loadTopShelfContent() async -> (any TVTopShelfContent)? {
        guard TopShelfEnabled.read() else {
            log.notice("Top Shelf switched off in Settings; rendering empty.")
            return nil
        }
        guard let sessions = ShelfSessions.read() else {
            log.notice("No shared session in keychain; TopShelf will render empty.")
            return nil
        }
        guard let feed = await TopShelfFeed.load(sessions: sessions), TopShelfFeed.current(sessions) else { return nil }

        let trailers = TopShelfEnabled.trailers
        let items: [TVTopShelfCarouselItem] = feed.movies.compactMap { movie in
            guard let image = movie.releaseImage, let detail = movie.releaseLink(play: false),
                  let play = movie.releaseLink(play: true) else { return nil }
            let item = TVTopShelfCarouselItem(identifier: "\(feed.owner)-\(movie.shelfKey)")
            item.title = movie.name
            item.displayAction = TVTopShelfAction(url: detail)
            item.playAction = TVTopShelfAction(url: play)

            // Composite and decode in the host, never in the 25 MB extension. tvOS can
            // also refresh the shelf while the host is asleep and discover a new movie.
            let api = TopShelfAPI(session: sessions.session(for: movie))
            let poster = feed.artwork(movie).flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
                ?? api.imageURL(movie: movie, kind: image.kind, tag: image.tag)
            item.setImageURL(poster, for: .screenScale1x)
            item.setImageURL(poster, for: .screenScale2x)
            if trailers, let preview = feed.preview(movie), FileManager.default.fileExists(atPath: preview.path) {
                // tvOS controls focus dwell, autoplay and audio. No Jellyfin URL or
                // playback token is exposed to the home screen.
                item.previewVideoURL = preview
            }
            return item
        }
        guard !items.isEmpty else { return nil }
        log.info("Release carousel items=\(items.count) previews=\(items.filter { $0.previewVideoURL != nil }.count)")
        return TVTopShelfCarouselContent(style: .actions, items: items)
    }
}
