import Foundation
import Testing
@testable import Mediaflow

@MainActor
struct DownloadManagerTests {
    private let profile = ProfileKey(serverID: "srv", userID: "usr")

    private func makeManager(backend: FakeDownloadBackend = FakeDownloadBackend(),
                             transport: FakeDownloadTransport = FakeDownloadTransport()) -> (DownloadManager, DownloadStore, FakeDownloadTransport) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DM-\(UUID().uuidString)")
        let store = DownloadStore(paths: DownloadPaths(root: root))
        store.activate(profile)
        let manager = DownloadManager(store: store, backend: backend, transport: transport)
        return (manager, store, transport)
    }

    private func movie(_ id: String) -> JellyfinItem {
        try! JSONDecoder().decode(JellyfinItem.self, from: Data(#"{"Id":"\#(id)","Name":"M","Type":"Movie","RunTimeTicks":36000000000}"#.utf8))
    }

    @Test func cancelDeletesOnlyTheRequestingProfileAfterASwitch() async throws {
        let (manager, store, transport) = makeManager()
        defer { try? store.deleteAll() }
        let other = ProfileKey(serverID: profile.serverID, userID: "other")
        try await manager.enqueue(item: movie("same"), quality: .original)
        let first = try #require(store.item("same"))
        store.activate(other)
        let second = try store.create(first.manifest, snapshot: first.snapshot)
        let media = second.directory.appendingPathComponent("media.mkv")
        try Data(count: 16).write(to: media)
        store.activate(profile)
        transport.duringCancel = { store.activate(other) }
        await manager.cancel(itemID: "same")
        let preserved = FileManager.default.fileExists(atPath: media.path)
        let originalRemoved = !FileManager.default.fileExists(atPath: first.directory.path)
        print("MFPROBE profile otherPreserved=\(preserved) firstRemoved=\(originalRemoved)")
        #expect(preserved)
        #expect(originalRemoved)
    }

    @Test(arguments: [DownloadManager.Action.pause, .cancel, .restart])
    func batchKeepsItsProfileDuringCancellation(action: DownloadManager.Action) async throws {
        let (manager, store, transport) = makeManager()
        defer { try? store.deleteAll() }
        let other = ProfileKey(serverID: "another-server", userID: profile.userID)
        let ids = ["a", "b", "c"]
        for id in ids { try await manager.enqueue(item: movie(id), quality: .original) }
        store.activate(other)
        for id in ids { try await manager.enqueue(item: movie(id), quality: .original) }
        let otherTags = Set(transport.started.suffix(2).map(\.tag))
        let tag = try #require(otherTags.first { $0.itemID == "a" })
        await manager.handle(event: .progress(tag, written: 9, expected: 10))
        let preserved = store.items.mapValues(\.manifest)
        store.activate(profile)
        #expect(manager.liveProgress["a"] == nil)
        transport.duringCancel = { store.activate(other) }
        transport.resumeDataOnCancel = Data([7])
        switch action {
        case .pause: await manager.pause(itemIDs: ids)
        case .cancel: await manager.cancel(itemIDs: ids)
        case .restart: await manager.applyNetworkPolicy()
        }
        #expect(store.activeProfile == other)
        #expect(store.items.mapValues(\.manifest) == preserved)
        #expect(manager.liveProgress["a"] == 0.9)
        #expect(Set(transport.live.keys) == otherTags)
        #expect(transport.started.count == 4)
        store.activate(profile)
        switch action {
        case .cancel: #expect(store.items.isEmpty)
        case .pause, .restart:
            let expected: DownloadState = action == .pause ? .paused : .queued
            #expect(ids.allSatisfy { store.item($0)?.manifest.state == expected })
            let item = try #require(store.item("a"))
            #expect(try Data(contentsOf: item.directory.appendingPathComponent("resume.data")) == Data([7]))
        }
    }

    @Test func cancelDuringStopEncodingLeavesNewProfileAlone() async throws {
        let backend = FakeDownloadBackend()
        backend.sourceBitrate = 30_000_000
        backend.transcodingUrl = "/videos/a/stream.mp4"
        let (manager, store, _) = makeManager(backend: backend)
        defer { try? store.deleteAll() }
        let other = ProfileKey(serverID: profile.serverID, userID: "other")
        try await manager.enqueue(item: movie("a"), quality: .mbps4)
        store.activate(other)
        try await manager.enqueue(item: movie("a"), quality: .mbps4)
        let preserved = try #require(store.item("a")?.manifest)
        store.activate(profile)
        backend.duringStopEncoding = { store.activate(other) }
        await manager.cancel(itemID: "a")
        #expect(backend.killedSessions == ["ps-a"])
        #expect(store.activeProfile == other)
        #expect(store.item("a")?.manifest == preserved)
        store.activate(profile)
        #expect(store.item("a") == nil)
    }

    @Test func removingCompletedEpisodesSkipsTheBackgroundSessions() async throws {
        let (manager, store, transport) = makeManager()
        defer { try? store.deleteAll() }
        let ids = ["a", "b", "c"]
        for id in ids {
            try await manager.enqueue(item: movie(id), quality: .original)
            let tag = try #require(transport.started.last?.tag)
            let directory = try #require(store.item(id)?.directory)
            let moved = directory.appendingPathComponent(tag.mediaFileName)
            try Data(count: 2).write(to: moved)
            transport.live[tag] = nil
            await manager.handle(event: .finished(tag, status: 200, movedTo: moved))
            #expect(store.completedItem(id) != nil)
        }
        var cancellations = 0
        transport.duringCancel = { cancellations += 1 }
        await manager.cancel(itemIDs: ids)
        #expect(store.items.isEmpty)
        #expect(cancellations == 0)
    }

    @Test func aLegacyTaskAndItsFileSurviveRelaunch() async throws {
        let (manager, store, transport) = makeManager()
        defer { try? store.deleteAll() }
        try await manager.enqueue(item: movie("legacy"), quality: .original)
        try store.update(itemID: "legacy") { $0.downloadID = nil }
        let legacy = try #require(DownloadTaskTag(encoded: "\(AppBrand.previousDownloadTag)|srv|usr|legacy|mkv"))
        transport.live = [legacy: 1]
        store.activate(profile)
        await manager.reattach()
        #expect(transport.started.count == 1)
        let directory = try #require(store.item("legacy")?.directory)
        try Data(count: 2).write(to: directory.appendingPathComponent("media.mkv"))
        transport.live = [:]
        await manager.reattach()
        #expect(store.completedItem("legacy")?.manifest.mediaFileName == "media.mkv")
    }

    @Test func backgroundFinishKeepsFileWhileManifestIsUnavailable() async throws {
        let (manager, store, transport) = makeManager()
        defer { try? store.deleteAll() }
        try await manager.enqueue(item: movie("a"), quality: .original)
        let tag = try #require(transport.started.first?.tag)
        let directory = try #require(store.item("a")?.directory)
        let manifest = directory.appendingPathComponent(DownloadPaths.manifestName)
        let backup = directory.appendingPathComponent("manifest.saved")
        let moved = directory.appendingPathComponent(tag.mediaFileName)
        try Data([1]).write(to: moved)
        transport.live = [:]
        store.activate(nil)
        try FileManager.default.moveItem(at: manifest, to: backup)
        await manager.handle(event: .finished(tag, status: 200, movedTo: moved))
        #expect(FileManager.default.fileExists(atPath: moved.path))
        try FileManager.default.moveItem(at: backup, to: manifest)
        store.activate(profile)
        await manager.reattach()
        #expect(transport.started.count == 1)
        #expect(store.completedItem("a")?.manifest.mediaFileName == tag.mediaFileName)
    }

    @Test func queueWriteFailureDoesNotStartUntrackedTaskOrConsumeResumeData() async throws {
        let (manager, store, transport) = makeManager()
        defer { try? store.deleteAll() }
        try await manager.enqueue(item: movie("a"), quality: .original)
        transport.resumeDataOnCancel = Data([7])
        await manager.pause(itemID: "a")
        try store.update(itemID: "a") { $0.transition(to: .queued) }
        let directory = try #require(store.item("a")?.directory)
        let manifest = directory.appendingPathComponent(DownloadPaths.manifestName)
        try FileManager.default.moveItem(at: manifest, to: directory.appendingPathComponent("manifest.saved"))
        // Force an atomic write to fail without changing permissions outside the fixture.
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
        manager.serversChanged()
        #expect(transport.started.count == 1)
        #expect(transport.live.isEmpty)
        #expect(store.item("a")?.manifest.state == .queued)
        #expect(try Data(contentsOf: directory.appendingPathComponent("resume.data")) == Data([7]))
    }

    @Test func lateCancellationAndBackgroundEventsLeaveNewDownloadAlone() async throws {
        let (manager, store, transport) = makeManager()
        defer { try? store.deleteAll() }
        try await manager.enqueue(item: movie("a"), quality: .original)
        let old = try #require(transport.started.first?.tag)
        #expect(old.downloadID != nil)
        #expect(DownloadTaskTag(encoded: old.encoded) == old)
        let first = try #require(store.item("a"))
        var replacement = first.manifest
        replacement.downloadID = UUID()
        let replacementManifest = replacement
        transport.duringCancel = {
            try? store.delete(itemID: "a")
            _ = try? store.create(replacementManifest, snapshot: first.snapshot)
        }
        await manager.cancel(itemID: "a")
        #expect(store.item("a")?.manifest == replacement)
        let moved = first.directory.appendingPathComponent(old.mediaFileName)
        try Data(count: 12).write(to: moved)
        await manager.handle(event: .progress(old, written: 1, expected: 2))
        await manager.handle(event: .failed(old, resumeData: Data([1]), cancelled: false))
        await manager.handle(event: .finished(old, status: 200, movedTo: moved))
        #expect(manager.liveProgress["a"] == nil)
        #expect(store.item("a")?.manifest == replacement)
        #expect(!FileManager.default.fileExists(atPath: moved.path))
        #expect(!FileManager.default.fileExists(atPath: first.directory.appendingPathComponent("resume.data").path))
    }

    @Test func auditDownloadDiskUsage() async throws {
        let (_, store, _) = makeManager()
        defer { try? store.deleteAll() }
        let dir = store.paths.profileDirectory(serverID: profile.serverID, userID: profile.userID)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var count = 0
        for n in [0, 50, 500] {
            for i in count..<n {
                let folder = dir.appendingPathComponent(String(i))
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                for name in [DownloadPaths.manifestName, DownloadPaths.snapshotName, "media.mkv"] {
                    try Data(count: 1024).write(to: folder.appendingPathComponent(name))
                }
            }
            count = n
            var times = [Double]()
            for _ in 0..<8 {
                let start = ProcessInfo.processInfo.systemUptime
                let result = await store.profileUsage(serverID: profile.serverID, userID: profile.userID)
                times.append(1000 * (ProcessInfo.processInfo.systemUptime - start))
                #expect(result?.items == n)
            }
            print("MFPROBE usage n=\(n) ms=\(times)")
        }
    }

    @Test func enqueueStoresTheSnapshotAndStartsTheTask() async throws {
        let (manager, store, transport) = makeManager()
        try await manager.enqueue(item: movie("a"), quality: .original)
        #expect(store.item("a")?.manifest.state == .downloading)
        #expect(store.item("a")?.manifest.route == .original)
        #expect(transport.started.map(\.tag.itemID) == ["a"])
        #expect(transport.started.first?.request.value(forHTTPHeaderField: "Authorization") == "MediaBrowser Token=\"T\"")
        #expect(transport.started.first?.request.url?.query == nil)
    }

    @Test func enqueueRefusesWithoutSpace() async {
        let backend = FakeDownloadBackend()
        backend.available = 10
        let (manager, store, transport) = makeManager(backend: backend)
        await #expect(throws: DownloadEnqueueError.noSpace) {
            try await manager.enqueue(item: movie("a"), quality: .original)
        }
        #expect(store.item("a") == nil)
        #expect(transport.started.isEmpty)
    }

    @Test func deniedProfileCannotQueueOriginalOrReducedQualityFiles() async {
        let backend = FakeDownloadBackend()
        backend.canDownloadMedia = false
        let (manager, store, transport) = makeManager(backend: backend)
        for quality: StreamingQuality in [.original, .mbps4] {
            await #expect(throws: DownloadEnqueueError.notAllowed) {
                try await manager.enqueue(item: movie("denied"), quality: quality)
            }
        }
        #expect(store.items.isEmpty)
        #expect(transport.started.isEmpty)
    }

    @Test func aThirdOriginalWaits() async throws {
        let (manager, store, transport) = makeManager()
        for id in ["a", "b", "c"] { try await manager.enqueue(item: movie(id), quality: .original) }
        #expect(transport.started.count == 2)
        #expect(store.item("c")?.manifest.state == .queued)
    }

    @Test func finishingMovesTheFileAndStartsTheNext() async throws {
        let (manager, store, transport) = makeManager()
        for id in ["a", "b", "c"] { try await manager.enqueue(item: movie(id), quality: .original) }
        let tag = transport.started[0].tag
        let dir = store.item("a")!.directory
        let moved = dir.appendingPathComponent("media.mkv")
        try Data(count: 10).write(to: moved)
        await manager.handle(event: .finished(tag, status: 200, movedTo: moved))
        #expect(store.item("a")?.manifest.state == .complete)
        #expect(store.item("a")?.manifest.mediaFileName == "media.mkv")
        #expect(store.completedItem("a") != nil)
        #expect(transport.started.map(\.tag.itemID) == ["a", "b", "c"])
    }

    @Test func finishWithForbiddenMarksNotAllowed() async throws {
        let (manager, store, transport) = makeManager()
        try await manager.enqueue(item: movie("a"), quality: .original)
        await manager.handle(event: .finished(transport.started[0].tag, status: 403, movedTo: nil))
        #expect(store.item("a")?.manifest.state == .failed)
        #expect(store.item("a")?.manifest.failure == .notAllowed)
    }

    @Test func aNetworkFailureKeepsResumeDataForOriginals() async throws {
        let (manager, store, transport) = makeManager()
        try await manager.enqueue(item: movie("a"), quality: .original)
        await manager.handle(event: .failed(transport.started[0].tag, resumeData: Data([1, 2, 3]), cancelled: false))
        #expect(store.item("a")?.manifest.state == .failed)
        #expect(store.item("a")?.manifest.failure == .network)
        manager.retry(itemID: "a")
        #expect(transport.started.last?.resumeData == Data([1, 2, 3]))
    }

    @Test func pauseAndResume() async throws {
        let (manager, store, transport) = makeManager()
        try await manager.enqueue(item: movie("a"), quality: .original)
        transport.resumeDataOnCancel = Data([9])
        await manager.pause(itemID: "a")
        #expect(store.item("a")?.manifest.state == .paused)
        manager.resume(itemID: "a")
        #expect(store.item("a")?.manifest.state == .downloading)
        #expect(transport.started.last?.resumeData == Data([9]))
    }

    @Test func aTranscodeRestartsFromZeroAndKillsItsEncodeOnCancel() async throws {
        let backend = FakeDownloadBackend()
        backend.sourceBitrate = 30_000_000
        backend.transcodingUrl = "/videos/a/stream.mp4?MediaSourceId=src&api_key=T"
        let (manager, store, transport) = makeManager(backend: backend)
        try await manager.enqueue(item: movie("a"), quality: .mbps4)
        #expect(store.item("a")?.manifest.route == .transcode)
        await manager.handle(event: .failed(transport.started[0].tag, resumeData: Data([1]), cancelled: false))
        manager.retry(itemID: "a")
        #expect(transport.started.last?.resumeData == nil)
        await manager.cancel(itemID: "a")
        #expect(backend.killedSessions == ["ps-a"])
        #expect(store.item("a") == nil)
    }

    /// upstream #202: Jellyfin hands such a user a transcode URL but copies the video, so a rung
    /// would download the original under a size it never had.
    @Test func aUserWithoutVideoTranscodingDownloadsTheOriginalForAnyRung() async throws {
        let backend = FakeDownloadBackend()
        backend.sourceBitrate = 30_000_000
        backend.transcodingUrl = "/videos/a/stream.mp4?MediaSourceId=src&api_key=T"
        backend.canTranscodeVideo = false
        let (manager, store, _) = makeManager(backend: backend)
        try await manager.enqueue(item: movie("a"), quality: .mbps2)
        #expect(store.item("a")?.manifest.route == .original)
        #expect(store.item("a")?.manifest.quality == .original)
        #expect(store.item("a")?.manifest.expectedBytes == 1000)
    }

    @Test func unauthorizedRetryRebuildsTheRequest() async throws {
        let backend = FakeDownloadBackend()
        let (manager, store, transport) = makeManager(backend: backend)
        try await manager.enqueue(item: movie("a"), quality: .original)
        await manager.handle(event: .finished(transport.started[0].tag, status: 401, movedTo: nil))
        #expect(store.item("a")?.manifest.failure == .unauthorized)
        backend.authorization = "MediaBrowser Token=\"NEW\""
        manager.retry(itemID: "a")
        #expect(transport.started.last?.request.value(forHTTPHeaderField: "Authorization") == "MediaBrowser Token=\"NEW\"")
    }

    @Test func reattachRequeuesOrphans() async throws {
        let (manager, store, transport) = makeManager()
        try await manager.enqueue(item: movie("a"), quality: .original)
        transport.live = [:]
        let before = transport.started.count
        await manager.reattach()
        // orphaned "downloading" went back to the queue and was started again
        #expect(transport.started.count == before + 1)
        #expect(store.item("a")?.manifest.state == .downloading)
    }

    @Test func reattachKeepsLiveTasks() async throws {
        let (manager, _, transport) = makeManager()
        try await manager.enqueue(item: movie("a"), quality: .original)
        let before = transport.started.count
        await manager.reattach()
        #expect(transport.started.count == before)
    }

    @Test func enqueueDownloadsTheChosenVersionByItsOwnID() async throws {
        let backend = FakeDownloadBackend()
        let (manager, store, transport) = makeManager(backend: backend)
        try await manager.enqueue(item: movie("a"), quality: .original, mediaSourceID: "v2")
        #expect(backend.requestedSourceIDs.first == "v2")
        #expect(store.item("a")?.manifest.mediaSourceID == "v2")
        #expect(transport.started.first?.request.url?.path == "/Items/v2/Download")
    }

    @Test func enqueueWithoutAChoiceTakesTheBestVersion() async throws {
        let backend = FakeDownloadBackend()
        let (manager, store, transport) = makeManager(backend: backend)
        let item = try JSONDecoder().decode(JellyfinItem.self, from: Data(#"""
            {"Id":"a","Name":"M","Type":"Movie","RunTimeTicks":36000000000,"MediaSources":[
            {"Id":"a","MediaStreams":[{"Index":0,"Type":"Video","Width":1920,"Height":1080}]},
            {"Id":"uhd","MediaStreams":[{"Index":0,"Type":"Video","Width":3840,"Height":2160}]}]}
            """#.utf8))
        try await manager.enqueue(item: item, quality: .original)
        #expect(store.item("a")?.manifest.mediaSourceID == "uhd")
        #expect(transport.started.first?.request.url?.path == "/Items/uhd/Download")
    }

    @Test func enqueueOfASingleVersionKeepsTheItemPath() async throws {
        let backend = FakeDownloadBackend()
        let (manager, _, transport) = makeManager(backend: backend)
        try await manager.enqueue(item: movie("a"), quality: .original)
        #expect(backend.requestedSourceIDs.first == .some(nil))
        #expect(transport.started.first?.request.url?.path == "/Items/a/Download")
    }

    @Test func enqueueSeasonAddsEveryEpisodeOnce() async throws {
        let backend = FakeDownloadBackend()
        backend.seasonEpisodes = ["e1", "e2", "e3"]
        let (manager, store, _) = makeManager(backend: backend)
        try await manager.enqueueSeason(seriesID: "s", seasonID: "se", quality: .original)
        try await manager.enqueueSeason(seriesID: "s", seasonID: "se", quality: .original)
        #expect(Set(store.items.keys) == ["e1", "e2", "e3"])
    }

    @Test func preparedDownloadPinsTheAudioAndAnnouncesTheQueuedCopyBeforeTransfer() async throws {
        let backend = FakeDownloadBackend()
        backend.transcodingUrl = "/videos/m/stream.mp4?AudioStreamIndex=1"
        let (manager, store, transport) = makeManager(backend: backend)
        defer { try? store.deleteAll() }
        let context = try manager.optionsContext(serverID: nil)
        var queuedBeforeTransfer = false
        try await manager.enqueue([.init(item: movie("m"), tracks: .init(audioIndex: 1, subtitleIndices: []))],
                                  quality: .original, processTracks: true, context: context) {
            queuedBeforeTransfer = transport.started.isEmpty && store.item("m")?.manifest.state == .queued
        }
        #expect(queuedBeforeTransfer)
        #expect(backend.requestedAudioIndices.compactMap { $0 } == [1])
        #expect(store.item("m")?.manifest.route == .transcode)
        #expect(store.item("m")?.manifest.audioStreamIndex == 1)
        #expect(transport.started.first?.request.url?.path == "/videos/m/stream.mp4")
    }

    @Test func preparedDownloadDoesNotReplaceTheSelectedTracksWithTheOriginal() async throws {
        let (manager, store, transport) = makeManager()
        defer { try? store.deleteAll() }
        await #expect(throws: DownloadEnqueueError.noSource) {
            try await manager.enqueue(item: movie("m"), quality: .original, processTracks: true)
        }
        #expect(transport.started.isEmpty)
        #expect(store.items.isEmpty)
    }
}

@MainActor
final class FakeDownloadBackend: DownloadBackend {
    var available: Int64? = 1_000_000_000_000
    var authorization = "MediaBrowser Token=\"T\""
    var sourceBitrate = 8_000_000
    var transcodingUrl: String?
    var seasonEpisodes: [String] = []
    var killedSessions: [String] = []
    let baseURL: URL? = URL(string: "https://jf.example")
    var userIDOverride: String?
    var userID: String { userIDOverride ?? "usr" }
    let preferredAudioLanguage: String? = nil
    var versionOrder: VersionOrder = .quality
    var canTranscodeVideo = true
    var canDownloadMedia = true

    func playbackInfo(itemID: String, profile: [String: Any], mediaSourceID: String?, audioStreamIndex: Int?) async throws -> PlaybackInfoResponse {
        if yieldsInPlaybackInfo { try await Task.sleep(for: .milliseconds(20)) }
        if failingItemIDs.contains(itemID) { throw Refused() }
        let tc = transcodingUrl.map { #","TranscodingUrl":"\#($0)""# } ?? ""
        requestedSourceIDs.append(mediaSourceID)
        requestedAudioIndices.append(audioStreamIndex)
        let json = #"{"PlaySessionId":"ps-\#(itemID)","MediaSources":[{"Id":"\#(mediaSourceID ?? "src-\(itemID)")","Container":"mkv","Size":1000,"Bitrate":\#(sourceBitrate)\#(tc),"MediaStreams":[{"Index":0,"Type":"Video","Codec":"hevc"},{"Index":1,"Type":"Audio","Codec":"aac"}]}]}"#
        return try JSONDecoder().decode(PlaybackInfoResponse.self, from: Data(json.utf8))
    }
    func itemDetail(itemID: String) async throws -> JellyfinItem {
        try JSONDecoder().decode(JellyfinItem.self, from: Data(#"{"Id":"\#(itemID)","Name":"x","Type":"Movie","RunTimeTicks":36000000000}"#.utf8))
    }
    func seasonEpisodes(seriesID: String, seasonID: String) async throws -> [JellyfinItem] {
        try seasonEpisodes.map {
            try JSONDecoder().decode(JellyfinItem.self, from: Data(#"{"Id":"\#($0)","Name":"e","Type":"Episode","SeriesId":"s","SeasonId":"se","RunTimeTicks":18000000000}"#.utf8))
        }
    }
    func subtitleURL(itemID: String, mediaSourceID: String, stream: MediaStream) -> URL? { nil }
    func artworkURLs(for item: JellyfinItem) -> [DownloadArtwork: URL] { [:] }
    func fetch(_ request: URLRequest) async throws -> Data { Data() }
    func availableCapacity() -> Int64? { available }
    var duringStopEncoding: (() -> Void)?
    func stopEncoding(playSessionID: String) async {
        killedSessions.append(playSessionID)
        duringStopEncoding?()
    }
    var allowsCellular = false
    var probedDuration: Double?
    var yieldsInPlaybackInfo = false
    var failingItemIDs: Set<String> = []
    var requestedSourceIDs: [String?] = []
    var requestedAudioIndices: [Int?] = []
    struct Refused: Error {}
    func mediaDuration(of url: URL) async -> Double? { probedDuration }
}

@MainActor
final class FakeDownloadTransport: DownloadTransport {
    struct Start { let request: URLRequest; let resumeData: Data?; let tag: DownloadTaskTag; let allowsCellular: Bool }
    var started: [Start] = []
    var live: [DownloadTaskTag: Int] = [:]
    var duringCancel: (() -> Void)?
    var resumeDataOnCancel: Data?
    private var nextID = 1

    func start(request: URLRequest, resumeData: Data?, tag: DownloadTaskTag, allowsCellular: Bool) -> Int {
        started.append(Start(request: request, resumeData: resumeData, tag: tag, allowsCellular: allowsCellular))
        nextID += 1
        live[tag] = nextID
        return nextID
    }
    func cancel(tag: DownloadTaskTag, producingResumeData: Bool) async -> Data? {
        duringCancel?()
        live[tag] = nil
        return producingResumeData ? resumeDataOnCancel : nil
    }
    func liveTags() async -> Set<DownloadTaskTag> { Set(live.keys) }
    func cancelAll(where matches: @escaping @Sendable (DownloadTaskTag) -> Bool) async {
        for tag in live.keys where matches(tag) { live[tag] = nil }
    }
}
