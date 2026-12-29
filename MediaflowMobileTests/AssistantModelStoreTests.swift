import CryptoKit
import Foundation
import FoundationModels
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
        let fixture = try Fixture(models: AssistantModel.recommendationModels)
        defer { fixture.cleanUp() }
        let store = fixture.store()
        #expect(store.selected == nil)
        #expect(store.installedModels.isEmpty)
        #expect(store.installedBytes == 0)
        store.select(.qwen)
        #expect(store.selected == nil)

        for (index, model) in AssistantModel.recommendationModels.enumerated() {
            let revision = store.revision
            store.download(model)
            await wait(for: .installed, model: model, store: store)
            #expect(store.selected == model)
            #expect(store.revision != revision)
            #expect(store.installedBytes == Int64((index + 1) * AssistantFixtureProtocol.contents.count))
            let file = try #require(store.installedURL(for: model))
            #expect(try Data(contentsOf: file) == AssistantFixtureProtocol.contents)
        }
        #expect(store.installedModels == AssistantModel.recommendationModels)
        #expect(fixture.store().selected == .ministral)
        store.select(.bonsai)
        try store.remove(.qwen)
        #expect(store.selected == .bonsai)
        let restored = fixture.store()
        #expect(restored.selected == .bonsai)
        let file = try #require(restored.installedURL(for: .bonsai))
        try restored.remove(.bonsai)
        #expect(restored.selected == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(fixture.store().selected == nil)
        #expect(restored.installedModels == [.gemmaLite, .ministral])
    }

    @Test(arguments: [AssistantModel.vikhr, .empero, .gemmaGGUF, .embedding])
    func previousDownloadsRemainDeletableOnly(_ model: AssistantModel) throws {
        let fixture = try Fixture(models: [model])
        defer { fixture.cleanUp() }
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        let asset = try #require(fixture.files[model])
        let target = fixture.directory.appendingPathComponent(asset.name)
        try AssistantFixtureProtocol.contents.write(to: target)
        fixture.defaults.set([model.rawValue: asset.sha256], forKey: "assistant.localModel.verified")
        fixture.defaults.set(model.rawValue, forKey: "assistant.localModel.selection")
        let store = fixture.store()
        #expect(store.installedModels == [model])
        #expect(store.selected == nil)
        store.select(model)
        #expect(store.selected == nil)
        try store.remove(model)
        #expect(store.installedBytes == 0)
        #expect(!FileManager.default.fileExists(atPath: target.path))
        store.download(model)
        #expect(store.status(of: model) == .available)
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

    @Test(arguments: AssistantModel.recommendationModels)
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
        #expect(lease.downloadRequest(for: .embedding, at: url) == nil)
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
        #expect(store.selected == .qwen)
    }

    @Test func catalogIncludesExactRequestedVariants() {
        let models = AssistantModel.recommendationModels
        #expect(models == [.qwen, .bonsai, .gemmaLite, .ministral])
        #expect(Set(models.map { $0.asset.downloadURL }).count == 4)
        #expect(models.allSatisfy { $0.asset.sha256.count == 64 && $0.asset.bytes > 0 })
        #expect(AssistantModel.qwen.asset.format == "Q5_K_M")
        #expect(AssistantModel.gemmaLite.asset.bytes == 2_481_831_936)
        #expect(AssistantModel.ministral.asset.format == "Q4_K_M")
        #expect(AssistantModel.bonsai.asset.format == "Q2_0")
        #expect(AssistantModel.harrier.asset.bytes == 1_198_183_680)
    }

    @Test func previousGemmaReceiptMovesToStorageWithoutCollidingWithNewDownload() throws {
        let catalog = AssistantModelFile.catalog
        #expect(catalog[.gemmaLite]?.name != catalog[.gemmaLiteLegacy]?.name)
        let fixture = try Fixture(models: [.gemmaLiteLegacy])
        defer { fixture.cleanUp() }
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        let asset = try #require(fixture.files[.gemmaLiteLegacy])
        let target = fixture.directory.appendingPathComponent(asset.name)
        try AssistantFixtureProtocol.contents.write(to: target)
        fixture.defaults.set(["gemmaLite": asset.sha256], forKey: "assistant.localModel.verified")
        let store = fixture.store()
        #expect(store.installedModels == [.gemmaLiteLegacy])
        #expect(store.installedURL(for: .gemmaLite) == nil)
        #expect(fixture.store().installedModels == [.gemmaLiteLegacy])
        try store.remove(.gemmaLiteLegacy)
        #expect(!FileManager.default.fileExists(atPath: target.path))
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

    @Test func automaticPrefersLastChoiceThenOtherCompatibleDownloads() async throws {
        let fixture = try Fixture(models: [.qwen, .bonsai, .ministral])
        defer { fixture.cleanUp() }
        let store = fixture.store()
        #expect(store.isAutomatic)
        #expect(store.effectiveModel == nil)
        for model: AssistantModel in [.qwen, .bonsai, .ministral] {
            store.download(model)
            await wait(for: .installed, model: model, store: store)
        }
        store.select(.bonsai)
        store.select(nil)
        let restored = fixture.store()
        #expect(restored.isAutomatic)
        #expect(restored.effectiveModel == .bonsai)
        #expect(restored.preferredModel(canRun: { $0 != .bonsai }) == .ministral)
        #expect(restored.preferredModel(canRun: { _ in false }) == nil)
        try restored.remove(.bonsai)
        #expect(restored.effectiveModel == .ministral)
        try restored.remove(.ministral)
        #expect(restored.effectiveModel == .qwen)
        try restored.remove(.qwen)
        #expect(fixture.store().effectiveModel == nil)
    }

    @Test func automaticAppleStatusMatchesTheActualRankingRequirements() {
        typealias Status = MobileMovieRecommendations.AppleReadiness
        #expect(Status.status(for: .available, supportsPrompt: true).fallbackProvider == .apple)
        #expect(Status.status(for: .available, supportsPrompt: false) == .unsupportedLanguage)
        #expect(Status.status(for: .unavailable(.deviceNotEligible), supportsPrompt: true) == .unsupportedDevice)
        #expect(Status.status(for: .unavailable(.appleIntelligenceNotEnabled), supportsPrompt: true) == .disabled)
        #expect(Status.status(for: .unavailable(.modelNotReady), supportsPrompt: true) == .preparing)
        for state: Status in [.unsupportedDevice, .disabled, .preparing, .unsupportedLanguage, .unavailable] {
            #expect(state.fallbackProvider == .metadata)
        }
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
