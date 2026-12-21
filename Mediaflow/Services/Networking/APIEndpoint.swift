import Foundation

protocol APIEndpoint: Sendable {
    var path: String { get }
    var method: HTTPMethod { get }
    var queryItems: [URLQueryItem]? { get }
    var body: (any Encodable & Sendable)? { get }
    /// A pre-encoded payload for endpoints that don't accept JSON.
    var rawBody: (data: Data, contentType: String)? { get }
    var requiresAuth: Bool { get }
    /// A fresh response is required, including after a write or a profile change.
    var bypassesResponseCache: Bool { get }
    /// Sensitive requests can require a direct response from the addressed server.
    var followsRedirects: Bool { get }
    /// Non-nil = already-percent-encoded path used verbatim, bypassing `appendingPathComponent` which double-encodes `%` (e.g. subtitle id containing `/`). Must start with "/" and exclude the base URL path prefix.
    var percentEncodedPath: String? { get }
    /// Per-endpoint timeout override; nil = HTTPClient default (30s). Raise for fire-and-forget writes surviving a slow CDN hiccup.
    var timeoutInterval: TimeInterval? { get }
}

extension APIEndpoint {
    var queryItems: [URLQueryItem]? { nil }
    var percentEncodedPath: String? { nil }
    var body: (any Encodable & Sendable)? { nil }
    var rawBody: (data: Data, contentType: String)? { nil }
    var requiresAuth: Bool { true }
    var bypassesResponseCache: Bool { false }
    var followsRedirects: Bool { true }
    var timeoutInterval: TimeInterval? { nil }
}
