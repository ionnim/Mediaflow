import CryptoKit
import Foundation
import MediaflowAI
import Testing
@testable import Mediaflow

@MainActor
struct AssistantModelStoreTests {
    @Test func diagnosticsAreOffByDefaultAndPersistWithoutChangingModelRevision() throws {
        let fixture = try Fixture(models: [])
        defer { fixture.cleanUp() }
        let store = fixture.store()
        let revision = store.revision
        #expect(!store.showsSearchDiagnostics)
        store.showsSearchDiagnostics = true
        #expect(store.revision == revision)
        let restored = fixture.store()
        #expect(restored.showsSearchDiagnostics)
        restored.showsSearchDiagnostics = false
        #expect(!fixture.store().showsSearchDiagnostics)
    }

    @Test func downloadsThenSwitchesAndDeletesModels() async throws {
        let fixture = try Fixture(models: [.qwen, .embedding])
        defer { fixture.cleanUp() }
        let store = fixture.store()
        #expect(store.selected == nil)
        #expect(store.status(of: .qwen) == .available)
        store.select(.qwen)
        #expect(store.selected == nil)

        store.download(.qwen)
        await wait(for: .installed, model: .qwen, store: store)
        #expect(store.selected == nil)
        let first = try #require(store.installedURL(for: .qwen))
        #expect(try Data(contentsOf: first) == AssistantFixtureProtocol.contents)
        store.select(.qwen)

        store.download(.embedding)
        await wait(for: .installed, model: .embedding, store: store)
        #expect(store.selected == .qwen)
        let revision = store.revision
        store.select(.embedding)
        #expect(store.selected == .embedding)
        #expect(store.revision != revision)
        try store.remove(.qwen)
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(store.selected == .embedding)

        let restored = fixture.store()
        #expect(restored.selected == .embedding)
        let second = try #require(restored.installedURL(for: .embedding))
        try restored.remove(.embedding)
        #expect(restored.selected == nil)
        #expect(restored.status(of: .embedding) == .available)
        #expect(!FileManager.default.fileExists(atPath: second.path))
        #expect(fixture.store().selected == nil)
    }

    @Test func rejectsWrongChecksumAndAllowsRetry() async throws {
        let fixture = try Fixture(models: [.qwen], sha256: String(repeating: "0", count: 64))
        defer { fixture.cleanUp() }
        let store = fixture.store()
        for _ in 0..<2 {
            store.download(.qwen)
            await wait(for: .failed(.integrity), model: .qwen, store: store)
            #expect(store.installedURL(for: .qwen) == nil)
            store.select(.qwen)
            #expect(store.selected == nil)
        }
    }

    @Test func cancelsPendingDownloadWithoutSelectingIt() async throws {
        let fixture = try Fixture(models: [.bonsai], waitsForResponse: true)
        defer { fixture.cleanUp() }
        let store = fixture.store()
        store.download(.bonsai)
        #expect(store.status(of: .bonsai) == .downloading(.init()))
        store.cancel(.bonsai)
        #expect(store.status(of: .bonsai) == .available)
        #expect(store.selected == nil)
    }

    @Test func downloadSpeedUsesRecentBytesAndResetsIfTransferRestarts() throws {
        let start = ContinuousClock.now
        let first = try #require(AssistantModelDownloadProgress().recording(receivedBytes: 40_000_000, at: start))
        #expect(first.recentSpeed(at: start) == nil)
        #expect(first.recording(receivedBytes: 41_000_000, at: start + .milliseconds(200)) == nil)

        let next = try #require(first.recording(receivedBytes: 43_000_000, at: start + .milliseconds(750)))
        #expect(next.receivedBytes == 43_000_000)
        #expect(next.recentSpeed(at: start + .seconds(1)) == 4_000_000)
        #expect(next.recentSpeed(at: start + .seconds(5)) == nil)

        let restarted = try #require(next.recording(receivedBytes: 200_000, at: start + .seconds(2)))
        #expect(restarted.receivedBytes == 200_000)
        #expect(restarted.recentSpeed(at: start + .seconds(2)) == nil)
    }

    @Test func liveActivityShowsBytesAndSpeedUntilChecksumValidationFinishes() throws {
        let now = ContinuousClock.now
        let progress = AssistantModelDownloadProgress(receivedBytes: 500, bytesPerSecond: 100, sampledAt: now)
        let download = try #require(AssistantModelStore.activityDisplay(for: [.bonsai: .downloading(progress)],
                                                                        expectedBytes: { _ in 1_000 }, now: now))
        #expect(download.title.contains(AssistantModel.bonsai.asset.name))
        #expect(download.subtitle.contains(assistantModelSize(100)))
        #expect(download.completed == 500 && download.total == 1_000)
        #expect(download.completion == nil)

        let validating = try #require(AssistantModelStore.activityDisplay(for: [.bonsai: .verifying, .qwen: .installed],
                                                                          expectedBytes: { _ in 1_000 }))
        #expect(validating.completed == 1_980 && validating.total == 2_000)
        #expect(validating.completion == nil)
        let installed = try #require(AssistantModelStore.activityDisplay(for: [.bonsai: .installed], expectedBytes: { _ in 1_000 }))
        #expect(installed.completed == installed.total && installed.completion == .success)
        let failed = try #require(AssistantModelStore.activityDisplay(for: [.bonsai: .failed(.integrity)], expectedBytes: { _ in 1_000 }))
        #expect(failed.completion == .failure)
    }

    @Test(arguments: [AssistantModel.harrier, .qwen, .bonsai])
    func mirrorLeaseBindsToCatalogAndAdmittedServerRoute(_ selected: AssistantModel) throws {
        let asset = selected.asset
        let key = String(repeating: "a", count: 64)
        let url = URL(string: "https://assistant.fixture.test/jellyfin/")!
        let model = AssistantModelLease.Asset(id: selected.id, format: asset.format, version: asset.revision,
                                              bytes: asset.bytes, sha256: asset.sha256)
        let lease = AssistantModelLease(schemaVersion: 1, model: model, key: key)
        let request = try #require(lease.downloadRequest(for: selected, at: url))
        #expect(request.url?.path == "/jellyfin/Mediaflow/v1/models/\(selected.id)/file")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + key)
        #expect(lease.downloadRequest(for: .ministral, at: url) == nil)
        #expect(AssistantModelLease(schemaVersion: 2, model: model, key: key).downloadRequest(for: selected, at: url) == nil)
    }

    @Test func unavailableMirrorRetriesTheVerifiedCatalogDownload() async throws {
        let fixture = try Fixture(models: [.qwen])
        defer { fixture.cleanUp() }
        let store = fixture.store()
        var mirror = URLRequest(url: URL(string: "https://assistant.fixture.test/missing")!)
        mirror.setValue("Bearer fixture", forHTTPHeaderField: "Authorization")
        store.download(.qwen, mirror: mirror, scope: "fixture")
        await wait(for: .installed, model: .qwen, store: store)
        #expect(store.selected == nil)
    }

    @Test func catalogIncludesExactRequestedVariants() {
        let models = AssistantModel.allCases
        #expect(models.count == 9)
        #expect(Set(models.map { $0.asset.downloadURL }).count == 9)
        #expect(models.allSatisfy { $0.asset.sha256.count == 64 && $0.asset.bytes > 0 })
        #expect(AssistantModel.qwen.asset.format == "Q5_K_M")
        #expect(AssistantModel.vikhr.asset.format == "Q5_K_M")
        #expect(AssistantModel.empero.asset.format == "Q4_K_M")
        #expect(AssistantModel.bonsai.asset.format == "Q2_0")
        #expect(AssistantModel.harrier.asset.bytes == 299_746_688)
    }

    @Test func legacyHarrierIsRetiredWithoutChangingTheRankingModel() async throws {
        let fixture = try Fixture(models: [.bonsai, .harrier])
        defer { fixture.cleanUp() }
        let store = fixture.store()
        store.download(.bonsai)
        await wait(for: .installed, model: .bonsai, store: store)
        store.select(.bonsai)
        let legacy = fixture.directory.appendingPathComponent("harrier")
        let resume = fixture.directory.appendingPathComponent(".harrier.resume")
        let attempt = AssistantTransferTag(model: .harrier)
        let staged = attempt.stagingURL(in: fixture.directory)
        for file in [legacy, resume, staged] { try AssistantFixtureProtocol.contents.write(to: file) }
        fixture.defaults.set("harrier", forKey: "assistant.libraryIndex.selection")
        fixture.defaults.set(["harrier": attempt.attempt.uuidString], forKey: "assistant.localModel.transfers")
        let restored = fixture.store()
        #expect(restored.selected == .bonsai)
        #expect(restored.installedURL(for: .bonsai) != nil)
        #expect(fixture.defaults.string(forKey: "assistant.libraryIndex.selection") == nil)
        for file in [legacy, resume, staged] { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        restored.download(.harrier)
        restored.select(.harrier)
        #expect(restored.status(of: .harrier) == .available)
        #expect(restored.selected == .bonsai)
    }

    @Test func serverQueriesRequireOptInForEachProfileAndServer() throws {
        let fixture = try Fixture(models: [])
        defer { fixture.cleanUp() }
        let store = fixture.store()
        let profile = ProfileKey(serverID: "a", userID: "b")
        #expect(!store.allowsServerQuery(for: profile))
        store.setServerQuery(true, for: profile)
        let restored = fixture.store()
        #expect(restored.allowsServerQuery(for: profile))
        #expect(!restored.allowsServerQuery(for: ProfileKey(serverID: "c", userID: "b")))
        #expect(!restored.allowsServerQuery(for: ProfileKey(serverID: "a", userID: "c")))
        restored.setServerQuery(false, for: profile)
        #expect(!fixture.store().allowsServerQuery(for: profile))
    }

    private func wait(for expected: AssistantModelStore.Status, model: AssistantModel, store: AssistantModelStore) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.status(of: model) != expected, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(store.status(of: model) == expected)
    }

    private struct Fixture {
        let identifier = "AssistantModelStoreTests.\(UUID().uuidString)"
        let directory: URL
        let defaults: UserDefaults
        let files: [AssistantModel: AssistantModelFile]

        init(models: [AssistantModel], sha256: String? = nil, waitsForResponse: Bool = false) throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(identifier)
            defaults = try #require(UserDefaults(suiteName: identifier))
            let bytes = AssistantFixtureProtocol.contents
            let hash = sha256 ?? SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let path = waitsForResponse ? "waiting" : "model"
            files = Dictionary(uniqueKeysWithValues: models.map { model in
                (model, .init(url: URL(string: "https://assistant.fixture.test/\(path)")!, name: model.rawValue,
                              bytes: Int64(bytes.count), sha256: hash))
            })
        }

        func store() -> AssistantModelStore {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [AssistantFixtureProtocol.self]
            return AssistantModelStore(directory: directory, defaults: defaults, configuration: configuration, files: files)
        }

        func cleanUp() {
            defaults.removePersistentDomain(forName: identifier)
            try? FileManager.default.removeItem(at: directory)
        }
    }
}

private nonisolated final class AssistantFixtureProtocol: URLProtocol, @unchecked Sendable {
    static let contents = Data("Mediaflow model transfer fixture".utf8)

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "assistant.fixture.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, url.lastPathComponent != "waiting",
              let response = HTTPURLResponse(url: url, statusCode: url.lastPathComponent == "missing" ? 404 : 200, httpVersion: "HTTP/1.1",
                                            headerFields: ["Content-Length": String(Self.contents.count)]) else {
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.contents)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
