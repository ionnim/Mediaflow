import Foundation
import Testing
@testable import Mediaflow
@testable import MediaflowAI

@MainActor
struct MobileMovieRecommendationsTests {
    @Test func serverIndexValidatesProfileModelAndCompletePages() throws {
        let profile = ProfileKey(serverID: "server", userID: "viewer")
        let id = String(repeating: "1", count: 32)
        var vector = [Float](repeating: 0, count: 640)
        vector[0] = 1
        let valid = vector.withUnsafeBytes { Data($0) }
        func page(user: String = "viewer", digest: String = AssistantModel.harrier.asset.sha256,
                  data: Data? = nil, rev: String = "a") throws -> MobileAssistantServerIndex.Page {
            let item: [String: Any] = ["Id": id, "Name": "Lantern", "Type": "Movie", "UserData": ["Played": false]]
            let row: [String: Any] = ["item": item, "moods": ["cozy"], "vector": (data ?? valid).base64EncodedString()]
            let obj: [String: Any] = ["rows": [row], "schema": 1, "moodSchema": 2, "serverId": "server",
                                      "userId": user, "revision": rev, "model": "harrier", "sha256": digest,
                                      "dimensions": 640, "normalization": "movie-text-v1/eos-last-causal/l2-f32le"]
            return try JSONDecoder().decode(MobileAssistantServerIndex.Page.self, from: JSONSerialization.data(withJSONObject: obj))
        }
        var snapshot = MobileAssistantServerIndex()
        #expect(throws: APIError.self) { try snapshot.append(page(user: "other"), profile: profile, after: nil) }
        #expect(throws: APIError.self) { try snapshot.append(page(digest: "other"), profile: profile, after: nil) }
        try snapshot.append(page(), profile: profile, after: nil)
        #expect(snapshot.items.map(\.id) == [id])
        #expect(snapshot.moods[id] == [.cozy])
        #expect(snapshot.vectors[id] == vector)
        var repeated = MobileAssistantServerIndex()
        let visible = try page()
        let withoutVector = MobileAssistantServerIndex.Page(schema: 1, moodSchema: 2, dimensions: 640,
            revision: visible.revision, serverId: "server", userId: "viewer", model: visible.model,
            sha256: visible.sha256, normalization: visible.normalization,
            rows: [.init(item: visible.rows[0].item, moods: ["cozy"], vector: nil)], next: nil)
        try repeated.append(withoutVector, profile: profile, after: nil, reusable: [id: valid, "revoked": valid])
        #expect(repeated.vectors.keys.sorted() == [id])
        #expect(throws: APIError.self) { try snapshot.append(page(rev: "b"), profile: profile, after: id) }
        #expect(throws: APIError.self) { try snapshot.append(page(), profile: profile, after: id) }
        var malformed = MobileAssistantServerIndex()
        #expect(throws: APIError.self) { try malformed.append(page(data: Data(count: 2560)), profile: profile, after: nil) }
    }

    #if targetEnvironment(simulator)
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEDIAFLOW_INDEX_BENCH_PORT"] != nil))
    func coldIndexOverLoopbackHTTP() async throws {
        let port = try #require(ProcessInfo.processInfo.environment["MEDIAFLOW_INDEX_BENCH_PORT"].flatMap(UInt16.init))
        let base = try #require(URL(string: "http://127.0.0.1:\(port)"))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let profile = ProfileKey(serverID: "fixture-server", userID: "fixture-viewer")
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        let transport = URLSession(configuration: config)
        defer { transport.finishTasksAndInvalidate() }
        // Model installation is a separate operation and ends before either index clock starts.
        let (temp, response) = try await transport.download(from: base.appendingPathComponent("weights"))
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let file = dir.appendingPathComponent("harrier.gguf")
        try FileManager.default.moveItem(at: temp, to: file)
        func service(_ mode: String) -> JellyfinLibraryService {
            let client = JellyfinClient(httpClient: HTTPClient(session: transport))
            client.baseURL = base.appendingPathComponent(mode)
            client.accessToken = "synthetic-index-fixture"
            return JellyfinLibraryService(client: client)
        }
        let local = service("local")
        let cache = MobileMovieLibraryIndex(directory: dir.appendingPathComponent("empty-cache"))
        let localStart = ContinuousClock.now
        let missing = try await local.assistantIndex(for: local.assistantIndexScope(for: profile), vectors: true)
        #expect(missing == nil)
        let (catalogue, _) = try await cache.movies(for: profile) {
            let query = ItemQuery(includeItemTypes: [.movie], sortBy: "SortName", sortOrder: "Ascending",
                                  limit: 200, startIndex: 0, enableTotalRecordCount: false,
                                  fields: "ProviderIds,Genres,Tags,Overview,People")
            return try await local.getItems(userID: profile.userID, query: query).items
        }
        let docs = catalogue.movies.map { ($0.id, AssistantMovie(title: $0.name, overview: $0.overview,
                                                                  genres: $0.genres ?? [], year: $0.productionYear)) }
        let before = try await cache.vectors(for: profile, movies: docs, file: file, catalogue: catalogue.id, execution: .cpu)
        let localTime = localStart.duration(to: .now)
        let remote = service("plugin")
        let remoteStart = ContinuousClock.now
        let scope = try remote.assistantIndexScope(for: profile)
        let loaded = try #require(try await remote.assistantIndex(for: scope, vectors: true))
        let remoteTime = remoteStart.duration(to: .now)
        #expect(before.count == 24 && loaded.vectors.keys == before.keys)
        for (id, x) in before {
            let y = try #require(loaded.vectors[id])
            #expect(zip(x,y).reduce(0.0) { $0 + Double($1.0)*Double($1.1) } > 0.999)
        }
        let warm = try #require(try await remote.assistantIndex(for: scope, vectors: true, previous: loaded))
        #expect(warm.id == loaded.id && warm.vectors.count == 24)
        print("Mediaflow cold index HTTP local=\(localTime) server=\(remoteTime) docs=\(loaded.vectors.count)")
    }
    #endif

    @Test func measureServerIndexImportAtTwoLibrarySizes() throws {
        let titles = ["Lantern Lake", "Storm Run", "Вечер дома", "La ruta corta"]
        let plots = ["A hopeful village builds a community library.", "Two travelers retrace a mountain route.",
                     "Уютная история о друзьях в деревне.", "Una travesía de suspense."]
        let genres = ["Drama", "Adventure", "Comedy", "Thriller"]
        let profile = ProfileKey(serverID: "server", userID: "viewer")
        var vector = Array(repeating: Float(0), count: 640)
        vector[0] = 1
        let base64 = vector.withUnsafeBytes { Data($0).base64EncodedString() }
        for size in [24, 10_000] {
            var snapshot = MobileAssistantServerIndex()
            var elapsed = Duration.zero
            var baseline = 0, bytes = 0
            var cursor: String?
            for start in stride(from: 0, to: size, by: 128) {
                let rows: [[String: Any]] = (start..<min(start + 128, size)).map { i in
                    let item: [String: Any] = ["Id": String(format: "%032x", i), "Name": titles[i % 4],
                                               "Overview": plots[i % 4], "Genres": [genres[i % 4]], "Type": "Movie",
                                               "UserData": ["Played": false], "ProductionYear": 2024]
                    return ["item": item, "moods": ["uplifting"], "vector": base64]
                }
                let object: [String: Any] = ["schema": 1, "moodSchema": 2, "serverId": "server", "userId": "viewer",
                                             "revision": "bench", "model": "harrier", "dimensions": 640,
                                             "sha256": AssistantModel.harrier.asset.sha256,
                                             "normalization": "movie-text-v1/eos-last-causal/l2-f32le", "rows": rows]
                let data = try JSONSerialization.data(withJSONObject: object)
                let old = try JSONSerialization.data(withJSONObject: ["Items": rows.compactMap { $0["item"] }])
                bytes += data.count
                baseline += old.count
                let t = ContinuousClock.now
                let page = try JSONDecoder().decode(MobileAssistantServerIndex.Page.self, from: data)
                try snapshot.append(page, profile: profile, after: cursor)
                elapsed += t.duration(to: .now)
                cursor = page.rows.last?.item.id
            }
            #expect(snapshot.items.count == size && snapshot.vectors.count == size)
            print("Mediaflow synthetic index size=\(size) metadataBytes=\(baseline) indexBytes=\(bytes) import=\(elapsed)")
        }
    }

    @Test func partialServerIndexComputesOnlyMissingMovieVectors() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = ProfileKey(serverID: "server", userID: "viewer")
        let cache = MobileMovieLibraryIndex(directory: directory, buildVectors: { films, _ in
            #expect(films.map(\.title) == ["Second"])
            return films.map { _ in Array(repeating: Float(0.25), count: 640) }
        })
        let server = Array(repeating: Float(0.5), count: 640)
        let rows = try await cache.vectors(for: profile, movies: [("a", .init(title: "First")), ("b", .init(title: "Second"))],
                                           file: directory, supplied: ["a": server])
        #expect(rows["a"] == server)
        #expect(rows["b"]?.count == 640)
    }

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

    #if DEBUG
    @Test func importedMoodLabelsAreScopedAndAffectMatchingWithoutChangingIndexText() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = ProfileKey(serverID: "server", userID: "viewer")
        let index = MobileMovieLibraryIndex(directory: directory)
        let light = movie("a-light", genre: "Action")
        let heavy = movie("z-heavy", genre: "Action")
        let anchor = movie("prior-card", genre: "Action")
        let catalogue = [light, heavy, anchor]
        _ = await index.cacheMovies(catalogue, for: profile)
        let scopeFile = try #require(FileManager.default.contentsOfDirectory(at: index.catalogueDirectory,
                                                                              includingPropertiesForKeys: nil).first)
        let scope = scopeFile.deletingPathExtension().lastPathComponent
        let importFile = index.catalogueDirectory.appendingPathComponent(scope).appendingPathExtension("moods-v2.json")
        let movies: [String: [String]] = [
            light.id: ["funny", "exciting"], heavy.id: ["dark", "tense"], anchor.id: ["dark"], "ambiguous": []
        ]
        func writeImport(version: Int, scope: String, dataMovies: Any? = nil, to filename: URL? = nil) throws {
            let data = try JSONSerialization.data(withJSONObject: ["version": version, "scope": scope, "movies": dataMovies ?? movies])
            try data.write(to: filename ?? importFile, options: .atomic)
        }
        try writeImport(version: 2, scope: scope)
        let moods = await index.importedMoods(for: profile)
        #expect(moods == [light.id: [.funny, .exciting], heavy.id: [.dark, .tense], anchor.id: [.dark]])
        #expect(await index.importedMoods(for: .init(serverID: "server", userID: "different")).isEmpty)

        let similar = MobileMovieRecommendations.candidatePool(catalogue, signals: [], watched: [anchor],
                                                                 feedback: [.init(item: anchor, reaction: .like)], moods: moods)
        let different = MobileMovieRecommendations.candidatePool(catalogue, signals: [], watched: [anchor],
                                                                   feedback: [.init(item: anchor, reaction: .dislike)], moods: moods)
        #expect(similar.movies.first?.id == heavy.id)
        #expect(different.movies.first?.id == light.id)
        let modelMovie = AssistantMovie(title: heavy.name, moods: moods[heavy.id] ?? [])
        #expect(modelMovie.indexText == AssistantMovie(title: heavy.name).indexText)
        #expect(AssistantRankingInput(evidence: [], candidates: [modelMovie]).prompt().contains("mood: dark, tense"))

        try writeImport(version: 3, scope: scope)
        #expect(await index.importedMoods(for: profile).isEmpty)
        try writeImport(version: 2, scope: "foreign")
        #expect(await index.importedMoods(for: profile).isEmpty)
        let legacyFile = directory.appendingPathComponent(scope).appendingPathExtension("moods.json")
        try writeImport(version: 1, scope: scope, dataMovies: [light.id: "light", "ambiguous": "unknown"], to: legacyFile)
        #expect(await index.importedMoods(for: profile) == [light.id: [.light]])
    }
    #endif

    @Test func detailedViewingRequestAppliesBeforeHistoryGenresAndUsesNegation() throws {
        let full = try movieWithStory("z-full", genre: "Action", plot: "Напарники планируют ограбление казино.")
        let partial = try movieWithStory("a-partial", genre: "Action", plot: "Напарники врываются на борт.")
        let unwanted = try movieWithStory("dark-match", genre: "Drama", plot: "Ограбление закончилось большой трагедией.")
        let history = [MobileMovieRecommendations.Signal(item: unwanted, watchRank: 1, isFavorite: true, rating: 10)]
        let tagSet: MobileMovieRecommendations.MovieMoods = [
            full.id: [.funny, .exciting], partial.id: [.exciting], unwanted.id: [.dark, .sad]
        ]
        let text = "Весёлый боевик с ограблением, без тяжёлой драмы"
        let notesOnly = AssistantViewingRequest(text: text)
        #expect(notesOnly.searchTerms.wantedMoods == [.funny, .exciting])
        #expect(notesOnly.searchTerms.unwantedMoods == [.dark, .sad])
        let withText = MobileMovieRecommendations.candidatePool([partial, unwanted, full], signals: history,
            watched: [], feedback: [], moods: tagSet, viewingRequest: notesOnly)
        #expect(withText.movies.first?.id == full.id)
        #expect(!withText.movies.map(\.id).contains(unwanted.id))

        let chosen = AssistantViewingRequest(moods: [.funny, .exciting], text: text)
        let withBoth = MobileMovieRecommendations.candidatePool([partial, unwanted, full], signals: history,
            watched: [], feedback: [], moods: tagSet, viewingRequest: chosen)
        #expect(withBoth.movies.map(\.id) == [full.id])
        let afterWatching = MobileMovieRecommendations.candidatePool([partial, full], signals: [],
            watched: [full], feedback: [], moods: tagSet, viewingRequest: chosen)
        #expect(afterWatching.movies.map(\.id) == [partial.id])

        let adventure = movie("a-adventure", genre: "Adventure")
        let action = movie("z-action", genre: "Action")
        let withoutLabels = MobileMovieRecommendations.candidatePool([adventure, action], signals: [], watched: [],
            feedback: [], viewingRequest: .init(text: "Хочу боевик"))
        #expect(withoutLabels.movies.first?.id == action.id)

        let candidate = AssistantMovie(title: "Выбор", moods: [.funny, .exciting])
        let base = AssistantRankingInput(evidence: [], candidates: [candidate])
        let request = AssistantRankingInput(evidence: [], candidates: [candidate], viewingRequest: chosen)
        #expect(request.profilePromptVariants == base.profilePromptVariants)
        #expect(request.prompt().contains(text))
        #expect(request.requestPrompt(overviewLimit: 80).contains(text))
    }

    @Test func requestedActorAndCharacterOutrankSelectedMoodAndHistory() throws {
        let decoys = (1...9).map { ("Исполнитель \($0)", "Охранник") }
        let match = try movieWithStory("spy", genre: "Thriller", plot: "Разведчик спасает коллегу.",
                                      credits: decoys + [("Том Круз", "Итан Хант / Другой герой")])
        let sameActor = try movieWithStory("pilot", genre: "Drama", plot: "Бывший пилот возвращается в авиацию.",
                                          credits: [("Том Круз", "Пит Митчелл")])
        let actorOnly = try movieWithStory("comedy", genre: "Comedy", plot: "Друзья уезжают в отпуск.",
                                          credits: [("Том Харди", "Турист"), ("Пенелопа Крус", "Гид")])
        let signals = Array(repeating: MobileMovieRecommendations.Signal(item: actorOnly, watchRank: 0, isFavorite: true, rating: 10), count: 25)
        let catalogue = [sameActor, actorOnly, match]
        let moods: MobileMovieRecommendations.MovieMoods = [match.id: [.tense], actorOnly.id: [.funny], sameActor.id: [.exciting]]

        let actor = AssistantViewingRequest(moods: [.funny], text: "Фильм с Томом Крузом")
        let actorPool = MobileMovieRecommendations.candidatePool(catalogue, signals: signals, watched: [], feedback: [],
                                                                 moods: moods, viewingRequest: actor)
        #expect(Set(actorPool.movies.map(\.id)) == [match.id, sameActor.id])
        #expect(actorPool.requestedCredits[match.id]?.actors == ["Том Круз"])

        let hero = AssistantViewingRequest(moods: [.funny], text: "Фильм, где есть Итан Хант")
        let heroPool = MobileMovieRecommendations.candidatePool(catalogue, signals: signals, watched: [], feedback: [],
                                                                moods: moods, viewingRequest: hero)
        #expect(heroPool.movies.map(\.id) == [match.id])
        #expect(heroPool.requestedCredits[match.id]?.characters == ["Итан Хант"])

        let exclusion = AssistantViewingRequest(text: "Фильм без Тома Круза")
        let allowed = MobileMovieRecommendations.candidatePool(catalogue, signals: [], watched: [], feedback: [], viewingRequest: exclusion)
        #expect(allowed.movies.map(\.id) == [actorOnly.id])
        #expect(AssistantViewingRequest(text: "Иван Петров").searchTerms.creditMention("Ivan Petrov") == .wanted)
        #expect(AssistantViewingRequest(text: "с Жан-Клодом Ван Даммом").searchTerms.creditMention("Жан-Клод Ван Дамм") == .wanted)
        #expect(AssistantViewingRequest(text: "Нео").searchTerms.creditMention("Нео", character: true) == .wanted)
    }

    @Test func plotSearchOutranksLongHistoryAndUsesTheQueryVectorWhenAvailable() throws {
        let historic = try movieWithStory("comedy", genre: "Comedy", plot: "Друзья открывают ресторан.")
        let plotMatch = try movieWithStory("storm", genre: "Thriller", plot: "Курьер попадает в снежную бурю.")
        let paraphrase = try movieWithStory("snow", genre: "Drama", plot: "Разносчик пережидает метель в заброшенной хижине.")
        let history = Array(repeating: MobileMovieRecommendations.Signal(item: historic, watchRank: 0, isFavorite: true, rating: 10), count: 25)
        let moods: MobileMovieRecommendations.MovieMoods = [historic.id: [.funny], plotMatch.id: [.tense]]
        let request = AssistantViewingRequest(moods: [.funny], text: "Фильм, где курьер попал в снежную бурю")
        let byWords = MobileMovieRecommendations.candidatePool([historic, plotMatch], signals: history, watched: [], feedback: [],
                                                               moods: moods, viewingRequest: request)
        #expect(byWords.movies.map(\.id) == [plotMatch.id])
        let byMeaning = MobileMovieRecommendations.candidatePool([historic, paraphrase], signals: history, watched: [], feedback: [],
            vectors: [historic.id: [0, 1], paraphrase.id: [1, 0]], moods: moods, viewingRequest: request, queryVector: [1, 0])
        #expect(byMeaning.movies.first?.id == paraphrase.id)
    }

    @Test func compactPromptKeepsNamedCreditsAndRelevantPlotDetails() {
        let story = "Много лет никто не покидал посёлок на окраине большой долины. Курьер попадает в снежную бурю."
        let matching = AssistantMovie(title: "Письма", overview: story,
                                      requestedCredits: .init(actors: ["Иван Петров"], characters: ["Нео"]))
        let plain = AssistantMovie(title: "Письма", overview: story)
        let request = AssistantViewingRequest(text: "Нео, Иван Петров, курьер в снежной буре")
        let input = AssistantRankingInput(evidence: [], candidates: [matching], direction: .similar, viewingRequest: request)
        let rows = input.compactCandidateRows(limit: 1, titleLimit: 60, plotLimit: 40, includeSecondaryGenre: true)
        #expect(matching.indexText == plain.indexText)
        #expect(rows.first?.contains("Курьер попадает в снежную бурю") == true)
        #expect(rows.first?.contains("requested actors: Иван Петров | requested characters: Нео") == true)
        #expect(input.requestPrompt(overviewLimit: 80).contains("Explicit viewing request (highest priority)"))
        #expect(input.prompt().contains("requested characters: Нео"))
    }

    @Test func sharedPromptUsesTheSameProfileAndKeepsCandidateIDsWhenTheBudgetShrinks() async throws {
        let history = AssistantEvidence(movie: .init(title: "Граница мира", favorite: true), watched: true,
                                        rating: 9, weight: 5)
        let reaction = AssistantEvidence(movie: .init(title: "Последняя станция"), watched: false, rating: nil,
                                          weight: 6, reaction: .like)
        let match = AssistantEvidence(movie: .init(title: "Город под водой"), watched: false, rating: nil,
                                       weight: 4, confirmedMatch: true)
        let profile = AssistantRankingInput.Profile(scope: "server:user", evidence: [history], actors: [], summary: "")
        let movies = (1...50).map {
            AssistantMovie(title: "Film \($0)", overview: "Герой ищет убежище в заброшенной шахте.", genres: ["Drama", "Mystery"])
        }
        let input = AssistantRankingInput(evidence: [history, reaction, match], candidates: movies,
                                          extraRatings: ["Другой фильм: 8/10"], reviewNotes: ["Хороший сюжет"],
                                          direction: .similar, profile: profile)
        let wide = try #require(await input.recommendationPrompt(contextBudget: 8_000) { $0.split(whereSeparator: \.isWhitespace).count })
        #expect(wide.candidates == AssistantRecommendationLimits.candidates)
        #expect(wide.text.contains("36. Film 36 | Drama, Mystery | Герой ищет убежище"))
        #expect(!wide.text.contains("37. Film 37"))
        #expect(wide.text.contains("Граница мира | 9.0/10 | favorite"))
        #expect(wide.text.contains("Другой фильм: 8/10"))
        #expect(wide.text.contains("Хороший сюжет"))
        #expect(wide.text.contains("Последняя станция | like"))
        #expect(wide.text.contains("Recommendations the viewer marked worth watching:\nГород под водой"))

        let budget = wide.tokens - 100
        let narrow = try #require(await input.recommendationPrompt(contextBudget: budget) { $0.split(whereSeparator: \.isWhitespace).count })
        #expect(narrow.tokens <= budget)
        #expect((2..<wide.candidates).contains(narrow.candidates))
        #expect(narrow.text.contains("\(narrow.candidates). Film \(narrow.candidates) |"))
        #expect(!narrow.text.contains("\(narrow.candidates + 1). Film \(narrow.candidates + 1) |"))
    }

    @Test func savedMatchesImproveTasteSignalsWithoutBreakingDislikePriority() {
        let match = movie("good film", genre: "Sci-Fi")
        let movies = [movie("action", genre: "Action"), movie("space", genre: "Sci-Fi")]
        let saved = MobileMovieRecommendations.applying([], to: [], savedMatches: [match, match])
        #expect(saved.count == 1)
        #expect(saved.first?.matchWeight == 4)
        let pool = MobileMovieRecommendations.candidatePool(movies, signals: saved, watched: [], feedback: [])
        #expect(pool.movies.map(\.id) == ["space"])
        #expect(pool.direction == .usual)

        let feedback = [MobileMovieRecommendations.Feedback(item: match, reaction: .dislike)]
        let rejected = MobileMovieRecommendations.applying(feedback, to: [], savedMatches: [match])
        #expect(rejected.first?.matchWeight == 0)
        #expect(rejected.first?.weight == -12)
    }

    @Test func readsLegacySavedMatchesOnlyForTheirJellyfinProfile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = ProfileKey(serverID: "server", userID: "viewer")
        let otherUser = ProfileKey(serverID: "server", userID: "other")
        let otherServer = ProfileKey(serverID: "other", userID: "viewer")
        let cache = MobileMovieLibraryIndex(directory: directory)
        _ = await cache.cacheMovies([], for: profile)
        let files = try FileManager.default.contentsOfDirectory(at: cache.catalogueDirectory, includingPropertiesForKeys: nil)
        let scopedFile = try #require(files.first).lastPathComponent
        try FileManager.default.createDirectory(at: cache.matchesDirectory, withIntermediateDirectories: true)
        let legacyRecords = [["itemID": "film", "source": "metadata"], ["itemID": "film", "source": "bonsai"]]
        try PropertyListEncoder().encode(legacyRecords).write(to: cache.matchesDirectory.appendingPathComponent(scopedFile))
        let matches: [MobileMovieRecommendations.SavedMatch] = [
            .init(itemID: "film", source: "metadata"), .init(itemID: "film", source: "bonsai"),
        ]

        let reopened = MobileMovieLibraryIndex(directory: directory)
        #expect(await reopened.savedMatches(for: profile) == matches)
        #expect(await reopened.savedMatches(for: otherUser).isEmpty)
        #expect(await reopened.savedMatches(for: otherServer).isEmpty)
        await reopened.removeCachedVectors()
        #expect(await reopened.savedMatches(for: profile) == matches)
        try await reopened.clearCaches()
        #expect(await reopened.savedMatches(for: profile).isEmpty)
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

        preparation.prepareOnHome(for: session, rankingModel: nil, load: load)
        preparation.prepareOnHome(for: session, rankingModel: nil, load: load)
        let first = try await preparation.preferences(for: session, load: load).value
        preparation.synchronize(profile: profile)
        preparation.prepareOnHome(for: session, rankingModel: nil, load: load)
        let repeated = try await preparation.preferences(for: session, load: load).value
        #expect(first.watched.map(\.id) == ["watched-1"])
        #expect(repeated.watched.map(\.id) == first.watched.map(\.id))
        #expect(loads == 1)

        let newSession = MobileAssistantPreparation.Session(profile: profile, token: "second-login")
        preparation.prepareOnHome(for: newSession, rankingModel: nil, load: load)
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

    private func movieWithStory(_ id: String, genre: String, plot: String,
                                credits: [(String, String)] = []) throws -> JellyfinItem {
        let data = try JSONSerialization.data(withJSONObject: [
            "Id": id, "Name": id, "Type": "Movie", "Genres": [genre], "Overview": plot,
            "People": credits.enumerated().map { ["Id": "cast-\($0.offset)", "Name": $0.element.0,
                                                   "Role": $0.element.1, "Type": "Actor"] },
            "UserData": ["Played": false],
        ])
        return try JSONDecoder().decode(JellyfinItem.self, from: data)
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
