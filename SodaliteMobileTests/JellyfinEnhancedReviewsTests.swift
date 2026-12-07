import Foundation
import Testing
@testable import Mediaflow

@MainActor
struct JellyfinEnhancedReviewsTests {
    private let viewer = "00112233-4455-6677-8899-AABBCCDDEEFF"
    private let enabled = #"{"ShowUserReviews":true}"#
    private let empty = #"{"reviews":[]}"#
    private let success = #"{"success":true}"#

    @Test func keysPreserveTheWebTMDBIDAndMediaType() throws {
        #expect(try key("Movie", id: "00603")?.tmdbID == "00603")
        #expect(try key("Movie")?.mediaType == "movie")
        #expect(try key("Series")?.mediaType == "tv")
        #expect(try key("Episode") == nil)
        #expect(try key("Movie", id: nil) == nil)
        #expect(try key("Movie", id: "603/other") == nil)
    }

    @Test(arguments: Array(1...10))
    func exactScaleOnWrite(_ score: Int) async throws {
        let target = try #require(try key("Movie"))
        let http = StubHTTPClient([enabled, empty, success])
        let service = makeService(http)
        var draft = JellyfinEnhancedReviewDraft(review: nil)
        draft.score = Double(score)

        let result = try await service.write(draft, replacing: nil, for: target)
        guard case .saved = result else {
            Issue.record("The rating should be saved")
            return
        }
        #expect(http.requests.map(\.httpMethod) == ["GET", "GET", "POST"])
        let post = try #require(http.requests.last)
        #expect(post.url?.path == "/jellyfin/JellyfinEnhanced/reviews/movie/603")
        #expect(post.value(forHTTPHeaderField: "Authorization")?.contains("Token=\"fixture-token\"") == true)
        #expect(post.cachePolicy == .reloadIgnoringLocalCacheData)
        let payload = try jsonBody(post)
        #expect(payload["rating"] as? Double == Double(score) / 2)
        #expect(payload["content"] as? String == "")
    }

    @Test func readEditAndDeleteTheSameSeriesReview() async throws {
        let target = try #require(try key("Series"))
        let initial = list(text: "From the web", stars: "4.5", updated: "1")
        let edited = list(text: "Edited in Mediaflow", stars: "null", updated: "2")
        let http = StubHTTPClient([enabled, initial, enabled, initial, success, edited, enabled, edited, success, empty])
        let service = makeService(http)
        let initialRows = try #require(try await service.availableReviews(for: target))
        let original = try #require(service.ownReview(in: initialRows))
        #expect(original.score == 9)
        #expect(original.content == "From the web")
        var draft = JellyfinEnhancedReviewDraft(review: original)
        draft.score = nil
        draft.text = "  Edited in Mediaflow\n"
        #expect(draft.canSave)

        _ = try await service.write(draft, replacing: original, for: target)
        let payload = try jsonBody(http.requests[4])
        #expect(payload["content"] as? String == "Edited in Mediaflow")
        #expect(payload["rating"] is NSNull)
        let current = try #require(service.ownReview(in: try await service.reviews(for: target)))
        #expect(current.score == nil)
        #expect(current.content == "Edited in Mediaflow")

        _ = try await service.write(nil, replacing: current, for: target)
        #expect(try await service.reviews(for: target).isEmpty)
        #expect(http.requests[8].httpMethod == "DELETE")
        #expect(http.requests[8].httpBody == nil)
        #expect(http.requests[8].url?.path == "/jellyfin/JellyfinEnhanced/reviews/tv/603")
    }

    @Test func aNewerWebEditPreventsOverwritingTheReview() async throws {
        let target = try #require(try key("Movie"))
        let before = list(text: "Before", stars: "0.5", updated: "1")
        let after = list(text: "Newer web review", stars: "1", updated: "2")
        let http = StubHTTPClient([enabled, before, enabled, after])
        let service = makeService(http)
        let rows = try #require(try await service.availableReviews(for: target))
        let original = try #require(service.ownReview(in: rows))
        #expect(original.score == 1)
        var draft = JellyfinEnhancedReviewDraft(review: original)
        draft.text = "Unsubmitted draft"

        let result = try await service.write(draft, replacing: original, for: target)
        guard case .changedOnServer(let latest) = result else {
            Issue.record("The newer review should be returned without writing")
            return
        }
        #expect(service.ownReview(in: latest)?.content == "Newer web review")
        #expect(http.requests.allSatisfy { $0.httpMethod == "GET" })
    }

    @Test func absentAndDisabledAreDifferentFromAnAuthenticationFailure() async throws {
        let target = try #require(try key("Movie"))
        let absent = StubHTTPClient([""], statusCodes: [404])
        #expect(try await makeService(absent).availableReviews(for: target) == nil)
        let disabled = StubHTTPClient([#"{"showUserReviews":false}"#])
        #expect(try await makeService(disabled).availableReviews(for: target) == nil)
        #expect(disabled.requests.count == 1)
        let unauthorized = StubHTTPClient([""], statusCodes: [401])
        await #expect(throws: APIError.self) {
            try await makeService(unauthorized).availableReviews(for: target)
        }
    }

    @Test func tokenChangeDuringPreflightCannotSendTheWrite() async throws {
        let target = try #require(try key("Movie"))
        let http = StubHTTPClient([enabled, empty])
        let client = makeClient(http)
        http.didRespond = { count in
            if count == 2 { client.accessToken = "different-profile-token" }
        }
        let service = JellyfinEnhancedReviewsService(client: client, viewerID: viewer) { true }
        var draft = JellyfinEnhancedReviewDraft(review: nil)
        draft.score = 1
        let edit = draft

        await #expect(throws: CancellationError.self) {
            try await service.write(edit, replacing: nil, for: target)
        }
        #expect(http.requests.map(\.httpMethod) == ["GET", "GET"])
    }

    @Test func activityKeepsSharedReviewsFromMultipleAuthors() async throws {
        let response = """
        {"items":[
          {"activityType":"Reviewed","userId":"user-one","userName":"First author","timestamp":1764504000000,
           "item":{"id":"fixture-movie","name":"Fixture movie","type":"Movie"},"rating":4.5},
          {"ActivityType":"Reviewed","UserId":"user-two","UserName":"Second author","Timestamp":1764503000000,
           "Item":{"Id":"fixture-series","Name":"Fixture series","Type":"Series"},"Content":"Shared text"},
          {"ActivityType":"Favorited","UserId":"user-three","UserName":"Third author","Timestamp":1764502000000,
           "Item":{"Id":"fixture-movie","Name":"Fixture movie","Type":"Movie"}},
          {"ActivityType":"Reviewed","UserId":"user-four","UserName":"Fourth author","Timestamp":1764501000000,
           "Item":{"Id":"fixture-episode","Name":"Fixture episode","Type":"Episode"},"Rating":2}
        ]}
        """
        let transport = StubHTTPClient([response])
        let reviews = try #require(try await makeService(transport).activityReviews())

        #expect(reviews.map(\.userName) == ["First author", "Second author", "Fourth author"])
        #expect(reviews.map(\.userID) == ["user-one", "user-two", "user-four"])
        #expect(reviews.map(\.title.id) == ["fixture-movie", "fixture-series", "fixture-episode"])
        #expect(reviews.map(\.title.supportsDetailNavigation) == [true, true, false])
        #expect(reviews.map(\.score) == [9, nil, 4])
        #expect(reviews.map(\.content) == [nil, "Shared text", nil])
        #expect(reviews.first?.date == Date(timeIntervalSince1970: 1_764_504_000))

        let request = try #require(transport.requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.path == "/jellyfin/JellyfinEnhanced/activity")
        #expect(request.url?.query == "limit=200")
        #expect(request.value(forHTTPHeaderField: "Authorization")?.contains("Token=\"fixture-token\"") == true)
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(request.timeoutInterval == 60)
    }

    @Test func activityCannotReturnRowsAfterTheProfileChanges() async throws {
        let transport = StubHTTPClient([#"{"Items":[]}"#])
        let client = makeClient(transport)
        transport.didRespond = { _ in client.accessToken = "different-profile-token" }
        let service = JellyfinEnhancedReviewsService(client: client, viewerID: viewer) { true }
        await #expect(throws: CancellationError.self) { try await service.activityReviews() }
    }

    @Test func activityCacheSurvivesRelaunchAndRetainsRowsUntilARefreshSucceeds() async throws {
        let activity = """
        {"Items":[{"ActivityType":"Reviewed","UserId":"another-user","UserName":"Another author","UserHasPrimaryImage":true,
          "Timestamp":1764504000123,"Item":{"Id":"rated-film","Name":"Fixture","Type":"Movie",
          "HasPrimaryImage":true,"HasThumbImage":false},
          "Rating":4.5,"Content":"Shared review"}]}
        """
        let transport = StubHTTPClient([activity, "{}", #"{"items":[]}"#, "{}"], statusCodes: [200, 503, 200, 403])
        let client = makeClient(transport)
        let server = JellyfinServer(id: UUID().uuidString, name: "Fixture", url: try #require(client.baseURL))
        let profile = ProfileKey(serverID: server.id, userID: viewer)
        let identity = CacheIdentity(serverID: server.id, userID: viewer)
        defer { FilterCache.shared.evict(identity: identity) }

        let session = ServerSessionRegistry(activeClient: client, httpClient: transport).active
        session.updateActive(server: server, userID: viewer)
        #expect(session.cachedActivityReviews(for: profile) == nil)
        let initial = try #require(try await session.refreshActivityReviews(for: profile))
        FilterCache.shared.flush()

        let relaunched = ServerSessionRegistry(activeClient: client, httpClient: transport).active
        let differentUser = ProfileKey(serverID: server.id, userID: "different-user")
        relaunched.updateActive(server: server, userID: differentUser.userID)
        #expect(relaunched.cachedActivityReviews(for: differentUser) == nil)
        #expect(relaunched.cachedActivityReviews(for: profile) == nil)
        relaunched.updateActive(server: server, userID: viewer)
        let restored = try #require(relaunched.cachedActivityReviews(for: profile))
        #expect(restored.map(\.id) == initial.map(\.id))
        #expect(restored.map(\.userName) == ["Another author"])
        #expect(restored.map(\.score) == [9])
        #expect(restored.map(\.content) == ["Shared review"])
        #expect(restored.first?.userHasPrimaryImage == true)
        #expect(restored.first?.title.hasPrimaryImage == true)
        #expect(restored.first?.title.hasThumbImage == false)
        #expect(transport.requests.count == 1)

        await #expect(throws: APIError.self) { try await relaunched.refreshActivityReviews(for: profile) }
        #expect(relaunched.cachedActivityReviews(for: profile)?.count == 1)

        let refreshed = try await relaunched.refreshActivityReviews(for: profile)
        #expect(refreshed?.isEmpty == true)
        #expect(relaunched.cachedActivityReviews(for: profile)?.isEmpty == true)
        await #expect(throws: APIError.self) { try await relaunched.refreshActivityReviews(for: profile) }
        #expect(relaunched.cachedActivityReviews(for: profile) == nil)
    }

    @Test func activityPreloadsOncePerSessionAndRefreshesWhenRequested() async throws {
        let activity = """
        {"Items":[{"ActivityType":"Reviewed","UserId":"review-user","UserName":"Another author",
          "Timestamp":1764504000123,"Item":{"Id":"rated-film","Name":"Fixture","Type":"Movie"},
          "Rating":4.5,"Content":"Shared review"}]}
        """
        let transport = StubHTTPClient([activity, #"{"items":[]}"#, activity])
        let client = makeClient(transport)
        let server = JellyfinServer(id: UUID().uuidString, name: "Fixture", url: try #require(client.baseURL))
        let profile = ProfileKey(serverID: server.id, userID: viewer)
        let identity = CacheIdentity(serverID: server.id, userID: viewer)
        defer { FilterCache.shared.evict(identity: identity) }
        let session = ServerSessionRegistry(activeClient: client, httpClient: transport).active
        session.updateActive(server: server, userID: viewer)

        _ = try await session.preloadActivityReviews(for: profile)
        _ = try await session.preloadActivityReviews(for: profile)
        #expect(session.cachedActivityReviews(for: profile)?.map(\.score) == [9])
        #expect(transport.requests.count == 1)

        _ = try await session.refreshActivityReviews(for: profile)
        _ = try await session.preloadActivityReviews(for: profile)
        #expect(session.cachedActivityReviews(for: profile)?.isEmpty == true)
        #expect(transport.requests.count == 2)

        FilterCache.shared.flush()
        let relaunched = ServerSessionRegistry(activeClient: client, httpClient: transport).active
        relaunched.updateActive(server: server, userID: viewer)
        #expect(relaunched.cachedActivityReviews(for: profile)?.isEmpty == true)
        _ = try await relaunched.preloadActivityReviews(for: profile)
        #expect(relaunched.cachedActivityReviews(for: profile)?.map(\.score) == [9])
        #expect(transport.requests.count == 3)
    }

    @Test func homeReviewRefreshRunsOncePerProfileEachLaunch() async throws {
        let emptyActivity = #"{"items":[]}"#
        let transport = StubHTTPClient([emptyActivity, emptyActivity])
        let client = makeClient(transport)
        let server = JellyfinServer(id: UUID().uuidString, name: "Fixture", url: try #require(client.baseURL))
        let profile = ProfileKey(serverID: server.id, userID: viewer)
        let identity = CacheIdentity(serverID: server.id, userID: viewer)
        let cache = FilterCache.shared
        defer { cache.evict(identity: identity) }
        let cachedAt = Date.now.addingTimeInterval(-60)
        cache.setActivityReviews(.init(reviews: [], fetchedAt: cachedAt), identity: identity)

        let session = ServerSessionRegistry(activeClient: client, httpClient: transport).active
        session.updateActive(server: server, userID: viewer)
        await session.refreshReviewsAfterShowingHome(for: profile)
        #expect(transport.requestLanes == [.background])
        let fetchedAt = try #require(cache.activityReviews(identity: identity)?.fetchedAt)
        #expect(fetchedAt > cachedAt)

        cache.setActivityReviews(.init(reviews: [], fetchedAt: nil), identity: identity)
        await session.refreshReviewsAfterShowingHome(for: profile)
        session.updateActive(server: server, userID: "another-viewer")
        session.updateActive(server: server, userID: viewer)
        await session.refreshReviewsAfterShowingHome(for: profile)
        #expect(transport.requestLanes == [.background])

        cache.setActivityReviews(.init(reviews: [], fetchedAt: .now), identity: identity)
        let relaunched = ServerSessionRegistry(activeClient: client, httpClient: transport).active
        relaunched.updateActive(server: server, userID: viewer)
        await relaunched.refreshReviewsAfterShowingHome(for: profile)
        #expect(transport.requestLanes == [.background, .background])
    }

    @Test func failedHomeReviewRefreshPreservesCacheAndAllowsManualRetry() async throws {
        let activity = """
        {"Items":[{"ActivityType":"Reviewed","UserId":"review-user","UserName":"Another author",
          "Timestamp":1764504000123,"Item":{"Id":"rated-film","Name":"Fixture","Type":"Movie"},
          "Rating":4.5,"Content":"Shared review"}]}
        """
        let transport = StubHTTPClient([activity, "{}", #"{"items":[]}"#, activity], statusCodes: [200, 503])
        let client = makeClient(transport)
        let server = JellyfinServer(id: UUID().uuidString, name: "Fixture", url: try #require(client.baseURL))
        let profile = ProfileKey(serverID: server.id, userID: viewer)
        let identity = CacheIdentity(serverID: server.id, userID: viewer)
        defer { FilterCache.shared.evict(identity: identity) }
        let session = ServerSessionRegistry(activeClient: client, httpClient: transport).active
        session.updateActive(server: server, userID: viewer)
        let cached = try #require(try await session.refreshActivityReviews(for: profile))
        #expect(cached.map(\.score) == [9])

        let relaunched = ServerSessionRegistry(activeClient: client, httpClient: transport).active
        relaunched.updateActive(server: server, userID: viewer)
        await relaunched.refreshReviewsAfterShowingHome(for: profile)
        await relaunched.refreshReviewsAfterShowingHome(for: profile)
        #expect(relaunched.cachedActivityReviews(for: profile)?.map(\.score) == [9])
        #expect(transport.requestLanes == [.interactive, .background])

        let fresh = try await relaunched.refreshActivityReviews(for: profile)
        #expect(fresh?.isEmpty == true)
        let reopened = try await relaunched.refreshActivityReviews(for: profile)
        #expect(reopened?.map(\.score) == [9])
        #expect(transport.requestLanes == [.interactive, .background, .interactive, .interactive])
    }

    @Test func recommendationRatingsDoNotStartAnActivityRequest() async throws {
        let transport = StubHTTPClient([#"{"items":[]}"#])
        let client = makeClient(transport)
        let server = JellyfinServer(id: UUID().uuidString, name: "Fixture", url: try #require(client.baseURL))
        let profile = ProfileKey(serverID: server.id, userID: viewer)
        let identity = CacheIdentity(serverID: server.id, userID: viewer)
        defer { FilterCache.shared.evict(identity: identity) }
        let session = ServerSessionRegistry(activeClient: client, httpClient: transport).active
        session.updateActive(server: server, userID: viewer)

        let preparation = try await session.loadReviewRatings(for: profile, canRequestActivity: false)
        #expect(preparation.ratings == nil)
        #expect(session.cachedReviewRatings(for: profile) == nil)
        #expect(transport.requests.isEmpty)

        _ = try await session.refreshActivityReviews(for: profile)
        let ratings = try await session.loadReviewRatings(for: profile, canRequestActivity: false)
        #expect(ratings.ratings?.isEmpty == true)
        #expect(transport.requestLanes == [.interactive])
    }

    @Test func personalRatingsVerifyTheTitleScoreAndExcludeOtherAuthors() async throws {
        let activity = """
        {"items":[
          {"activityType":"Reviewed","userId":"00112233445566778899aabbccddeeff","userName":"Fixture",
           "timestamp":1764504000000,"item":{"id":"fixture-series","name":"Series","type":"Series"},"rating":5},
          {"activityType":"Reviewed","userId":"\(viewer)","userName":"Fixture",
           "timestamp":1764503000000,"item":{"id":"fixture-movie","name":"Movie","type":"Movie"},"rating":4.5},
          {"activityType":"Reviewed","userId":"\(viewer)","userName":"Fixture",
           "timestamp":1764502500000,"item":{"id":"FixtureMovie","name":"Movie","type":"Movie"},"rating":4},
          {"activityType":"Reviewed","userId":"somebody-else","userName":"Another viewer",
           "timestamp":1764502000000,"item":{"id":"another-movie","name":"Other movie","type":"Movie"},"rating":3.5}
        ]}
        """
        let metadata = """
        {"Items":[
          {"Id":"fixture-movie","Name":"Movie","Type":"Movie","ProviderIds":{"Tmdb":"603"}},
          {"Id":"fixture-series","Name":"Series","Type":"Series","ProviderIds":{"Tmdb":"1399"}}
        ],"TotalRecordCount":2}
        """
        let transport = StubHTTPClient([activity, metadata], repliesByPath: [
            "/jellyfin/JellyfinEnhanced/reviews/movie/603": list(text: "Edited", stars: "3.5", updated: "2"),
            "/jellyfin/JellyfinEnhanced/reviews/tv/1399":
                #"{"reviews":[{"userId":"somebody-else","userName":"Another viewer","rating":5}]}"#
        ])

        let service = makeService(transport)
        let candidates = try #require(try await service.activityReviews())
        let ratings = try await service.personalRatings(from: candidates)
        #expect(ratings.map(\.id) == ["fixture-movie"])
        #expect(ratings.map(\.score) == [7])
        let url = try #require(transport.requests[1].url)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        #expect(query?.first { $0.name == "Ids" }?.value == "fixture-series,fixture-movie")
        #expect(transport.requests.count == 4)
    }

    @Test func firstRatingsLoadSharesActivityWithTheFeedAndWarmsTheProfile() async throws {
        let activity = """
        {"Items":[{"ActivityType":"Reviewed","UserId":"\(viewer)","UserName":"Fixture",
          "Timestamp":1764504000000,"Item":{"Id":"rated-film","Name":"Fixture movie","Type":"Movie"},
          "Rating":4.5}]}
        """
        let metadata = #"{"Items":[{"Id":"rated-film","Name":"Fixture movie","Type":"Movie","ProviderIds":{"Tmdb":"603"}}],"TotalRecordCount":1}"#
        let transport = StubHTTPClient([activity, metadata], repliesByPath: [
            "/jellyfin/JellyfinEnhanced/reviews/movie/603": list(text: "", stars: "4.5", updated: "1")
        ])
        let client = makeClient(transport)
        let server = JellyfinServer(id: UUID().uuidString, name: "Fixture", url: try #require(client.baseURL))
        let profile = ProfileKey(serverID: server.id, userID: viewer)
        let identity = CacheIdentity(serverID: server.id, userID: viewer)
        defer { FilterCache.shared.evict(identity: identity) }
        let session = ServerSessionRegistry(activeClient: client, httpClient: transport).active
        session.updateActive(server: server, userID: viewer)
        #expect(session.cachedReviewRatings(for: profile) == nil)

        let (started, announceStart) = AsyncStream<Void>.makeStream()
        let (resume, releaseResponse) = AsyncStream<Void>.makeStream()
        transport.willRespond = {
            guard transport.requests.count == 1 else { return }
            announceStart.yield(())
            for await _ in resume { break }
        }
        let feed = Task { try await session.preloadActivityReviews(for: profile) }
        for await _ in started { break }
        let comparison = Task { try await session.loadReviewRatings(for: profile) }
        releaseResponse.yield(())

        let feedRows = try await feed.value
        let ratings = try await comparison.value
        #expect(feedRows?.count == 1)
        #expect(ratings.ratings?.map(\.score) == [9])
        #expect(transport.requests.count == 3)
        #expect(transport.requests.filter { $0.url?.path.hasSuffix("/activity") == true }.count == 1)

        FilterCache.shared.flush()
        let relaunched = ServerSessionRegistry(activeClient: client, httpClient: transport).active
        relaunched.updateActive(server: server, userID: viewer)
        let restored = try await relaunched.loadReviewRatings(for: profile)
        #expect(restored.ratings?.map(\.id) == ["rated-film"])
        #expect(transport.requests.count == 3)
    }

    @Test func staleComparisonCacheSurvivesAClosedSheetAndRetainsASavedRating() async throws {
        let transport = StubHTTPClient([#"{"items":[]}"#])
        let client = makeClient(transport)
        let server = JellyfinServer(id: UUID().uuidString, name: "Fixture", url: try #require(client.baseURL))
        let profile = ProfileKey(serverID: server.id, userID: viewer)
        let identity = CacheIdentity(serverID: server.id, userID: viewer)
        defer { FilterCache.shared.evict(identity: identity) }

        let item = try JSONDecoder().decode(JellyfinItem.self, from: Data(
            #"{"Id":"rating-movie","Name":"Fixture movie","Type":"Movie","ProviderIds":{"Tmdb":"603"}}"#.utf8
        ))
        let key = try #require(JellyfinEnhancedReviewKey(item))
        let rating = JellyfinEnhancedPersonalRating(item: item, key: key, score: 3)
        FilterCache.shared.setReviewRatings(
            .init(fetchedAt: Date.now.addingTimeInterval(-3_600), ratings: [rating]), identity: identity
        )
        FilterCache.shared.flush()

        let session = ServerSessionRegistry(activeClient: client, httpClient: transport).active
        session.updateActive(server: server, userID: viewer)
        #expect(session.cachedReviewRatings(for: profile)?.ratings?.first?.score == 3)
        #expect(session.cachedReviewRatings(for: profile)?.isFresh == false)
        #expect(session.cachedReviewRatings(for: ProfileKey(serverID: server.id, userID: "different-user")) == nil)

        let (started, announceStart) = AsyncStream<Void>.makeStream()
        let (resume, releaseResponse) = AsyncStream<Void>.makeStream()
        transport.willRespond = {
            announceStart.yield(())
            for await _ in resume { break }
        }
        let closedSheet = Task { try await session.loadReviewRatings(for: profile) }
        for await _ in started { break }
        closedSheet.cancel()
        session.updateCachedReviewRating(for: profile, item: item, score: 7)
        let reopenedSheet = Task { try await session.loadReviewRatings(for: profile) }
        releaseResponse.yield(())
        let updated = try await reopenedSheet.value
        _ = try? await closedSheet.value
        #expect(updated.ratings?.map(\.score) == [7])
        #expect(transport.requests.count == 1)

        FilterCache.shared.flush()
        let relaunched = ServerSessionRegistry(activeClient: client, httpClient: transport).active
        relaunched.updateActive(server: server, userID: viewer)
        #expect(relaunched.cachedReviewRatings(for: profile)?.ratings?.map(\.score) == [7])
        _ = try await relaunched.loadReviewRatings(for: profile)
        #expect(transport.requests.count == 1)
    }

    @Test func unknownPluginProtocolUsesTheExistingServices() async throws {
        let transport = StubHTTPClient([], repliesByPath: [
            "/jellyfin/Mediaflow/v1/capabilities": #"{"apiVersion":2,"features":{"reviews":true}}"#
        ])
        let features = try await makeClient(transport).mediaflowFeatures(viewerID: viewer, token: "fixture-token", isCurrent: { true })
        #expect(features.isEmpty)
    }

    @Test func nativeReviewsUseJellyfinIDsAndAtomicRevision() async throws {
        let id = "00112233445566778899aabbccddeeff"
        let base = "/jellyfin/Mediaflow/v1"
        let row = #"{"userId":"00112233445566778899aabbccddeeff","userName":"Fixture","rating":3,"revision":"abc"}"#
        let transport = StubHTTPClient([], repliesByPath: [
            base + "/capabilities": #"{"apiVersion":1,"features":["reviews"]}"#,
            base + "/reviews/items/" + id: "{\"reviews\":[\(row)],\"success\":true}",
            base + "/reviews/ratings": "{\"ratings\":{\"\(id)\":{\"average\":3,\"count\":1}}}"
        ])
        let service = makeService(transport)
        let item = try JSONDecoder().decode(JellyfinItem.self, from: Data(
            "{\"Id\":\"\(id)\",\"Name\":\"Fixture\",\"Type\":\"Movie\"}".utf8))
        let key = try #require(JellyfinEnhancedReviewKey(item))
        let reviews = try #require(try await service.availableReviews(for: key))
        let own = try #require(service.ownReview(in: reviews))
        #expect(try await service.communityScore(for: key) == 6)
        var draft = JellyfinEnhancedReviewDraft(review: own)
        draft.score = 7
        _ = try await service.write(draft, replacing: own, for: key)
        let last = try #require(transport.requests.last)
        #expect(last.httpMethod == "PUT")
        #expect(try jsonBody(last)["expectedRevision"] as? String == "abc")
        #expect(transport.discoveryCount == 1)
    }

    private func key(_ type: String, id: String? = "603") throws -> JellyfinEnhancedReviewKey? {
        var item: [String: Any] = ["Id": "fixture-item", "Name": "Fixture", "Type": type]
        if let id { item["ProviderIds"] = ["Tmdb": id] }
        let data = try JSONSerialization.data(withJSONObject: item)
        return JellyfinEnhancedReviewKey(try JSONDecoder().decode(JellyfinItem.self, from: data))
    }

    private func list(text: String, stars: String, updated: String) -> String {
        """
        {"reviews":[{"userId":"00112233445566778899aabbccddeeff","userName":"Fixture",
        "content":"\(text)","rating":\(stars),"createdAt":"0","updatedAt":"\(updated)"}]}
        """
    }

    private func jsonBody(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func makeClient(_ transport: StubHTTPClient) -> JellyfinClient {
        let client = JellyfinClient(httpClient: transport)
        client.baseURL = URL(string: "https://example.test/jellyfin")
        client.accessToken = "fixture-token"
        return client
    }

    private func makeService(_ transport: StubHTTPClient) -> JellyfinEnhancedReviewsService {
        JellyfinEnhancedReviewsService(client: makeClient(transport), viewerID: viewer) { true }
    }

    private final class StubHTTPClient: HTTPClientProtocol, @unchecked Sendable {
        private let replies: [String]
        private let statusCodes: [Int]
        private let repliesByPath: [String: String]
        private(set) var discoveryCount = 0
        private(set) var requests: [URLRequest] = []
        private(set) var requestLanes: [AsyncSemaphore.Lane] = []
        var willRespond: (() async -> Void)?
        var didRespond: ((Int) -> Void)?

        init(_ replies: [String], statusCodes: [Int] = [], repliesByPath: [String: String] = [:]) {
            self.replies = replies
            self.statusCodes = statusCodes
            self.repliesByPath = repliesByPath
        }

        func request<T: Decodable>(
            baseURL: URL, endpoint: APIEndpoint, headers: [String: String], responseType: T.Type
        ) async throws -> T {
            let (data, _) = try await requestData(baseURL: baseURL, endpoint: endpoint, headers: headers)
            return try JSONDecoder().decode(responseType, from: data)
        }

        func request(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws {
            _ = try await requestData(baseURL: baseURL, endpoint: endpoint, headers: headers)
        }

        func requestData(
            baseURL: URL, endpoint: APIEndpoint, headers: [String: String]
        ) async throws -> (Data, HTTPURLResponse) {
            let index = requests.count
            let request = try HTTPClient().buildRequest(baseURL: baseURL, endpoint: endpoint, headers: headers)
            if endpoint.path == "/Mediaflow/v1/capabilities" {
                discoveryCount += 1
                let url = try #require(request.url)
                guard let response = repliesByPath[url.path] else { throw APIError.httpError(statusCode: 404, data: nil) }
                return (Data(response.utf8), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
            }
            requests.append(request)
            requestLanes.append(AsyncSemaphore.Lane.current)
            await willRespond?()
            let url = try #require(request.url)
            let nextReply = replies.indices.contains(index) ? replies[index] : nil
            guard let reply = repliesByPath[url.path] ?? nextReply else { throw APIError.invalidResponse }
            let status = statusCodes.indices.contains(index) ? statusCodes[index] : 200
            let data = Data(reply.utf8)
            if status == 401 { throw APIError.unauthorized(message: nil) }
            guard (200...299).contains(status) else { throw APIError.httpError(statusCode: status, data: data) }
            didRespond?(requests.count)
            let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            return (data, response)
        }
    }
}
