import Foundation
import Testing
@testable import Mediaflow

@MainActor
struct JellyfinInvitationLinkTests {
    private let token = String(repeating: "A", count: 43)

    @Test func sharedLinkKeepsTokenInFragmentAndPreservesJellyfinBasePath() throws {
        let address = try #require(URL(string: "https://Example.Test:443/jellyfin/"))
        let invitation = try #require(JellyfinInvitationLink(serverURL: address, token: token))
        let shared = invitation.shareURL
        let parts = try #require(URLComponents(url: shared, resolvingAgainstBaseURL: false))
        #expect(parts.path == "/jellyfin/Mediaflow/v1/invitations/open")
        #expect(parts.query == nil)
        #expect(parts.fragment == token)
        let opened = try #require(JellyfinInvitationLink.parse(shared))
        #expect(opened.serverURL.absoluteString == "https://example.test/jellyfin")
        #expect(opened.token == token)
    }

    @Test func nativeHandoffAndExistingMediaLinksUseSeparateRoutes() throws {
        let native = try #require(URL(string: "mediaflow://invite?server=https%3A%2F%2Fexample.test%3A8920%2Fjf&token=\(token)"))
        #expect(JellyfinInvitationLink.parse(native)?.serverURL.absoluteString == "https://example.test:8920/jf")
        #expect(DeepLinkRoute.parse(native) == nil)
        let item = try #require(URL(string: "mediaflow://item/1234567890abcdef1234567890abcdef"))
        #expect(DeepLinkRoute.parse(item) != nil)
        #expect(JellyfinInvitationLink.parse(item) == nil)
    }

    @Test func rejectsCredentialsInURLsInvalidPathsAndAmbiguousTokens() throws {
        for value in [
            "mediaflow://invite?server=http%3A%2F%2Fexample.test&token=\(token)",
            "mediaflow://invite?server=https%3A%2F%2Fname%3Apassword%40example.test&token=\(token)",
            "mediaflow://invite?server=https%3A%2F%2Fexample.test&token=\(token)&token=\(token)",
            "mediaflow://invite/path?server=https%3A%2F%2Fexample.test&token=\(token)",
            "https://example.test/jellyfin/%2e%2e/Mediaflow/v1/invitations/open#\(token)",
            "https://example.test/jellyfin%2Fprivate/Mediaflow/v1/invitations/open#\(token)",
            "https://example.test/Mediaflow/v1/invitations/open?token=\(token)",
            "https://example.test/Mediaflow/v1/invitations/open#short",
        ] {
            let url = try #require(URL(string: value))
            #expect(JellyfinInvitationLink.parse(url) == nil)
        }
    }
}
