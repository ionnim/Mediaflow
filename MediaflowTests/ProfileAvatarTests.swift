import Foundation
import Testing
@testable import Mediaflow
#if os(iOS)
import ImageIO
import UIKit
#endif

/// ASD-R201: one initials rule and one URL rule for every avatar.
@MainActor
struct ProfileAvatarTests {
    @Test func initialsTakeTwoWordsOrTwoLetters() {
        #expect("Vincent Herbst".profileInitials == "VH")
        #expect("anna".profileInitials == "AN")
        #expect("A".profileInitials == "A")
        #expect("".profileInitials == "")
    }

    @Test func aNamedServersAvatarCarriesNoToken() throws {
        let container = DependencyContainer(keychainService: InMemoryKeychain())
        let url = try #require(container.profileAvatarURL(
            userID: "u1", tag: "t", baseURL: URL(string: "https://jf.example")!))
        #expect(url.absoluteString.hasPrefix("https://jf.example/Users/u1/Images/Primary"))
        #expect(!url.absoluteString.lowercased().contains("api_key"))
        #expect(!url.absoluteString.lowercased().contains("apikey"))
    }

    @Test func noTagMeansInitials() {
        let container = DependencyContainer(keychainService: InMemoryKeychain())
        #expect(container.profileAvatarURL(userID: "u1", tag: nil, baseURL: URL(string: "https://jf.example")!) == nil)
    }

    #if os(iOS)
    private func photo() async throws -> JellyfinProfilePhoto {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: 1600, height: 800)
        let data = UIGraphicsImageRenderer(size: size, format: format).pngData { ctx in
            UIColor.orange.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
        let prepared = await JellyfinProfilePhoto.prepare(data)
        return try #require(prepared)
    }

    @Test func photoIsSquareAndUploadedAsBase64WithoutJSON() async throws {
        let invalid = await JellyfinProfilePhoto.prepare(Data("not a photo".utf8))
        #expect(invalid == nil)
        let upload = try await photo()
        let source = try #require(CGImageSourceCreateWithData(upload.jpeg as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == image.height && image.width <= 1024)
        let request = try HTTPClient(recordsDiagnostics: false).buildRequest(
            baseURL: URL(string: "https://example.invalid/jellyfin")!, endpoint: upload, headers: [:])
        #expect(request.url?.path == "/jellyfin/UserImage")
        #expect(request.url?.query == nil)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "image/jpeg")
        #expect(request.httpBody == upload.jpeg.base64EncodedData())
        #expect(upload.requiresAuth && !upload.followsRedirects)
    }

    @Test(arguments: [PhotoServer.Reply.updated, .denied, .switched, .readFailed])
    func uploadChangesOnlyTheOriginalProfileAfterSuccess(_ reply: PhotoServer.Reply) async throws {
        let server = JellyfinServer(id: "s1", name: "Test", url: URL(string: "https://example.invalid")!)
        let user = JellyfinUser(id: "u1", name: "Viewer", serverID: "s1", hasPassword: true, primaryImageTag: "old", policy: nil)
        let state = AppState()
        state.setAuthenticated(server: server, user: user)
        let storage = InMemoryKeychain()
        let http = PhotoServer(reply: reply)
        let container = DependencyContainer(keychainService: storage, httpClient: http)
        container.appState = state
        container.jellyfinClient.baseURL = server.url
        container.jellyfinClient.routeGate = nil
        container.jellyfinClient.accessToken = "fixture"
        try storage.save(server.id, for: KeychainKeys.activeServerID)
        try storage.save(user.id, for: KeychainKeys.userID(serverID: server.id))
        try storage.save("old", for: KeychainKeys.activeUserImageTag)
        try container.rememberUser(.init(id: user.id, serverID: server.id, name: user.name, imageTag: "old", token: "fixture"))
        let identity = try #require(StatisticsIdentity(appState: state, dependencies: container))
        let upload = try await photo()
        if reply == .switched { container.jellyfinClient.accessToken = "replacement" }
        do {
            try await container.saveProfilePhoto(upload, for: identity)
            #expect(reply == .updated || reply == .readFailed)
        } catch is CancellationError {
            #expect(reply == .switched)
        } catch let error as APIError where error.isUnauthorized {
            #expect(reply == .denied)
        }
        let tag = try #require(state.activeUser?.primaryImageTag)
        switch reply {
        case .updated:
            #expect(tag == "new")
            #expect(http.paths == ["/UserImage", "/Users/Me"])
        case .readFailed:
            #expect(tag != "old")
            #expect(http.paths == ["/UserImage", "/Users/Me"])
        case .denied:
            #expect(tag == "old" && http.paths == ["/UserImage"])
        case .switched:
            #expect(tag == "old" && http.paths.isEmpty)
        }
        #expect(try storage.loadString(for: KeychainKeys.activeUserImageTag) == tag)
        #expect(container.listRememberedUsers(serverID: server.id).first?.imageTag == tag)
    }

    final class PhotoServer: HTTPClientProtocol {
        enum Reply: Sendable { case updated, denied, switched, readFailed }
        let reply: Reply
        var paths: [String] = []
        init(reply: Reply) { self.reply = reply }

        func request(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws {
            paths.append(endpoint.path)
            #expect(endpoint.method == .post && endpoint.rawBody != nil)
            #expect(headers["Authorization"] != nil)
            if reply == .denied { throw APIError.httpError(statusCode: 403, data: nil) }
        }

        func request<T: Decodable & Sendable>(baseURL: URL, endpoint: APIEndpoint,
                                              headers: [String: String], responseType: T.Type) async throws -> T {
            paths.append(endpoint.path)
            #expect(endpoint.bypassesResponseCache)
            if reply == .readFailed { throw APIError.timeout }
            let body = #"{"Id":"u1","Name":"Viewer","ServerId":"s1","PrimaryImageTag":"new"}"#
            return try JSONDecoder().decode(T.self, from: Data(body.utf8))
        }

        func requestData(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws -> (Data, HTTPURLResponse) {
            throw APIError.invalidResponse
        }
    }
    #endif
}
