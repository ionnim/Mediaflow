import CryptoKit
import Foundation

/// A movie or series in the recipient's library or Catalog. A catalog link only carries
/// the public TMDB ID and kind, even when a particular library already has the title.
struct SharedTitleLink: Equatable {
    private static let appHost = "share"
    private static let catalogHost = "catalog"
    private static let appPathPrefix = "/v1/"
    private static let webPathPrefix = "/\(appHost)\(appPathPrefix)"

    enum Kind: String {
        case movie, series

        init?(itemType: ItemType) {
            switch itemType {
            case .movie: self = .movie
            case .series: self = .series
            default: return nil
            }
        }

        var itemType: ItemType { self == .movie ? .movie : .series }
    }

    struct ProviderIDs: Equatable {
        let tmdb: Int?
        let imdb: String?
        let tvdb: Int?

        init(tmdb: Int?, imdb: String?, tvdb: Int?) {
            self.tmdb = tmdb.flatMap { $0 > 0 ? $0 : nil }
            self.imdb = imdb.flatMap { raw in
                let value = raw.lowercased()
                return value.range(of: #"\Att[0-9]{7,16}\z"#, options: .regularExpression) != nil
                    && value.dropFirst(2).contains(where: { $0 != "0" }) ? value : nil
            }
            self.tvdb = tvdb.flatMap { $0 > 0 ? $0 : nil }
        }

        init(item: JellyfinItem) {
            self.init(tmdb: item.tmdbID, imdb: item.imdbID, tvdb: item.tvdbID)
        }

        var isEmpty: Bool { tmdb == nil && imdb == nil && tvdb == nil }

        func conflicts(with other: Self) -> Bool {
            (tmdb != nil && other.tmdb != nil && tmdb != other.tmdb)
                || (imdb != nil && other.imdb != nil && imdb != other.imdb)
                || (tvdb != nil && other.tvdb != nil && tvdb != other.tvdb)
        }

        func matches(_ other: Self) -> Bool {
            !conflicts(with: other) && (
                (tmdb != nil && tmdb == other.tmdb)
                    || (imdb != nil && imdb == other.imdb)
                    || (tvdb != nil && tvdb == other.tvdb)
            )
        }
    }

    struct LibraryItem: Equatable {
        let id: String
        let scope: String

        init?(itemID: String, serverID: String) {
            guard let id = SharedTitleLink.jellyfinID(itemID),
                  let scope = Self.scope(serverID: serverID, itemID: id) else { return nil }
            self.id = id
            self.scope = scope
        }

        fileprivate init?(id: String, scope: String) {
            guard SharedTitleLink.jellyfinID(id) == id,
                  scope.range(of: #"\A[0-9a-f]{64}\z"#, options: .regularExpression) != nil else { return nil }
            self.id = id
            self.scope = scope
        }

        func belongs(to serverID: String) -> Bool {
            Self.scope(serverID: serverID, itemID: id) == scope
        }

        private static func scope(serverID: String, itemID: String) -> String? {
            guard let serverID = SharedTitleLink.jellyfinID(serverID) else { return nil }
            let input = Data("mediaflow.share.v1:\(serverID):\(itemID)".utf8)
            return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
        }
    }

    static var configuredHost: String? {
        host(Bundle.main.object(forInfoDictionaryKey: "MediaflowShareHost") as? String)
    }

    let kind: Kind
    let providers: ProviderIDs
    let libraryItem: LibraryItem?
    private(set) var opensCatalog = false

    init?(catalog kind: Kind, tmdbID: Int) {
        self.init(kind: kind, providers: .init(tmdb: tmdbID, imdb: nil, tvdb: nil))
        opensCatalog = true
    }

    var catalogMedia: SeerrMedia? {
        guard opensCatalog, let tmdb = providers.tmdb else { return nil }
        return .stub(tmdbID: tmdb, mediaType: kind == .movie ? .movie : .tv)
    }

    init?(kind: Kind, providers: ProviderIDs, libraryItem: LibraryItem? = nil) {
        guard !providers.isEmpty || libraryItem != nil else { return nil }
        self.kind = kind
        self.providers = providers
        self.libraryItem = libraryItem
    }

    init?(item: JellyfinItem, serverID: String?) {
        guard let kind = Kind(itemType: item.type), !item.isVirtual else { return nil }
        let origin = item.serverID ?? serverID
        self.init(
            kind: kind,
            providers: ProviderIDs(item: item),
            libraryItem: origin.flatMap { LibraryItem(itemID: item.id, serverID: $0) }
        )
    }

    func url(host: String? = Self.configuredHost) -> URL? {
        let webHost = Self.host(host)
        var parts = URLComponents()
        if let webHost, !opensCatalog {
            parts.scheme = "https"
            parts.host = webHost
            parts.path = Self.webPathPrefix + kind.rawValue
        } else {
            parts.scheme = AppBrand.urlScheme
            parts.host = opensCatalog ? Self.catalogHost : Self.appHost
            parts.path = Self.appPathPrefix + kind.rawValue
        }
        var query: [URLQueryItem] = []
        if let tmdb = providers.tmdb { query.append(.init(name: "tmdb", value: String(tmdb))) }
        if let imdb = providers.imdb { query.append(.init(name: "imdb", value: imdb)) }
        if let tvdb = providers.tvdb { query.append(.init(name: "tvdb", value: String(tvdb))) }
        if let libraryItem {
            query.append(.init(name: "item", value: libraryItem.id))
            query.append(.init(name: "scope", value: libraryItem.scope))
        }
        parts.queryItems = query
        return parts.url
    }

    static func parse(_ url: URL, host: String? = Self.configuredHost) -> Self? {
        let address = url.absoluteString
        guard address.utf8.count <= 512 else { return nil }
        let lowercaseAddress = address.lowercased()
        let pathPrefix: String
        let isCatalog = lowercaseAddress.hasPrefix("\(AppBrand.urlScheme)://\(Self.catalogHost)/")
        if isCatalog || lowercaseAddress.hasPrefix("\(AppBrand.urlScheme)://\(Self.appHost)/") {
            pathPrefix = Self.appPathPrefix
        } else if let host = Self.host(host), lowercaseAddress.hasPrefix("https://\(host)/") {
            pathPrefix = Self.webPathPrefix
        } else {
            return nil
        }
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.fragment == nil,
              parts.percentEncodedPath.hasPrefix(pathPrefix),
              let kind = Kind(rawValue: String(parts.percentEncodedPath.dropFirst(pathPrefix.count))),
              let query = parts.percentEncodedQueryItems else { return nil }

        var values: [String: String] = [:]
        for field in query {
            guard ["tmdb", "imdb", "tvdb", "item", "scope"].contains(field.name),
                  let value = field.value, values.updateValue(value, forKey: field.name) == nil else { return nil }
        }

        let providers = ProviderIDs(tmdb: values["tmdb"].flatMap(Int.init),
                                    imdb: values["imdb"], tvdb: values["tvdb"].flatMap(Int.init))
        guard providers.tmdb.map(String.init) == values["tmdb"],
              providers.tvdb.map(String.init) == values["tvdb"],
              providers.imdb == values["imdb"] else { return nil }

        if isCatalog {
            guard values.count == 1, let tmdbID = providers.tmdb else { return nil }
            return Self(catalog: kind, tmdbID: tmdbID)
        }

        var libraryItem: LibraryItem?
        if values["item"] != nil || values["scope"] != nil {
            guard let id = values["item"], let scope = values["scope"],
                  let item = LibraryItem(id: id, scope: scope) else { return nil }
            libraryItem = item
        }
        return Self(kind: kind, providers: providers, libraryItem: libraryItem)
    }

    nonisolated static func jellyfinID(_ value: String) -> String? {
        let hex = value.replacingOccurrences(of: "-", with: "").lowercased()
        guard hex.range(of: #"\A[0-9a-f]{32}\z"#, options: .regularExpression) != nil,
              hex.contains(where: { $0 != "0" }),
              value.utf8.count == 32 || UUID(uuidString: value) != nil else { return nil }
        return hex
    }

    private static func host(_ value: String?) -> String? {
        guard let value, value.utf8.count <= 253,
              value.range(of: #"\A(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\z"#,
                          options: .regularExpression) != nil else { return nil }
        return value.lowercased()
    }
}
