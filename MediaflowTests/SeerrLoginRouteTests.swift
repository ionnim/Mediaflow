import Testing
import Foundation
@testable import Mediaflow

/// upstream #214: a Seerr backed by Plex answers /auth/jellyfin with HTTP 500 "Jellyfin login is
/// disabled", so typed credentials have to reach /auth/local there.
@MainActor
struct SeerrLoginRouteTests {

    private func settings(_ json: String) throws -> SeerrPublicSettings {
        try JSONDecoder().decode(SeerrPublicSettings.self, from: Data(json.utf8))
    }

    @Test func plexServerGoesLocalEvenWithoutAnEmail() throws {
        let plex = try settings(#"{"localLogin":true,"mediaServerLogin":true,"mediaServerType":1}"#)
        #expect(!plex.acceptsJellyfinLogin)
        #expect(SeerrLoginRoute.resolve(identifier: "tom", settings: plex) == .local)
    }

    @Test func mediaServerLoginOffGoesLocal() throws {
        let off = try settings(#"{"localLogin":true,"mediaServerLogin":false,"mediaServerType":2}"#)
        #expect(SeerrLoginRoute.resolve(identifier: "tom", settings: off) == .local)
    }

    @Test func jellyfinServerSplitsOnTheEmailShape() throws {
        let jellyfin = try settings(#"{"localLogin":true,"mediaServerLogin":true,"mediaServerType":2}"#)
        #expect(SeerrLoginRoute.resolve(identifier: "tom", settings: jellyfin) == .jellyfin)
        #expect(SeerrLoginRoute.resolve(identifier: "tom@example.com", settings: jellyfin) == .local)
    }

    @Test func localLoginOffKeepsJellyfin() throws {
        let noLocal = try settings(#"{"localLogin":false,"mediaServerLogin":true,"mediaServerType":3}"#)
        #expect(SeerrLoginRoute.resolve(identifier: "tom@example.com", settings: noLocal) == .jellyfin)
    }

    @Test func unknownSettingsKeepThePreviousRouteForUsernames() {
        #expect(SeerrLoginRoute.resolve(identifier: "tom", settings: nil) == .jellyfin)
        #expect(SeerrLoginRoute.resolve(identifier: "tom@example.com", settings: nil) == .local)
    }

    @Test func missingFieldsDecodeAsPermissive() throws {
        let bare = try settings("{}")
        #expect(bare.acceptsJellyfinLogin)
        #expect(bare.acceptsLocalLogin)
    }

    private final class RecordingAuth: SeerrAuthServiceProtocol, @unchecked Sendable {
        var calls: [SeerrLoginRoute] = []
        var localError: APIError?
        var jellyfinError: APIError?

        func loginWithJellyfin(username: String, password: String) async throws -> SeerrUser {
            calls.append(.jellyfin)
            if let jellyfinError { throw jellyfinError }
            return .stub
        }
        func loginWithLocal(email: String, password: String) async throws -> SeerrUser {
            calls.append(.local)
            if let localError { throw localError }
            return .stub
        }
        func publicSettings() async throws -> SeerrPublicSettings { throw APIError.invalidResponse }
        func currentUser() async throws -> SeerrUser { .stub }
        func logout() async throws {}
    }

    /// A Jellyfin username that happens to be an email: local rejects it with 403, Jellyfin signs in.
    @Test func rejectedLocalFallsBackToJellyfin() async throws {
        let auth = RecordingAuth()
        auth.localError = .httpError(statusCode: 403, data: nil)
        let jellyfin = try settings(#"{"localLogin":true,"mediaServerLogin":true,"mediaServerType":2}"#)
        _ = try await auth.loginWithTypedCredentials(identifier: "tom@example.com", password: "p", settings: jellyfin)
        #expect(auth.calls == [.local, .jellyfin])
    }

    @Test func plexServerNeverFallsBackToJellyfin() async throws {
        let auth = RecordingAuth()
        auth.localError = .httpError(statusCode: 403, data: nil)
        let plex = try settings(#"{"localLogin":true,"mediaServerLogin":true,"mediaServerType":1}"#)
        await #expect(throws: APIError.self) {
            _ = try await auth.loginWithTypedCredentials(identifier: "tom@example.com", password: "p", settings: plex)
        }
        #expect(auth.calls == [.local])
    }

    /// A rejected username without "@" never goes local: Seerr only matches local accounts by email.
    @Test func rejectedUsernameDoesNotTryLocal() async throws {
        let auth = RecordingAuth()
        auth.jellyfinError = .unauthorized(message: nil)
        await #expect(throws: APIError.self) {
            _ = try await auth.loginWithTypedCredentials(identifier: "tom", password: "p", settings: nil)
        }
        #expect(auth.calls == [.jellyfin])
    }

    /// A server error is not a credential verdict, so it surfaces instead of trying the other route.
    @Test func serverErrorIsNotRetried() async throws {
        let auth = RecordingAuth()
        auth.localError = .httpError(statusCode: 500, data: nil)
        await #expect(throws: APIError.self) {
            _ = try await auth.loginWithTypedCredentials(identifier: "tom@example.com", password: "p", settings: nil)
        }
        #expect(auth.calls == [.local])
    }
}

private extension SeerrUser {
    static var stub: SeerrUser {
        try! JSONDecoder().decode(SeerrUser.self, from: Data(#"{"id":1}"#.utf8))
    }
}

@MainActor
struct ManagedSeerrLoginTests {
    private let serverID = "0c2026e0c18c4bb09be89445b21be587"
    private let userID = "9cef987de23d426988ad8e9dfd4cc701"
    private let username = "viewer@example.invalid"
    private let seerrURL = URL(string: "https://requests.example.invalid/services/seerr")!

    private final class Wire: HTTPClientProtocol, @unchecked Sendable {
        typealias Handler = (URL, APIEndpoint, [String: String]) throws -> (Data, HTTPURLResponse)
        private let handler: Handler

        init(_ handler: @escaping Handler) { self.handler = handler }

        func requestData(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws -> (Data, HTTPURLResponse) {
            try handler(baseURL, endpoint, headers)
        }

        func request<T: Decodable>(baseURL: URL, endpoint: APIEndpoint, headers: [String: String], responseType: T.Type) async throws -> T {
            let (body, _) = try handler(baseURL, endpoint, headers)
            return try JSONDecoder().decode(responseType, from: body)
        }

        func request(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws {
            _ = try handler(baseURL, endpoint, headers)
        }

        static func reply(_ text: String, at url: URL, headers: [String: String] = [:]) -> (Data, HTTPURLResponse) {
            (Data(text.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
    }

    private func fixture(seerr: Wire, configuredURL: URL? = nil) throws -> (DependencyContainer, AppState, InMemoryKeychain) {
        let configuredURL = configuredURL ?? seerrURL
        let jellyfin = Wire { base, endpoint, headers in
            guard endpoint.path == "/Mediaflow/v1/seerr" else { throw APIError.invalidResponse }
            #expect(base.scheme == "https")
            #expect(endpoint.requiresAuth && endpoint.bypassesResponseCache && !endpoint.followsRedirects)
            #expect(headers.values.contains { $0.contains("fixture-jellyfin-token") })
            #expect(endpoint.body == nil)
            return Wire.reply("{\"url\":\"\(configuredURL.absoluteString)\"}", at: base)
        }
        let server = JellyfinServer(id: serverID, name: "Fixture", internalURL: nil,
                                   externalURL: URL(string: "https://jellyfin.example.invalid/media"))
        let user = JellyfinUser(id: userID, name: username, serverID: serverID, hasPassword: true,
                              primaryImageTag: nil, policy: nil)
        let keychain = InMemoryKeychain()
        let defaultsName = "ManagedSeerrTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsName)!
        defaults.removePersistentDomain(forName: defaultsName)
        let dependencies = DependencyContainer(keychainService: keychain, httpClient: jellyfin,
                                              managedSeerrHTTPClient: seerr, defaults: defaults)
        let state = AppState()
        dependencies.appState = state
        try dependencies.saveSession(server: server, user: user, token: "fixture-jellyfin-token", password: "fixture-password")
        state.setAuthenticated(server: server, user: user)
        return (dependencies, state, keychain)
    }

    @Test func aFreshJellyfinLoginConnectsSeerrUsingTheSameProfile() async throws {
        var requests = 0
        let seerr = Wire { base, endpoint, headers in
            #expect(base == seerrURL)
            switch endpoint.path {
            case "/api/v1/auth/jellyfin":
                requests += 1
                #expect(!endpoint.requiresAuth && !endpoint.followsRedirects)
                #expect(!headers.values.contains { $0.contains("fixture-jellyfin-token") })
                let body = try #require(endpoint.body)
                let sent = try JSONDecoder().decode([String: String].self, from: JSONEncoder().encode(body))
                #expect(sent == ["username": username, "password": "fixture-password"])
                return Wire.reply("{\"id\":7,\"jellyfinUserId\":\"\(userID)\"}", at: base,
                                  headers: ["Set-Cookie": "connect.sid=fixture-seerr; Path=/; Secure"])
            case "/api/v1/settings/public":
                return Wire.reply("{\"mediaServerType\":2,\"mediaServerLogin\":true}", at: base)
            case "/api/v1/auth/me":
                #expect(headers["Cookie"] == "connect.sid=fixture-seerr")
                return Wire.reply("{\"id\":7,\"jellyfinUserId\":\"\(userID)\"}", at: base)
            default:
                throw APIError.invalidResponse
            }
        }
        let (dependencies, state, keychain) = try fixture(seerr: seerr)
        await dependencies.applySeerrSession(forJellyfinUserID: userID, jellyfinServerID: serverID,
                                             freshJellyfinPassword: "fixture-password")
        #expect(requests == 1)
        #expect(state.activeSeerrUser?.id == 7)
        let stored = try keychain.loadData(for: KeychainKeys.rememberedSeerr(jellyfinServerID: serverID, jellyfinUserID: userID))
        let data = try #require(stored)
        #expect(try JSONDecoder().decode(RememberedSeerrSession.self, from: data).cookie == "connect.sid=fixture-seerr")
    }

    @Test func anUnapprovedURLDoesNotReceiveTheSavedJellyfinPassword() async throws {
        let seerr = Wire { _, endpoint, _ in
            #expect(endpoint.path != "/api/v1/auth/jellyfin")
            throw APIError.invalidResponse
        }
        let (dependencies, state, _) = try fixture(seerr: seerr)
        await dependencies.applySeerrSession(forJellyfinUserID: userID, jellyfinServerID: serverID)
        #expect(!state.isSeerrConnected)
    }

    @Test func aDifferentJellyfinIdentityDoesNotInstallTheSeerrCookie() async throws {
        let seerr = Wire { base, endpoint, _ in
            if endpoint.path == "/api/v1/settings/public" {
                return Wire.reply("{\"mediaServerType\":2,\"mediaServerLogin\":true}", at: base)
            }
            return Wire.reply("{\"id\":7,\"jellyfinUserId\":\"159645e732994f79ad5c382dd49878d4\"}", at: base,
                              headers: ["Set-Cookie": "connect.sid=other-profile; Path=/; Secure"])
        }
        let (dependencies, state, _) = try fixture(seerr: seerr)
        await dependencies.applySeerrSession(forJellyfinUserID: userID, jellyfinServerID: serverID,
                                             freshJellyfinPassword: "fixture-password")
        #expect(!state.isSeerrConnected)
        #expect(dependencies.seerrClient.sessionCookie == nil)
    }

    @Test func aDisabledSeerrLoginDoesNotReceiveCredentials() async throws {
        var checkedSettings = false
        let seerr = Wire { base, endpoint, _ in
            #expect(endpoint.path == "/api/v1/settings/public")
            checkedSettings = true
            return Wire.reply("{\"mediaServerType\":2,\"mediaServerLogin\":false}", at: base)
        }
        let (dependencies, state, _) = try fixture(seerr: seerr)
        await dependencies.applySeerrSession(forJellyfinUserID: userID, jellyfinServerID: serverID,
                                             freshJellyfinPassword: "fixture-password")
        #expect(checkedSettings && !state.isSeerrConnected)
    }

    @Test func aProfileSwitchDiscardsTheLateSeerrLogin() async throws {
        var switchProfile: (() throws -> Void)?
        let seerr = Wire { base, endpoint, _ in
            if endpoint.path == "/api/v1/settings/public" {
                return Wire.reply("{\"mediaServerType\":2,\"mediaServerLogin\":true}", at: base)
            }
            try switchProfile?()
            return Wire.reply("{\"id\":7,\"jellyfinUserId\":\"\(userID)\"}", at: base,
                              headers: ["Set-Cookie": "connect.sid=late-reply; Path=/; Secure"])
        }
        let (dependencies, state, _) = try fixture(seerr: seerr)
        let server = try #require(state.activeServer)
        let next = JellyfinUser(id: "47d29c30f2004cc99afa34dd9db02aed", name: "other", serverID: serverID,
                               hasPassword: nil, primaryImageTag: nil, policy: nil)
        switchProfile = {
            try dependencies.saveSession(server: server, user: next, token: "other-fixture-token")
            state.setAuthenticated(server: server, user: next)
        }
        await dependencies.applySeerrSession(forJellyfinUserID: userID, jellyfinServerID: serverID,
                                             freshJellyfinPassword: "fixture-password")
        switchProfile = nil
        #expect(state.activeUser?.id == next.id)
        #expect(!state.isSeerrConnected && dependencies.seerrClient.sessionCookie == nil)
    }

    @Test func validatesTheConfiguredDestinationAndKeepsItsPrefix() throws {
        let base = try #require(ManagedSeerrConfiguration.validatedURL("HTTPS://REQUESTS.example.invalid:443/services/seerr/"))
        let endpoint = SeerrEndpoint.authJellyfin(body: .init(username: "fixture", password: "fixture"))
        let request = try HTTPClient().buildRequest(baseURL: base, endpoint: endpoint, headers: [:])
        #expect(request.url?.absoluteString == "https://requests.example.invalid/services/seerr/api/v1/auth/jellyfin")
        for unsafe in ["http://requests.example.invalid", "https://user@requests.example.invalid", "https://requests.example.invalid/?a=1",
                       "https://requests.example.invalid/#fragment", "https://requests.example.invalid/%5Credirect"] {
            #expect(ManagedSeerrConfiguration.validatedURL(unsafe) == nil)
        }
    }
}
