import Foundation
import Testing
@testable import Mediaflow

@MainActor
@Suite(.serialized)
struct StreamingProgressTests {
    private let profile = ProfileKey(serverID: "one", userID: "u")
    private let item = JellyfinItem(id: "ep", name: "Episode", type: .episode,
                                    seriesId: "series", runTimeTicks: 12_832_400_000)
    private let date = Date().addingTimeInterval(-120)
    private let suite = "test.streaming-progress.\(UUID())"
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }

    private func data(_ ticks: Int64, played: Bool = false, offset: TimeInterval = -60) -> UserItemData {
        UserItemData(playbackPositionTicks: ticks, playCount: nil, isFavorite: nil, played: played,
                     unplayedItemCount: nil, playedPercentage: nil,
                     lastPlayedDate: JellyfinDate.format(date.addingTimeInterval(offset)))
    }

    private func player(_ store: StreamingProgressStore, http: ProgressHTTP = ProgressHTTP()) -> PlayerViewModel {
        let client = JellyfinClient(httpClient: http)
        client.baseURL = URL(string: "https://example.invalid")
        let vm = PlayerViewModel(item: item, startFromBeginning: false,
                                 playbackService: JellyfinPlaybackService(client: client), userID: profile.userID,
                                 preferences: PlaybackPreferences(store: defaults))
        vm.streamingProgress = (store, profile)
        return vm
    }

    @Test func staleCardRefreshesBeforePrerollsAndExplicitStartWins() async {
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = FakeUserDataService(answers: [item.id: data(1_552_900_000)])
        let store = StreamingProgressStore(defaults: defaults) { _ in service }
        let vm = player(store)
        vm.item.setResumePosition(0)
        await vm.refreshStreamingPosition()
        #expect(vm.item.userData?.playbackPositionTicks == 1_552_900_000)
        #expect(JellyfinEndpoint.userItemData(itemID: item.id, userID: "u").bypassesResponseCache)
        vm.item.setResumePosition(0)
        vm.startFromBeginning = true
        await vm.refreshStreamingPosition()
        #expect(vm.item.userData?.playbackPositionTicks == 0)
        vm.startFromBeginning = false
        vm.resumeOverrideSeconds = 227
        await vm.refreshStreamingPosition()
        #expect(vm.item.userData?.playbackPositionTicks == 0)
    }

    @Test func networkLossStopColdReopenAndRecovery() async {
        defer { defaults.removePersistentDomain(forName: suite) }
        let http = ProgressHTTP()
        http.offline = true
        let store = StreamingProgressStore(defaults: defaults) { _ in nil }
        let vm = player(store, http: http)
        vm.hasStartedPlaying = true
        vm.hasReportedStart = true
        vm.playbackTime = 157.293
        await vm.reportProgress()
        vm.playbackTime = 163.395
        let stop = vm.makeServerSessionClose(positionTicks: vm.currentPositionTicks)
        let expected = vm.currentPositionTicks
        stop()
        for _ in 0..<100 where http.stops.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(http.stops == [expected])
        let service = FakeUserDataService(answers: [item.id: data(1_552_940_000)])
        let restored = StreamingProgressStore(defaults: defaults) { [profile] key in key == profile ? service : nil }
        let next = player(restored)
        next.item.setResumePosition(0)
        await next.refreshStreamingPosition()
        #expect(next.item.userData?.playbackPositionTicks == expected)
        await restored.sync()
        #expect(service.updates.map(\.positionTicks) == [expected])
        let reopened = StreamingProgressStore(defaults: defaults) { _ in service }
        await reopened.sync()
        #expect(service.updates.count == 1)
    }

    @Test func clockResetNeverEmitsOldSessionStartButRestartAndRewindWork() async {
        defer { defaults.removePersistentDomain(forName: suite) }
        let http = ProgressHTTP()
        let store = StreamingProgressStore(defaults: defaults) { _ in nil }
        let vm = player(store, http: http)
        vm.resumePositionTicks = 1_000_000_000
        vm.hasStartedPlaying = true
        vm.playbackTime = 227
        await vm.reportProgress()
        vm.beginBackgroundReload()
        vm.playbackTime = 0
        await vm.reportProgress()
        #expect(vm.currentPositionTicks == 2_270_000_000)
        vm.finishBackgroundReload(holdPaused: false)
        await vm.reportProgress()
        #expect(http.positions == [2_270_000_000])
        #expect(vm.currentPositionTicks == 2_270_000_000)
        vm.playbackTime = 227.5
        await vm.reportProgress()
        vm.playbackTime = 70
        await vm.reportProgress()
        vm.playbackTime = 0
        #expect(vm.currentPositionTicks == 700_000_000)
        await vm.reportProgress(allowsZero: true)
        #expect(http.positions == [2_270_000_000, 2_275_000_000, 700_000_000, 0])
    }

    @Test func newerRemoteRewindOrFinishWinsEvenAfterPausedHeartbeat() async {
        defer { defaults.removePersistentDomain(forName: suite) }
        for position: Int64 in [0, 800_000_000] {
            let service = FakeUserDataService(answers: [item.id: data(position, played: position == 0, offset: 10)])
            let store = StreamingProgressStore(defaults: defaults) { _ in service }
            store.save(item: item, profile: profile, ticks: 2_270_000_000, sendingReport: false, now: date)
            store.save(item: item, profile: profile, ticks: 2_270_000_000, sendingReport: false, now: date.addingTimeInterval(30))
            let fresh = await store.latest(for: item, profile: profile)
            #expect(fresh?.playbackPositionTicks == position)
            await store.sync()
            #expect(service.updates.isEmpty)
        }
    }

    @Test func serverAndUserScopeAndLateAcknowledgement() async {
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = FakeUserDataService(answers: [item.id: data(0)])
        let store = StreamingProgressStore(defaults: defaults) { [profile] key in key == profile ? service : nil }
        let old = store.save(item: item, profile: profile, ticks: 2_270_000_000, sendingReport: true, now: date)
        await store.sync()
        #expect(service.updates.isEmpty)
        store.save(item: item, profile: profile, ticks: 900_000_000, sendingReport: false, now: date)
        #expect(!store.complete(old, success: true))
        for other in [ProfileKey(serverID: "two", userID: "u"), ProfileKey(serverID: "one", userID: "other")] {
            let result = await store.latest(for: item, profile: other)
            #expect(result == nil)
        }
        await store.sync()
        #expect(service.updates.map(\.positionTicks) == [900_000_000])
    }

    @Test func supersededReadCannotSendAndNewEditDuringWriteSurvives() async {
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = FakeUserDataService(answers: [item.id: data(0)])
        let store = StreamingProgressStore(defaults: defaults) { _ in service }
        store.save(item: item, profile: profile, ticks: 800_000_000, sendingReport: false, now: date)
        service.beforeReply = { [weak store, item, profile, date] in
            store?.save(item: item, profile: profile, ticks: 1_200_000_000, sendingReport: false, now: date)
        }
        await store.sync()
        #expect(service.updates.isEmpty)
        service.beforeReply = nil
        service.beforeUpdateReply = { [weak store, item, profile, date] in
            store?.save(item: item, profile: profile, ticks: 1_300_000_000, sendingReport: false, now: date)
        }
        await store.sync()
        service.beforeUpdateReply = nil
        await store.sync()
        #expect(service.updates.map(\.positionTicks) == [1_200_000_000, 1_300_000_000])
    }

    @Test func manualClearAndOfflineFinish() async {
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = FakeUserDataService(answers: [item.id: data(0)])
        let store = StreamingProgressStore(defaults: defaults) { _ in service }
        store.save(item: item, profile: profile, ticks: 900_000_000, sendingReport: false, now: date)
        store.discard(serverID: profile.serverID, userID: profile.userID, itemID: item.id)
        await store.sync()
        #expect(service.updates.isEmpty)
        store.save(item: item, profile: profile, ticks: 12_832_400_000, sendingReport: false, now: date)
        await store.sync()
        #expect(service.updates.map(\.positionTicks) == [0])
        #expect(service.updates.first?.played == true)
    }

    @Test func suspensionSavesBeforeTheNextTickAndDoesNotAdvanceThePausedDate() async {
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = StreamingProgressStore(defaults: defaults) { _ in nil }
        let vm = player(store)
        vm.hasStartedPlaying = true
        vm.playbackTime = 212
        await vm.reportProgress()
        let paused = vm.lastStreamingPosition?.date
        vm.holdReportsForSuspension(pictureInPictureActive: false, backgroundAudioPlaying: false)
        #expect(vm.lastStreamingPosition?.date == paused)
        vm.playbackTime = 0
        await vm.reportProgress()
        let cold = StreamingProgressStore(defaults: defaults) { _ in nil }
        let saved = await cold.latest(for: item, profile: profile)
        #expect(saved?.playbackPositionTicks == 2_120_000_000)
    }

    @Test func refreshCanClearAStaleResumeButCannotAffectANewEpisode() async {
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = FakeUserDataService(answers: [item.id: data(0, played: true)])
        let store = StreamingProgressStore(defaults: defaults) { _ in service }
        let vm = player(store)
        vm.item.setResumePosition(1_200_000_000)
        await vm.refreshStreamingPosition()
        #expect(vm.item.userData?.playbackPositionTicks == 0)
        #expect(vm.item.userData?.played == true)
        let next = JellyfinItem(id: "new", name: "Next", type: .episode)
        service.beforeReply = { [weak vm] in vm?.resetSessionState(.itemSwitch(to: next)) }
        await vm.refreshStreamingPosition()
        #expect(vm.item.id == next.id)
        #expect(vm.item.userData == nil)
    }

    @Test func interruptedSyncSurvivesAnotherLaunchAndUsesOnlyTheOriginalAccount() async {
        defer { defaults.removePersistentDomain(forName: suite) }
        let missing = FakeUserDataService(answers: [:])
        let store = StreamingProgressStore(defaults: defaults) { _ in missing }
        store.save(item: item, profile: profile, ticks: 2_100_000_000, sendingReport: false, now: date)
        await store.sync()
        let service = FakeUserDataService(answers: [item.id: data(50)])
        let restored = StreamingProgressStore(defaults: defaults) { [profile] key in key == profile ? service : nil }
        await restored.sync()
        #expect(service.updates.map(\.positionTicks) == [2_100_000_000])
    }

    @Test func markerOrThresholdCompletesWithoutDependingOnCountdown() {
        let short = JellyfinItem(id: "short", name: "Short", type: .episode, runTimeTicks: 4_000_000_000)
        func finished(_ seconds: Double, marker: Double? = nil) -> Bool {
            PlaybackCompletionReport.isFinished(item: short, ticks: Int64(seconds * 10_000_000),
                                                outroStart: marker, sourceTime: seconds)
        }
        #expect(!finished(349.99, marker: 350))
        #expect(finished(350, marker: 350))
        #expect(!finished(375))
        #expect(!finished(380, marker: 0))
        #expect(finished(380.1, marker: 395))
    }
}

private final class ProgressHTTP: HTTPClientProtocol, @unchecked Sendable {
    var positions: [Int64] = []
    var stops: [Int64] = []
    var offline = false

    func request(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws {
        switch endpoint as? JellyfinEndpoint {
        case .sessionProgress(let report): positions.append(report.positionTicks)
        case .sessionStopped(let report): stops.append(report.positionTicks)
        default: break
        }
        if offline { throw URLError(.notConnectedToInternet) }
    }

    func request<T: Decodable & Sendable>(baseURL: URL, endpoint: APIEndpoint, headers: [String: String],
                                         responseType: T.Type) async throws -> T {
        throw URLError(.unsupportedURL)
    }

    func requestData(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws -> (Data, HTTPURLResponse) {
        throw URLError(.unsupportedURL)
    }
}

private final class PlaybackFixtureHTTP: HTTPClientProtocol, @unchecked Sendable {
    var document: JellyfinTrackPreferences.Document?
    var movie: UserItemData?
    var items: [JellyfinItem] = []
    var next: [JellyfinItem] = []
    var reads: [String] = []
    var writes: [String] = []
    var beforeReply: (@MainActor () -> Void)?

    func request(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws {
        guard let preferences = endpoint as? JellyfinTrackPreferences, let payload = preferences.document else {
            throw URLError(.unsupportedURL)
        }
        writes.append(preferences.path)
        document = try JSONDecoder().decode(JellyfinTrackPreferences.Document.self, from: JSONEncoder().encode(payload))
    }

    func request<T: Decodable & Sendable>(baseURL: URL, endpoint: APIEndpoint, headers: [String: String],
                                         responseType: T.Type) async throws -> T {
        guard endpoint.bypassesResponseCache else { throw URLError(.unsupportedURL) }
        reads.append(endpoint.path)
        beforeReply?()
        if endpoint is JellyfinTrackPreferences, let result = document as? T { return result }
        switch endpoint as? JellyfinEndpoint {
        case .userItemData:
            if let result = movie as? T { return result }
        case .items(_, let query):
            let result = items.filter { query.ids?.contains($0.id) == true }
            if let response = JellyfinItemsResponse(items: result, totalRecordCount: result.count) as? T { return response }
        case .nextUp:
            if let response = JellyfinItemsResponse(items: next, totalRecordCount: next.count) as? T { return response }
        default: break
        }
        throw URLError(.unsupportedURL)
    }

    func requestData(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws -> (Data, HTTPURLResponse) {
        throw URLError(.unsupportedURL)
    }
}

extension StreamingProgressTests {
    private func detail(_ title: JellyfinItem, http: PlaybackFixtureHTTP) -> DetailViewModel {
        let client = JellyfinClient(httpClient: http)
        client.baseURL = URL(string: "https://example.invalid")
        return DetailViewModel(item: title, itemService: JellyfinItemService(client: client),
                               imageService: JellyfinImageService(baseURLProvider: { nil }), userID: profile.userID,
                               libraryService: JellyfinLibraryService(client: client))
    }

    @Test func openMovieReadsOnlyItsOwnStateAndRejectsLateResults() async {
        let http = PlaybackFixtureHTTP()
        var title = JellyfinItem(id: "film", name: "Film", type: .movie, runTimeTicks: 10_000_000_000)
        title.userData = data(4_000_000_000)
        let model = detail(title, http: http)
        http.movie = data(2_000_000_000)
        _ = await model.refreshVisiblePlayback(ids: ["other"], current: { true })
        #expect(http.reads.isEmpty)
        _ = await model.refreshVisiblePlayback(ids: ["film"], current: { true })
        #expect(model.resolvedForPlayback(model.item).userData?.playbackPositionTicks == 2_000_000_000)
        #expect(model.item.name == "Film")
        http.movie = data(0, played: true)
        var current = true
        http.beforeReply = { current = false }
        let accepted = await model.refreshVisiblePlayback(ids: [], current: { current })
        #expect(!accepted)
        #expect(!model.isPlayed)
        http.beforeReply = nil
        _ = await model.refreshVisiblePlayback(ids: [], current: { true })
        #expect(model.isPlayed)
        #expect(model.effectiveState(of: model.item).positionTicks == 0)
        #expect(http.writes.isEmpty)
    }

    @Test func openSeriesUpdatesSelectedEpisodeAndTargetWithoutChangingSeason() async {
        let http = PlaybackFixtureHTTP()
        let title = JellyfinItem(seriesStub: "series", name: "Show")
        let model = detail(title, http: http)
        model.selectedSeasonID = "s1"
        model.episodes = [item]
        model.nextUpEpisode = item
        model.currentEpisodeID = item.id
        var episode = item
        episode.userData = data(0, played: true)
        var successor = JellyfinItem(id: "next", name: "Next", type: .episode, seriesId: title.id)
        successor.userData = data(900_000_000)
        http.items = [episode]
        http.next = [successor]
        var selection = item
        _ = await model.refreshVisiblePlayback(ids: ["ep"], selectedID: item.id, current: { true }) { id, data in
            if selection.id == id { selection.userData = data }
        }
        #expect(selection.userData?.played == true)
        #expect(model.episodes.first?.userData?.played == true)
        #expect(model.selectedSeasonID == "s1")
        #expect(model.nextUpEpisode?.userData?.playbackPositionTicks == 900_000_000)
        #expect(model.currentEpisodeID == "next")
        http.next = []
        _ = await model.refreshVisiblePlayback(ids: ["ep"], current: { true })
        #expect(model.nextUpEpisode == nil)
        #expect(model.currentEpisodeID == nil)
        #expect(http.writes.isEmpty)
        let query = JellyfinEndpoint.nextUp(userID: "u", seriesID: "series", limit: 1, rewatching: false)
        #expect(query.queryItems?.first(where: { $0.name == "EnableResumable" })?.value == "true")
    }

    @Test func pauseDetectsRewindCompletionAndClearButNotOlderOrUnchangedReports() async {
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = StreamingProgressStore(defaults: defaults) { _ in nil }
        let pause = PlaybackPause(store: store, profile: profile, itemID: item.id, ticks: 5_000_000_000)
        pause.baseline = data(5_000_000_000, offset: 0)
        #expect(pause.differs(data(2_000_000_000, offset: 1)))
        #expect(pause.differs(data(7_000_000_000, offset: 1)))
        #expect(pause.differs(data(0, played: true, offset: 1)))
        #expect(pause.differs(data(0, offset: 0)))
        #expect(!pause.differs(data(5_001_000_000, offset: 1)))
        #expect(!pause.differs(data(4_000_000_000, offset: -30)))
    }

    @Test func aPausedPlayerNeverRewritesRemoteProgressThroughTimerOrStop() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let http = ProgressHTTP()
        let service = FakeUserDataService(answers: [item.id: data(2_100_000_000, offset: 10)])
        let store = StreamingProgressStore(defaults: defaults) { _ in service }
        let model = player(store, http: http)
        model.hasStartedPlaying = true
        model.hasReportedStart = true
        model.playbackTime = 500
        let pause = PlaybackPause(store: store, profile: profile, itemID: item.id, ticks: 5_000_000_000)
        pause.baseline = data(5_000_000_000, offset: 0)
        model.playbackPause = pause
        let allowed = await pause.permitsStop()
        #expect(!allowed)
        #expect(model.checkPausedPlayback())
        await model.resumeCheck?.value
        #expect(model.playbackConflict?.remoteTicks == 2_100_000_000)
        #expect(model.playbackTime == 500)
        await model.reportProgress()
        model.playbackConflict = nil
        model.holdReportsForSuspension(pictureInPictureActive: false, backgroundAudioPlaying: false)
        model.stopPlayback()
        try await Task.sleep(for: .milliseconds(50))
        #expect(http.positions.isEmpty)
        #expect(http.stops.isEmpty)
        #expect(model.lastStreamingPosition == nil)
        #expect(service.updates.isEmpty)
    }

    @Test func twoPlayersExchangeManualDubsAndSubtitleOffThroughTheRightSession() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let http = PlaybackFixtureHTTP()
        let app = DependencyContainer(keychainService: InMemoryKeychain(), httpClient: http, defaults: defaults)
        let server = JellyfinServer(id: profile.serverID, name: "test", internalURL: URL(string: "https://example.invalid"), externalURL: nil)
        app.sessionRegistry.apply(active: (server, profile.userID), secondaries: [], baseURL: { $0.url })
        app.sessionRegistry.active.client.baseURL = server.url
        let route = try #require(PlaybackUserRoute(profile, dependencies: app))
        let title = JellyfinItem(id: "aa01", name: "E", type: .episode, seriesId: "beef")
        let tracks = try JSONDecoder().decode([MediaStream].self, from: Data(
            #"[{"Index":3,"Type":"Audio","Language":"rus","Codec":"ac3","Title":"Dub A","Channels":6},{"Index":7,"Type":"Audio","Language":"rus","Codec":"ac3","Title":"Dub B","Channels":6},{"Index":9,"Type":"Subtitle","Language":"rus","Codec":"srt"}]"#.utf8))
        func make(_ episode: JellyfinItem) -> PlayerViewModel {
            let model = PlayerViewModel(item: episode, startFromBeginning: false, playbackService: route.session.playbackService,
                                        userID: profile.userID, preferences: app.playbackPreferences, trackMemory: TrackSelectionMemory(store: defaults))
            model.playbackUserRoute = route
            return model
        }
        let sender = make(title)
        let receiver = make(JellyfinItem(id: "aa02", name: "Next", type: .episode, seriesId: "beef"))
        let key = try #require(sender.memoryScopeKey)
        sender.trackMemory?.recordAudio(TrackSelectionMatcher.audioSignature(tracks[1], in: tracks), for: key)
        sender.trackMemory?.recordSubtitleOffset(2, for: key)
        sender.subtitleStreams = [tracks[2]]
        sender.selectSubtitleTrack(id: nil, userInitiated: true)
        let until = ContinuousClock.now.advanced(by: .seconds(2))
        while http.document == nil && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(5)) }
        #expect(http.writes == ["/DisplayPreferences/beef"])
        #expect(http.document?.selection?.subtitleOffset == nil)
        #expect(receiver.trackMemory?.entry(for: key) == nil)
        await receiver.restoreSharedTracks()
        let restored = try #require(receiver.trackMemory?.entry(for: key))
        #expect(restored.subtitle == .off)
        #expect(TrackSelectionMatcher.serverAudioIndex(entry: restored, mediaStreams: tracks) == 7)
        #expect(TrackSelectionMatcher.plan(entry: restored, subtitleStreams: [tracks[2]], audioTracks: []).subtitle == .off)
        let newer = Date().addingTimeInterval(30)
        receiver.trackMemory?.recordSubtitle(.track(TrackSelectionMatcher.subtitleSignature(tracks[2])), for: key, now: newer)
        await receiver.restoreSharedTracks()
        #expect(receiver.trackMemory?.entry(for: key)?.updatedAt == newer)
        let count = http.reads.count
        app.playbackPreferences.rememberTrackSelections = false
        await receiver.restoreSharedTracks()
        #expect(http.reads.count == count)
        app.playbackPreferences.rememberTrackSelections = true
        app.sessionRegistry.apply(active: (server, "other"), secondaries: [], baseURL: { $0.url })
        await receiver.restoreSharedTracks()
        #expect(http.reads.count == count)
    }
}
