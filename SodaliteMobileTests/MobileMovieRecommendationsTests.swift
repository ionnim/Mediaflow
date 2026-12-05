import Foundation
import Testing
@testable import Mediaflow
@testable import MediaflowAI

@MainActor
struct MobileMovieRecommendationsTests {
    @Test func bonsaiRowsPreserveShortlistNumbersPrimaryGenreAndPlotClues() {
        let movie = AssistantMovie(title: "Signal | Echo", overview: "Герой ищет убежище. Затем исследует старую станцию.",
                                   genres: ["Science Fiction", "Drama"], actors: ["First Actor", "Ирина Петрова"])
        let next = AssistantMovie(title: "River", overview: "A detective searches the flooded valley.", genres: ["Crime"])
        let input = AssistantRankingInput(evidence: [], candidates: [movie, next], preferredActors: ["ирина петрова"])

        let compact = input.compactCandidateRows(limit: 2, titleLimit: 42, plotLimit: 19, includeSecondaryGenre: false)
        #expect(compact.first == "1. Signal ¦ Echo | Science Fiction | Герой ищет убежище. | Ирина Петрова")
        #expect(compact.last?.hasPrefix("2. River | Crime | A detective") == true)
        let detailed = input.compactCandidateRows(limit: 1, titleLimit: 64, plotLimit: 100, includeSecondaryGenre: true)
        #expect(detailed == ["1. Signal ¦ Echo | Science Fiction, Drama | Герой ищет убежище. Затем исследует старую станцию. | Ирина Петрова"])
    }

    @Test func metadataUsesFavoritesRatingsAndGenresAcrossLanguages() {
        let history: [MobileMovieRecommendations.Signal] = [
            .init(item: movie("favorite", genre: "Научная фантастика"), watchRank: 0, isFavorite: true, rating: 9),
            .init(item: movie("low-rated", genre: "Криминал"), watchRank: 1, isFavorite: false, rating: 2),
        ]
        let candidates = [movie("crime", genre: "Crime"), movie("drama", genre: "Drama"),
                          movie("space", genre: "Sci-Fi")]
        let weights = MobileMovieRecommendations.genreWeights(for: history)
        let result = MobileMovieRecommendations.rankedMovies(candidates, weights: weights, watched: [])
        #expect(result.map(\.id) == ["space", "drama", "crime"])
    }

    @Test func excludesWatchedResumableVirtualAndDuplicateMovies() throws {
        let watched = try movieWithProviderIDs("watched", played: true, providerIDs: ["Imdb": "tt001"])
        let watchedCopy = try movieWithProviderIDs("watched-copy", providerIDs: ["Tmdb": "111", "Imdb": "tt001"])
        let fresh = try movieWithProviderIDs("fresh", providerIDs: ["Tmdb": "222", "Imdb": "tt002"])
        let freshCopy = try movieWithProviderIDs("fresh-copy", providerIDs: ["Imdb": "tt002"])
        var virtual = movie("virtual")
        virtual.locationType = "Virtual"
        let series = JellyfinItem(seriesStub: "series", name: "Series")

        let result = MobileMovieRecommendations.rankedMovies(
            [watched, watchedCopy, movie("resumable", position: 100), virtual, fresh, freshCopy, series],
            weights: [:], watched: [watched]
        )
        #expect(result.map(\.id) == ["fresh"])
    }

    @Test func onlyAcceptsNumberedCandidatesAndOtherwiseKeepsMetadataOrder() {
        let candidates = [movie("first"), movie("second"), movie("third")]
        #expect(MobileMovieRecommendations.prioritize(3, in: candidates).map(\.id) == ["third", "first", "second"])
        for invalid: Int? in [nil, 0, Int.min, 4] {
            #expect(MobileMovieRecommendations.prioritize(invalid, in: candidates).map(\.id) == candidates.map(\.id))
        }
    }

    @Test func jellyfinSuggestionsContributeOnlyEligibleMovies() throws {
        let watched = try movieWithProviderIDs("old", played: true, providerIDs: ["Imdb": "tt111"])
        let duplicate = try movieWithProviderIDs("recommended-copy", providerIDs: ["Imdb": "tt111"])
        let eligible = movie("recommended")
        let result = MobileMovieRecommendations.rankedMovies(
            [movie("new"), movie("started", position: 100), duplicate, eligible], weights: [:], watched: [watched],
            suggestedIDs: ["recommended", "recommended-copy", "started"]
        )
        #expect(result.map(\.id) == ["recommended", "new"])
    }

    @Test func currentReactionsOverrideAnItemsHistoryAndExcludeRejectedCopies() throws {
        let animation = try movieWithProviderIDs("rejected", providerIDs: ["Imdb": "tt987"], genre: "Animation")
        let copy = try movieWithProviderIDs("rejected-copy", providerIDs: ["Imdb": "tt987"])
        let liked = movie("liked", genre: "Drama")
        let reactions: [MobileMovieRecommendations.Feedback] = [
            .init(item: animation, reaction: .dislike), .init(item: liked, reaction: .like),
        ]
        let history: [MobileMovieRecommendations.Signal] = [
            .init(item: animation, watchRank: 0, isFavorite: true, rating: 10),
        ]

        let signals = MobileMovieRecommendations.applying(reactions, to: history)
        let weights = MobileMovieRecommendations.genreWeights(for: signals)
        let result = MobileMovieRecommendations.rankedMovies(
            [animation, copy, movie("other-cartoon", genre: "Animation"), movie("new-drama")],
            weights: weights, watched: [], disliked: [animation]
        )

        #expect(signals.count == 2)
        #expect(signals.first?.rating == 10)
        #expect(signals.first?.reaction == .dislike)
        #expect((weights["Animation"] ?? 0) < 0)
        #expect((weights["Drama"] ?? 0) > 0)
        #expect(result.map(\.id) == ["new-drama", "other-cartoon"])
    }

    @Test func returnsExactlyOneModelSelection() {
        let candidates = (1...12).map { movie("film-\($0)") }
        let evidence = [MobileMovieRecommendations.Signal(item: movie("rated"), watchRank: 1,
                                                          isFavorite: true, rating: 9, reaction: .like)]
        let input = MobileMovieRecommendations.ModelInput(candidates: candidates.count, evidence: evidence)
        let batch = MobileMovieRecommendations.Batch(candidates: candidates, jellyfinIDs: ["film-12", "filtered"],
            model: .init(provider: .local(.embedding), outcome: .selected(12), input: input), elapsed: .milliseconds(500))

        #expect(batch.candidateCount == 12)
        #expect(batch.jellyfinCandidateCount == 1)
        #expect(batch.items.count == 1)
        #expect(batch.items.first?.id == "film-12")
        #expect(batch.modelUsed(forCardAt: 0) == .local(.embedding))
        #expect(batch.modelUsed(forCardAt: 1) == nil)
        #expect(batch.modelUsed(forCardAt: 8) == nil)
        #expect(batch.model.input?.candidates == 12)
        #expect(batch.model.input?.history == 1)
        #expect(batch.model.input?.watched == 1)
        #expect(batch.model.input?.favorites == 1)
        #expect(batch.model.input?.rated == 1)
        #expect(batch.model.input?.reactions == 1)
    }

    @Test func reportsMissingWeightsWithNoModelInputAndKeepsMetadataOrder() async {
        let candidates = [movie("first"), movie("second")]
        let report = await MobileMovieRecommendations.choose(engine: .local(.qwen, nil), candidates: candidates, signals: [])
        let batch = MobileMovieRecommendations.Batch(candidates: candidates, jellyfinIDs: [], model: report, elapsed: .zero)
        guard case .fallback(.missingWeights) = report.outcome else {
            Issue.record("Expected the metadata fallback for missing weights")
            return
        }
        #expect(report.input == nil)
        #expect(batch.items.map(\.id) == ["first"])
        #expect(batch.modelUsed(forCardAt: 0) == nil)
    }

    @Test func poolUsesThreeGenresAndKeepsOnlyTheHundredHighestRatedWhenOversized() throws {
        let signals: [MobileMovieRecommendations.Signal] = ["Crime", "Drama", "Sci-Fi", "Animation"].enumerated().map {
            .init(item: movie("seen-\($0.offset)", genre: $0.element), watchRank: $0.offset,
                  isFavorite: false, rating: 10 - Double($0.offset))
        }
        let ranked = try (1...301).map { number in
            try ratedMovie("available-\(number)", genres: ["Crime"], rating: Double(number) / 40)
        }
        let unrelated = movie("other-genre", genre: "Animation")
        let larger = MobileMovieRecommendations.candidatePool(ranked + [unrelated], signals: signals, watched: [], feedback: [])
        #expect(larger.genres == ["Crime", "Drama", "Science Fiction"])
        #expect(larger.movies.count == 100)
        #expect(Set(larger.movies.map(\.id)) == Set((202...301).map { "available-\($0)" }))
        let exact = MobileMovieRecommendations.candidatePool(Array(ranked.prefix(300)), signals: signals, watched: [], feedback: [])
        #expect(exact.movies.count == 300)
    }

    @Test func mainGenreHasPriorityAndTheSecondDislikeChangesDirection() throws {
        let signal = MobileMovieRecommendations.Signal(item: movie("loved", genre: "Crime"), watchRank: 0,
                                                        isFavorite: true, rating: 10)
        let lead = try ratedMovie("main-crime", genres: ["Crime", "Drama"], rating: 7)
        let secondary = try ratedMovie("second-crime", genres: ["Drama", "Crime"], rating: 7)
        let result = MobileMovieRecommendations.rankedMovies([secondary, lead], weights: ["Crime": 10], watched: [])
        #expect(result.first?.id == lead.id)

        let first = movie("refused-first", genre: "Crime")
        let second = movie("refused-second", genre: "Crime")
        let single = MobileMovieRecommendations.candidatePool(
            [lead, secondary], signals: [signal], watched: [],
            feedback: [.init(item: first, reaction: .dislike)]
        )
        #expect(single.direction == .adjust)
        #expect(single.movies.contains { $0.id == lead.id })
        let repeated = MobileMovieRecommendations.candidatePool(
            [lead, secondary], signals: [signal], watched: [],
            feedback: [.init(item: second, reaction: .dislike), .init(item: first, reaction: .dislike)]
        )
        #expect(repeated.direction == .change)
        #expect(repeated.movies.map(\.id) == [secondary.id])

        let liked = MobileMovieRecommendations.candidatePool(
            [movie("a-comedy", genre: "Comedy"), lead], signals: [signal], watched: [],
            feedback: [.init(item: first, reaction: .like)]
        )
        #expect(liked.direction == .similar)
        #expect(liked.movies.first?.id == lead.id)
    }

    @Test func groupedSelectionVisitsAllCandidatesAndReturnsOneGlobalPosition() async throws {
        let titles = (1...100).map { AssistantMovie(title: "\($0)") }
        let input = AssistantRankingInput(evidence: [], candidates: titles)
        var visited = Set<String>()
        let choice = try await input.rankInGroups(size: 12) { group in
            visited.formUnion(group.candidates.map(\.title))
            return group.candidates.count
        }
        #expect(visited.count == 100)
        #expect(choice == 100)
    }

    @Test func harrierIndexPersistsAndEmbedsOnlyNewOrChangedMoviesForEachProfile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = RecordingEmbedder()
        let first = ProfileKey(serverID: "server", userID: "viewer")
        let other = ProfileKey(serverID: "server", userID: "other")
        let file = directory.appendingPathComponent("weights")
        let catalogue = [("1", AssistantMovie(title: "First")), ("2", AssistantMovie(title: "Second"))]
        let initial = MobileMovieLibraryIndex(directory: directory, buildVectors: { movies, _ in await recorder.encode(movies) })
        #expect(!(await initial.hasCompleteIndex(for: first)))
        let built = try await initial.vectors(for: first, movies: catalogue, file: file)
        #expect(built.keys.sorted() == ["1", "2"])

        let restored = MobileMovieLibraryIndex(directory: directory, buildVectors: { movies, _ in await recorder.encode(movies) })
        #expect(await restored.hasCompleteIndex(for: first))
        #expect(!(await restored.hasCompleteIndex(for: other)))
        _ = try await restored.vectors(for: first, movies: catalogue, file: file)
        #expect(await recorder.calls == [["First", "Second"]])

        let refreshed = try await restored.vectors(
            for: first, movies: [("2", AssistantMovie(title: "Edited")), ("3", AssistantMovie(title: "New"))], file: file
        )
        #expect(refreshed.keys.sorted() == ["2", "3"])
        _ = try await restored.vectors(for: other, movies: catalogue, file: file)
        #expect(await recorder.calls == [["First", "Second"], ["Edited", "New"], ["First", "Second"]])
    }

    @Test func harrierIndexResumesAnIncompleteBuild() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = RecordingEmbedder()
        let profile = ProfileKey(serverID: "server", userID: "viewer")
        let file = directory.appendingPathComponent("weights")
        let movies = [("1", AssistantMovie(title: "First")), ("2", AssistantMovie(title: "Second"))]
        let initial = MobileMovieLibraryIndex(directory: directory, buildVectors: { movies, _ in
            await recorder.encode(Array(movies.prefix(1)))
        })
        let partial = try await initial.vectors(for: profile, movies: movies, file: file)
        #expect(partial.keys.sorted() == ["1"])
        #expect(!(await initial.hasCompleteIndex(for: profile)))

        let resumed = MobileMovieLibraryIndex(directory: directory, buildVectors: { movies, _ in await recorder.encode(movies) })
        let complete = try await resumed.vectors(for: profile, movies: movies, file: file)
        #expect(complete.keys.sorted() == ["1", "2"])
        #expect(await resumed.hasCompleteIndex(for: profile))
        #expect(await recorder.calls == [["First"], ["Second"]])
    }

    @Test func cataloguePersistsMetadataPerProfileAndSurvivesRemovingHarrier() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = ProfileKey(serverID: "server", userID: "viewer")
        let initial = MobileMovieLibraryIndex(directory: directory)
        let films = [movie("m", genre: "Drama", position: 120)]
        let (downloaded, fromCache) = try await initial.movies(for: profile) { films }
        #expect(!fromCache)
        await initial.removeCachedVectors()

        let restored = MobileMovieLibraryIndex(directory: directory)
        let (cached, reused) = try await restored.movies(for: profile) { throw CancellationError() }
        #expect(reused)
        #expect(cached.id == downloaded.id)
        #expect(cached.movies.first?.genres == ["Drama"])
        #expect(cached.movies.first?.userData?.playbackPositionTicks == 120)
        #expect(await restored.cachedMovies(for: ProfileKey(serverID: "server", userID: "other")) == nil)
        #expect(await restored.cachedMovies(for: ProfileKey(serverID: "other", userID: "viewer")) == nil)
    }

    @Test func expiredCatalogueIsUsableWhileOneRefreshReplacesIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = ProfileKey(serverID: "server", userID: "viewer")
        let cache = MobileMovieLibraryIndex(directory: directory)
        _ = await cache.cacheMovies([movie("old")], for: profile, now: .now.addingTimeInterval(-3_600))
        let releases = AsyncStream<Void>.makeStream()
        defer { releases.continuation.finish() }
        let updated = [movie("updated")]
        let (first, cacheHit) = try await cache.movies(for: profile) {
            for await _ in releases.stream { break }
            return updated
        }
        let (second, _) = try await cache.movies(for: profile) {
            Issue.record("A refresh is already pending for this profile")
            return []
        }
        #expect(cacheHit)
        #expect(first.movies.map(\.id) == ["old"])
        #expect(first.id == second.id)
        releases.continuation.yield(())
        let deadline = ContinuousClock.now + .seconds(2)
        while await cache.cachedMovies(for: profile)?.id == first.id, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await cache.cachedMovies(for: profile)?.movies.map(\.id) == ["updated"])
    }

    @Test func assistantProfilePreparationIsSharedUntilTheLoginChanges() async throws {
        let preparation = MobileAssistantPreparation()
        let profile = ProfileKey(serverID: "server", userID: "viewer")
        let session = MobileAssistantPreparation.Session(profile: profile, token: "first-login")
        var loads = 0
        let load: MobileAssistantPreparation.Loader = {
            loads += 1
            return .init(watched: [movie("watched-\(loads)")], history: [], favoriteActors: [], extraRatings: [], reviewNotes: [],
                         modelProfile: .init(scope: profile.storageScope, evidence: [], actors: [], summary: ""))
        }

        preparation.prepareOnHome(for: session, bonsaiFile: nil, load: load)
        preparation.prepareOnHome(for: session, bonsaiFile: nil, load: load)
        let first = try await preparation.preferences(for: session, load: load).value
        preparation.synchronize(profile: profile)
        preparation.prepareOnHome(for: session, bonsaiFile: nil, load: load)
        let repeated = try await preparation.preferences(for: session, load: load).value
        #expect(first.watched.map(\.id) == ["watched-1"])
        #expect(repeated.watched.map(\.id) == first.watched.map(\.id))
        #expect(loads == 1)

        let newSession = MobileAssistantPreparation.Session(profile: profile, token: "second-login")
        preparation.prepareOnHome(for: newSession, bonsaiFile: nil, load: load)
        let afterLogin = try await preparation.preferences(for: newSession, load: load).value
        #expect(afterLogin.watched.map(\.id) == ["watched-2"])
        #expect(loads == 2)
    }

    @Test func clearingAssistantIndexAndMetadataCancelsAnInFlightCatalogue() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = MobileMovieLibraryIndex(directory: directory, buildVectors: { movies, _ in
            movies.map { _ in Array(repeating: Float(0.1), count: 640) }
        })
        let profile = ProfileKey(serverID: "server", userID: "viewer")
        let catalogue = await cache.cacheMovies([movie("saved")], for: profile)
        _ = try await cache.vectors(for: profile, movies: [("saved", .init(title: "Saved"))],
                                    file: directory.appendingPathComponent("weights"), catalogue: catalogue.id)
        #expect(DependencyContainer.assistantDiskUsage(directory, options: [.skipsSubdirectoryDescendants]) > 0)
        #expect(DependencyContainer.assistantDiskUsage(cache.catalogueDirectory) > 0)

        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        defer { started.continuation.finish(); release.continuation.finish() }
        let other = ProfileKey(serverID: "server", userID: "other")
        let pending = Task {
            try await cache.movies(for: other) {
                started.continuation.yield(())
                for await _ in release.stream { break }
                return []
            }
        }
        for await _ in started.stream { break }
        try await cache.clearCaches()
        release.continuation.yield(())
        await #expect(throws: CancellationError.self) { try await pending.value }
        #expect(await cache.cachedMovies(for: profile) == nil)
        #expect(await cache.cachedMovies(for: other) == nil)
        #expect(await cache.preparedVectors(for: profile, catalogue: catalogue.id) == nil)
        #expect(DependencyContainer.assistantDiskUsage(directory) == 0)
        try await cache.clearCaches()
    }

    private actor RecordingEmbedder {
        private(set) var calls: [[String]] = []

        func encode(_ movies: [AssistantMovie]) -> [[Float]] {
            calls.append(movies.map(\.title))
            return movies.map { _ in Array(repeating: Float(0.1), count: 640) }
        }
    }

    private func ratedMovie(_ id: String, genres: [String], rating: Double) throws -> JellyfinItem {
        let data = try JSONSerialization.data(withJSONObject: [
            "Id": id, "Name": id, "Type": "Movie", "Genres": genres, "CommunityRating": rating,
            "UserData": ["PlaybackPositionTicks": 0, "PlayCount": 0, "IsFavorite": false, "Played": false],
        ])
        return try JSONDecoder().decode(JellyfinItem.self, from: data)
    }

    private func movie(_ id: String, genre: String = "Drama", position: Int64 = 0) -> JellyfinItem {
        var item = JellyfinItem(id: id, name: id, type: .movie, genres: [genre])
        item.userData = UserItemData(playbackPositionTicks: position, playCount: 0, isFavorite: false,
                                     played: false, unplayedItemCount: nil, playedPercentage: nil, lastPlayedDate: nil)
        return item
    }

    private func movieWithProviderIDs(_ id: String, played: Bool = false,
                                      providerIDs: [String: String], genre: String = "Drama") throws -> JellyfinItem {
        let data = try JSONSerialization.data(withJSONObject: [
            "Id": id, "Name": id, "Type": "Movie", "Genres": [genre],
            "UserData": ["Played": played], "ProviderIds": providerIDs,
        ])
        return try JSONDecoder().decode(JellyfinItem.self, from: data)
    }
}
