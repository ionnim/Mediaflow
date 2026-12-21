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
