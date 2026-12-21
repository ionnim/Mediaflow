import Foundation
import Security

nonisolated struct InvitationLibrary: Decodable, Identifiable {
    let id: UUID
    let name: String
}

nonisolated struct InvitationPermissions: Encodable {
    var allLibraries = false
    var libraryIds: Set<UUID> = []
    var allowDownloads = false
    var allowTranscoding = true
    var allowLiveTv = false
}

struct InvitationOptions {
    let libraries: [InvitationLibrary]
    let address: URL
}

struct CreatedInvitation {
    let link: JellyfinInvitationLink
    let expiresAt: Date
}

enum UserProvisioningError: LocalizedError {
    case denied, updatePlugin, secureAddress, differentAddress, unavailable, credentials, nameTaken, librariesChanged, busy, connection

    var errorDescription: String? {
        switch self {
        case .denied: String(localized: "userProvisioning.error.denied", defaultValue: "A Jellyfin administrator must perform this action.")
        case .updatePlugin: String(localized: "userProvisioning.error.plugin", defaultValue: "Update the Mediaflow server plugin to create invitations.")
        case .secureAddress: String(localized: "userProvisioning.error.secureAddress", defaultValue: "Set a reachable HTTPS address for this Jellyfin server in Settings → Servers.")
        case .differentAddress: String(localized: "userProvisioning.error.differentAddress", defaultValue: "This address differs from the one saved for this server. Check the link with your administrator.")
        case .unavailable: String(localized: "userProvisioning.error.unavailable", defaultValue: "This invitation is unavailable. If you have already created a profile, sign in with it.")
        case .credentials: String(localized: "userProvisioning.error.credentials", defaultValue: "Check the username and password. Make sure the username is available.")
        case .nameTaken: String(localized: "userProvisioning.error.nameTaken", defaultValue: "That username already exists. Choose another one.")
        case .librariesChanged: String(localized: "userProvisioning.error.librariesChanged", defaultValue: "The server’s libraries changed. Reload the list and choose the libraries again.")
        case .busy: String(localized: "userProvisioning.error.busy", defaultValue: "The server is processing other registrations. Try again in a moment.")
        case .connection: String(localized: "userProvisioning.error.connection", defaultValue: "Couldn’t complete the request. Check the server connection and try again.")
        }
    }

    @MainActor static func message(for error: Error) -> String {
        ErrorText.user(for: error as? UserProvisioningError ?? .connection)
    }
}

@MainActor
final class JellyfinUserAdministration {
    private let live: JellyfinClient
    private let server: JellyfinServer
    private let profile: ProfileKey
    private let token: String
    private let isCurrentProfile: () -> Bool
    private let requests = UserProvisioningTransport.client(trustSavedCertificate: true)

    init?(client: JellyfinClient, server: JellyfinServer, profile: ProfileKey,
          isCurrentProfile: @escaping () -> Bool) {
        guard let token = client.accessToken, !token.isEmpty else { return nil }
        live = client
        self.server = server
        self.profile = profile
        self.token = token
        self.isCurrentProfile = isCurrentProfile
    }

    var isCurrent: Bool { isCurrentProfile() && live.accessToken == token }

    func isAdministrator() async throws -> Bool {
        let current: JellyfinUser = try await request(JellyfinEndpoint.currentUser)
        return current.policy?.isAdministrator == true
            && UserProvisioningTransport.sameID(current.id, profile.userID)
            && UserProvisioningTransport.sameID(current.serverID, profile.serverID)
    }

    func createUser(username: String, password: String) async throws -> JellyfinUser {
        do {
            return try await request(ProvisioningEndpoint(
                path: "/Users/New", method: .post,
                body: ["Name": username, "Password": password]
            ))
        } catch APIError.httpError(400, _), APIError.httpError(409, _) {
            throw UserProvisioningError.credentials
        }
    }

    func invitationOptions() async throws -> InvitationOptions {
        let result: LibraryOptionsResponse
        do {
            result = try await request(ProvisioningEndpoint(path: "/Mediaflow/v1/invitations/options", method: .get))
        } catch let error as APIError where error.isNotFound {
            throw UserProvisioningError.updatePlugin
        }
        let currentAddress = try await live.admittedBaseURL()
        guard isCurrent, UserProvisioningTransport.sameID(result.systemId, server.id),
              let address = [server.externalURL, currentAddress].compactMap({ $0 })
                .compactMap(JellyfinInvitationLink.normalizedBase).first else {
            throw UserProvisioningError.secureAddress
        }

        // Verify the URL recipients will actually use, with no administrator token attached.
        let publicClient = UserProvisioningTransport.client()
        publicClient.baseURL = address
        let info = try? await publicClient.request(endpoint: JellyfinEndpoint.publicInfo, responseType: JellyfinPublicServerInfo.self)
        try Task.checkCancellation()
        guard isCurrent, let info, let id = info.id, UserProvisioningTransport.sameID(id, server.id) else {
            throw UserProvisioningError.secureAddress
        }
        return InvitationOptions(libraries: result.libraries, address: address)
    }

    func createInvitation(permissions: InvitationPermissions, options: InvitationOptions) async throws -> CreatedInvitation {
        var permissions = permissions
        if permissions.allLibraries { permissions.libraryIds.removeAll() }
        let result: InvitationResponse
        do {
            result = try await request(ProvisioningEndpoint(path: "/Mediaflow/v1/invitations", method: .post, body: permissions))
        } catch APIError.httpError(409, _) {
            throw UserProvisioningError.librariesChanged
        }
        guard let link = JellyfinInvitationLink(serverURL: options.address, token: result.token) else {
            throw UserProvisioningError.connection
        }
        return CreatedInvitation(link: link, expiresAt: Date(timeIntervalSince1970: result.expiresAt))
    }

    private func request<Value: Decodable & Sendable>(_ endpoint: any APIEndpoint) async throws -> Value {
        guard isCurrent else { throw UserProvisioningError.denied }
        let address = try await live.admittedBaseURL()
        try Task.checkCancellation()
        guard isCurrent else { throw UserProvisioningError.denied }
        requests.baseURL = address
        requests.accessToken = token
        do {
            let result = try await requests.request(endpoint: endpoint, responseType: Value.self)
            try Task.checkCancellation()
            guard isCurrent else { throw UserProvisioningError.denied }
            return result
        } catch let error as APIError where error.isUnauthorized {
            throw UserProvisioningError.denied
        }
    }

    private nonisolated struct LibraryOptionsResponse: Decodable {
        let systemId: String
        let libraries: [InvitationLibrary]
    }

    private nonisolated struct InvitationResponse: Decodable {
        let token: String
        let expiresAt: Double
    }
}

@MainActor
final class JellyfinInvitationRegistration {
    private let link: JellyfinInvitationLink
    // This client can only use the address from the invitation and has no saved Jellyfin token.
    private let client = UserProvisioningTransport.client()

    init(link: JellyfinInvitationLink) {
        self.link = link
        client.baseURL = link.serverURL
    }

    func preview(knownServers: [JellyfinServer]) async throws -> JellyfinServer {
        let preview: PreviewResponse = try await request("preview", body: ["token": link.token])
        guard DeepLinkRoute.isItemID(preview.systemId) else { throw UserProvisioningError.unavailable }
        if let known = knownServers.first(where: { UserProvisioningTransport.sameID($0.id, preview.systemId) }) {
            let saved = [known.internalURL, known.externalURL].compactMap { $0 }
                .compactMap(JellyfinInvitationLink.normalizedBase)
            guard saved.contains(link.serverURL) else { throw UserProvisioningError.differentAddress }
            return known
        }
        return JellyfinServer(id: preview.systemId, name: preview.serverName, url: link.serverURL)
    }

    func redeem(username: String, password: String) async throws -> String {
        let response: RedeemResponse = try await request("redeem", body: [
            "token": link.token, "username": username, "password": password
        ])
        return response.userId
    }

    func login(username: String, password: String, server: JellyfinServer, createdUserID: String) async throws -> JellyfinAuthResponse {
        let response = try await JellyfinAuthService(client: client).login(username: username, password: password)
        guard UserProvisioningTransport.sameID(response.serverID, server.id),
              UserProvisioningTransport.sameID(response.user.serverID, server.id),
              UserProvisioningTransport.sameID(response.user.id, createdUserID) else {
            throw UserProvisioningError.differentAddress
        }
        return response
    }

    private func request<Value: Decodable & Sendable>(_ operation: String, body: [String: String]) async throws -> Value {
        do {
            return try await client.request(endpoint: ProvisioningEndpoint(
                path: "/Mediaflow/v1/invitations/" + operation, method: .post, body: body, requiresAuth: false
            ), responseType: Value.self)
        } catch APIError.httpError(404, _), APIError.httpError(410, _) {
            throw UserProvisioningError.unavailable
        } catch APIError.httpError(409, _) {
            throw UserProvisioningError.nameTaken
        } catch APIError.httpError(400, _) {
            throw UserProvisioningError.credentials
        } catch APIError.httpError(429, _) {
            throw UserProvisioningError.busy
        }
    }

    private nonisolated struct PreviewResponse: Decodable {
        let systemId: String
        let serverName: String
    }

    private nonisolated struct RedeemResponse: Decodable {
        let userId: String
    }
}

private nonisolated struct ProvisioningEndpoint: APIEndpoint {
    let path: String
    let method: HTTPMethod
    var body: (any Encodable & Sendable)? = nil
    var requiresAuth = true
    let bypassesResponseCache = true
}

private enum UserProvisioningTransport {
    private static let recipientTransport = transport(trustSavedCertificate: false)
    private static let administratorTransport = transport(trustSavedCertificate: true)

    static func client(trustSavedCertificate: Bool = false) -> JellyfinClient {
        JellyfinClient(httpClient: trustSavedCertificate ? administratorTransport : recipientTransport)
    }

    private static func transport(trustSavedCertificate: Bool) -> HTTPClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(
            configuration: configuration,
            delegate: ProvisioningSessionDelegate(trustSavedCertificate: trustSavedCertificate),
            delegateQueue: nil
        )
        return HTTPClient(session: session, recordsDiagnostics: false)
    }

    static func sameID(_ lhs: String, _ rhs: String) -> Bool {
        lhs.replacingOccurrences(of: "-", with: "")
            .caseInsensitiveCompare(rhs.replacingOccurrences(of: "-", with: "")) == .orderedSame
    }
}

nonisolated final class ProvisioningSessionDelegate: NSObject, URLSessionTaskDelegate {
    private let trustSavedCertificate: Bool

    init(trustSavedCertificate: Bool) {
        self.trustSavedCertificate = trustSavedCertificate
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        if trustSavedCertificate, let trust = space.serverTrust, ServerTrustDelegate.decide(
            host: space.host, port: space.port, authenticationMethod: space.authenticationMethod,
            serverTrust: trust, store: ServerTrustDelegate.shared.store
        ) == .useCredential {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
