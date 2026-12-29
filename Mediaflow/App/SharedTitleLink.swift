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

    struct Episode: Equatable {
        let season: Int
        let number: Int

        init?(season: Int, number: Int) {
            guard (0...9999).contains(season), (1...99999).contains(number) else { return nil }
            self.season = season
            self.number = number
        }

        init?(item: JellyfinItem, seriesID: String) {
            guard item.type == .episode, !item.isVirtual,
                  let parent = item.seriesId.flatMap(SharedTitleLink.jellyfinID),
                  parent == SharedTitleLink.jellyfinID(seriesID),
                  let season = item.parentIndexNumber, let number = item.indexNumber else { return nil }
            self.init(season: season, number: number)
        }

        var label: String { String(format: "S%02dE%02d", season, number) }
    }

    let episode: Episode?
    let seconds: Int?
    /// A version is meaningful only on the originating library item.
    let version: String?
    let kind: Kind
    let providers: ProviderIDs
    let libraryItem: LibraryItem?
    private(set) var opensCatalog = false

    init?(catalog kind: Kind, tmdbID: Int) {
        self.init(kind: kind, providers: .init(tmdb: tmdbID, imdb: nil, tvdb: nil))
        opensCatalog = true
    }

    var catalogMedia: SeerrMedia? {
        guard opensCatalog else { return nil }
        return catalogFallback
    }

    var catalogFallback: SeerrMedia? {
        guard let tmdb = providers.tmdb else { return nil }
        return .stub(tmdbID: tmdb, mediaType: kind == .movie ? .movie : .tv)
    }

    init?(kind: Kind, providers: ProviderIDs, libraryItem: LibraryItem? = nil,
          episode: Episode? = nil, seconds: Int? = nil, version: String? = nil) {
        guard !providers.isEmpty || libraryItem != nil,
              episode == nil || kind == .series,
              seconds == nil || ((kind == .movie || episode != nil) && (0...604_799).contains(seconds ?? -1))
        else { return nil }
        if let version {
            guard kind == .movie, libraryItem != nil, Self.jellyfinID(version) == version else { return nil }
        }
        self.episode = episode
        self.seconds = seconds
        self.version = version
        self.kind = kind
        self.providers = providers
        self.libraryItem = libraryItem
    }

    init?(item: JellyfinItem, serverID: String?, episode selected: JellyfinItem? = nil,
          seconds: Int? = nil, version: String? = nil) {
        guard let kind = Kind(itemType: item.type), !item.isVirtual else { return nil }
        let origin = item.serverID ?? serverID
        let episode = selected.flatMap { Episode(item: $0, seriesID: item.id) }
        guard selected == nil || (episode != nil && (selected?.serverID == nil || selected?.serverID == origin)) else { return nil }
        let library = origin.flatMap { LibraryItem(itemID: item.id, serverID: $0) }
        let source = version.flatMap(Self.jellyfinID)
        if version != nil {
            guard let source, library != nil,
                  item.selectableMediaSources.contains(where: { Self.jellyfinID($0.id) == source }) else { return nil }
        }
        self.init(
            kind: kind,
            providers: ProviderIDs(item: item),
            libraryItem: library, episode: episode, seconds: seconds, version: source
        )
    }

    /// Avoid exposing even an opaque library ID on public links when TMDB identifies
    /// the work. Preserve the scoped target for a known edition and legacy QR routes.
    func shareURL(host: String? = Self.configuredHost, keepEdition: Bool = false) -> URL? {
        guard Self.host(host) != nil, !opensCatalog, !keepEdition, version == nil, providers.tmdb != nil
        else { return url(host: host) }
        return Self(kind: kind, providers: providers, episode: episode, seconds: seconds)?.url(host: host)
    }

    func url(host: String? = Self.configuredHost) -> URL? {
        var parts = URLComponents()
        let webHost = opensCatalog ? nil : Self.host(host)
        let short = webHost != nil && libraryItem == nil && providers.tmdb != nil
        parts.scheme = webHost == nil ? AppBrand.urlScheme : "https"
        parts.host = webHost ?? (opensCatalog ? Self.catalogHost : Self.appHost)
        var query: [URLQueryItem] = []
        if short, let tmdb = providers.tmdb {
            parts.path = "/\(kind.rawValue)/\(tmdb)"
            if let episode { parts.path += "/season/\(episode.season)/episode/\(episode.number)" }
        } else {
            parts.path = (webHost == nil ? Self.appPathPrefix : Self.webPathPrefix) + kind.rawValue
            if let tmdb = providers.tmdb { query.append(.init(name: "tmdb", value: String(tmdb))) }
            if let episode {
                query.append(.init(name: "season", value: String(episode.season)))
                query.append(.init(name: "episode", value: String(episode.number)))
            }
        }
        if let imdb = providers.imdb { query.append(.init(name: "imdb", value: imdb)) }
        if let tvdb = providers.tvdb { query.append(.init(name: "tvdb", value: String(tvdb))) }
        if let libraryItem {
            query.append(.init(name: "item", value: libraryItem.id))
            query.append(.init(name: "scope", value: libraryItem.scope))
        }
        if let version { query.append(.init(name: "version", value: version)) }
        if let seconds { query.append(.init(name: "t", value: String(seconds))) }
        if !query.isEmpty { parts.queryItems = query }
        guard let url = parts.url, url.absoluteString.utf8.count <= 512 else { return nil }
        return url
    }

    static func parse(_ url: URL, host: String? = Self.configuredHost) -> Self? {
        let address = url.absoluteString
        guard address.utf8.count <= 512,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.fragment == nil, parts.percentEncodedQuery != "" else { return nil }
        let lower = address.lowercased()
        let isCatalog = lower.hasPrefix("\(AppBrand.urlScheme)://\(Self.catalogHost)/")
        let app = isCatalog || lower.hasPrefix("\(AppBrand.urlScheme)://\(Self.appHost)/")
        guard app || Self.host(host).map({ lower.hasPrefix("https://\($0)/") }) == true else { return nil }

        let path = parts.percentEncodedPath
        let prefix = app ? Self.appPathPrefix : Self.webPathPrefix
        let kind: Kind
        var values: [String: String] = [:]
        let short = !path.hasPrefix(prefix)
        if short {
            let segments = path.components(separatedBy: "/")
            guard !app, segments.count == 3 || segments.count == 7, segments[0].isEmpty,
                  let type = Kind(rawValue: segments[1]) else { return nil }
            kind = type
            values["tmdb"] = segments[2]
            if segments.count == 7 {
                guard segments[3] == "season", segments[5] == "episode" else { return nil }
                values["season"] = segments[4]
                values["episode"] = segments[6]
            }
        } else {
            guard let type = Kind(rawValue: String(path.dropFirst(prefix.count))) else { return nil }
            kind = type
        }
        let allowed = short ? ["t", "imdb", "tvdb"] :
            ["tmdb", "imdb", "tvdb", "item", "scope", "version", "season", "episode", "t"]
        for field in parts.percentEncodedQueryItems ?? [] {
            guard allowed.contains(field.name), let value = field.value,
                  values.updateValue(value, forKey: field.name) == nil else { return nil }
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
        var episode: Episode?
        if values["season"] != nil || values["episode"] != nil {
            guard let season = values["season"].flatMap(Int.init), String(season) == values["season"],
                  let number = values["episode"].flatMap(Int.init), String(number) == values["episode"],
                  let target = Episode(season: season, number: number) else { return nil }
            episode = target
        }
        let seconds = values["t"].flatMap(Int.init)
        guard seconds.map(String.init) == values["t"] else { return nil }
        return Self(kind: kind, providers: providers, libraryItem: libraryItem, episode: episode,
                    seconds: seconds, version: values["version"])
    }

    static func pasted(_ input: String) -> Self? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 512, let url = URL(string: text, encodingInvalidCharacters: false) else { return nil }
        return parse(url)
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
