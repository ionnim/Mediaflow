import Foundation

struct JellyfinInvitationLink: Identifiable {
    let id = UUID()
    let serverURL: URL
    let token: String

    private static let landingPath = "/Mediaflow/v1/invitations/open"

    init?(serverURL: URL, token: String) {
        guard let server = Self.normalizedBase(serverURL), Self.isToken(token) else { return nil }
        self.serverURL = server
        self.token = token
    }

    var shareURL: URL {
        // The initializer validates these components. The HTTP request to the landing page
        // omits the fragment, keeping the invitation out of proxy logs and link previews.
        var components = URLComponents(url: serverURL, resolvingAgainstBaseURL: false)!
        components.percentEncodedPath += Self.landingPath
        components.fragment = token
        return components.url!
    }

    static func parse(_ url: URL) -> Self? {
        guard url.absoluteString.utf8.count <= 2048,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil else { return nil }
        if parts.scheme?.lowercased() == "https" {
            guard parts.percentEncodedPath.hasSuffix(landingPath), parts.query == nil,
                  let token = parts.percentEncodedFragment else { return nil }
            parts.percentEncodedPath = String(parts.percentEncodedPath.dropLast(landingPath.count))
            parts.fragment = nil
            return parts.url.flatMap { Self(serverURL: $0, token: token) }
        }

        guard parts.scheme?.lowercased() == AppBrand.urlScheme, parts.host == "invite",
              parts.port == nil, parts.path.isEmpty, parts.fragment == nil,
              let query = parts.queryItems, query.count == 2,
              let address = query.first(where: { $0.name == "server" })?.value,
              let server = URL(string: address),
              let token = query.first(where: { $0.name == "token" })?.value else { return nil }
        return Self(serverURL: server, token: token)
    }

    static func normalizedBase(_ url: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port.map({ 1...65535 ~= $0 }) ?? true else { return nil }
        let encodedPath = parts.percentEncodedPath.lowercased()
        guard encodedPath.utf8.count <= 1024, !encodedPath.contains("//"),
              !encodedPath.contains("%2f"), !encodedPath.contains("%5c"), !encodedPath.contains("%25"),
              !parts.path.contains("\\"),
              !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        if parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        parts.scheme = "https"
        parts.host = host.lowercased()
        if parts.port == 443 { parts.port = nil }
        return parts.url
    }

    private static func isToken(_ token: String) -> Bool {
        token.utf8.count == 43 && token.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }
}
