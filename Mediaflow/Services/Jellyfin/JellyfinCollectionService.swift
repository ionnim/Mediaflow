import Foundation

/// Creating a box set with its first member is a single Jellyfin operation.
enum JellyfinCollectionEndpoint: APIEndpoint {
    case add(itemID: String, collectionID: String)
    case create(name: String, itemID: String)

    var path: String {
        switch self {
        case .add(_, let id): "/Collections/\(id)/Items"
        case .create: "/Collections"
        }
    }

    var method: HTTPMethod { .post }
    var bypassesResponseCache: Bool { true }
    var followsRedirects: Bool { false }

    var queryItems: [URLQueryItem]? {
        switch self {
        case .add(let id, _):
            [.init(name: "ids", value: id)]
        case .create(let name, let id):
            [.init(name: "name", value: name), .init(name: "ids", value: id)]
        }
    }
}

@MainActor
struct JellyfinCollectionService {
    private nonisolated struct Created: Decodable, Sendable {
        let id: String
        enum CodingKeys: String, CodingKey { case id = "Id" }
    }

    let client: JellyfinClient
    let userID: String
    let sessionIsCurrent: () -> Bool

    private func checkSession() throws {
        try Task.checkCancellation()
        guard sessionIsCurrent() else { throw CancellationError() }
    }

    func collections() async throws -> [JellyfinItem] {
        try checkSession()
        let query = ItemQuery(includeItemTypes: [.boxSet], sortBy: "SortName", sortOrder: "Ascending",
                              enableUserData: false, fields: "", bypassesResponseCache: true)
        let response = try await client.request(
            endpoint: JellyfinEndpoint.items(userID: userID, query: query),
            responseType: JellyfinItemsResponse.self, sessionIsCurrent: sessionIsCurrent
        )
        try checkSession()
        return response.items.filter { $0.type == .boxSet }
    }

    func add(itemID: String, to collection: JellyfinItem) async throws {
        try checkSession()
        guard collection.type == .boxSet, !collection.id.isEmpty,
              collection.id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else {
            throw APIError.invalidResponse
        }
        try await client.request(
            endpoint: JellyfinCollectionEndpoint.add(itemID: itemID, collectionID: collection.id),
            sessionIsCurrent: sessionIsCurrent
        )
        try checkSession()
    }

    func create(name: String, including itemID: String) async throws -> JellyfinItem {
        try checkSession()
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw APIError.invalidResponse }
        let created = try await client.request(
            endpoint: JellyfinCollectionEndpoint.create(name: title, itemID: itemID),
            responseType: Created.self, sessionIsCurrent: sessionIsCurrent
        )
        try checkSession()
        guard !created.id.isEmpty else { throw APIError.invalidResponse }
        return JellyfinItem(id: created.id, name: title, type: .boxSet)
    }
}
