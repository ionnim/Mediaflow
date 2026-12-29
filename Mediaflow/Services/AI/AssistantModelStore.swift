#if os(iOS) || os(tvOS)
import CryptoKit
import Foundation
import MediaflowAI
import Observation

nonisolated struct AssistantModelFile: Sendable {
    let url: URL
    let name: String
    let bytes: Int64
    let sha256: String

    static var catalog: [AssistantModel: Self] {
        Dictionary(uniqueKeysWithValues: AssistantModel.allCases.map { model in
            let asset = model.asset
            // The two Gemma releases have the same upstream filename. Keep the
            // verified earlier download visible and removable independently.
            let name = switch model {
            case .gemmaLite: "\(asset.sha256).litertlm"
            case .harrier: "harrier-oss-v1-270m-q8_0.gguf" // cleanup of pre-server downloads only
            default: asset.filename
            }
            return (model, .init(url: asset.downloadURL, name: name, bytes: asset.bytes, sha256: asset.sha256))
        })
    }
}

private nonisolated struct ModelLeaseEndpoint: APIEndpoint {
    let path: String
    let method = HTTPMethod.post
    let bypassesResponseCache = true
    let timeoutInterval: TimeInterval? = 4
}

nonisolated struct AssistantModelLease: Decodable {
    struct Asset: Decodable {
        let id: String
        let format: String
        let version: String
        let bytes: Int64
        let sha256: String
    }
    let schemaVersion: Int
    let model: Asset
    let key: String

    func downloadRequest(for selected: AssistantModel, at baseURL: URL) -> URLRequest? {
        let asset = selected.asset
        guard schemaVersion == 1, model.id == selected.rawValue, model.bytes == asset.bytes,
              model.sha256 == asset.sha256, model.format == asset.format,
              model.version == asset.revision, key.utf8.count == 64, key.allSatisfy(\.isHexDigit) else { return nil }
        // Only this server's fixed route may receive the short-lived, single-model lease.
        var request = URLRequest(url: baseURL.appendingPathComponent("Mediaflow/v1/models/\(selected.rawValue)/file"))
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }
}

@MainActor
@Observable
final class AssistantModelStore {
    #if os(iOS)
    static let downloadActivityIdentifier = "\(AppBrand.bundleIdentifier).assistant.downloads.progress"
    #endif

    private static let modelsRoot: URL = {
        #if os(tvOS)
        URL.cachesDirectory
        #else
        URL.applicationSupportDirectory
        #endif
    }()
    static let shared = AssistantModelStore(
        directory: modelsRoot.appendingPathComponent("AssistantModels", isDirectory: true),
        defaults: .standard,
        configuration: .background(withIdentifier: AssistantModelTransfer.sessionID),
        showsDownloadActivity: true
    )

    enum Status: Equatable {
        case available, downloading(AssistantModelDownloadProgress), verifying, installed, failed(Failure)
    }

    enum Failure: Equatable {
        case download, interrupted, insufficientStorage, integrity, storage
    }

    private(set) var selected: AssistantModel?
    var installedModels: [AssistantModel] {
        AssistantModel.allCases.filter { installedURL(for: $0) != nil }
    }

    var installedBytes: Int64 {
        installedModels.reduce(0) { $0 + (files[$1]?.bytes ?? 0) }
    }

    // A nil selection is a persistent mode, even while a downloaded model is in use.
    private var recentSelections: [AssistantModel] = []

    var isAutomatic: Bool { selected.map(isSelected) != true }

    var effectiveModel: AssistantModel? {
        preferredModel { MobileMovieRecommendations.hasMemory(for: $0) }
    }

    func preferredModel(canRun: (AssistantModel) -> Bool) -> AssistantModel? {
        if let selected, isSelected(selected) { return selected }
        return recentSelections.first { model in
            model.hasRuntime && installedURL(for: model) != nil && canRun(model)
        }
    }

    private func remember(_ model: AssistantModel) {
        recentSelections.removeAll { $0 == model }
        recentSelections.insert(model, at: 0)
        defaults.set(recentSelections.map(\.rawValue), forKey: Self.recencyKey)
    }

    private(set) var revision = UUID()
    var showsSearchDiagnostics: Bool {
        didSet { defaults.set(showsSearchDiagnostics, forKey: Self.searchDiagnosticsKey) }
    }
    private var statuses: [AssistantModel: Status] = [:]
    var isTransferring: Bool {
        statuses.values.contains {
            switch $0 {
            case .downloading, .verifying: true
            default: false
            }
        }
    }
    @ObservationIgnored private var attempts: [AssistantModel: UUID] = [:]
    @ObservationIgnored private var verification: [AssistantTransferTag: Task<Void, Never>] = [:]
    @ObservationIgnored private var tasks: [AssistantTransferTag: URLSessionTask] = [:]
    @ObservationIgnored private var pausing: Set<AssistantTransferTag> = []
    #if os(iOS)
    @ObservationIgnored private var activityModels: Set<AssistantModel> = []
    @ObservationIgnored private lazy var downloadActivity = DownloadLiveActivity(
        identifier: Self.downloadActivityIdentifier,
        display: { [weak self] in self?.downloadActivityDisplay() },
        didStop: { [weak self] in self?.pauseActivityDownloads() },
        didEnd: { [weak self] in self?.activityModels.removeAll() }
    )
    #endif
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private var receipts: [String: String] = [:]
    private let files: [AssistantModel: AssistantModelFile]
    private let directory: URL
    private let defaults: UserDefaults
    #if os(iOS)
    private let showsDownloadActivity: Bool
    #endif

    private static let selectionKey = "assistant.localModel.selection"
    private static let recencyKey = "assistant.localModel.recency"
    private static let searchDiagnosticsKey = "assistant.search.diagnostics"
    private static let attemptsKey = "assistant.localModel.transfers"
    private static let receiptsKey = "assistant.localModel.verified"

    init(directory: URL, defaults: UserDefaults, configuration: URLSessionConfiguration,
         files: [AssistantModel: AssistantModelFile] = AssistantModelFile.catalog, showsDownloadActivity: Bool = false) {
        self.directory = directory
        self.defaults = defaults
        self.files = files.filter { $0.key != .harrier }
        #if os(iOS)
        self.showsDownloadActivity = showsDownloadActivity
        #endif
        self.showsSearchDiagnostics = defaults.bool(forKey: Self.searchDiagnosticsKey)
        try? Self.prepareDirectory(directory)
        let transfer = AssistantModelTransfer(directory: directory)
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 60 * 60 * 24
        session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: nil)

        receipts = defaults.dictionary(forKey: Self.receiptsKey) as? [String: String] ?? [:]
        if let legacy = files[.gemmaLiteLegacy], receipts[AssistantModel.gemmaLite.rawValue] == legacy.sha256 {
            receipts[AssistantModel.gemmaLiteLegacy.rawValue] = legacy.sha256
            receipts[AssistantModel.gemmaLite.rawValue] = nil
            defaults.set(receipts, forKey: Self.receiptsKey)
        }
        // Retire only the former index model and its transfer. Restored URLSession
        // tasks without a matching attempt are cancelled by restoreDownloads().
        defaults.removeObject(forKey: "assistant.libraryIndex.selection")
        if let legacy = files[.harrier] {
            try? FileManager.default.removeItem(at: fileURL(for: legacy))
            try? FileManager.default.removeItem(at: resumeURL(for: .harrier))
            if receipts.removeValue(forKey: AssistantModel.harrier.rawValue) != nil {
                defaults.set(receipts, forKey: Self.receiptsKey)
            }
        }
        for (model, file) in self.files {
            if !AssistantModel.recommendationModels.contains(model) {
                try? FileManager.default.removeItem(at: resumeURL(for: model))
            }
            if receipts[model.rawValue] == file.sha256, Self.length(of: fileURL(for: file)) == file.bytes {
                statuses[model] = .installed
            }
        }
        let savedOrder = defaults.stringArray(forKey: Self.recencyKey) ?? []
        for model in savedOrder.compactMap(AssistantModel.init(rawValue:)) + AssistantModel.recommendationModels
        where AssistantModel.recommendationModels.contains(model) && !recentSelections.contains(model) {
            recentSelections.append(model)
        }
        if let key = defaults.string(forKey: Self.selectionKey), let model = AssistantModel(rawValue: key),
           AssistantModel.recommendationModels.contains(model), model.hasRuntime,
           status(of: model) == .installed {
            selected = model
            if savedOrder.first != model.rawValue { remember(model) }
        } else {
            defaults.removeObject(forKey: Self.selectionKey)
        }
        for (key, value) in defaults.dictionary(forKey: Self.attemptsKey) as? [String: String] ?? [:] {
            guard let model = AssistantModel(rawValue: key), let attempt = UUID(uuidString: value) else { continue }
            if !AssistantModel.recommendationModels.contains(model) {
                let tag = AssistantTransferTag(model: model, attempt: attempt)
                try? FileManager.default.removeItem(at: tag.stagingURL(in: directory))
                continue
            }
            guard self.files[model] != nil, status(of: model) != .installed else { continue }
            attempts[model] = attempt
            statuses[model] = .downloading(.init())
        }

        saveAttempts()
        eventTask = Task { [weak self] in
            for await event in transfer.events {
                guard let self else { break }
                handle(event)
            }
        }
        Task { [weak self] in await self?.restoreDownloads() }
    }

    deinit { eventTask?.cancel() }

    func status(of model: AssistantModel) -> Status {
        let status = statuses[model, default: .available]
        #if os(tvOS)
        // tvOS may evict the cache even when a verification receipt still exists.
        if status == .installed, let file = files[model], Self.length(of: fileURL(for: file)) != file.bytes {
            return .available
        }
        #endif
        return status
    }

    func installedURL(for model: AssistantModel) -> URL? {
        guard let file = files[model], status(of: model) == .installed,
              Self.length(of: fileURL(for: file)) == file.bytes else { return nil }
        return fileURL(for: file)
    }

    func select(_ model: AssistantModel?) {
        if let model, !AssistantModel.recommendationModels.contains(model) || !model.hasRuntime || installedURL(for: model) == nil { return }
        guard model != selected else { return }
        selected = model
        if let model { remember(model) }
        defaults.set(model?.rawValue, forKey: Self.selectionKey)
        revision = UUID()
    }

    func isSelected(_ model: AssistantModel) -> Bool {
        guard model.hasRuntime, installedURL(for: model) != nil else { return false }
        return selected == model
    }

    func download(_ model: AssistantModel, from client: JellyfinClient, viewerID: String,
                  isCurrent: @escaping @MainActor () -> Bool) async {
        guard AssistantModel.recommendationModels.contains(model), model.hasRuntime, files[model] != nil else { return }
        guard let token = client.accessToken, let address = client.baseURL else {
            if isCurrent() { download(model) }
            return
        }
        let live = { isCurrent() && client.accessToken == token && client.baseURL == address && !Task.isCancelled }
        var mirror: URLRequest?
        do {
            let features = try await client.mediaflowFeatures(viewerID: viewerID, token: token, isCurrent: live)
            if features.contains("models") {
                let endpoint = ModelLeaseEndpoint(path: "/Mediaflow/v1/models/\(model.rawValue)/lease")
                let lease = try await client.request(endpoint: endpoint, responseType: AssistantModelLease.self, sessionIsCurrent: live)
                if let verified = client.verifiedBaseURL { mirror = lease.downloadRequest(for: model, at: verified) }
            }
        } catch { /* The built-in catalog remains available when the mirror is offline. */ }
        guard live() else { return }
        // Resume data belongs to the originating server and viewer. The account token is never
        // attached to the background model transfer or its persisted request.
        let scope = mirror.map { _ in
            SHA256.hash(data: Data("\(address.absoluteString)|\(viewerID)|\(token)".utf8))
                .map { String(format: "%02x", $0) }.joined()
        }
        download(model, mirror: mirror, scope: scope)
    }

    func download(_ model: AssistantModel, mirror: URLRequest? = nil, scope: String? = nil) {
        guard AssistantModel.recommendationModels.contains(model), model.hasRuntime, let file = files[model] else { return }
        switch status(of: model) {
        case .available, .failed: break
        default: return
        }
        do {
            try Self.prepareDirectory(directory)
            #if os(tvOS)
            let capacity = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityKey])
                .volumeAvailableCapacity.map(Int64.init)
            #else
            let capacity = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage
            #endif
            let pendingBytes = statuses.reduce(Int64.zero) { total, entry in
                if entry.key != model, case .downloading(let progress) = entry.value {
                    return total + max(0, (files[entry.key]?.bytes ?? 0) - progress.receivedBytes)
                }
                return total
            }
            if let capacity, capacity < file.bytes + pendingBytes + 32 * 1_024 * 1_024 {
                statuses[model] = .failed(.insufficientStorage)
                return
            }

            if let tag = currentTag(for: model) { discard(tag) }
            let tag = AssistantTransferTag(model: model)
            attempts[model] = tag.attempt
            statuses[model] = .downloading(.init())
            saveAttempts()
            let resumeURL = resumeURL(for: model)
            let scopeKey = "assistant.localModel.resumeSource." + model.rawValue
            let sameSource = defaults.string(forKey: scopeKey) == scope
            let resume = sameSource ? try? Data(contentsOf: resumeURL) : nil
            defaults.set(scope, forKey: scopeKey)
            try? FileManager.default.removeItem(at: resumeURL)
            let task = resume.map(session.downloadTask(withResumeData:)) ?? session.downloadTask(with: mirror ?? URLRequest(url: file.url))
            task.taskDescription = tag.value
            tasks[tag] = task
            task.resume()
            #if os(iOS)
            if showsDownloadActivity {
                activityModels.formUnion(attempts.keys.filter { model in
                    switch status(of: model) {
                    case .downloading, .verifying: true
                    default: false
                    }
                })
                downloadActivity.begin()
            }
            #endif
        } catch {
            statuses[model] = .failed(.storage)
        }
    }

    func cancel(_ model: AssistantModel) {
        guard let tag = currentTag(for: model) else { return }
        discard(tag)
        attempts[model] = nil
        saveAttempts()
        try? FileManager.default.removeItem(at: resumeURL(for: model))
        statuses[model] = .available
    }

    func remove(_ model: AssistantModel) throws {
        guard let asset = files[model], status(of: model) == .installed else { return }
        let file = fileURL(for: asset)
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        if selected == model { select(nil) }
        statuses[model] = .available
        receipts[model.rawValue] = nil
        defaults.set(receipts, forKey: Self.receiptsKey)
        Task { await AssistantInference.shared.removeCache(for: file) }
    }

    private func restoreDownloads() async {
        let live = await session.allTasks
        for task in live where task.state == .running || task.state == .suspended {
            guard let tag = AssistantTransferTag(task.taskDescription) else { continue }
            if currentTag(for: tag.model) == tag { tasks[tag] = task } else { task.cancel() }
        }
        for (model, id) in attempts {
            let tag = AssistantTransferTag(model: model, attempt: id)
            let staged = tag.stagingURL(in: directory)
            if FileManager.default.fileExists(atPath: staged.path) {
                validate(tag, file: staged)
            } else if tasks[tag] == nil, case .downloading = status(of: model) {
                if let asset = files[model], Self.length(of: fileURL(for: asset)) == asset.bytes {
                    validate(tag, file: fileURL(for: asset))
                } else {
                    // A background-session callback in flight can still complete this attempt.
                    statuses[model] = .failed(.interrupted)
                }
            }
        }
        saveAttempts()
    }

    private func handle(_ event: AssistantModelTransfer.Event) {
        switch event {
        case let .progress(tag, progress):
            guard currentTag(for: tag.model) == tag, verification[tag] == nil else { return }
            statuses[tag.model] = .downloading(progress)
        case let .staged(tag, file):
            guard currentTag(for: tag.model) == tag else {
                try? FileManager.default.removeItem(at: file)
                return
            }
            validate(tag, file: file)
        case let .mirrorUnavailable(tag):
            guard currentTag(for: tag.model) == tag, !pausing.contains(tag) else { return }
            finish(tag, status: .available)
            download(tag.model)
        case let .failed(tag, resume):
            guard !pausing.contains(tag) else { return }
            interrupt(tag, resume: resume, reason: .download)
        case .backgroundEventsFinished:
            DownloadRelaunch.sessionFinishedEvents(AssistantModelTransfer.sessionID)
        }
    }

    private func validate(_ tag: AssistantTransferTag, file: URL) {
        guard let asset = files[tag.model], verification[tag] == nil else { return }
        pausing.remove(tag)
        tasks[tag] = nil
        statuses[tag.model] = .verifying
        verification[tag] = Task { [weak self] in
            let worker = Task.detached(priority: .utility) { try Self.verify(file, against: asset) }
            let verified = await withTaskCancellationHandler {
                (try? await worker.value) == true
            } onCancel: { worker.cancel() }
            guard let self, !Task.isCancelled, currentTag(for: tag.model) == tag else { return }
            let target = fileURL(for: asset)
            defer {
                if file != target { try? FileManager.default.removeItem(at: file) }
            }
            guard verified else {
                finish(tag, status: .failed(.integrity))
                return
            }
            do {
                if file != target {
                    if FileManager.default.fileExists(atPath: target.path) {
                        _ = try FileManager.default.replaceItemAt(target, withItemAt: file)
                    } else {
                        try FileManager.default.moveItem(at: file, to: target)
                    }
                }
                receipts[tag.model.rawValue] = asset.sha256
                defaults.set(receipts, forKey: Self.receiptsKey)
                try? FileManager.default.removeItem(at: resumeURL(for: tag.model))
                finish(tag, status: .installed)
                if selected == tag.model { revision = UUID() } else { select(tag.model) }
            } catch {
                finish(tag, status: .failed(.storage))
            }
        }
    }

    private func finish(_ tag: AssistantTransferTag, status: Status) {
        tasks[tag] = nil
        verification[tag] = nil
        attempts[tag.model] = nil
        statuses[tag.model] = status
        saveAttempts()
    }

    private func discard(_ tag: AssistantTransferTag) {
        pausing.remove(tag)
        tasks.removeValue(forKey: tag)?.cancel()
        verification.removeValue(forKey: tag)?.cancel()
        try? FileManager.default.removeItem(at: tag.stagingURL(in: directory))
    }

    private func currentTag(for model: AssistantModel) -> AssistantTransferTag? {
        attempts[model].map { AssistantTransferTag(model: model, attempt: $0) }
    }

    #if os(iOS)
    private func pauseActivityDownloads() {
        for model in activityModels {
            guard let tag = currentTag(for: model), let transfer = tasks[tag] as? URLSessionDownloadTask,
                  pausing.insert(tag).inserted else { continue }
            transfer.cancel(byProducingResumeData: { @Sendable [weak self] resume in
                Task { @MainActor in
                    guard let self, self.pausing.remove(tag) != nil else { return }
                    self.interrupt(tag, resume: resume, reason: .interrupted)
                }
            })
        }
    }
    #endif

    private func interrupt(_ tag: AssistantTransferTag, resume: Data?, reason: Failure) {
        guard currentTag(for: tag.model) == tag, verification[tag] == nil else { return }
        if let resume { try? resume.write(to: resumeURL(for: tag.model), options: .atomic) }
        finish(tag, status: .failed(reason))
    }

    #if os(iOS)
    private func downloadActivityDisplay() -> DownloadLiveActivity.Display? {
        let states = Dictionary(uniqueKeysWithValues: activityModels.map { ($0, status(of: $0)) })
        return Self.activityDisplay(for: states, expectedBytes: { files[$0]?.bytes })
    }

    static func activityDisplay(for states: [AssistantModel: Status], expectedBytes: (AssistantModel) -> Int64?,
                                now: ContinuousClock.Instant = .now) -> DownloadLiveActivity.Display? {
        guard !states.isEmpty else { return nil }
        var received: Int64 = 0
        var expected: Int64 = 0
        var speed: Int64 = 0
        var downloading = false
        var verifying = false
        var installed = 0
        for (model, status) in states {
            let size = max(0, expectedBytes(model) ?? 0)
            expected += size
            switch status {
            case .downloading(let progress):
                downloading = true
                received += max(0, min(progress.receivedBytes, size))
                speed += progress.recentSpeed(at: now) ?? 0
            case .verifying:
                verifying = true
                received += size
            case .installed:
                installed += 1
                received += size
            case .failed, .available:
                break
            }
        }
        let title: String
        if states.count == 1, let model = states.keys.first {
            title = "\(model.asset.name) · \(model.asset.format)"
        } else {
            title = String(localized: "settings.assistant.activity.title")
        }
        let total = max(1, expected)
        // Keep the last percent for the checksum, and report bytes so slow transfers still move the system's progress.
        let transferred = min(received, total - max(1, total / 100))
        let subtitle: String
        let completion: DownloadLiveActivity.Completion?
        if downloading {
            let percentLabel = (Double(transferred) / Double(total)).formatted(.percent.precision(.fractionLength(0)))
            let transferLabel = speed > 0 ? String(localized: "settings.assistant.downloading.speed \(assistantModelSize(speed))")
                : String(localized: "settings.assistant.downloading")
            subtitle = "\(percentLabel) · \(transferLabel)"
            completion = nil
        } else if verifying {
            subtitle = String(localized: "settings.assistant.verifying")
            completion = nil
        } else if installed == states.count {
            subtitle = String(localized: "settings.assistant.installed")
            completion = .success
        } else {
            subtitle = String(localized: "settings.assistant.download.failed")
            completion = .failure
        }
        return .init(title: title, subtitle: subtitle, completed: completion == .success ? total : transferred,
                     total: total, completion: completion)
    }

    #endif

    private func saveAttempts() {
        let values = Dictionary(uniqueKeysWithValues: attempts.map { ($0.key.rawValue, $0.value.uuidString) })
        defaults.set(values, forKey: Self.attemptsKey)
    }

    private func fileURL(for asset: AssistantModelFile) -> URL {
        directory.appendingPathComponent(asset.name)
    }

    private func resumeURL(for model: AssistantModel) -> URL {
        directory.appendingPathComponent(".\(model.rawValue).resume")
    }

    private static func prepareDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        var target = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
        #endif
    }

    private nonisolated static func length(of file: URL) -> Int64? {
        try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init)
    }

    private nonisolated static func verify(_ file: URL, against asset: AssistantModelFile) throws -> Bool {
        guard length(of: file) == asset.bytes else { return false }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined() == asset.sha256
    }
}

#endif
