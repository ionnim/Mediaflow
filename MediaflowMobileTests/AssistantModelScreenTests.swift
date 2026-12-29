import MediaflowAI
import SwiftUI
import UIKit
import XCTest
@testable import Mediaflow

nonisolated final class AssistantModelScreenTests: XCTestCase {
    @MainActor
    func testModelDownloadLiveActivityOnDevice() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires a physical device for the system Live Activity.")
        #else
        let marker = URL.cachesDirectory.appendingPathComponent("AssistantDownloadActivity.request")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: marker.path), "Requires an explicit device activity request.")
        defer { try? FileManager.default.removeItem(at: marker) }
        var state = AssistantModelStore.Status.downloading(.init())
        var displays: [DownloadLiveActivity.Display] = []
        var ended = false
        let activity = DownloadLiveActivity(identifier: AssistantModelStore.downloadActivityIdentifier, display: {
            let display = AssistantModelStore.activityDisplay(for: [.bonsai: state], expectedBytes: { _ in 1_000 })
            if let display { displays.append(display) }
            return display
        }, didStop: { XCTFail("The system ended the activity before the test finished") }, didEnd: { ended = true })
        func wait(until condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(8)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertTrue(condition())
        }

        activity.begin()
        try await wait { displays.count > 1 }
        state = .downloading(.init(receivedBytes: 420, bytesPerSecond: 80, sampledAt: .now))
        try await wait { displays.last?.completed == 420 }
        state = .verifying
        try await wait { displays.last?.completed == 990 && displays.last?.completion == nil }
        state = .installed
        try await wait { ended }
        XCTAssertEqual(displays.last?.completion, .success)
        print("Model download system activity presented progress, validation and completion")
        #endif
    }

    @MainActor
    func testBonsaiRestoresProfileOnDevice() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires a physical device.")
        #else
        let caches = URL.cachesDirectory
        let request = caches.appendingPathComponent("AssistantProfileCache.request")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: request.path), "Requires an explicit device benchmark request.")
        defer { try? FileManager.default.removeItem(at: request) }
        let wasIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = wasIdleTimerDisabled }
        let installed = try XCTUnwrap(AssistantModelStore.shared.installedURL(for: .bonsai))
        let file = caches.appendingPathComponent("AssistantProfileTest-\(UUID().uuidString).gguf")
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: installed)
        defer { try? FileManager.default.removeItem(at: file) }
        let profileFiles = AssistantInference.cacheDirectory.appendingPathComponent(file.lastPathComponent)
        defer { try? FileManager.default.removeItem(at: profileFiles) }

        let history = (1...25).map { number in
            AssistantEvidence(movie: .init(title: "Космическая станция \(number)",
                                           overview: "Инженер восстанавливает станцию после аварии, чтобы вернуться к семье.",
                                           genres: ["Science Fiction", "Drama"]), watched: true, rating: 10, weight: 5)
        }
        let favorites = (1...40).map { number in
            AssistantEvidence(movie: .init(title: "Избранный фильм номер \(number)", favorite: true),
                              watched: false, rating: 9, weight: 5)
        }
        let evidence = history + favorites
        let profile = AssistantRankingInput.Profile(scope: "fixture:viewer", evidence: evidence, actors: [], summary: "")
        var movies = (1...100).map { number in
            AssistantMovie(title: "Городской конкурс номер \(number)",
                           overview: "Участники конкурса пирогов спорят о рецептах на городском празднике, пока зрители обсуждают семейные истории и вспоминают прошлое.",
                           genres: ["Comedy", "Family"], actors: ["Александр Петров", "Владимир Васильев", "Анастасия Иванова"])
        }
        movies[23] = .init(title: "Последняя орбита",
                           overview: "После поломки космической станции инженер остаётся один и ищет путь к семье.",
                           genres: ["Science Fiction", "Drama"])
        let input = AssistantRankingInput(evidence: evidence, candidates: movies, preferredGenres: ["Science Fiction"], profile: profile)
        let inference = AssistantInference()
        let start = ContinuousClock.now
        try await inference.prepareRankingProfile(input, model: .bonsai, file: file)
        let files = try FileManager.default.subpathsOfDirectory(atPath: profileFiles.path)
        XCTAssertEqual(files.filter { $0.hasSuffix(".state") }.count, 1)
        print("Bonsai profile prepared before ranking in \(start.duration(to: .now))")

        let candidates = movies.enumerated().map { index, movie in
            JellyfinItem(id: "candidate-\(index + 1)", name: movie.title, type: .movie,
                         overview: movie.overview, genres: movie.genres)
        }
        let signals = evidence.enumerated().map { index, evidence in
            let movie = evidence.movie
            let item = JellyfinItem(id: "history-\(index)", name: movie.title, type: .movie,
                                   overview: movie.overview, genres: movie.genres)
            return MobileMovieRecommendations.Signal(item: item, watchRank: evidence.watched ? index : nil,
                                                      isFavorite: movie.favorite, rating: evidence.rating)
        }
        let warm = AssistantRunMetrics()
        let report = await MobileMovieRecommendations.choose(engine: .local(.bonsai, file), candidates: candidates, signals: signals,
                                                             genres: ["Science Fiction"], cachedProfile: profile, metrics: warm)
        warm.finish()
        let selected = try XCTUnwrap(report.selection)
        let first = MobileMovieRecommendations.prioritize(selected, in: candidates).first
        XCTAssertEqual(first?.id, "candidate-\(selected)")
        XCTAssertTrue((1...36).contains(selected))
        XCTAssertEqual(report.input?.candidates, 36)
        XCTAssertEqual(warm.snapshot.contextTokens, 24_576)
        XCTAssertEqual(warm.snapshot.passes, 1)
        XCTAssertGreaterThan(warm.snapshot.reusedProfileTokens, 0)
        XCTAssertLessThanOrEqual(warm.snapshot.inputTokens - warm.snapshot.reusedProfileTokens, 3_000)
        XCTAssertNil(warm.snapshot.milliseconds[.profilePrefill])
        print(line("Bonsai profile restored choice=\(selected)", warm.snapshot))
        await inference.removeCache(for: file)
        #endif
    }

    @MainActor
    func testInstalledRankersUseOnePassOnDevice() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires a physical device.")
        #else
        let caches = URL.cachesDirectory
        let marker = caches.appendingPathComponent("AssistantComparison.request")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: marker.path), "Requires an explicit device benchmark request.")
        defer { try? FileManager.default.removeItem(at: marker) }
        let idleTimerWasDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = idleTimerWasDisabled }

        let scenario = BonsaiPromptFixtures.scenarios[0]
        let models = AssistantModel.recommendationModels.filter { AssistantModelStore.shared.installedURL(for: $0) != nil }
        try XCTSkipUnless(!models.isEmpty, "Requires downloaded ranking models.")
        let inference = AssistantInference.shared
        for model in models {
            let installed = try XCTUnwrap(AssistantModelStore.shared.installedURL(for: model))
            let file = caches.appendingPathComponent("AssistantComparison-\(UUID().uuidString).\(installed.pathExtension)")
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: installed)
            defer { try? FileManager.default.removeItem(at: file) }
            let cache = AssistantInference.cacheDirectory.appendingPathComponent(file.lastPathComponent)
            defer { try? FileManager.default.removeItem(at: cache) }
            do {
                if model.supportsProfileCache {
                    try await inference.prepareRankingProfile(scenario.input, model: model, file: file)
                }
                let metrics = AssistantRunMetrics()
                let sampler = sample(metrics)
                defer { sampler.cancel() }
                let selection = try await inference.rank(scenario.input, model: model, file: file, metrics: metrics, packing: .detailed)
                metrics.finish()
                let run = metrics.snapshot
                let matched = selection.map { scenario.acceptable.contains($0) } ?? false
                print(line("Shared prompt \(model.rawValue) choice=\(selection ?? 0) fixtureMatch=\(matched)", run))
                XCTAssertEqual(run.passes, 1, model.rawValue)
                XCTAssertGreaterThan(run.candidates, 1, model.rawValue)
                XCTAssertLessThanOrEqual(run.candidates, AssistantRecommendationLimits.candidates, model.rawValue)
                let choice = try XCTUnwrap(selection, model.rawValue)
                XCTAssertTrue((1...scenario.input.candidates.count).prefix(run.candidates).contains(choice), model.rawValue)
                if model.supportsProfileCache {
                    XCTAssertGreaterThan(run.reusedProfileTokens, 0, model.rawValue)
                    XCTAssertLessThanOrEqual(run.inputTokens - run.reusedProfileTokens, AssistantRecommendationLimits.newInputTokens,
                                             model.rawValue)
                }
            } catch {
                XCTFail("\(model.rawValue) failed shared ranking: \(error)")
            }
        }
        #endif
    }

    @MainActor
    func testBonsaiCandidateLayoutsOnDevice() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires a physical device.")
        #else
        let caches = URL.cachesDirectory
        let request = caches.appendingPathComponent("AssistantPromptLayouts.request")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: request.path), "Requires an explicit device benchmark request.")
        defer { try? FileManager.default.removeItem(at: request) }
        let previousIdleTimer = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = previousIdleTimer }
        let installed = try XCTUnwrap(AssistantModelStore.shared.installedURL(for: .bonsai))
        let file = caches.appendingPathComponent("AssistantPromptLayouts-\(UUID().uuidString).gguf")
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: installed)
        defer { try? FileManager.default.removeItem(at: file) }
        let profileFiles = AssistantInference.cacheDirectory.appendingPathComponent(file.lastPathComponent)
        defer { try? FileManager.default.removeItem(at: profileFiles) }

        let scenarios = BonsaiPromptFixtures.scenarios
        let inference = AssistantInference.shared
        try await inference.prepareRankingProfile(scenarios[0].input, model: .bonsai, file: file)
        var report = ["Bonsai layouts on iOS \(UIDevice.current.systemVersion). Low Power Mode: \(ProcessInfo.processInfo.isLowPowerModeEnabled)"]
        for (index, scenario) in scenarios.enumerated() {
            let layouts: [AssistantCandidatePacking] = index.isMultiple(of: 2)
                ? [.adaptive, .compact, .detailed] : [.detailed, .compact, .adaptive]
            for packing in layouts {
                let metrics = AssistantRunMetrics()
                let sampler = sample(metrics)
                defer { sampler.cancel() }
                let selection = try await inference.rank(scenario.input, model: .bonsai, file: file, metrics: metrics, packing: packing)
                let choice = try XCTUnwrap(selection)
                metrics.finish()
                let run = metrics.snapshot
                let fresh = run.inputTokens - run.reusedProfileTokens
                XCTAssertGreaterThan(run.candidates, 1)
                XCTAssertTrue((1...run.candidates).contains(choice))
                XCTAssertGreaterThan(run.reusedProfileTokens, 0)
                if packing != .adaptive {
                    XCTAssertEqual(run.passes, 1)
                    XCTAssertEqual(run.candidateEntries, run.candidates)
                    XCTAssertLessThanOrEqual(fresh, 3_000)
                }
                let fittable = scenario.acceptable.contains { $0 <= run.candidates }
                let matched = scenario.acceptable.contains(choice)
                let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
                let summary = "Bonsai layout \(scenario.name) \(packing) choice=\(choice) fresh=\(fresh) available=\(fittable) match=\(matched) lowPower=\(lowPower)"
                let row = line(summary, run)
                print(row)
                report.append(row)
            }
        }
        let attachment = XCTAttachment(string: report.joined(separator: "\n"))
        attachment.name = "Bonsai candidate layout comparison"
        attachment.lifetime = .keepAlways
        add(attachment)
        #endif
    }

    @MainActor
    func testHarrierAndBonsaiOnDevice() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires a physical device.")
        #else
        let request = URL.cachesDirectory.appendingPathComponent("AssistantDeviceBenchmark.request")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: request.path), "Requires an explicit device benchmark request.")
        defer { try? FileManager.default.removeItem(at: request) }
        let wasIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = wasIdleTimerDisabled }
        let models = AssistantModelStore.shared
        // This optional reference benchmark uses only an explicit test fixture.
        let harrier = URL.cachesDirectory.appendingPathComponent("AssistantBenchmark-Harrier.gguf")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: harrier.path), "Requires external Harrier fixture.")
        let bonsai = try XCTUnwrap(models.installedURL(for: .bonsai))
        let catalogue = (1...1_300).map { number in
            let genres = ["Crime", "Science Fiction", "Drama", "Mystery", "Adventure"]
            return AssistantMovie(title: "Фильм \(number)",
                                  overview: "В небольшом городе расследуют исчезновение. Герои восстанавливают цепочку событий по письмам и разговорам с соседями. Им приходится разобраться в старом конфликте и найти свидетеля.",
                                  genres: [genres[number % genres.count], "Drama"], year: 1995 + number % 30)
        }
        let history = (1...25).map { number in
            AssistantEvidence(movie: .init(title: "Космическая станция \(number)",
                                           overview: "Одинокий космонавт чинит станцию и ищет путь к семье.",
                                           genres: ["Science Fiction", "Drama"], favorite: true),
                              watched: true, rating: 10, weight: 5)
        }
        var candidates = Array(catalogue.prefix(100))
        candidates[87] = .init(title: "Последняя орбита",
                               overview: "После поломки станции инженер остаётся один в космосе и ищет путь домой, где его ждёт дочь. Камерная научная фантастика.",
                               genres: ["Science Fiction", "Drama"])
        let input = AssistantRankingInput(evidence: history, candidates: candidates, preferredGenres: ["Science Fiction"])
        let inference = AssistantInference()
        let reportURL = URL.cachesDirectory.appendingPathComponent("AssistantDeviceBenchmark.txt")
        var lines: [String] = []
        func record(_ line: String) throws {
            lines.append(line)
            try lines.joined(separator: "\n").write(to: reportURL, atomically: true, encoding: .utf8)
            print(line)
        }
        try record("iOS \(UIDevice.current.systemVersion). Fixed synthetic catalogue. Harrier Q8_0 and Bonsai Q2_0.")

        let runs: [(String, AssistantCandidatePacking)] = [
            ("Bonsai fixed 32 first", .fixedGroups), ("Bonsai adaptive", .adaptive), ("Bonsai fixed 32 repeat", .fixedGroups)
        ]
        for (name, packing) in runs {
            let metrics = AssistantRunMetrics()
            let sampler = sample(metrics)
            defer { sampler.cancel() }
            let pick = try await inference.rank(input, model: .bonsai, file: bonsai, metrics: metrics, packing: packing)
            metrics.finish()
            XCTAssertTrue((1...candidates.count).contains(pick ?? 0))
            try record(line(name + " choice=\(pick ?? 0) expected=88", metrics.snapshot))
        }

        let items = catalogue.enumerated().map { position, document in
            var item = JellyfinItem(id: "\(position)", name: document.title, type: .movie, overview: document.overview,
                                    genres: document.genres)
            item.userData = UserItemData(playbackPositionTicks: 0, playCount: 0, isFavorite: false, played: false,
                                         unplayedItemCount: nil, playedPercentage: nil, lastPlayedDate: nil)
            return item
        }
        let metrics = AssistantRunMetrics()
        let sampler = sample(metrics)
        defer { sampler.cancel() }
        metrics.catalogue(movies: items.count)
        let reference = try await inference.libraryVectors(for: catalogue, file: harrier, metrics: metrics)
        let vectors = Dictionary(uniqueKeysWithValues: zip(items.map(\.id), reference))
        sampler.cancel()
        metrics.finish()
        XCTAssertEqual(vectors.count, 1_300)
        XCTAssertEqual(vectors.values.first?.count, 1024)
        try record(line("Harrier cold index", metrics.snapshot))
        let signals = items.prefix(25).enumerated().map { offset, item in
            MobileMovieRecommendations.Signal(item: item, watchRank: offset, isFavorite: true, rating: 10)
        }
        let shortlistMetrics = AssistantRunMetrics()
        let shortlistAt = shortlistMetrics.begin(.shortlist)
        let shortlist = MobileMovieRecommendations.candidatePool(items, signals: signals, watched: Array(items.prefix(25)),
                                                                 feedback: [], vectors: vectors)
        shortlistMetrics.end(.shortlist, since: shortlistAt)
        shortlistMetrics.finish()
        XCTAssertEqual(shortlist.movies.count, 100)
        try record(line("Mediaflow metadata and vector shortlist", shortlistMetrics.snapshot))
        try record(line("Bonsai reduced background CPU sample", try await cpuSample(inference, input: input, file: bonsai)))
        let attachment = XCTAttachment(string: lines.joined(separator: "\n"))
        attachment.name = "Assistant device benchmark"
        attachment.lifetime = .keepAlways
        add(attachment)
        #endif
    }

    nonisolated private func sample(_ metrics: AssistantRunMetrics) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            while !Task.isCancelled {
                metrics.sample()
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    nonisolated private func cpuSample(_ inference: AssistantInference, input: AssistantRankingInput,
                                       file: URL) async throws -> AssistantRunMetrics.Snapshot {
        let short = AssistantRankingInput(evidence: input.evidence, candidates: Array(input.candidates.prefix(8)))
        let metrics = AssistantRunMetrics()
        let sampler = sample(metrics)
        defer { sampler.cancel() }
        _ = try await inference.rank(short, model: .bonsai, file: file, execution: .cpu, metrics: metrics)
        metrics.finish()
        return metrics.snapshot
    }

    nonisolated private func line(_ name: String, _ snapshot: AssistantRunMetrics.Snapshot) -> String {
        let stages = AssistantRunMetrics.Stage.allCases.compactMap { stage in
            snapshot.milliseconds[stage].map { "\(stage.rawValue)=\(Int($0))ms" }
        }.joined(separator: " ")
        return "\(name) \(snapshot.rankingBackend ?? snapshot.indexBackend ?? "cache") "
            + "elapsed=\(Int(snapshot.elapsed * 1_000))ms peak=\(snapshot.peakBytes ?? 0) "
            + "baseline=\(snapshot.baselineBytes ?? 0) CPU=\(Int(snapshot.cpuPercent ?? 0))% "
            + "thermal=\(snapshot.thermalState) passes=\(snapshot.passes) promptTokens=\(snapshot.inputTokens) "
            + "entries=\(snapshot.candidateEntries) encoded=\(snapshot.encoded) "
            + "reusedProfileTokens=\(snapshot.reusedProfileTokens) profileBytes=\(snapshot.profileCacheBytes) " + stages
    }

    @MainActor
    func testCatalogRendersInDeviceWindow() async throws {
        let catalog = NavigationStack { AssistantModelSettingsView() }
        try await capture(catalog, named: "Assistant model catalog", style: .light)
        try await capture(catalog, named: "Assistant model catalog dark", style: .dark)
    }

    @MainActor
    func testStorageShowsCurrentAndPreviousModels() async throws {
        let name = "AssistantStorageTests." + UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        let models: [AssistantModel] = [.qwen, .bonsai, .gemmaLite, .gemmaGGUF, .ministral]
        var files: [AssistantModel: AssistantModelFile] = [:]
        for model in models {
            let url = directory.appendingPathComponent(model.id)
            // Sparse placeholders render the real file sizes without fetching model weights.
            try Data().write(to: url)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(model.asset.bytes))
            try handle.close()
            files[model] = .init(url: url, name: model.id, bytes: model.asset.bytes, sha256: model.asset.sha256)
        }
        defaults.set(Dictionary(uniqueKeysWithValues: models.map { ($0.id, $0.asset.sha256) }),
                     forKey: "assistant.localModel.verified")
        let store = AssistantModelStore(directory: directory, defaults: defaults, configuration: .ephemeral, files: files)
        store.select(.bonsai)
        XCTAssertEqual(store.installedModels, models)
        let screen = NavigationStack {
            MobileSettingsForm(title: "settings.mobile.storage") {
                Section("settings.assistant.storage.title") { InstalledAssistantModelRows(models: store) }
            }
        }
        try await capture(screen, named: "Downloaded models", style: .dark)
    }

    @MainActor
    func testDownloadProgressRendersInDeviceWindow() async throws {
        let progress = AssistantModelDownloadProgress(receivedBytes: 40_000_000, bytesPerSecond: 4_000_000, sampledAt: .now)
        let screen = NavigationStack {
            MobileSettingsForm(title: "settings.assistant.model") {
                Section {
                    AssistantModelDownloadProgressView(progress: progress, expectedBytes: 120_000_000)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .mobileSettingsRow()
                }
            }
        }
        try await capture(screen, named: "Assistant download speed", style: .light)
    }

    @MainActor
    func testRecommendationSourceAndCountsRenderInDeviceWindow() async throws {
        let candidates = (1...12).map { JellyfinItem(id: "\($0)", name: "Film \($0)", type: .movie) }
        let evidence = [MobileMovieRecommendations.Signal(item: candidates[0], watchRank: 0,
                                                          isFavorite: true, rating: 9, reaction: .dislike)]
        let input = MobileMovieRecommendations.ModelInput(candidates: candidates.count, evidence: evidence)
        let batch = MobileMovieRecommendations.Batch(candidates: candidates, jellyfinIDs: ["1", "3"],
            model: .init(provider: .local(.bonsai), outcome: .selected(5), input: input), elapsed: .milliseconds(500),
            usedHarrier: true, textSearch: .semantic)
        let fallback = MobileMovieRecommendations.Batch(candidates: candidates, jellyfinIDs: ["1", "3"],
            model: .init(provider: .apple, outcome: .fallback(.appleUnavailable)), elapsed: .milliseconds(20))
        let metrics = AssistantRunMetrics()
        metrics.catalogue(movies: 1_300)
        metrics.index(vectors: 1_300)
        metrics.ranking(candidates: candidates.count)
        metrics.ranking(backend: "llama.cpp · Metal / CPU", bytes: 860_000_000, context: 8_192)
        let prefill = metrics.begin(.prefill)
        metrics.pass(candidates: candidates.count, inputTokens: 700)
        metrics.didReadTokens(256)
        let screen = ScrollView {
            VStack(spacing: 16) {
                MobileAssistantDiagnostics(batch: batch, isExpanded: .constant(true))
                MobileAssistantDiagnostics(batch: fallback, isExpanded: .constant(false))
                MobileAssistantDiagnostics(batch: nil, isExpanded: .constant(true), metrics: metrics,
                                           searching: true, selectedModel: .bonsai)
            }
            .padding()
        }
        try await capture(screen, named: "Home assistant diagnostics", style: .light)
        metrics.end(.prefill, since: prefill)
        metrics.finish()
    }

    @MainActor
    func testRecommendationSurvivesHomeRemountAndOpensReactionRow() async throws {
        let profile = ProfileKey(serverID: "fixture", userID: "viewer")
        let item = JellyfinItem(id: "1", name: "A film", type: .movie).stamped(serverID: profile.serverID)
        let next = JellyfinItem(id: "2", name: "A similar film", type: .movie).stamped(serverID: profile.serverID)
        let defaultsName = "AssistantWatchlist-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let server = JellyfinServer(id: profile.serverID, name: "Fixture", url: URL(string: "https://jellyfin.invalid")!)
        let appState = AppState()
        appState.activeServer = server
        appState.activeUser = JellyfinUser(id: profile.userID, name: "Viewer", serverID: profile.serverID,
                                          hasPassword: nil, primaryImageTag: nil, policy: nil)
        let dependencies = DependencyContainer(httpClient: RecommendationItemTransport(), defaults: defaults)
        dependencies.appState = appState
        dependencies.jellyfinClient.baseURL = server.url
        dependencies.sessionRegistry.apply(active: (server, profile.userID), secondaries: [], baseURL: { $0.url })

        let search = MobileAssistantSearch()
        let viewingRequest = AssistantViewingRequest(moods: [.funny, .exciting], text: "Про ограбление казино")
        let load: MobileAssistantSearch.Loader = { feedback, shown, activeRequest, _, _ in
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(activeRequest, viewingRequest)
            if !feedback.isEmpty {
                XCTAssertEqual(feedback.first?.reaction, .like)
                XCTAssertEqual(shown.map(\.id), [item.id])
            }
            return .init(candidates: [feedback.isEmpty ? item : next], jellyfinIDs: [],
                         model: .init(provider: .local(.bonsai), outcome: .selected(1)), elapsed: .zero)
        }
        let assistant = ScrollView {
            MobileHomeAssistant(isShown: true, profile: profile, search: search, loadSuggestions: load,
                                imageURL: { _ in nil }, onSelect: { _ in })
                .padding()
        }.defaultScrollAnchor(.bottom)
            .environment(\.appState, appState)
            .environment(\.dependencies, dependencies)

        search.submit(viewingRequest, for: profile, load: load)
        XCTAssertTrue(search.searching)
        try await capture(Text("Another tab"), named: "While searching", style: .light)
        XCTAssertEqual(search.suggestion?.id, item.id)
        let title = try XCTUnwrap(WatchlistTitle(item: item, profile: profile))
        try await capture(assistant, named: "Home assistant before saving", style: .dark)
        XCTAssertFalse(try dependencies.watchlistStore.state(for: profile).isSaved(title))
        try dependencies.setWatchlisted(true, title: title, for: profile)
        XCTAssertFalse(search.searching)
        XCTAssertEqual(search.suggestion?.id, item.id)
        let reopened = WatchlistStore(defaults: defaults)
        let saved = try XCTUnwrap(reopened.state(for: profile).changes.first?.title)
        XCTAssertEqual(saved, title)
        let otherProfile = ProfileKey(serverID: profile.serverID, userID: "another")
        XCTAssertTrue(try reopened.state(for: otherProfile).changes.isEmpty)
        if case .library(let opened) = await dependencies.watchlistDestination(for: saved, profile: profile) {
            XCTAssertEqual(opened.id, item.id)
            XCTAssertEqual(opened.serverID, profile.serverID)
        } else {
            XCTFail("The Watchlist entry did not resolve to the suggested Jellyfin item")
        }
        try await capture(assistant, named: "Home assistant saved movie", style: .dark)
        try await capture(assistant, named: "Home assistant saved movie light", style: .light)
        search.react(.like, to: item, for: profile, load: load)
        search.willResignActive()
        XCTAssertTrue(search.searching)
        XCTAssertTrue(search.paused)
        search.didBecomeActive()
        XCTAssertFalse(search.paused)
        try await capture(Text("Another tab"), named: "While searching for similar", style: .light)
        XCTAssertEqual(search.suggestion?.id, next.id)
        try await capture(assistant, named: "Home assistant next movie", style: .dark)
        let nextTitle = try XCTUnwrap(WatchlistTitle(item: next, profile: profile))
        let list = try dependencies.watchlistStore.state(for: profile)
        XCTAssertTrue(list.isSaved(title))
        XCTAssertFalse(list.isSaved(nextTitle))
        try dependencies.setWatchlisted(false, title: title, for: profile)
        XCTAssertFalse(try WatchlistStore(defaults: defaults).state(for: profile).isSaved(title))
        search.closeCard()
        XCTAssertNil(search.suggestion)
        XCTAssertEqual(search.result?.items.first?.id, next.id)
        search.synchronize(profile: .init(serverID: "fixture", userID: "another"), modelRevision: UUID())
        XCTAssertTrue(search.viewingRequest.isEmpty)
    }

    @MainActor
    func testRecommendationHelpRendersInDeviceWindow() async throws {
        try await capture(MobileAssistantHelp(), named: "Home assistant help", style: .dark)
    }

    @MainActor
    func testViewingRequestRendersInDeviceWindow() async throws {
        let request = AssistantViewingRequest(moods: [.funny, .exciting], text: "Без тяжёлой драмы")
        let sheet = MobileAssistantViewingRequestSheet(current: request, submit: { _ in }).tint(.blue)
        try await capture(sheet, named: "Home assistant viewing request dark", style: .dark)
        try await capture(sheet, named: "Home assistant viewing request light", style: .light)
    }

    @MainActor
    private func capture(_ view: some View, named name: String, style: UIUserInterfaceStyle) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: view.environment(\.locale, Locale(identifier: "ru")))
        window.rootViewController = host
        window.overrideUserInterfaceStyle = style
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previous?.makeKey()
        }
        try await Task.sleep(for: .milliseconds(200))
        let bounds = host.view.bounds
        XCTAssertGreaterThan(bounds.width, 0)
        XCTAssertGreaterThan(bounds.height, 0)
        let image = UIGraphicsImageRenderer(bounds: bounds).image { _ in
            XCTAssertTrue(host.view.drawHierarchy(in: bounds, afterScreenUpdates: true))
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

private nonisolated struct RecommendationItemTransport: HTTPClientProtocol {
    func request<T: Decodable>(baseURL: URL, endpoint: APIEndpoint, headers: [String: String],
                               responseType: T.Type) async throws -> T {
        guard endpoint.path == "/Users/viewer/Items/1" else { throw APIError.invalidURL }
        let json = #"{"Id":"1","Name":"A film","Type":"Movie"}"#
        return try JSONDecoder().decode(responseType, from: Data(json.utf8))
    }

    func request(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws {
        throw APIError.invalidURL
    }

    func requestData(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws -> (Data, HTTPURLResponse) {
        throw APIError.invalidURL
    }
}

private enum BonsaiPromptFixtures {
    struct Scenario {
        let name: String
        let input: AssistantRankingInput
        let acceptable: Set<Int>
    }

    static var scenarios: [Scenario] {
        let orbit = [
            AssistantMovie(title: "Последняя орбита", overview: "Инженер чинит космическую станцию после аварии. Дочь ждёт его возвращения на Землю, пока экипаж делит остатки кислорода.",
                           genres: ["Science Fiction", "Drama"], actors: ["Лина Орлова"]),
            AssistantMovie(title: "Far from Home", overview: "A stranded astronaut repairs an orbital station to get back to her daughter before the last rescue ship leaves. The crew must share a dwindling oxygen supply.",
                           genres: ["Science Fiction", "Drama"]),
            AssistantMovie(title: "Связь с Землёй", overview: "Астронавт восстанавливает станцию и ищет путь к семье. Связь становится прерывистой, когда в обшивке снова появляется утечка.",
                           genres: ["Science Fiction", "Drama"], actors: ["Лина Орлова"]),
        ]
        let village = [
            AssistantMovie(title: "Тропа за деревней", overview: "Детектив расследует пропажу подростка в глухой деревне. Он идёт по следам в лес и узнаёт, почему жители дали одинаковые показания.",
                           genres: ["Crime", "Mystery"]),
            AssistantMovie(title: "The Village Beyond the Pines", overview: "A detective looks for a missing teenager in a remote forest village. A trail in the woods links the disappearance to an old dispute among the residents.",
                           genres: ["Crime", "Drama"]),
            AssistantMovie(title: "Глухой лес", overview: "Сыщик ищет пропавшую девушку в лесной деревне. Жители скрывают, что накануне видели её у старого моста.", genres: ["Crime", "Mystery"]),
        ]
        let drama = [
            AssistantMovie(title: "Дежурный свет", overview: "Врач проводит ночь с пациентами маленькой больницы во время наводнения. Ему приходится решить, как помочь людям до прибытия спасателей.", genres: ["Drama"]),
            AssistantMovie(title: "Ward After Midnight", overview: "Doctors fight to evacuate a rural hospital during a flood. One nurse stays behind to care for patients who cannot be moved without help.", genres: ["Drama", "Thriller"]),
            AssistantMovie(title: "Выше воды", overview: "Медсестра спасает пациентов в затопленном городе. В маленькой больнице гаснет свет, а помощь застревает на другом берегу.", genres: ["Drama"]),
        ]
        let distractors = [
            AssistantMovie(title: "Городской пирог", overview: "Пекарь спорит с соседями о рецепте праздничного пирога. Жюри из местного кафе готовится к ежегодному конкурсу и обещает победителю поездку.", genres: ["Comedy", "Family"]),
            AssistantMovie(title: "Audition Night", overview: "An aspiring stand-up comedian sneaks into a summer talent show. An argument with the host forces her to change the act in front of a live audience.", genres: ["Comedy", "Drama"]),
            AssistantMovie(title: "Сделка в порту", overview: "Два контрабандиста скрывают груз от полиции в большом порту. Соперничающий экипаж продаёт их маршрут перед последним рейсом.", genres: ["Crime", "Action"]),
            AssistantMovie(title: "Сад на крыше", overview: "Супруги выращивают цветы на крыше городского магазина. Новый владелец просит их освободить площадку перед летним фестивалем.", genres: ["Romance", "Comedy"]),
            AssistantMovie(title: "Rivals in Court", overview: "A lawyer defends an architect accused of stealing plans for a skyscraper. He tries to win by questioning a former partner who witnessed the contract signing.", genres: ["Crime", "Drama"]),
            AssistantMovie(title: "Дом на склоне", overview: "Семья переезжает в дом на склоне горы. По ночам незнакомый голос зовёт их в подвал, где строители забыли закрыть тайный проход.", genres: ["Horror", "Mystery"]),
            AssistantMovie(title: "The Brass Clock", overview: "A watchmaker uncovers a secret code inside a clock at a royal palace. A servant offers help in exchange for finding a lost letter.", genres: ["Adventure", "History"]),
            AssistantMovie(title: "Музыка фонарей", overview: "Рисованные зверята готовят парад на городском празднике. Когда гаснут огни, друзья собирают новый оркестр из игрушек.", genres: ["Animation", "Family"]),
            AssistantMovie(title: "Market Day Robots", overview: "An android opens a stall in a busy city market. A merchant hires it to test new price labels before officials inspect the vendors.", genres: ["Science Fiction", "Comedy"]),
            AssistantMovie(title: "Зимний музей", overview: "Искусствовед подбирает картины для выставки в пустом музее. Во время ремонта она встречает прежнего хранителя коллекции и спорит о подлинности работ.", genres: ["Drama", "History"]),
            AssistantMovie(title: "Trails of Glass", overview: "Two climbers tackle an ice wall to recover a missing camera. A local guide wants them to turn back before another storm arrives.", genres: ["Adventure", "Thriller"]),
            AssistantMovie(title: "Песок и соль", overview: "Геолог ищет подземный источник рядом с пустынным городом. Мэр проводит выборы и пытается помешать публикации результатов экспедиции.", genres: ["Drama", "Adventure"]),
        ]
        let history = (1...25).map { number in
            AssistantEvidence(movie: .init(title: "Орбитальная станция \(number)", overview: "Инженер устраняет аварию на станции и пытается вернуться к семье.",
                                           genres: ["Science Fiction", "Drama"]), watched: true, rating: 9, weight: 5)
        }
        let favorites = (1...40).map { number in
            AssistantEvidence(movie: .init(title: "Фильм из избранного \(number)", favorite: true), watched: false, rating: 9, weight: 4)
        }
        let evidence = history + favorites
        let profile = AssistantRankingInput.Profile(scope: "fixture:prompt-layouts", evidence: evidence, actors: ["Лина Орлова"],
                                                    summary: "The viewer likes realistic space survival and family reunions, especially orbital station emergencies.")
        let like = AssistantEvidence(movie: .init(title: "След у посёлка", overview: "Детектив ищет пропавшего подростка в лесной деревне.",
                                                 genres: ["Crime", "Mystery"]), watched: false, rating: nil, weight: 12, reaction: .like)
        let dislikes = [
            AssistantEvidence(movie: distractors[7], watched: false, rating: nil, weight: -12, reaction: .dislike),
            AssistantEvidence(movie: orbit[0], watched: false, rating: nil, weight: -12, reaction: .dislike),
        ]

        func scenario(_ name: String, preferred: [String], direction: AssistantRankingInput.Direction,
                      reactions: [AssistantEvidence], matches: [AssistantMovie], positions: [Int]) -> Scenario {
            var candidates = (1...100).map { number in
                let item = distractors[(number - 1) % distractors.count]
                return AssistantMovie(title: "\(item.title) \(number)", overview: item.overview, genres: item.genres)
            }
            for (position, movie) in zip(positions, matches) { candidates[position - 1] = movie }
            let input = AssistantRankingInput(evidence: reactions + evidence, candidates: candidates, preferredGenres: preferred,
                                              preferredActors: ["Лина Орлова"], direction: direction, profile: profile)
            return Scenario(name: name, input: input, acceptable: Set(positions))
        }

        return [
            scenario("history", preferred: ["Science Fiction", "Drama"], direction: .usual,
                     reactions: [], matches: orbit, positions: [7, 24, 81]),
            scenario("like", preferred: ["Crime", "Mystery"], direction: .similar,
                     reactions: [like], matches: village, positions: [9, 22, 74]),
            scenario("change", preferred: ["Drama", "Thriller"], direction: .change,
                     reactions: dislikes, matches: drama, positions: [5, 19, 68]),
            scenario("coverage", preferred: ["Science Fiction", "Drama"], direction: .usual,
                     reactions: [], matches: orbit, positions: [66, 82, 94]),
        ]
    }
}
