import Foundation

nonisolated struct SeerrDiscoverResult: Codable, Sendable {
    let page: Int
    let totalPages: Int
    let totalResults: Int
    let results: [SeerrMedia]
}

nonisolated struct SeerrWatchlistPage: Decodable, Sendable {
    struct Entry: Decodable, Sendable {
        let tmdbId: Int?
        let mediaType: SeerrMediaType
        let title: String?
    }

    let totalPages: Int
    let results: [Entry]
}

struct SeerrWatchlistBody: Encodable, Sendable {
    let tmdbId: Int
    let mediaType: SeerrMediaType
    let title: String
}

nonisolated struct SeerrRequestsResult: Codable, Sendable {
    let pageInfo: SeerrPageInfo
    let results: [SeerrRequest]
}

struct SeerrPageInfo: Codable, Sendable {
    let pages: Int
    let pageSize: Int
    let results: Int
    let page: Int
}
