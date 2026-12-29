import Foundation
import Testing
@testable import Mediaflow

/// Audit wave 2, shared root cause 1: every service reads the live client's token and address when a
/// request is sent, so work that finishes after a profile or server switch wrote into the new one.
@Suite("Session-bound reports", .serialized)
@MainActor
struct SessionBoundReportTests {
    @Test func aServerThatLeftTheRegistryResolvesToNothing() {
        let http = HTTPClient()
        let live = JellyfinClient(httpClient: http)
        let registry = ServerSessionRegistry(activeClient: live, httpClient: http)
        let server = JellyfinServer(id: "a", name: "a", internalURL: URL(string: "http://a.lan:8096"), externalURL: nil)
        registry.apply(active: (server, "u-a"), secondaries: [], baseURL: { $0.url })
        #expect(registry.resolve(serverID: "a") === registry.active)
        #expect(registry.resolve(serverID: nil) === registry.active)
        #expect(registry.resolve(serverID: "left") == nil)
    }

    /// FR-NET-1, the app shape: enforced gate, one live client, the profile picked next takes the
    /// token over while the stop still waits for the address to prove itself.
    @Test func aStopWaitingForTheAddressDoesNotGoOutWithTheNextProfilesToken() async throws {
        let http = RecordingHTTPClient()
        let container = DependencyContainer(
            keychainService: InMemoryKeychain(),
            httpClient: http,
            defaults: UserDefaults(suiteName: "fr-net-1-\(UUID().uuidString)")!
        )
        container.verifiesServerIdentity = true
        container.currentPathReading = { nil }
        container.jellyfinProbe = { _, _ in false }
        let proven = RouteTestFlag()
        container.jellyfinIdentity = { _, _ in
            while await !(MainActor.run { proven.value }) { try? await Task.sleep(for: .milliseconds(10)) }
            return .matches
        }
        let server = JellyfinServer(id: "srv", name: "Home", internalURL: URL(string: "http://10.0.0.2:8096"), externalURL: nil)
        let parent = try JSONDecoder().decode(JellyfinUser.self, from: Data(#"{"Id":"parent","Name":"P","ServerId":"srv"}"#.utf8))
        try container.saveSession(server: server, user: parent, token: "tok-parent")
        #expect(container.jellyfinClient.verifiedBaseURL == nil)

        let service = container.sessionBoundReportService(for: container.jellyfinPlaybackService)
        let stop = Task {
            try? await service.reportPlaybackStopped(
                PlaybackStopReport(itemId: "A", mediaSourceId: "src", playSessionId: "ps", positionTicks: 1, liveStreamId: nil))
        }
        try? await Task.sleep(for: .milliseconds(50))
        try container.switchToUser(
            RememberedUser(id: "child", serverID: "srv", name: "C", imageTag: nil, token: "tok-child"), server: server)
        proven.value = true
        await stop.value
        try? await Task.sleep(for: .milliseconds(200))

        #expect(!http.sent.filter { $0.path == "/Sessions/Playing/Stopped" }
            .contains { $0.headers["Authorization"]?.contains("tok-child") == true })
    }

    // MARK: SHELL-203

    @Test func aDownloadSyncDoesNotWriteIntoTheProfileThatTookOver() async throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BoundSync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(paths: DownloadPaths(root: root))
        let a = ProfileKey(serverID: "s", userID: "a")
        let b = ProfileKey(serverID: "s", userID: "b")
        for profile in [a, b] {
            store.activate(profile)
            var m = DownloadManifest(itemID: "X", seriesID: nil, seasonID: nil, quality: .original, route: .original,
                                     mediaSourceID: "src", audioStreamIndex: nil, playSessionID: nil, state: .queued, createdAt: t0)
            m.transition(to: .downloading)
            m.transition(to: .complete)
            let item = try JSONDecoder().decode(JellyfinItem.self, from: Data(#"{"Id":"X","Name":"x","Type":"Movie"}"#.utf8))
            let src = try JSONDecoder().decode(PlaybackMediaSource.self, from: Data(#"{"Id":"src"}"#.utf8))
            try store.create(m, snapshot: DownloadSnapshot(item: item, series: nil, season: nil, source: src))
        }
        store.activate(a)

        let gate = TestGate()
        let service = GatedUserDataService(gate: gate)
        let sync = DownloadProgressSync(store: store, service: service, userID: "a")
        let run = Task { await sync.run() }
        await gate.arrival(1)
        store.activate(b)
        gate.open()
        await run.value

        #expect(store.item("X")?.manifest.progress.positionTicks == 0)
        #expect(store.manifest(serverID: "s", userID: "b", itemID: "X")?.progress.positionTicks == 0)
        #expect(store.manifest(serverID: "s", userID: "a", itemID: "X")?.progress.positionTicks == 0)
    }
}

private final class GatedUserDataService: UserItemDataServing, @unchecked Sendable {
    let gate: TestGate
    init(gate: TestGate) { self.gate = gate }
    func userData(itemID: String, userID: String) async throws -> UserItemData {
        await gate.pass()
        return try JSONDecoder().decode(
            UserItemData.self,
            from: Data(#"{"PlaybackPositionTicks":777,"Played":true,"LastPlayedDate":"2027-01-15T09:00:00.0000000Z"}"#.utf8))
    }
    func updateUserData(itemID: String, userID: String, positionTicks: Int64, played: Bool, lastPlayed: Date) async throws {}
}
