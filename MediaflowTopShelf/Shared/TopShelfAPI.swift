import Foundation

/// The extension can't fit the app's dependency graph. Its requests are read-only and
/// profile scoped. It never needs a playback session or a watch-history update.
nonisolated struct TopShelfAPI: Sendable {
    let session: SharedSession

    private static let deviceID: String = {
        // Stable per-extension device id (App Group UserDefaults, distinct from the main app's) so shelf refreshes don't fill Jellyfin's session list with one-off rows.
        let defaults = UserDefaults(suiteName: TopShelfCachePolicy.appGroup)
        let key = "topShelf.deviceID"
        if let existing = defaults?.string(forKey: key) { return existing }
        let new = UUID().uuidString
        defaults?.set(new, forKey: key)
        return new
    }()

    func releases(now: Date) async throws -> [TopShelfItem] {
        let response: ItemsResponse = try await get(releasesURL(now: now))
        return response.items ?? []
    }

    func releasesURL(now: Date) -> URL {
        endpoint(path: "/Users/\(session.userID)/Items", query: [
            "Recursive": "true", "IncludeItemTypes": "Movie", "SortBy": "PremiereDate,SortName",
            "SortOrder": "Descending,Ascending", "MaxPremiereDate": now.ISO8601Format(),
            "IsVirtualItem": "false", "IsMissing": "false", "Limit": "32",
            "EnableUserData": "false", "EnableTotalRecordCount": "false",
            "Fields": "ImageTags,BackdropImageTags,ProviderIds,LocalTrailerCount,Etag"
        ])
    }

    func trailers(for movie: TopShelfItem) async throws -> [Trailer] {
        let url = endpoint(path: "/Users/\(session.userID)/Items/\(movie.id)/LocalTrailers",
                           query: ["UserId": session.userID, "Fields": "MediaSources"])
        let trailers: [Trailer] = try await get(url)
        return trailers.filter { $0.id != movie.id && $0.sourceID != movie.id && $0.isCandidate }
    }

    nonisolated struct Trailer: Decodable, Sendable {
        let id: String
        let container: String?
        let locationType: String?
        let runTimeTicks: Int64?
        let type: String?
        let mediaSources: [Source]?

        nonisolated struct Source: Decodable, Sendable {
            let id: String?
            let container: String?
            enum CodingKeys: String, CodingKey {
                case id = "Id", container = "Container"
            }
        }

        enum CodingKeys: String, CodingKey {
            case id = "Id", container = "Container", locationType = "LocationType"
            case runTimeTicks = "RunTimeTicks", type = "Type"
            case mediaSources = "MediaSources"
        }

        var sourceID: String { mediaSources?.first?.id ?? id }

        var fileType: String {
            (mediaSources?.first?.container ?? container ?? "").lowercased()
                .split(separator: ",").first.map(String.init) ?? ""
        }

        var isCandidate: Bool {
            TopShelfAPI.validID(id) && locationType?.caseInsensitiveCompare("Virtual") != .orderedSame
                && (type == nil || type == "Trailer" || type == "Video")
                && (runTimeTicks.map { (1...6_000_000_000).contains($0) } ?? true)
        }
    }

    static func validID(_ value: String) -> Bool {
        let compact = value.utf8.filter { $0 != 45 }
        return compact.count == 32 && compact.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }

    /// The extension may need the public backdrop while the host prepares a composite.
    /// No credentials are sent to tvOS, including on this fallback path.
    func imageURL(movie: TopShelfItem, kind: String, tag: String) -> URL {
        var query = ["tag": tag, "maxWidth": kind == "Logo" ? "900" : "1920"]
        if kind == "Logo" { query["format"] = "png" }
        return endpoint(path: "/Items/\(movie.id)/Images/\(kind)", query: query)
    }

    func image(at url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        let (data, response) = try await Self.urlSession.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    /// Ask for progressive MP4 when the original container isn't native to tvOS.
    /// Only LocalTrailers results are eligible. The main movie is never requested here.
    func previewRequest(_ trailer: Trailer, original: Bool) -> URLRequest {
        var query = ["MediaSourceId": trailer.sourceID, "Static": original ? "true" : "false"]
        if !original {
            query.merge(["VideoCodec": "h264", "AudioCodec": "aac", "MaxWidth": "1920",
                         "MaxHeight": "1080", "MaxAudioChannels": "2", "VideoBitRate": "4500000",
                         "AudioBitRate": "160000", "SubtitleStreamIndex": "-1"]) { _, value in value }
        }
        let ext = original && ["mov", "m4v"].contains(trailer.fileType) ? trailer.fileType : "mp4"
        let url = endpoint(path: "/Videos/\(trailer.id)/stream.\(ext)", query: query)
        var request = URLRequest(url: url)
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        return request
    }

    private func endpoint(path: String, query: [String: String]) -> URL {
        var base = session.baseURL.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        var components = URLComponents(string: base + path)!
        components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        return components.url!
    }

    /// Ignore proxy caches across profiles. An unreachable secondary should not hold
    /// up the active server's releases beyond Home's own deadline for that server.
    private static let urlSession = makeSession(request: 8, resource: 10)
    private static let secondaryURLSession = makeSession(request: 4, resource: 4)

    private static func makeSession(request: TimeInterval, resource: TimeInterval) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = request
        configuration.timeoutIntervalForResource = resource
        return URLSession(configuration: configuration)
    }

    private func get<T: Decodable>(_ url: URL) async throws -> T {
        var request = URLRequest(url: url)
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let urlSession = session.serverID == nil ? Self.urlSession : Self.secondaryURLSession
        let (data, response) = try await urlSession.data(for: request)
        // A 401 after a token rotation used to surface as a JSON decode error, which named the
        // wrong cause in the log.
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw TopShelfHTTPError(status: http.statusCode)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private var authHeader: String {
        let parts = [
            "Client=\"\(AppBrand.name)\"",
            "Device=\"\(ClientDevice.name)\"",
            "DeviceId=\"\(Self.deviceID)\"",
            "Version=\"1.0\"",
            "Token=\"\(session.accessToken)\"",
        ]
        return "MediaBrowser " + parts.joined(separator: ", ")
    }

}

nonisolated private struct ItemsResponse: Decodable {
    let items: [TopShelfItem]?
    enum CodingKeys: String, CodingKey {
        case items = "Items"
    }
}

nonisolated struct TopShelfHTTPError: LocalizedError {
    let status: Int
    var errorDescription: String? { "HTTP \(status)" }
}
