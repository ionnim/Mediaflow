import Foundation

nonisolated enum SeerrImageURL: Equatable, Sendable {
    case direct
    case proxy(URL)
    case unavailable

    private static let directBase = URL(string: "https://image.tmdb.org/t/p")!
    private static let proxyPath = "imageproxy/tmdb/t/p"

    /// Image requests to this public route carry neither a Seerr cookie nor a Jellyfin token.
    static func isProxyURL(_ url: URL) -> Bool {
        let path = url.path
        guard let route = path.range(of: "/\(proxyPath)/", options: .backwards) else { return false }
        return path[route.upperBound...].split(separator: "/").count == 2
    }

    private func url(path: String?, size: String) -> URL? {
        guard let path else { return nil }
        let filename = path.hasPrefix("/") ? String(path.dropFirst()) : path
        guard !filename.isEmpty, !filename.contains("/"), filename != ".", filename != ".." else { return nil }
        let base: URL
        switch self {
        case .direct:
            base = Self.directBase
        case .proxy(let server):
            guard var components = URLComponents(url: server, resolvingAgainstBaseURL: true) else { return nil }
            components.query = nil
            components.fragment = nil
            guard let server = components.url else { return nil }
            base = server.appendingPathComponent(Self.proxyPath)
        case .unavailable:
            return nil
        }
        return base.appendingPathComponent(size).appendingPathComponent(filename)
    }

    enum PosterSize: String {
        case w342, w500, w780

        /// Smallest rendition that still covers `pixelWidth`, the same rule `ImageWidth` applies to
        /// Jellyfin (upstream #129). A poster card is 572px at Large Cards on tvOS, which w500 does
        /// not reach, so the card asks by width rather than taking the default.
        static func covering(_ pixelWidth: Int) -> PosterSize {
            if pixelWidth <= 342 { return .w342 }
            return pixelWidth <= 500 ? .w500 : .w780
        }
    }

    enum BackdropSize: String {
        case w780, w1280
        /// The upright iPhone's 4:5 crop of a backdrop needs more than w1280's 720 rows.
        case original

        /// Smallest rendition that still covers `pixelWidth`. The 16:9 tiles reach 936px at Large
        /// Cards on tvOS, past what w780 carries.
        static func covering(_ pixelWidth: Int) -> BackdropSize {
            pixelWidth <= 780 ? .w780 : .w1280
        }
    }

    func poster(path: String?, size: PosterSize = .w500) -> URL? {
        url(path: path, size: size.rawValue)
    }

    func backdrop(path: String?, size: BackdropSize = .w1280) -> URL? {
        url(path: path, size: size.rawValue)
    }

    /// Seerr can send a full TMDB URL for a season's still, including a double slash before the filename.
    func episodeStill(path: String?) -> URL? {
        guard let path else { return nil }
        if let source = URLComponents(string: path), source.scheme != nil {
            let segments = source.path.split(separator: "/")
            guard source.scheme?.lowercased() == "https",
                  source.host?.lowercased() == Self.directBase.host,
                  segments.count == 4, segments[0] == "t", segments[1] == "p" else { return nil }
            return url(path: String(segments[3]), size: "original")
        }
        return url(path: path, size: "original")
    }

    /// TMDB duotone treatment: collapses a colour logo to white-on-grey so network/studio tiles stay consistent on dark, matching Jellyseerr's CompanyCard.
    func duotoneLogo(path: String?) -> URL? {
        url(path: path, size: "w780_filter(duotone,ffffff,bababa)")
    }

    enum ProfileSize: String {
        case w185, h632

        /// Smallest rendition that still covers `pixelWidth`. TMDB offers nothing between the two,
        /// so anything past 185 jumps to h632 (about 421pt wide at the 2:3 profile ratio).
        static func covering(_ pixelWidth: Int) -> ProfileSize {
            pixelWidth <= 185 ? .w185 : .h632
        }
    }

    func profile(path: String?, size: ProfileSize = .w185) -> URL? {
        url(path: path, size: size.rawValue)
    }

    func logo(path: String?) -> URL? {
        url(path: path, size: "w92")
    }
}
