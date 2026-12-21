import Foundation

@MainActor
final class JellyfinClient {
    let httpClient: HTTPClientProtocol
    /// Stable per-install device id (auth header + stream URLs). Exposed because /Videos/ActiveEncodings kills transcodes by (DeviceId, PlaySessionId).
    private(set) var deviceID: String
    private let appVersion: String

    /// Discovery is scoped to the live Jellyfin session and expires when the host changes plugins.
    private var mediaflowCapabilities: (url: URL?, viewer: String, token: String, expires: Date, features: Set<String>)?

    var baseURL: URL?
    var accessToken: String? {
        didSet {
            if oldValue != accessToken {
                mediaflowCapabilities = nil
                onAccessTokenChange?()
            }
            if let accessToken { onAccessTokenSet?(accessToken) }
        }
    }
    /// Registers credentials with the log redactors, on both live and bound clients.
    var onAccessTokenSet: ((String) -> Void)?
    /// Observed by the active session owner, including when a credential is cleared.
    var onAccessTokenChange: (() -> Void)?
    /// Holds requests back from a LAN address that has not proved it is this session's server
    /// (audit NET-201). nil on a sign-in client, whose route is resolved before it sends anything.
    var routeGate: RouteGate?
    /// Set on a client that reports for a session that may already be over (a stop, a track's
    /// progress): the address follows this source instead of `baseURL`, and the request is dropped
    /// when the check says the session is no longer the live one. The token it carries is its own.
    var baseURLSource: (() -> URL?)?
    var sessionIsStillCurrent: (() -> Bool)?
    /// A sign-in client's route probe while it runs, so the screens share one (audit review R-ROUTE-24).
    var pendingRouteResolve: Task<URL, Never>?

    /// `accessToken` for a URL built on the spot (image `api_key`, a download's header), or nil
    /// while the address has not proved itself, so such a URL goes out without it.
    var verifiedAccessToken: String? {
        guard let baseURL, routeGate?.allows(baseURL) ?? true else { return nil }
        return accessToken
    }

    /// `baseURL` once credentials may go there, nil before.
    var verifiedBaseURL: URL? {
        guard let baseURL, routeGate?.allows(baseURL) ?? true else { return nil }
        return baseURL
    }

    init(httpClient: HTTPClientProtocol = HTTPClient()) {
        self.httpClient = httpClient
        self.deviceID = Self.getOrCreateDeviceID()
        self.appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    func request<T: Decodable & Sendable>(
        endpoint: APIEndpoint,
        responseType: T.Type,
        sessionIsCurrent: (() -> Bool)? = nil
    ) async throws -> T {
        let baseURL = try await admittedBaseURL()
        // Route admission can suspend while a profile switch replaces the live token.
        if let sessionIsCurrent, !sessionIsCurrent() { throw CancellationError() }
        let headers = buildHeaders(requiresAuth: endpoint.requiresAuth)
        return try await httpClient.request(
            baseURL: baseURL,
            endpoint: endpoint,
            headers: headers,
            responseType: responseType
        )
    }

    /// Variant with a caller-supplied decoder, needed for Live TV whose date format the shared `.iso8601` decoder can't parse.
    func request<T: Decodable & Sendable>(
        endpoint: APIEndpoint,
        responseType: T.Type,
        decoder: JSONDecoder
    ) async throws -> T {
        let baseURL = try await admittedBaseURL()
        let headers = buildHeaders(requiresAuth: endpoint.requiresAuth)
        let (data, _) = try await httpClient.requestData(
            baseURL: baseURL, endpoint: endpoint, headers: headers)
        do {
            // Off the main actor, like HTTPClient.request (audit NET-204).
            return try await HTTPClient.decodeValue(from: data, using: decoder)
        } catch {
            // Mirror HTTPClient.request: localized message instead of raw DecodingError.
            throw APIError.decodingError(error)
        }
    }

    func request(endpoint: APIEndpoint, sessionIsCurrent: (() -> Bool)? = nil) async throws {
        let baseURL = try await admittedBaseURL()
        if let sessionIsCurrent, !sessionIsCurrent() { throw CancellationError() }
        let headers = buildHeaders(requiresAuth: endpoint.requiresAuth)
        try await httpClient.request(
            baseURL: baseURL,
            endpoint: endpoint,
            headers: headers
        )
    }

    /// Every request waits here, the unauthenticated ones included: the stored-password login is one
    /// of them.
    func admittedBaseURL() async throws -> URL {
        let current: () -> URL? = { self.baseURLSource?() ?? self.baseURL }
        let url: URL
        if let routeGate {
            url = try await routeGate.admit(current)
        } else {
            guard let baseURL = current() else { throw APIError.invalidURL }
            url = baseURL
        }
        if let sessionIsStillCurrent, !sessionIsStillCurrent() { throw CancellationError() }
        return url
    }

    /// The header for a request built on the spot, like `verifiedAccessToken` it carries the token
    /// only while the address has proved itself (audit final review FR-NET-5).
    var verifiedAuthHeader: String {
        buildMediaBrowserHeader(includeToken: verifiedAccessToken != nil)
    }

    func buildAuthHeader() -> String {
        buildMediaBrowserHeader(includeToken: true)
    }

    /// Single owner of the MediaBrowser header so client/device/version can't drift between the engine device profile and per-request headers.
    private func buildMediaBrowserHeader(includeToken: Bool) -> String {
        var authParts = [
            "Client=\"\(AppBrand.name)\"",
            "Device=\"\(ClientDevice.name)\"",
            "DeviceId=\"\(deviceID)\"",
            "Version=\"\(appVersion)\"",
        ]
        if includeToken, let token = accessToken {
            authParts.append("Token=\"\(token)\"")
        }
        return "MediaBrowser \(authParts.joined(separator: ", "))"
    }

    private func buildHeaders(requiresAuth: Bool) -> [String: String] {
        [
            "Authorization": buildMediaBrowserHeader(includeToken: requiresAuth),
            "Accept": "application/json",
        ]
    }

    private static func getOrCreateDeviceID() -> String {
        let key = AppBrand.deviceIDKey
        if let existing = UserDefaults.standard.string(forKey: key) {
            return existing
        }
        let newID = UUID().uuidString
        UserDefaults.standard.set(newID, forKey: key)
        return newID
    }
}

extension JellyfinClient {
    func mediaflowSeerrURL(token: String, secureAlternative: URL?, isCurrent: () -> Bool) async throws -> URL? {
        var route = try await admittedBaseURL()
        // This response chooses where a password may go. An unauthenticated transport cannot choose it.
        if route.scheme?.lowercased() != "https", let secureAlternative {
            await routeGate?.waitUntilSettled()
            if routeGate?.hasVerified(secureAlternative) == true { route = secureAlternative }
        }
        guard route.scheme?.lowercased() == "https" else { return nil }
        try Task.checkCancellation()
        guard accessToken == token, isCurrent() else { throw CancellationError() }
        let configuration: ManagedSeerrConfiguration
        do {
            configuration = try await httpClient.request(
                baseURL: route, endpoint: ManagedSeerrConfiguration.Endpoint(),
                headers: buildHeaders(requiresAuth: true), responseType: ManagedSeerrConfiguration.self
            )
        } catch let error as APIError where error.isNotFound {
            return nil
        }
        try Task.checkCancellation()
        guard accessToken == token, isCurrent() else { throw CancellationError() }
        return configuration.url.flatMap(ManagedSeerrConfiguration.validatedURL)
    }

    /// A missing plugin or a different major version has no usable v1 features. Authentication
    /// and transport errors propagate so a denied request cannot silently select another source.
    func mediaflowFeatures(viewerID: String, token: String, isCurrent: @escaping () -> Bool) async throws -> Set<String> {
        let url = baseURL
        let live = { self.accessToken == token && self.baseURL == url && isCurrent() }
        try Task.checkCancellation()
        guard live() else { throw CancellationError() }
        if let cached = mediaflowCapabilities, cached.url == url, cached.token == token,
           cached.viewer == viewerID, cached.expires > Date.now { return cached.features }
        let features: Set<String>
        do {
            let result = try await request(endpoint: CapabilitiesEndpoint(), responseType: Capabilities.self,
                                           sessionIsCurrent: live)
            features = result.features
        } catch let error as APIError where error.isNotFound {
            features = []
        }
        try Task.checkCancellation()
        guard live() else { throw CancellationError() }
        mediaflowCapabilities = (url, viewerID, token, Date.now.addingTimeInterval(60), features)
        return features
    }

    private nonisolated struct Capabilities: Decodable {
        let features: Set<String>

        private enum CodingKeys: String, CodingKey { case apiVersion, features }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let version = try fields.decode(Int.self, forKey: .apiVersion)
            features = version == 1 ? try fields.decode(Set<String>.self, forKey: .features) : []
        }
    }

    private nonisolated struct CapabilitiesEndpoint: APIEndpoint {
        let path = "/Mediaflow/v1/capabilities"
        let method = HTTPMethod.get
        let bypassesResponseCache = true
    }
}
