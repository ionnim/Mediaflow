import Foundation
import Observation

/// One Jellyfin server's live session: a client and the services built on it (upstream #85). The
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
    /// A secondary's account as its server sees it, for the policy (upstream #202). nil until it has
    /// loaded, and always on the active session, whose user lives in `AppState`.
    private(set) var user: JellyfinUser?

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
        var canRequestActivity: Bool
        var changes: [ReviewRatingChange] = []
    }

    private struct ActivityReviewsRequest {
        let id: UUID
        let profile: ProfileKey
        let token: String
        let lane: AsyncSemaphore.Lane
        let task: Task<[JellyfinEnhancedActivityReview]?, Error>
        var isComplete = false
        var wasInvalidated = false
    }

    @ObservationIgnored private var recentReviewRatings: RecentReviewRatings?
    @ObservationIgnored private var reviewRatingsRequest: ReviewRatingsRequest?
    @ObservationIgnored private var activityReviewsRequest: ActivityReviewsRequest?
    @ObservationIgnored private var startedHomeReviewRefreshes: Set<ProfileKey> = []

    func cachedActivityReviews(for profile: ProfileKey) -> [JellyfinEnhancedActivityReview]? {
        guard let token = reviewToken(for: profile), !token.isEmpty else { return nil }
        let identity = CacheIdentity(serverID: profile.serverID, userID: profile.userID)
        return FilterCache.shared.activityReviews(identity: identity)?.reviews
    }

    func refreshReviewsAfterShowingHome(for profile: ProfileKey) async {
        guard !Task.isCancelled, let token = reviewToken(for: profile), !token.isEmpty,
              startedHomeReviewRefreshes.insert(profile).inserted else { return }
        do {
            _ = try await loadActivityReviews(for: profile, refresh: false, lane: .background)
        } catch {
            return
        }
        #if os(iOS)
        guard reviewToken(for: profile) == token else { return }
        _ = try? await AsyncSemaphore.Lane.$requestContext.withValue(.background) {
            try await loadReviewRatings(for: profile, canRequestActivity: false)
        }
        #endif
    }

    func preloadActivityReviews(for profile: ProfileKey) async throws -> [JellyfinEnhancedActivityReview]? {
        let lane = AsyncSemaphore.Lane.requestContext ?? .interactive
        return try await loadActivityReviews(for: profile, refresh: false, lane: lane)
    }

    func refreshActivityReviews(for profile: ProfileKey) async throws -> [JellyfinEnhancedActivityReview]? {
        let lane = AsyncSemaphore.Lane.requestContext ?? .interactive
        return try await loadActivityReviews(for: profile, refresh: true, lane: lane)
    }

    private func loadActivityReviews(for profile: ProfileKey, refresh: Bool, lane: AsyncSemaphore.Lane) async throws
        -> [JellyfinEnhancedActivityReview]? {
        try Task.checkCancellation()
        guard let token = reviewToken(for: profile), !token.isEmpty else { throw APIError.unauthorized(message: nil) }
        // Keep the result for this signed-in session. A menu refresh may replace it once it's complete.
        if let request = activityReviewsRequest, request.profile == profile, request.token == token, !request.wasInvalidated,
           !refresh || !request.isComplete {
            do {
                return try await request.task.value
            } catch APIError.timeout where refresh && lane == .interactive && request.lane == .background {
                // A manual open can share a warmup, then retry with its own deadline if it times out.
                return try await loadActivityReviews(for: profile, refresh: true, lane: lane)
            }
        }

        activityReviewsRequest?.task.cancel()
        let requestID = UUID()
        let identity = CacheIdentity(serverID: profile.serverID, userID: profile.userID)
        let service = JellyfinEnhancedReviewsService(client: client, viewerID: profile.userID) { [weak self] in
            self?.reviewToken(for: profile) == token
        }
        // Keep the request alive when the sheet closes. The deadline covers the route and queue too.
        let deadline: Duration = lane == .background ? .seconds(10) : .seconds(60)
        let task = Task { [weak self] in
            defer {
                if self?.activityReviewsRequest?.id == requestID { self?.activityReviewsRequest?.isComplete = true }
            }
            let response: Result<[JellyfinEnhancedActivityReview]?, Error>? = await AsyncSemaphore.Lane.$requestContext.withValue(lane) {
                await Deadline.race(deadline) { @MainActor in
                    do {
                        return .success(try await service.activityReviews())
                    } catch {
                        return .failure(error)
                    }
                }
            }
            try Task.checkCancellation()
            guard let self, self.reviewToken(for: profile) == token,
                  let request = self.activityReviewsRequest, request.id == requestID else { throw CancellationError() }
            let result = response ?? .failure(APIError.timeout)
            if request.wasInvalidated {
                // A saved review invalidated this snapshot. Existing callers can still finish.
                self.activityReviewsRequest = nil
                return try result.get()
            }
            let cache = FilterCache.shared
            switch result {
            case .success(let reviews):
                if let reviews {
                    cache.setActivityReviews(.init(reviews: reviews, fetchedAt: .now), identity: identity)
                } else {
                    cache.removeActivityReviews(identity: identity)
                }
                return reviews
            case .failure(let error):
                if (error as? APIError)?.isUnauthorized == true {
                    cache.removeActivityReviews(identity: identity)
                }
                throw error
            }
        }
        activityReviewsRequest = ActivityReviewsRequest(id: requestID, profile: profile, token: token, lane: lane, task: task)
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

    func loadReviewRatings(for profile: ProfileKey, refresh: Bool = false, canRequestActivity: Bool = true) async throws
        -> FilterCache.ReviewRatingsEntry {
        try Task.checkCancellation()
        guard let token = reviewToken(for: profile), !token.isEmpty else { throw CancellationError() }
        if let request = reviewRatingsRequest, request.profile == profile, request.token == token {
            if canRequestActivity { reviewRatingsRequest?.canRequestActivity = true }
            return try await request.task.value
        }
        let identity = CacheIdentity(serverID: profile.serverID, userID: profile.userID)
        let activityFetchedAt = FilterCache.shared.activityReviews(identity: identity)?.fetchedAt
        if !refresh, let cached = cachedReviewRatings(for: profile) {
            let matchesActivity = activityFetchedAt.map { $0 <= cached.fetchedAt } ?? cached.isFresh
            if matchesActivity { return cached }
        }

        reviewRatingsRequest?.task.cancel()
        let requestID = UUID()
        let service = JellyfinEnhancedReviewsService(client: client, viewerID: profile.userID) { [weak self] in
            self?.reviewToken(for: profile) == token
        }
        let lane = AsyncSemaphore.Lane.requestContext ?? .interactive
        // The editor and Home can wait on this one session-owned refresh.
        let task = Task(priority: .utility) { [weak self] in
            defer {
                if self?.reviewRatingsRequest?.id == requestID { self?.reviewRatingsRequest = nil }
            }
            guard let self, self.reviewToken(for: profile) == token else { throw CancellationError() }
            return try await AsyncSemaphore.Lane.$requestContext.withValue(lane) {
                let ratings: [JellyfinEnhancedPersonalRating]?
                if let personal = try await service.serverPersonalRatings() {
                    ratings = personal
                } else {
                    let activity: [JellyfinEnhancedActivityReview]?
                    if refresh, self.reviewRatingsRequest?.canRequestActivity == true {
                        activity = try await self.refreshActivityReviews(for: profile)
                    } else if let cached = self.cachedActivityReviews(for: profile) {
                        activity = cached
                    } else if let request = self.activityReviewsRequest, !request.wasInvalidated,
                              request.profile == profile, request.token == token {
                        activity = try await request.task.value
                    } else if self.reviewRatingsRequest?.canRequestActivity == true {
                        activity = try await self.preloadActivityReviews(for: profile)
                    } else {
                        // Recommendations can use a cached or running feed without starting a new one.
                        return self.cachedReviewRatings(for: profile) ?? .init(fetchedAt: .distantPast, ratings: nil)
                    }
                    try Task.checkCancellation()
                    ratings = if let activity { try await service.personalRatings(from: activity) } else { nil }
                }
                try Task.checkCancellation()
                guard self.reviewToken(for: profile) == token,
                      let request = self.reviewRatingsRequest, request.id == requestID else { throw CancellationError() }
                var entry = FilterCache.ReviewRatingsEntry(fetchedAt: .now, ratings: ratings)
                for change in request.changes { change.apply(to: &entry) }
                self.storeReviewRatings(entry, for: profile, token: token)
                return entry
            }
        }
        reviewRatingsRequest = ReviewRatingsRequest(id: requestID, profile: profile, token: token, task: task,
                                                    canRequestActivity: canRequestActivity)
        return try await task.value
    }

    func invalidateReviewActivity(for profile: ProfileKey) {
        guard reviewToken(for: profile) != nil else { return }
        if activityReviewsRequest?.isComplete == true {
            activityReviewsRequest = nil
        } else {
            activityReviewsRequest?.wasInvalidated = true
        }
        FilterCache.shared.removeActivityReviews(identity: CacheIdentity(serverID: profile.serverID, userID: profile.userID))
    }

    func updateCachedReviewRating(for profile: ProfileKey, item: JellyfinItem, score: Double?) {
        guard let token = reviewToken(for: profile), let key = JellyfinEnhancedReviewKey(item) else { return }
        invalidateReviewActivity(for: profile)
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
        if self.server?.id != server?.id || self.userID != userID {
            activityReviewsRequest?.task.cancel()
            activityReviewsRequest = nil
            recentReviewRatings = nil
            reviewRatingsRequest?.task.cancel()
            reviewRatingsRequest = nil
        }
        self.server = server
        self.userID = userID
    }
}
