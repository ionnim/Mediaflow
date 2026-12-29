import Foundation
#if !os(tvOS)
import ImageIO
import UniformTypeIdentifiers

/// Jellyfin resolves /UserImage from the authenticated session. Never send another user's ID.
nonisolated struct JellyfinProfilePhoto: APIEndpoint {
    let path = "/UserImage"
    let method = HTTPMethod.post
    let bypassesResponseCache = true
    let followsRedirects = false
    let jpeg: Data
    var rawBody: (data: Data, contentType: String)? { (jpeg.base64EncodedData(), "image/jpeg") }

    private init(jpeg: Data) { self.jpeg = jpeg }

    /// Orient and downsample before cropping. Re-encoding the pixels leaves location and other
    /// photo metadata out of the upload. The preview uses these exact same JPEG bytes.
    @concurrent static func prepare(_ data: Data) async -> Self? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1024
        ]
        guard !Task.isCancelled,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        let side = min(image.width, image.height)
        let rect = CGRect(x: (image.width - side) / 2, y: (image.height - side) / 2, width: side, height: side)
        let bytes = NSMutableData()
        guard !Task.isCancelled, let square = image.cropping(to: rect),
              let output = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(output, square, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
        guard CGImageDestinationFinalize(output) else { return nil }
        return Self(jpeg: bytes as Data)
    }
}

/// Keep authenticated URLs out of Spotlight. Ask Jellyfin for a small JPEG, then enforce
/// our own size limit and strip metadata even if a server returns the original image.
nonisolated struct SpotlightPoster: APIEndpoint {
    let itemID: String
    let tag: String
    var portrait = false
    let method = HTTPMethod.get
    let followsRedirects = false
    let bypassesResponseCache = true
    let timeoutInterval: TimeInterval? = 8
    var path: String { "/Items/\(itemID)/Images/Primary" }
    var queryItems: [URLQueryItem]? {
        [
            .init(name: "tag", value: tag),
            .init(name: "maxWidth", value: portrait ? "96" : "128"),
            .init(name: "maxHeight", value: portrait ? "144" : "192"),
            .init(name: "quality", value: "70"),
            .init(name: "format", value: "Jpg")
        ]
    }

    static let byteLimit = 8 * 1024

    @concurrent func cachedThumbnail(for url: URL, cache: URLCache? = ImageFetch.session.configuration.urlCache) async -> Data? {
        guard !Task.isCancelled,
              let cached = cache?.cachedResponse(for: URLRequest(url: url)),
              let response = cached.response as? HTTPURLResponse,
              response.statusCode == 200, response.url == url else { return nil }
        return await Self.thumbnail(cached.data, portrait: portrait)
    }

    @concurrent static func thumbnail(_ data: Data, portrait: Bool = false) async -> Data? {
        let sizes = portrait ? [(144, 0.60), (96, 0.50), (72, 0.38)] : [(192, 0.66), (144, 0.52), (96, 0.42)]
        return ArtworkThumbnail.jpeg(data, sizes: sizes, byteLimit: portrait ? 4096 : byteLimit)
    }
}

nonisolated enum ArtworkThumbnail {
    // At 3× a watchlist poster can be 480 pixels high. Wide cards may span a whole row.
    // Budget the compressed bytes per card separately from Spotlight's search thumbnails.
    static let widgetByteLimit = 96 * 1024

    @concurrent static func widget(_ data: Data, poster: Bool) async -> Data? {
        let sizes = poster ? [(540, 0.90), (512, 0.84), (448, 0.78), (360, 0.72)]
                           : [(768, 0.88), (672, 0.83), (576, 0.78), (448, 0.72)]
        return jpeg(data, sizes: sizes, byteLimit: widgetByteLimit)
    }

    fileprivate static func jpeg(_ data: Data, sizes: [(Int, Double)], byteLimit: Int) -> Data? {
        guard !Task.isCancelled, data.count <= 4 * 1024 * 1024, ImagePayload.isComplete(data),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        for (size, quality) in sizes {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: size
            ]
            let bytes = NSMutableData()
            guard !Task.isCancelled,
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  let output = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            if CGImageDestinationFinalize(output), bytes.length <= byteLimit { return bytes as Data }
        }
        return nil
    }
}
#endif

nonisolated enum ImageType: String, Codable, Sendable {
    case primary = "Primary"
    case backdrop = "Backdrop"
    case thumb = "Thumb"
    case logo = "Logo"
}

final class JellyfinImageService {
    /// Base URL and token of the server an image lives on; nil `serverID` means the active one
    /// (upstream #85).
    private let endpoint: (String?) -> (baseURL: URL, token: String?)?

    init(endpoint: @escaping (String?) -> (baseURL: URL, token: String?)?) {
        self.endpoint = endpoint
    }

    convenience init(
        baseURLProvider: @escaping () -> URL?,
        accessTokenProvider: @escaping () -> String? = { nil }
    ) {
        self.init(endpoint: { _ in baseURLProvider().map { ($0, accessTokenProvider()) } })
    }

    func imageURL(
        itemID: String,
        serverID: String? = nil,
        imageType: ImageType = .primary,
        tag: String? = nil,
        maxWidth: Int? = nil,
        maxHeight: Int? = nil
    ) -> URL? {
        guard let (base, token) = endpoint(serverID) else { return nil }
        return Self.buildURL(
            base: base,
            path: "/Items/\(itemID)/Images/\(imageType.rawValue)",
            tag: tag,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            token: token
        )
    }

    /// Manual concat (not "\(base)") so a trailing-slash baseURL doesn't double-slash (some proxies reject it); threads the token through both `api_key` (classic) and `ApiKey` (10.9+) for version coverage.
    private static func buildURL(
        base: URL,
        path: String,
        tag: String?,
        maxWidth: Int?,
        maxHeight: Int?,
        token: String?
    ) -> URL? {
        var baseString = base.absoluteString
        while baseString.hasSuffix("/") { baseString.removeLast() }
        let leadingPath = path.hasPrefix("/") ? path : "/\(path)"

        var queryItems: [String] = []
        if let tag { queryItems.append("tag=\(tag)") }
        if let maxWidth { queryItems.append("maxWidth=\(maxWidth)") }
        if let maxHeight { queryItems.append("maxHeight=\(maxHeight)") }
        queryItems.append("quality=90")
        if let token {
            queryItems.append(JellyfinTokenQuery.queryString(token))
        }

        var raw = baseString + leadingPath
        if !queryItems.isEmpty {
            raw += "?" + queryItems.joined(separator: "&")
        }
        return URL(string: raw)
    }

    func backdropURL(for item: JellyfinItem, maxWidth: Int = ImageWidth.fullBleed) -> URL? {
        if let tags = item.backdropImageTags, let tag = tags.first {
            return imageURL(itemID: item.id, serverID: item.serverID, imageType: .backdrop, tag: tag, maxWidth: maxWidth)
        }
        if let tags = item.parentBackdropImageTags, let tag = tags.first, let seriesId = item.seriesId {
            return imageURL(itemID: seriesId, serverID: item.serverID, imageType: .backdrop, tag: tag, maxWidth: maxWidth)
        }
        return nil
    }

    /// upstream #50. Skips the item's own backdrop and goes straight to the parent series, so a
    /// veiled episode cannot paint its own art full bleed behind the whole screen.
    func parentBackdropURL(for item: JellyfinItem, maxWidth: Int = ImageWidth.fullBleed) -> URL? {
        guard let tags = item.parentBackdropImageTags, let tag = tags.first, let seriesId = item.seriesId
        else { return nil }
        return imageURL(itemID: seriesId, serverID: item.serverID, imageType: .backdrop, tag: tag, maxWidth: maxWidth)
    }

    /// upstream #66. Show-level art only: the series backdrop, else the series poster. Never the
    /// item's own still or backdrop, so a veiled episode can be painted unblurred wherever the
    /// user asked for show art (Continue Watching set to Backdrop or Thumb).
    func seriesArtworkURL(for item: JellyfinItem, maxWidth: Int = ImageWidth.wideCard) -> URL? {
        if let url = parentBackdropURL(for: item, maxWidth: maxWidth) { return url }
        guard let seriesId = item.seriesId, let tag = item.seriesPrimaryImageTag else { return nil }
        return imageURL(itemID: seriesId, serverID: item.serverID, imageType: .primary, tag: tag, maxWidth: maxWidth)
    }

    /// Episode thumbnail fallback chain: own primary → own thumb → own backdrop → series backdrop → series poster.
    func episodeThumbnailURL(for item: JellyfinItem, maxWidth: Int = ImageWidth.wideCard) -> URL? {
        if let tag = item.imageTags?.primary {
            return imageURL(itemID: item.id, serverID: item.serverID, imageType: .primary, tag: tag, maxWidth: maxWidth)
        }
        if let tag = item.imageTags?.thumb {
            return imageURL(itemID: item.id, serverID: item.serverID, imageType: .thumb, tag: tag, maxWidth: maxWidth)
        }
        if let tags = item.backdropImageTags, let tag = tags.first {
            return imageURL(itemID: item.id, serverID: item.serverID, imageType: .backdrop, tag: tag, maxWidth: maxWidth)
        }
        if let tags = item.parentBackdropImageTags, let tag = tags.first, let seriesId = item.seriesId {
            return imageURL(itemID: seriesId, serverID: item.serverID, imageType: .backdrop, tag: tag, maxWidth: maxWidth)
        }
        if item.type == .episode, let seriesId = item.seriesId, let tag = item.seriesPrimaryImageTag {
            return imageURL(itemID: seriesId, serverID: item.serverID, imageType: .primary, tag: tag, maxWidth: maxWidth)
        }
        return nil
    }

    /// 16:9 card art in a folder-browsed library (upstream #180). A video's own primary is already its
    /// still; a folder's primary is usually a portrait or a square channel avatar, so its thumb and
    /// backdrop go first and the primary is the last resort.
    func folderBrowseArtworkURL(for item: JellyfinItem, maxWidth: Int = ImageWidth.wideCard) -> URL? {
        guard item.type == .folder else { return episodeThumbnailURL(for: item, maxWidth: maxWidth) }
        if let tag = item.imageTags?.thumb {
            return imageURL(itemID: item.id, serverID: item.serverID, imageType: .thumb, tag: tag, maxWidth: maxWidth)
        }
        if let tag = item.backdropImageTags?.first {
            return imageURL(itemID: item.id, serverID: item.serverID, imageType: .backdrop, tag: tag, maxWidth: maxWidth)
        }
        return posterURL(for: item, maxWidth: maxWidth)
    }

    func posterURL(for item: JellyfinItem, maxWidth: Int = ImageWidth.card) -> URL? {
        if let tag = item.imageTags?.primary {
            return imageURL(itemID: item.id, serverID: item.serverID, imageType: .primary, tag: tag, maxWidth: maxWidth)
        }
        if item.type == .episode, let seriesId = item.seriesId, let tag = item.seriesPrimaryImageTag {
            return imageURL(itemID: seriesId, serverID: item.serverID, imageType: .primary, tag: tag, maxWidth: maxWidth)
        }
        return nil
    }

    func contentLogoURL(for item: JellyfinItem) -> URL? {
        if let tag = item.imageTags?.logo {
            return imageURL(itemID: item.id, serverID: item.serverID, imageType: .logo,
                            tag: tag, maxWidth: ImageWidth.wideCard)
        }
        guard item.type == .episode, let parentID = item.parentLogoItemID,
              let tag = item.parentLogoImageTag else { return nil }
        return imageURL(itemID: parentID, serverID: item.serverID, imageType: .logo,
                        tag: tag, maxWidth: ImageWidth.wideCard)
    }

    /// upstream #84. Tile art for a library (CollectionFolder / UserView): its own Primary image,
    /// else its Thumb. Nil when the library carries neither, which is what leaves the generic-icon
    /// tile on screen.
    func libraryArtworkURL(for library: JellyfinLibrary, maxWidth: Int = ImageWidth.wideCard) -> URL? {
        if let tag = library.imageTags?.primary {
            return imageURL(itemID: library.id, serverID: library.serverID, imageType: .primary, tag: tag, maxWidth: maxWidth)
        }
        if let tag = library.imageTags?.thumb {
            return imageURL(itemID: library.id, serverID: library.serverID, imageType: .thumb, tag: tag, maxWidth: maxWidth)
        }
        return nil
    }

    func personImageURL(personID: String, tag: String?, maxWidth: Int = ImageWidth.avatar, serverID: String? = nil) -> URL? {
        guard let (base, token) = endpoint(serverID), let tag else { return nil }
        return Self.buildURL(
            base: base,
            path: "/Items/\(personID)/Images/Primary",
            tag: tag,
            maxWidth: maxWidth,
            maxHeight: nil,
            token: token
        )
    }

    /// Reviews can identify an author with an image without carrying its cache tag.
    func userProfileImageURL(userID: String, tag: String?, maxWidth: Int = ImageWidth.avatar,
                             serverID: String? = nil, allowMissingTag: Bool = false) -> URL? {
        guard let (base, token) = endpoint(serverID) else { return nil }
        return userProfileImageURL(
            userID: userID, tag: tag, baseURL: base, token: token, maxWidth: maxWidth,
            allowMissingTag: allowMissingTag
        )
    }

    /// Avatar on a named server rather than the active one. The server list and the launch picker draw the remembered profiles of EVERY known server, and the providers above answer for whichever one happens to be active, so those URLs pointed at the wrong host with an id it does not know and answered 404 into the initials placeholder (upstream #119). The token belongs to the profile on that server: `AsyncCachedImage` attaches `X-Emby-Token` only for the active host, so a foreign host is served by the `api_key` in the query or not at all.
    func userProfileImageURL(
        userID: String,
        tag: String?,
        baseURL: URL,
        token: String?,
        maxWidth: Int = ImageWidth.avatar,
        allowMissingTag: Bool = false
    ) -> URL? {
        guard tag != nil || (allowMissingTag && DeepLinkRoute.isItemID(userID)) else { return nil }
        return Self.buildURL(
            base: baseURL,
            path: "/Users/\(userID)/Images/Primary",
            tag: tag,
            maxWidth: maxWidth,
            maxHeight: nil,
            token: token
        )
    }

}
