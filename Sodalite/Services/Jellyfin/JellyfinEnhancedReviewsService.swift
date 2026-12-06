import Foundation

nonisolated struct JellyfinEnhancedReviewKey: Codable, Hashable, Sendable {
    let mediaType: String
    let tmdbID: String
    let itemID: String?

    init?(_ item: JellyfinItem) {
        switch item.type {
        case .movie: mediaType = "movie"
        case .series: mediaType = "tv"
        default: return nil
        }
        let uuid = normalizedReviewID(item.id)
        itemID = uuid.count == 32 && uuid.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) ? uuid : nil
        let tmdb = item.tmdbProviderID ?? ""
        tmdbID = tmdb.utf8.allSatisfy({ (48...57).contains($0) }) ? tmdb : ""
        guard itemID != nil || !tmdbID.isEmpty else { return nil }
    }
}

nonisolated struct JellyfinEnhancedReview: Decodable, Equatable, Identifiable, Sendable {
    let userId: String
    let userName: String
    let content: String?
    var id: String { userId }
    var score: Double? { rating.map { $0 * 2 } }
    var date: Date? { createdAt.flatMap(ISODateParser.parse) ?? updatedAt.flatMap(ISODateParser.parse) }

    private let rating: Double?
    let revision: String?
    private let createdAt: String?
    private let updatedAt: String?

    func isBy(_ userID: String) -> Bool {
        normalizedReviewID(userId) == normalizedReviewID(userID)
    }
}

private nonisolated func normalizedReviewID(_ id: String) -> String {
    id.replacingOccurrences(of: "-", with: "").lowercased()
}

nonisolated struct JellyfinEnhancedPersonalRating: Codable, Identifiable, Sendable {
    let id: String
    let key: JellyfinEnhancedReviewKey
    let name: String
    let imageTag: String?
    let score: Double

    init(item: JellyfinItem, key: JellyfinEnhancedReviewKey, score: Double) {
        id = item.id
        self.key = key
        name = item.name
        imageTag = item.imageTags?.primary
        self.score = score
    }
}

nonisolated struct JellyfinEnhancedActivityReview: Codable, Sendable {
    struct Title: Codable, Hashable, Sendable {
        let id: String
        let name: String
        let type: String
        let hasPrimaryImage: Bool?
        let hasThumbImage: Bool?

        var supportsDetailNavigation: Bool { type == "Movie" || type == "Series" }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: ActivityField.self)
            id = try fields.value(String.self, "id")
            name = try fields.value(String.self, "name")
            type = try fields.value(String.self, "type")
            hasPrimaryImage = try fields.optional(Bool.self, "hasPrimaryImage")
            hasThumbImage = try fields.optional(Bool.self, "hasThumbImage")
        }
    }

    let title: Title
    let userID: String
    let userName: String
    let userHasPrimaryImage: Bool?
    let content: String?
    var date: Date { Date(timeIntervalSince1970: timestamp / 1_000) }
    var id: String { "\(userID)|\(title.id)|\(date.timeIntervalSince1970)" }
    var score: Double? { rating.map { $0 * 2 } }

    func isBy(_ userID: String) -> Bool {
        normalizedReviewID(self.userID) == normalizedReviewID(userID)
    }

    private let rating: Double?
    private let activityType: String
    private let timestamp: Double
    fileprivate var isReview: Bool { activityType == "reviewed" }

    private enum CodingKeys: String, CodingKey {
        case title = "item"
        case userID = "userId"
        case userName, userHasPrimaryImage, content, timestamp, rating, activityType
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: ActivityField.self)
        activityType = try fields.value(String.self, "activityType").lowercased()
        title = try fields.value(Title.self, "item")
        userID = try fields.value(String.self, "userId")
        userName = try fields.value(String.self, "userName")
        userHasPrimaryImage = try fields.optional(Bool.self, "userHasPrimaryImage")
        content = try fields.optional(String.self, "content")
        timestamp = try fields.value(Double.self, "timestamp")
        rating = try fields.optional(Double.self, "rating")
    }
}

/// Jellyfin hosts can serialize Activity DTOs with camelCase or PascalCase property names.
private nonisolated struct ActivityField: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

private nonisolated extension KeyedDecodingContainer where Key == ActivityField {
    func value<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        try decode(type, forKey: key(named: name))
    }

    func optional<T: Decodable>(_ type: T.Type, _ name: String) throws -> T? {
        try decodeIfPresent(type, forKey: key(named: name))
    }

    private func key(named name: String) -> ActivityField {
        let camelCase = ActivityField(stringValue: name)
        if contains(camelCase) { return camelCase }
        return ActivityField(stringValue: name.prefix(1).uppercased() + name.dropFirst())
    }
}

nonisolated struct JellyfinEnhancedReviewDraft: Equatable, Sendable {
    static let maximumContentLength = 2_000
    static let scores = 1...10

    var text: String
    var score: Double?

    init(review: JellyfinEnhancedReview?) {
        text = review?.content ?? ""
        score = review?.score
    }

    var content: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var exceedsContentLimit: Bool { content.utf16.count > Self.maximumContentLength }
    var canSave: Bool { !exceedsContentLimit && (score != nil || !content.isEmpty) }
}

@MainActor
final class JellyfinEnhancedReviewsService {
    enum WriteResult {
        case saved
        case changedOnServer([JellyfinEnhancedReview])
        case unavailable
    }

    private let client: JellyfinClient
    private let viewerID: String
    private let sessionToken: String?
    private let isCurrentProfile: () -> Bool

    init(client: JellyfinClient, viewerID: String, isCurrentProfile: @escaping () -> Bool) {
        self.client = client
        self.viewerID = viewerID
        sessionToken = client.accessToken
        self.isCurrentProfile = isCurrentProfile
    }

    func ownReview(in reviews: [JellyfinEnhancedReview]) -> JellyfinEnhancedReview? {
        reviews.first { $0.isBy(viewerID) }
    }

    /// nil means the plugin is absent or its administrator has disabled the web review panel.
    func availableReviews(for key: JellyfinEnhancedReviewKey) async throws -> [JellyfinEnhancedReview]? {
        if try await hasServerReviews() {
            guard let id = key.itemID else { return nil }
            return try await nativeReviews(for: id)
        }
        guard !key.tmdbID.isEmpty else { return nil }
        do {
            let config = try await request(Endpoint.publicConfig, as: PublicConfig.self)
            guard config.showUserReviews else { return nil }
            return try await request(Endpoint.reviews(key), as: ReviewList.self).reviews
        } catch let error as APIError where error.isNotFound {
            return nil
        }
    }

    func reviews(for key: JellyfinEnhancedReviewKey) async throws -> [JellyfinEnhancedReview] {
        if try await hasServerReviews() {
            guard let id = key.itemID else { return [] }
            return try await nativeReviews(for: id)
        }
        guard !key.tmdbID.isEmpty else { return [] }
        return try await request(Endpoint.reviews(key), as: ReviewList.self).reviews
    }

    private func nativeReviews(for id: String) async throws -> [JellyfinEnhancedReview] {
        var result: [JellyfinEnhancedReview] = []
        var cursor: String?
        repeat {
            let page = try await request(Native.item(id, cursor), as: ReviewList.self)
            result += page.reviews
            if let next = page.nextCursor, next == cursor || page.reviews.isEmpty { throw APIError.invalidResponse }
            cursor = page.nextCursor
        } while cursor != nil
        return result
    }

    func communityScore(for key: JellyfinEnhancedReviewKey) async throws -> Double? {
        if try await hasServerReviews() {
            guard let id = key.itemID else { return nil }
            let result = try await request(Native.ratings([id]), as: RatingSummary.self)
            return (result.ratings[id] ?? nil).flatMap { Self.scoreOutOfTen($0.average * 2) }
        }
        guard !key.tmdbID.isEmpty else { return nil }
        do {
            let result = try await request(Endpoint.ratings(key), as: RatingSummary.self)
            let summary = result.ratings["\(key.mediaType):\(key.tmdbID)"] ?? nil
            guard let summary, summary.count > 0 else { return nil }
            return Self.scoreOutOfTen(summary.average * 2)
        } catch let error as APIError where error.isNotFound {
            // Older versions expose rated reviews before they expose an aggregate endpoint.
            let ratings = try await reviews(for: key).compactMap { $0.score.flatMap(Self.scoreOutOfTen) }
            return ratings.isEmpty ? nil : ratings.reduce(0, +) / Double(ratings.count)
        }
    }

    private static func scoreOutOfTen(_ value: Double) -> Double? {
        (1...10).contains(value) ? value : nil
    }

    /// The same recent activity feed that Jellyfin Enhanced shows on its web Activity page.
    func activityReviews() async throws -> [JellyfinEnhancedActivityReview]? {
        if try await hasServerReviews() {
            return try await request(Native.activity, as: ActivityFeed.self).items
        }
        return try await activity()?.filter(\.isReview)
    }

    func serverPersonalRatings() async throws -> [JellyfinEnhancedPersonalRating]? {
        guard try await hasServerReviews() else { return nil }
        var result: [JellyfinEnhancedPersonalRating] = []
        var cursor: String?
        repeat {
            let page = try await request(Native.personal(cursor), as: PersonalPage.self)
            result += page.items
            if let next = page.nextCursor, next == cursor || page.items.isEmpty { throw APIError.invalidResponse }
            cursor = page.nextCursor
        } while cursor != nil
        return result
    }

    /// Activity identifies recent candidates. Use the actual top-level review for the score:
    /// Enhanced can attach a season/episode review to the parent series in the activity feed.
    func personalRatings(from activity: [JellyfinEnhancedActivityReview]) async throws -> [JellyfinEnhancedPersonalRating] {
        var seenIDs = Set<String>()
        let ids = activity.filter {
            $0.isBy(viewerID) && $0.title.supportsDetailNavigation
                && seenIDs.insert(normalizedReviewID($0.title.id)).inserted
        }.map(\.title.id)
        var itemsByID: [String: JellyfinItem] = [:]
        for start in stride(from: 0, to: ids.count, by: 50) {
            let page = Array(ids[start..<min(start + 50, ids.count)])
            let query = ItemQuery(ids: page, includeItemTypes: [.movie, .series],
                                  enableTotalRecordCount: false, fields: "ProviderIds")
            let response = try await request(JellyfinEndpoint.items(userID: viewerID, query: query),
                                             as: JellyfinItemsResponse.self)
            for item in response.items {
                itemsByID[normalizedReviewID(item.id)] = item
            }
        }

        var seenKeys = Set<JellyfinEnhancedReviewKey>()
        let titles: [(key: JellyfinEnhancedReviewKey, item: JellyfinItem)] = ids.compactMap { id in
            guard let item = itemsByID[normalizedReviewID(id)],
                  let key = JellyfinEnhancedReviewKey(item), seenKeys.insert(key).inserted else { return nil }
            return (key, item)
        }
        var scores: [JellyfinEnhancedReviewKey: Double] = [:]
        for start in stride(from: 0, to: titles.count, by: 4) {
            let batch = titles[start..<min(start + 4, titles.count)]
            try await withThrowingTaskGroup(of: (JellyfinEnhancedReviewKey, Double?).self) { group in
                for (key, _) in batch {
                    group.addTask { [self] in
                        let rows = try await reviews(for: key)
                        return (key, await ownReview(in: rows)?.score)
                    }
                }
                for try await (key, score) in group {
                    scores[key] = score.flatMap(Self.scoreOutOfTen)
                }
            }
        }
        return titles.compactMap { title in
            scores[title.key].map { JellyfinEnhancedPersonalRating(item: title.item, key: title.key, score: $0) }
        }
    }

    private func activity() async throws -> [JellyfinEnhancedActivityReview]? {
        do {
            let feed = try await request(Endpoint.activity, as: ActivityFeed.self)
            return feed.items
        } catch let error as APIError where error.isNotFound {
            return nil
        }
    }

    /// Enhanced accepts a complete replacement. Refetch first to catch a web edit that was
    /// already saved while the editor was open. The API has no atomic conditional write.
    func write(
        _ draft: JellyfinEnhancedReviewDraft?,
        replacing original: JellyfinEnhancedReview?,
        for key: JellyfinEnhancedReviewKey
    ) async throws -> WriteResult {
        if try await hasServerReviews() {
            guard let id = key.itemID else { return .unavailable }
            if let original, original.revision == nil {
                return .changedOnServer(try await reviews(for: key))
            }
            let endpoint: Native
            if let draft {
                endpoint = .save(id, NativePayload(content: draft.content, rating: draft.score.map { $0 / 2 },
                                                   expectedRevision: original?.revision))
            } else if let revision = original?.revision {
                endpoint = .delete(id, revision)
            } else {
                return .changedOnServer(try await reviews(for: key))
            }
            do {
                guard try await request(endpoint, as: MutationResult.self).success else { throw APIError.invalidResponse }
            } catch APIError.httpError(409, _) {
                return .changedOnServer(try await reviews(for: key))
            }
            notifyChange(key)
            return .saved
        }
        guard let latest = try await availableReviews(for: key) else { return .unavailable }
        guard ownReview(in: latest) == original else { return .changedOnServer(latest) }

        let endpoint: Endpoint = draft.map { .save(key, ReviewPayload(draft: $0)) } ?? .delete(key)
        let result = try await request(endpoint, as: MutationResult.self)
        guard result.success else { throw APIError.invalidResponse }
        notifyChange(key)
        return .saved
    }

    private func notifyChange(_ key: JellyfinEnhancedReviewKey) {
        NotificationCenter.default.post(name: .jellyfinEnhancedReviewDidChange, object: client,
                                        userInfo: ["title": key])
    }

    private func hasServerReviews() async throws -> Bool {
        guard let token = sessionToken else { throw APIError.unauthorized(message: nil) }
        return try await client.mediaflowFeatures(viewerID: viewerID, token: token, isCurrent: isCurrentProfile).contains("reviews")
    }

    private nonisolated struct PersonalPage: Decodable {
        let items: [JellyfinEnhancedPersonalRating]
        let nextCursor: String?
    }

    private nonisolated struct NativePayload: Encodable, Sendable {
        let content: String
        let rating: Double?
        let expectedRevision: String?
    }

    private nonisolated enum Native: APIEndpoint {
        case activity, personal(String?), item(String, String?), ratings([String])
        case save(String, NativePayload), delete(String, String)

        var path: String {
            switch self {
            case .activity: "/Mediaflow/v1/reviews/activity"
            case .personal: "/Mediaflow/v1/reviews/personal"
            case .ratings: "/Mediaflow/v1/reviews/ratings"
            case .item(let id, _), .save(let id, _), .delete(let id, _): "/Mediaflow/v1/reviews/items/\(id)"
            }
        }

        var method: HTTPMethod {
            switch self {
            case .save: .put
            case .delete: .delete
            default: .get
            }
        }

        var queryItems: [URLQueryItem]? {
            switch self {
            case .personal(let cursor?), .item(_, let cursor?): [URLQueryItem(name: "cursor", value: cursor)]
            case .ratings(let ids): [URLQueryItem(name: "ids", value: ids.joined(separator: ","))]
            case .delete(_, let revision): [URLQueryItem(name: "expectedRevision", value: revision)]
            default: nil
            }
        }

        var body: (any Encodable & Sendable)? {
            if case .save(_, let payload) = self { return payload }
            return nil
        }

        var bypassesResponseCache: Bool { true }
    }

    private func request<T: Decodable>(_ endpoint: some APIEndpoint, as type: T.Type) async throws -> T {
        guard let token = sessionToken, !token.isEmpty else { throw APIError.unauthorized(message: nil) }
        let isCurrent = { self.isCurrentProfile() && self.client.accessToken == token }
        guard isCurrent() else { throw CancellationError() }
        let response = try await client.request(endpoint: endpoint, responseType: type, sessionIsCurrent: isCurrent)
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        return response
    }

    private nonisolated struct PublicConfig: Decodable {
        let showUserReviews: Bool

        private enum CodingKeys: String, CodingKey {
            case showUserReviews
            case pascalCase = "ShowUserReviews"
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            showUserReviews = try values.decodeIfPresent(Bool.self, forKey: .showUserReviews)
                ?? values.decode(Bool.self, forKey: .pascalCase)
        }
    }

    private nonisolated struct ReviewList: Decodable {
        let reviews: [JellyfinEnhancedReview]
        let nextCursor: String?
    }

    private nonisolated struct RatingSummary: Decodable {
        struct Entry: Decodable {
            let average: Double
            let count: Int
        }
        let ratings: [String: Entry?]
    }

    private nonisolated struct ActivityFeed: Decodable {
        let items: [JellyfinEnhancedActivityReview]

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: ActivityField.self)
            items = try fields.value([JellyfinEnhancedActivityReview].self, "items")
        }
    }

    private nonisolated struct MutationResult: Decodable {
        let success: Bool
    }

    private nonisolated struct ReviewPayload: Encodable, Sendable {
        let content: String
        let rating: Double?

        private enum CodingKeys: String, CodingKey {
            case content, rating
        }

        init(draft: JellyfinEnhancedReviewDraft) {
            content = draft.content
            rating = draft.score.map { $0 / 2 }
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(content, forKey: .content)
            try values.encode(rating, forKey: .rating)
        }
    }

    private nonisolated enum Endpoint: APIEndpoint {
        case publicConfig
        case activity
        case reviews(JellyfinEnhancedReviewKey)
        case ratings(JellyfinEnhancedReviewKey)
        case save(JellyfinEnhancedReviewKey, ReviewPayload)
        case delete(JellyfinEnhancedReviewKey)

        var path: String {
            switch self {
            case .publicConfig:
                "/JellyfinEnhanced/public-config"
            case .activity:
                "/JellyfinEnhanced/activity"
            case .ratings:
                "/JellyfinEnhanced/reviews/ratings"
            case .reviews(let key), .save(let key, _), .delete(let key):
                "/JellyfinEnhanced/reviews/\(key.mediaType)/\(key.tmdbID)"
            }
        }

        var method: HTTPMethod {
            switch self {
            case .publicConfig, .activity, .reviews, .ratings: .get
            case .save: .post
            case .delete: .delete
            }
        }

        var body: (any Encodable & Sendable)? {
            if case .save(_, let payload) = self { return payload }
            return nil
        }

        var queryItems: [URLQueryItem]? {
            if case .activity = self { return [URLQueryItem(name: "limit", value: "200")] }
            if case .ratings(let key) = self { return [URLQueryItem(name: "keys", value: "\(key.mediaType):\(key.tmdbID)")] }
            return nil
        }

        var timeoutInterval: TimeInterval? {
            if case .activity = self { return 60 }
            return nil
        }

        var bypassesResponseCache: Bool { true }
    }
}

extension Notification.Name {
    static let jellyfinEnhancedReviewDidChange = Notification.Name("jellyfinEnhancedReviewDidChange")
}
