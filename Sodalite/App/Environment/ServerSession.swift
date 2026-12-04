import Foundation
import Observation

/// One Jellyfin server's live session: a client and the services built on it (Sodalite#85). The
/// active session wraps the container's own `jellyfinClient`, whose writers stay where they are.
@MainActor
@Observable
final class ServerSession {
    let client: JellyfinClient
    let libraryService: JellyfinLibraryServiceProtocol
    let itemService: JellyfinItemServiceProtocol
    let playbackService: JellyfinPlaybackServiceProtocol
    let liveTvService: JellyfinLiveTvServiceProtocol
    let musicService: JellyfinMusicServiceProtocol
    let isActive: Bool
    private(set) var server: JellyfinServer?
    private(set) var userID: String
    /// A secondary's account as its server sees it, for the policy (Sodalite#202). nil until it has
    /// loaded, and always on the active session, whose user lives in `AppState`.
    private(set) var user: JellyfinUser?

    #if os(iOS) || os(tvOS)
    private struct RecentReviewRatings {
        let profile: ProfileKey
        let token: String
        let entry: FilterCache.ReviewRatingsEntry
    }

    private struct ReviewRatingChange {
        let key: JellyfinEnhancedReviewKey
        let rating: JellyfinEnhancedPersonalRating?

        func apply(to entry: inout FilterCache.ReviewRatingsEntry) {
            entry.ratings?.removeAll { $0.key == key }
            if let rating { entry.ratings?.insert(rating, at: 0) }
        }
    }

    private struct ReviewRatingsRequest {
        let id: UUID
        let profile: ProfileKey
        let token: String
        let task: Task<FilterCache.ReviewRatingsEntry, Error>
        var changes: [ReviewRatingChange] = []
    }

    private struct ActivityReviewsRequest {
        let id: UUID
        let profile: ProfileKey
        let token: String
        let task: Task<[JellyfinEnhancedActivityReview]?, Error>
        var changedWhileLoading = false
    }

    @ObservationIgnored private var recentReviewRatings: RecentReviewRatings?
    @ObservationIgnored private var reviewRatingsRequest: ReviewRatingsRequest?
    @ObservationIgnored private var activityReviewsRequest: ActivityReviewsRequest?

    func cachedActivityReviews(for profile: ProfileKey) -> (reviews: [JellyfinEnhancedActivityReview], shouldRefresh: Bool)? {
        guard let token = reviewToken(for: profile), !token.isEmpty else { return nil }
        let identity = CacheIdentity(serverID: profile.serverID, userID: profile.userID)
        guard let entry = FilterCache.shared.activityReviews(identity: identity) else { return nil }
        let isRefreshing = activityReviewsRequest?.profile == profile && activityReviewsRequest?.token == token
        return (entry.reviews, entry.needsRefresh || isRefreshing)
    }

    func refreshActivityReviews(for profile: ProfileKey) async throws -> [JellyfinEnhancedActivityReview]? {
        try Task.checkCancellation()
        guard let token = reviewToken(for: profile), !token.isEmpty else { throw APIError.unauthorized(message: nil) }
        if let request = activityReviewsRequest, request.profile == profile, request.token == token {
            return try await request.task.value
        }

        activityReviewsRequest?.task.cancel()
        let requestID = UUID()
        let identity = CacheIdentity(serverID: profile.serverID, userID: profile.userID)
        let service = JellyfinEnhancedReviewsService(client: client, viewerID: profile.userID) { [weak self] in
            self?.reviewToken(for: profile) == token
        }
        // Keep the expensive request alive when the sheet closes. Bound the total wait, including
        // route admission and the connection queue, which are outside the HTTP timeout.
        let task = Task { [weak self] in
            defer {
                if self?.activityReviewsRequest?.id == requestID { self?.activityReviewsRequest = nil }
            }
            let response: Result<[JellyfinEnhancedActivityReview]?, Error>? = await Deadline.race(.seconds(60)) { @MainActor in
                do {
                    return .success(try await service.activityReviews())
                } catch {
                    return .failure(error)
                }
            }
            try Task.checkCancellation()
            guard let self, self.reviewToken(for: profile) == token,
                  let request = self.activityReviewsRequest, request.id == requestID else { throw CancellationError() }
            let cache = FilterCache.shared
            switch response ?? .failure(APIError.timeout) {
            case .success(let reviews):
                if let reviews {
                    cache.setActivityReviews(.init(reviews: reviews, needsRefresh: request.changedWhileLoading,
                                                   fetchedAt: .now),
                                             identity: identity)
                } else {
                    cache.removeActivityReviews(identity: identity)
                }
                return reviews
            case .failure(let error):
                if (error as? APIError)?.isUnauthorized == true {
                    cache.removeActivityReviews(identity: identity)
                } else if !request.changedWhileLoading, var cached = cache.activityReviews(identity: identity),
                          cached.needsRefresh {
                    // Keep the last response and let the next retry be user-initiated.
                    cached.needsRefresh = false
                    cache.setActivityReviews(cached, identity: identity)
                }
                throw error
            }
        }
        activityReviewsRequest = ActivityReviewsRequest(id: requestID, profile: profile, token: token, task: task)
        return try await task.value
    }

    func cachedReviewRatings(for profile: ProfileKey) -> FilterCache.ReviewRatingsEntry? {
        guard let token = reviewToken(for: profile) else { return nil }
        if let snapshot = recentReviewRatings, snapshot.profile == profile, snapshot.token == token {
            return snapshot.entry.canDisplay ? snapshot.entry : nil
        }
        let identity = CacheIdentity(serverID: profile.serverID, userID: profile.userID)
        guard let entry = FilterCache.shared.reviewRatings(identity: identity), entry.canDisplay else { return nil }
        recentReviewRatings = RecentReviewRatings(profile: profile, token: token, entry: entry)
        return entry
    }

    func loadReviewRatings(for profile: ProfileKey, refresh: Bool = false) async throws -> FilterCache.ReviewRatingsEntry {
        try Task.checkCancellation()
        guard let token = reviewToken(for: profile), !token.isEmpty else { throw CancellationError() }
        if let request = reviewRatingsRequest, request.profile == profile, request.token == token {
            return try await request.task.value
        }
        if !refresh, let cached = cachedReviewRatings(for: profile), cached.isFresh { return cached }

        reviewRatingsRequest?.task.cancel()
        let requestID = UUID()
        let identity = CacheIdentity(serverID: profile.serverID, userID: profile.userID)
        let service = JellyfinEnhancedReviewsService(client: client, viewerID: profile.userID) { [weak self] in
            self?.reviewToken(for: profile) == token
        }
        // Login, the editor, and Home can all wait on this one session-owned refresh.
        let task = Task(priority: .utility) { [weak self] in
            defer {
                if self?.reviewRatingsRequest?.id == requestID { self?.reviewRatingsRequest = nil }
            }
            guard let self, self.reviewToken(for: profile) == token else { throw CancellationError() }
            let activity: [JellyfinEnhancedActivityReview]? = if !refresh,
                let cached = FilterCache.shared.activityReviews(identity: identity), cached.isFresh {
                cached.reviews
            } else {
                try await self.refreshActivityReviews(for: profile)
            }
            try Task.checkCancellation()
            let ratings: [JellyfinEnhancedPersonalRating]? = if let activity {
                try await service.personalRatings(from: activity)
            } else {
                nil
            }
            try Task.checkCancellation()
            guard self.reviewToken(for: profile) == token,
                  let request = self.reviewRatingsRequest, request.id == requestID else { throw CancellationError() }
            var entry = FilterCache.ReviewRatingsEntry(fetchedAt: .now, ratings: ratings)
            for change in request.changes { change.apply(to: &entry) }
            self.storeReviewRatings(entry, for: profile, token: token)
            return entry
        }
        reviewRatingsRequest = ReviewRatingsRequest(id: requestID, profile: profile, token: token, task: task)
        return try await task.value
    }

    func updateCachedReviewRating(for profile: ProfileKey, item: JellyfinItem, score: Double?) {
        guard let token = reviewToken(for: profile), let key = JellyfinEnhancedReviewKey(item) else { return }
        if activityReviewsRequest?.profile == profile, activityReviewsRequest?.token == token {
            activityReviewsRequest?.changedWhileLoading = true
        }
        let identity = CacheIdentity(serverID: profile.serverID, userID: profile.userID)
        if var cached = FilterCache.shared.activityReviews(identity: identity), !cached.needsRefresh {
            cached.needsRefresh = true
            FilterCache.shared.setActivityReviews(cached, identity: identity)
        }

        let rating = score.flatMap { value in
            (1...10).contains(value) ? JellyfinEnhancedPersonalRating(item: item, key: key, score: value) : nil
        }
        let change = ReviewRatingChange(key: key, rating: rating)
        if reviewRatingsRequest?.profile == profile, reviewRatingsRequest?.token == token {
            reviewRatingsRequest?.changes.append(change)
        }
        guard var entry = cachedReviewRatings(for: profile), entry.ratings != nil else { return }
        change.apply(to: &entry)
        storeReviewRatings(entry, for: profile, token: token)
    }

    private func reviewToken(for profile: ProfileKey) -> String? {
        guard server?.id == profile.serverID, userID == profile.userID else { return nil }
        return client.accessToken
    }

    private func storeReviewRatings(_ entry: FilterCache.ReviewRatingsEntry, for profile: ProfileKey, token: String) {
        recentReviewRatings = RecentReviewRatings(profile: profile, token: token, entry: entry)
        FilterCache.shared.setReviewRatings(entry, identity: CacheIdentity(serverID: profile.serverID,
                                                                            userID: profile.userID))
    }
    #endif

    init(
        client: JellyfinClient,
        libraryService: JellyfinLibraryServiceProtocol,
        itemService: JellyfinItemServiceProtocol,
        playbackService: JellyfinPlaybackServiceProtocol,
        liveTvService: JellyfinLiveTvServiceProtocol,
        musicService: JellyfinMusicServiceProtocol,
        isActive: Bool,
        server: JellyfinServer?,
        userID: String
    ) {
        self.client = client
        self.libraryService = libraryService
        self.itemService = itemService
        self.playbackService = playbackService
        self.liveTvService = liveTvService
        self.musicService = musicService
        self.isActive = isActive
        self.server = server
        self.userID = userID
    }

    /// A secondary session on its own client over the shared Jellyfin HTTPClient, so the request
    /// limit stays one ceiling for every server.
    /// `routeGate` holds its token back from a LAN address until the route resolve has heard that
    /// address answer as this server (audit NET-201), so it starts unsettled.
    static func secondary(
        _ candidate: ParticipantCandidate,
        baseURL: URL,
        httpClient: HTTPClientProtocol,
        routeGate: RouteGate? = nil
    ) -> ServerSession {
        let client = JellyfinClient(httpClient: httpClient)
        client.onAccessTokenSet = { LogSecrets.register($0) }
        routeGate?.reset()
        client.routeGate = routeGate
        client.baseURL = baseURL
        client.accessToken = candidate.credential.token
        let libraryService = JellyfinLibraryService(client: client)
        return ServerSession(
            client: client,
            libraryService: libraryService,
            itemService: JellyfinItemService(client: client),
            playbackService: JellyfinPlaybackService(client: client),
            liveTvService: JellyfinLiveTvService(client: client),
            musicService: JellyfinMusicService(client: client, libraryService: libraryService),
            isActive: false,
            server: candidate.server,
            userID: candidate.credential.userID
        )
    }

    /// Loads `user` once; a server that is away gets asked again on the next refresh or route probe.
    func loadUserIfNeeded() async {
        guard !isActive, user == nil,
              let loaded = try? await JellyfinAuthService(client: client).getCurrentUser() else { return }
        user = loaded
    }

    func updateActive(server: JellyfinServer?, userID: String) {
        #if os(iOS) || os(tvOS)
        if self.server?.id != server?.id || self.userID != userID {
            activityReviewsRequest?.task.cancel()
            activityReviewsRequest = nil
            recentReviewRatings = nil
            reviewRatingsRequest?.task.cancel()
            reviewRatingsRequest = nil
        }
        #endif
        self.server = server
        self.userID = userID
    }
}
