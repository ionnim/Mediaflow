import AetherEngine
import Foundation
import SwiftUI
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

    @Test func titleReviewsShowAStandalonePrivateScoreAndKeepPublicReviews() throws {
        let other = try displayedReview(author: "other", stars: "4.5")
        let entries = TitleReviewEntry.entries(reviews: [other], ownReview: nil, personalRating: 7)
        #expect(entries.count == 2)
        #expect(entries.first?.privateRating == 7 && entries.first?.review == nil)
        #expect(entries.last?.review == other && entries.last?.privateRating == nil)
        #expect(TitleReviewEntry.entries(reviews: [], ownReview: nil, personalRating: 8).first?.privateRating == 8)
        #expect(TitleReviewEntry.entries(reviews: [], ownReview: nil, personalRating: 0).isEmpty)
    }

    @Test func titleReviewIdentifiersAreReadableOffMainActor() async throws {
        let review = try displayedReview(author: "other", stars: "4.5")
        let entries = TitleReviewEntry.entries(reviews: [review], ownReview: nil, personalRating: 7)
        let ids = await Task.detached { entries.map(\.id) }.value
        #expect(ids == ["private-rating", "review.other"])
    }

    @Test func titleReviewsKeepExistingTextAndPreferTheViewerPublicScore() throws {
        let other = try displayedReview(author: "other", stars: "4.5")
        let ownText = try displayedReview(author: viewer, stars: "null")
        let personal = TitleReviewEntry.entries(reviews: [other, ownText], ownReview: ownText, personalRating: 7)
        #expect(personal.compactMap(\.review) == [ownText, other])
        #expect(personal.first?.review?.content == "Fixture text" && personal.first?.privateRating == 7)
        let ownScore = try displayedReview(author: viewer, stars: "3")
        let shared = TitleReviewEntry.entries(reviews: [other, ownScore], ownReview: ownScore, personalRating: 7)
        #expect(shared.compactMap(\.review) == [other, ownScore])
        #expect(shared.compactMap(\.privateRating).isEmpty)
        #expect(shared.last?.review?.score == 6)
    }

    private func displayedReview(author: String, stars: String) throws -> JellyfinEnhancedReview {
        let json = """
        {"userId":"\(author)","userName":"Fixture","content":"Fixture text","rating":\(stars)}
        """
        return try JSONDecoder().decode(JellyfinEnhancedReview.self, from: Data(json.utf8))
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
        let original = try #require(service.ownReview(in: initialRows.reviews))
        #expect(!initialRows.supportsSpoilers)
        #expect(!original.isSpoiler)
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
        let original = try #require(service.ownReview(in: rows.reviews))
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
            base + "/reviews/ratings": "{\"ratings\":{\"\(id)\":{\"average\":4,\"count\":2,\"personal\":3}}}"
        ])
        let service = makeService(transport)
        let item = try JSONDecoder().decode(JellyfinItem.self, from: Data(
            "{\"Id\":\"\(id)\",\"Name\":\"Fixture\",\"Type\":\"Movie\"}".utf8))
        let key = try #require(JellyfinEnhancedReviewKey(item))
        let reviews = try #require(try await service.availableReviews(for: key))
        let own = try #require(service.ownReview(in: reviews.reviews))
        let scores = try #require(try await service.titleScores(for: key))
        #expect(scores.community == 8 && scores.personal == 6)
        let hidden = try #require(try await service.titleScores(for: key, showCommunity: false))
        #expect(hidden.community == nil && hidden.personal == 6)
        var draft = JellyfinEnhancedReviewDraft(review: own)
        draft.score = 7
        _ = try await service.write(draft, replacing: own, for: key)
        let last = try #require(transport.requests.last)
        #expect(last.httpMethod == "PUT")
        #expect(try jsonBody(last)["expectedRevision"] as? String == "abc")
        #expect(try jsonBody(last)["isSpoiler"] == nil)
        #expect(transport.discoveryCount == 1)
    }

    @Test func personalStarAndCaptionUseOnlyThisViewersScoreOrReview() throws {
        let mine = try displayedReview(author: viewer, stars: "4.5")
        let text = try displayedReview(author: viewer, stars: "null")
        let rated = PersonalReviewStatus(own: mine, serverScore: 4, privateScore: 5)
        #expect(rated.hasReviewOrRating && rated.score == 9)
        let written = PersonalReviewStatus(own: text, serverScore: 4, privateScore: nil)
        #expect(written.hasReviewOrRating && written.score == nil && written.label != nil)
        #expect(PersonalReviewStatus(own: nil, serverScore: 7, privateScore: 8).score == 7)
        #expect(!PersonalReviewStatus(own: nil, serverScore: nil, privateScore: 0).hasReviewOrRating)
    }

    @Test func seriesPromptSkipsExistingScoresAndUnavailableReviews() async throws {
        let id = "00112233445566778899aabbccddeeff"
        let key = try #require(JellyfinEnhancedReviewKey(JellyfinItem(id: id, name: "Fixture", type: .series)))
        let base = "/jellyfin/Mediaflow/v1"
        func model(rows: String, summary: String = #"{"ratings":{}}"#) -> DetailReviewsModel {
            let transport = StubHTTPClient([], repliesByPath: [
                base + "/capabilities": #"{"apiVersion":1,"features":["reviews"]}"#,
                base + "/reviews/items/" + id: rows,
                base + "/reviews/ratings": summary
            ])
            let session = ServerSessionRegistry(activeClient: makeClient(transport), httpClient: transport).active
            return DetailReviewsModel(key: key, session: session, profile: .init(serverID: "test", userID: viewer),
                                      service: makeService(transport))
        }
        let mine = #"{"reviews":[{"userId":"\#(viewer)","userName":"Fixture","rating":3}]}"#
        let textOnly = #"{"reviews":[{"userId":"\#(viewer)","userName":"Fixture","content":"Text"}]}"#
        let summary = #"{"ratings":{"\#(id)":{"average":4,"count":2,"personal":3}}}"#
        #expect(await model(rows: empty).prepareRatingPrompt(privateScore: nil))
        #expect(await model(rows: textOnly).prepareRatingPrompt(privateScore: nil))
        #expect(!(await model(rows: empty).prepareRatingPrompt(privateScore: 8)))
        #expect(!(await model(rows: mine).prepareRatingPrompt(privateScore: nil)))
        #expect(!(await model(rows: empty, summary: summary).prepareRatingPrompt(privateScore: nil)))
        #expect(!(await model(rows: "malformed").prepareRatingPrompt(privateScore: nil)))
    }

    @Test(.serialized, arguments: [false, true])
    func postPlaybackEditorSurvivesRebuildingPortraitAndLandscapeActions(series: Bool) async throws {
        let id = "00112233445566778899aabbccddeeff"
        let base = "/jellyfin/Mediaflow/v1"
        let episode = JellyfinItem(id: "final", name: "Final", type: .episode, seriesId: id,
                                   seasonId: "season", parentIndexNumber: 2, indexNumber: 4, runTimeTicks: 10_000_000_000)
        let listing = JellyfinItemsResponse(items: [episode], totalRecordCount: 1)
        let transport = StubHTTPClient([], repliesByPath: [
            "/jellyfin/Sessions/Playing/Stopped": "{}",
            "/jellyfin/Items": String(decoding: try JSONEncoder().encode(listing), as: UTF8.self),
            "/jellyfin/Users/\(viewer)/Items/\(id)": #"{"Id":"\#(id)","Name":"Fixture","Type":"Series"}"#,
            base + "/capabilities": #"{"apiVersion":1,"features":["reviews"]}"#,
            base + "/reviews/items/" + id: empty,
            base + "/reviews/ratings": #"{"ratings":{}}"#,
            base + "/reviews/personal": #"{"items":[]}"#
        ])
        let client = makeClient(transport)
        let state = AppState()
        let server = JellyfinServer(id: UUID().uuidString, name: "Fixture", url: try #require(client.baseURL))
        state.activeServer = server
        state.activeUser = try JSONDecoder().decode(JellyfinUser.self, from: Data(
            "{\"Id\":\"\(viewer)\",\"Name\":\"Fixture\",\"ServerId\":\"\(server.id)\"}".utf8))
        let session = ServerSessionRegistry(activeClient: client, httpClient: transport).active
        session.updateActive(server: server, userID: viewer)
        let item = series ? episode : JellyfinItem(id: id, name: "Fixture", type: .movie, runTimeTicks: 10_000_000_000)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .light
        var schemes: [ColorScheme] = []
        var action: EpisodeRatingAction?
        var moviePrompt: Binding<RatingPrompt?>?
        let host = UIHostingController(rootView: PromptPage(item: item, observe: { schemes.append($0) },
                                                           onLaunch: { action = $0; moviePrompt = $1 })
            .modifier(TitleDetailReviews(item: series ? nil : item, session: session))
            .modifier(SeriesRatingAfterPlayback(session: session, isPlaying: false))
            .environment(\.appState, state))
        window.rootViewController = host
        host.traitOverrides.horizontalSizeClass = UIDevice.current.userInterfaceIdiom == .pad ? .regular : .compact
        host.traitOverrides.verticalSizeClass = .regular
        window.makeKeyAndVisible()
        defer {
            host.dismiss(animated: false)
            window.isHidden = true
            previous?.makeKey()
            FilterCache.shared.evict(identity: CacheIdentity(serverID: server.id, userID: viewer))
        }
        var closedAt: ContinuousClock.Instant?
        do {
            for _ in 0..<50 where moviePrompt == nil { try await Task.sleep(for: .milliseconds(50)) }
            let launch = try #require(action)
            #expect(launch.source == state.profileKey)
            let suite = "playback.prompt.\(UUID())"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let player = PlayerViewModel(item: item, startFromBeginning: true,
                                         playbackService: session.playbackService, userID: viewer,
                                         preferences: PlaybackPreferences(store: defaults), engine: try AetherEngine())
            player.onFinishedEpisodeAtExit = launch.finish
            let prompt = try #require(moviePrompt)
            player.onFinishedMovie = { prompt.wrappedValue = RatingPrompt(itemID: $0.id) }
            let controller = PlayerHostController(viewModel: player, theme: .default, mode: .continuing,
                                                  onDismiss: { closedAt = .now })
            let coordinator = MobilePlayerCoordinator.shared
            coordinator.present(controller, in: scene)
            defer { if coordinator.owns(controller) { coordinator.close() } }
            player.hasStartedPlaying = true
            player.playbackTime = 999
            player.isLoading = false
            controller.closeMobilePlayer()
            #expect(coordinator.owns(controller))
            #expect(host.presentedViewController == nil)
            #expect(!transport.requests.contains { $0.url?.path == "/jellyfin/Items" })
            for _ in 0..<100 where coordinator.owns(controller) {
                #expect(host.presentedViewController == nil)
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(player.didStopPlayback)
            #expect(closedAt != nil)
        }
        for _ in 0..<250 where host.presentedViewController == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let editor = try #require(host.presentedViewController)
        let exit = try #require(closedAt)
        #expect(exit.duration(to: .now) >= .milliseconds(50))
        if series {
            let listingRequest = try #require(transport.requests.first { $0.url?.path == "/jellyfin/Items" })
            let query = URLComponents(url: try #require(listingRequest.url), resolvingAgainstBaseURL: false)?.queryItems
            #expect(query?.contains(URLQueryItem(name: "ParentId", value: id)) == true)
            #expect(query?.contains(URLQueryItem(name: "UserId", value: viewer)) == true)
            #expect(transport.requests.contains { $0.url?.path == base + "/reviews/items/" + id })
        }
        try await Task.sleep(for: .milliseconds(500))
        for size in [UIUserInterfaceSizeClass.compact, .regular] {
            host.traitOverrides.verticalSizeClass = size
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(500))
            #expect(host.presentedViewController === editor)
            #expect(!editor.isBeingDismissed)
        }
        #expect(schemes.first == .light && !schemes.contains(.dark))
        if series {
            #expect(transport.requests.filter { $0.url?.path == base + "/reviews/items/" + id }.count == 1)
        }
    }

    private struct PromptPage: View {
        @Environment(\.colorScheme) private var scheme
        @Environment(\.episodeRating) private var episodeRating
        let item: JellyfinItem
        @State var prompt: RatingPrompt?
        let observe: (ColorScheme) -> Void
        let onLaunch: (EpisodeRatingAction?, Binding<RatingPrompt?>) -> Void
        var body: some View {
            TitleDetailPage(backdrop: nil, genres: [], certification: nil, synopsis: nil, spoilerItem: item) {
                Text(verbatim: item.name)
            } actions: {
                DetailReviewsButton(item: item, hasFullDetail: true, afterPlayback: $prompt)
            } metadata: {
                EmptyView()
            } sections: {
                EmptyView()
            }
            .onChange(of: scheme, initial: true) { _, value in observe(value) }
            .onAppear { onLaunch(episodeRating, $prompt) }
        }
    }

    @Test func reviewMenuAndDeletionRespectAuthorshipAndRevision() async throws {
        #expect(ReviewCardAccess.resolve(isAuthor: true, isAdministrator: false, canModerate: false) == .author)
        #expect(ReviewCardAccess.resolve(isAuthor: true, isAdministrator: true, canModerate: true) == .author)
        #expect(ReviewCardAccess.resolve(isAuthor: false, isAdministrator: false, canModerate: true) == .readOnly)
        #expect(ReviewCardAccess.resolve(isAuthor: false, isAdministrator: true, canModerate: true) == .moderator)
        #expect(ReviewCardAccess.resolve(isAuthor: false, isAdministrator: true, canModerate: false) == .readOnly)
        let id = "00112233445566778899aabbccddeeff"
        let author = "ffeeddccbbaa99887766554433221100"
        let base = "/jellyfin/Mediaflow/v1"
        let target = base + "/reviews/items/" + id
        let row = #"{"userId":"FFEEDDCC-BBAA-9988-7766-554433221100","userName":"Other","rating":3,"revision":"abc"}"#
        let other = try JSONDecoder().decode(JellyfinEnhancedReview.self, from: Data(row.utf8))
        let transport = StubHTTPClient([], repliesByPath: [
            base + "/capabilities": #"{"apiVersion":1,"features":["reviews"]}"#,
            target + "/authors/" + author: success
        ])
        let service = makeService(transport)
        let item = try JSONDecoder().decode(JellyfinItem.self, from: Data(
            "{\"Id\":\"\(id)\",\"Name\":\"Fixture\",\"Type\":\"Series\"}".utf8))
        let key = try #require(JellyfinEnhancedReviewKey(item))
        let draft = JellyfinEnhancedReviewDraft(review: other)
        await #expect(throws: APIError.self) { try await service.write(nil, replacing: other, for: key) }
        await #expect(throws: APIError.self) { try await service.write(draft, replacing: other, for: key, moderating: true) }
        #expect(transport.requests.isEmpty)
        _ = try await service.write(nil, replacing: other, for: key, moderating: true)
        let request = try #require(transport.requests.first)
        #expect(request.httpMethod == "DELETE")
        #expect(request.url?.path == target + "/authors/" + author)
        #expect(request.url?.query == "expectedRevision=abc")
        #expect(transport.requests.count == 1)
    }

    @Test func staleActivityCannotTargetAnotherAuthorOrANewerVersion() throws {
        func activity(_ extra: String) throws -> JellyfinEnhancedActivityReview {
            let json = """
            {"ActivityType":"Reviewed","UserId":"\(viewer)","UserName":"Fixture","Content":"Fixture text",
             "Rating":4,"Timestamp":1764504000123,"Item":{"Id":"movie","Name":"Title","Type":"Movie"}\(extra)}
            """
            return try JSONDecoder().decode(JellyfinEnhancedActivityReview.self, from: Data(json.utf8))
        }
        let oldCache = try activity("")
        #expect(try oldCache.matches(displayedReview(author: viewer, stars: "4")))
        #expect(try !oldCache.matches(displayedReview(author: viewer, stars: "3.5")))
        #expect(try !oldCache.matches(displayedReview(author: "someone-else", stars: "4")))
        let versioned = try activity(#","revision":"current""#)
        let data = try JSONEncoder().encode(versioned)
        let restored = try JSONDecoder().decode(JellyfinEnhancedActivityReview.self, from: data)
        #expect(restored.revision == "current")
        #expect(try !restored.matches(displayedReview(author: viewer, stars: "4")))
    }

    @Test func moderationUpdatesTheFeedWithoutClearingTheAdminsOwnImportedScore() async throws {
        let id = "112233445566778899aabbccddeeff00"
        let otherID = "ffeeddccbbaa99887766554433221100"
        let base = "/jellyfin/Mediaflow/v1"
        let own = #"{"userId":"00112233445566778899aabbccddeeff","userName":"Admin","content":"Text","rating":4.5,"revision":"mine","source":"jellyfinEnhanced"}"#
        let other = #"{"userId":"ffeeddccbbaa99887766554433221100","userName":"Other","rating":3,"revision":"theirs"}"#
        let transport = StubHTTPClient([
            "{\"reviews\":[\(other),\(own)]}", success, "{\"reviews\":[\(own)]}"
        ], repliesByPath: [base + "/capabilities": #"{"apiVersion":1,"features":["reviews"]}"#])
        let client = makeClient(transport)
        let state = AppState()
        let server = JellyfinServer(id: UUID().uuidString, name: "Fixture", url: try #require(client.baseURL))
        let profile = ProfileKey(serverID: server.id, userID: viewer)
        let identity = CacheIdentity(serverID: server.id, userID: viewer)
        defer { FilterCache.shared.evict(identity: identity) }
        state.activeServer = server
        let session = ServerSessionRegistry(activeClient: client, httpClient: transport).active
        session.updateActive(server: server, userID: viewer)
        let item = try JSONDecoder().decode(JellyfinItem.self, from: Data(
            "{\"Id\":\"\(id)\",\"Type\":\"Movie\",\"Name\":\"Fixture\"}".utf8))
        let key = try #require(JellyfinEnhancedReviewKey(item))
        let model = DetailReviewsModel(key: key, session: session, profile: profile, appState: state)
        func user(admin: Bool) throws -> JellyfinUser {
            let json = """
            {"Id":"\(viewer)","Name":"Viewer","ServerId":"\(server.id)","Policy":{"IsAdministrator":\(admin)}}
            """
            return try JSONDecoder().decode(JellyfinUser.self, from: Data(json.utf8))
        }
        state.activeUser = try user(admin: false)
        await model.refresh()
        let target = try #require(model.visibleReviews.first(where: { $0.isBy(otherID) }))
        let delete = ReviewActions.Deletion(model: model, item: item, review: target)
        let actions = ReviewActions()
        await actions.delete(delete, appState: state)
        #expect(transport.requests.count == 1)
        state.activeUser = try user(admin: true)
        FilterCache.shared.setReviewRatings(.init(fetchedAt: .now, ratings: [
            JellyfinEnhancedPersonalRating(item: item, key: key, score: 9)
        ]), identity: identity)
        FilterCache.shared.setActivityReviews(.init(reviews: [], fetchedAt: .now), identity: identity)
        FilterCache.shared.flush()
        #expect(session.cachedActivityReviews(for: profile) != nil)
        await actions.delete(delete, appState: state)
        #expect(actions.error == nil)
        #expect(transport.requests.map(\.httpMethod) == ["GET", "DELETE", "GET"])
        #expect(model.visibleReviews.count == 1 && model.ownReview?.score == 9)
        #expect(session.cachedReviewRatings(for: profile)?.ratings?.first?.score == 9)
        #expect(session.cachedActivityReviews(for: profile) == nil)
    }

    @Test func nativeSpoilerFlagTravelsInWritesAndCachedActivity() async throws {
        let id = "00112233445566778899aabbccddeeff"
        let base = "/jellyfin/Mediaflow/v1"
        let row = #"{"userId":"00112233445566778899aabbccddeeff","userName":"Fixture","content":"Ending","revision":"marked","isSpoiler":true}"#
        let activity = """
        {"Items":[{"ActivityType":"Reviewed","UserId":"\(viewer)","UserName":"Fixture","Content":"Ending",
          "Timestamp":1764504000123,"Item":{"Id":"\(id)","Name":"Fixture","Type":"Movie"},"IsSpoiler":true}]}
        """
        let transport = StubHTTPClient([], repliesByPath: [
            base + "/capabilities": #"{"apiVersion":1,"features":["reviews","reviewSpoilers"]}"#,
            base + "/reviews/items/" + id: "{\"reviews\":[\(row)],\"success\":true}",
            base + "/reviews/activity": activity
        ])
        let service = makeService(transport)
        let item = try JSONDecoder().decode(JellyfinItem.self, from: Data(
            "{\"Id\":\"\(id)\",\"Name\":\"Fixture\",\"Type\":\"Movie\"}".utf8))
        let key = try #require(JellyfinEnhancedReviewKey(item))
        let snapshot = try #require(try await service.availableReviews(for: key))
        #expect(snapshot.supportsSpoilers)
        let own = try #require(service.ownReview(in: snapshot.reviews))
        var draft = JellyfinEnhancedReviewDraft(review: own)
        #expect(draft.marksSpoiler)
        _ = try await service.write(draft, replacing: own, for: key)
        let markedWrite = try #require(transport.requests.last)
        #expect(try jsonBody(markedWrite)["isSpoiler"] as? Bool == true)
        draft.isSpoiler = false
        _ = try await service.write(draft, replacing: own, for: key)
        let clearedWrite = try #require(transport.requests.last)
        #expect(try jsonBody(clearedWrite)["isSpoiler"] as? Bool == false)

        let feed = try #require(try await service.activityReviews())
        let reopened = try JSONDecoder().decode([JellyfinEnhancedActivityReview].self, from: JSONEncoder().encode(feed))
        #expect(reopened.first?.isSpoiler == true)
    }

    @Test func anUnupgradedServerNeverReceivesMarkedTextAsAnOrdinaryReview() async throws {
        let base = "/jellyfin/Mediaflow/v1"
        let nativeOld = StubHTTPClient([], repliesByPath: [
            base + "/capabilities": #"{"apiVersion":1,"features":["reviews"]}"#
        ])
        let legacy = StubHTTPClient([])
        let target = try #require(try key("Movie"))
        var draft = JellyfinEnhancedReviewDraft(review: nil)
        draft.text = "Ending"
        draft.isSpoiler = true
        for transport in [nativeOld, legacy] {
            let result = try await makeService(transport).write(draft, replacing: nil, for: target)
            guard case .spoilersUnavailable = result else {
                Issue.record("Publishing a marked review requires server support")
                continue
            }
            #expect(transport.requests.isEmpty)
        }
        draft.text = " \n "
        draft.score = 7
        #expect(draft.canSave)
        #expect(!draft.marksSpoiler)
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
