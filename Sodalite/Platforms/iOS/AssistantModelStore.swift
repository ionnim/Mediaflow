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
            return (model, .init(url: asset.downloadURL, name: asset.filename, bytes: asset.bytes, sha256: asset.sha256))
        })
    }
}

@MainActor
@Observable
final class AssistantModelStore {
    static let shared = AssistantModelStore(
        directory: URL.applicationSupportDirectory.appendingPathComponent("AssistantModels", isDirectory: true),
        defaults: .standard,
        configuration: .background(withIdentifier: AssistantModelTransfer.sessionID)
    )

    enum Status: Equatable {
        case available, downloading(AssistantModelDownloadProgress), verifying, installed, failed(Failure)
    }

    enum Failure: Error, Equatable {
        case download, interrupted, insufficientStorage, integrity, storage
    }

    private(set) var selected: AssistantModel?
    private(set) var selectedIndex: AssistantModel?
    private(set) var revision = UUID()
    var showsSearchDiagnostics: Bool {
        didSet { defaults.set(showsSearchDiagnostics, forKey: Self.searchDiagnosticsKey) }
    }
    private var statuses: [AssistantModel: Status] = [:]
    @ObservationIgnored private var attempts: [AssistantModel: UUID] = [:]
    @ObservationIgnored private var verification: [AssistantTransferTag: Task<Void, Never>] = [:]
    @ObservationIgnored private var tasks: [AssistantTransferTag: URLSessionTask] = [:]
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private var receipts: [String: String] = [:]
    private let files: [AssistantModel: AssistantModelFile]
    private let directory: URL
    private let defaults: UserDefaults

    private static let selectionKey = "assistant.localModel.selection"
    private static let indexSelectionKey = "assistant.libraryIndex.selection"
    private static let searchDiagnosticsKey = "assistant.search.diagnostics"
    private static let attemptsKey = "assistant.localModel.transfers"
    private static let receiptsKey = "assistant.localModel.verified"

    init(directory: URL, defaults: UserDefaults, configuration: URLSessionConfiguration,
         files: [AssistantModel: AssistantModelFile] = AssistantModelFile.catalog) {
        self.directory = directory
        self.defaults = defaults
        self.files = files
        self.showsSearchDiagnostics = defaults.bool(forKey: Self.searchDiagnosticsKey)
        try? Self.prepareDirectory(directory)
        let transfer = AssistantModelTransfer(directory: directory)
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 60 * 60 * 24
        session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: nil)

        receipts = defaults.dictionary(forKey: Self.receiptsKey) as? [String: String] ?? [:]
        for (model, file) in files {
            if receipts[model.rawValue] == file.sha256, Self.length(of: fileURL(for: file)) == file.bytes {
                statuses[model] = .installed
            }
        }
        if let key = defaults.string(forKey: Self.selectionKey), let model = AssistantModel(rawValue: key), model != .harrier,
           status(of: model) == .installed {
            selected = model
        } else {
            defaults.removeObject(forKey: Self.selectionKey)
        }
        if defaults.string(forKey: Self.indexSelectionKey) == AssistantModel.harrier.rawValue,
           status(of: .harrier) == .installed {
            selectedIndex = .harrier
        } else {
            defaults.removeObject(forKey: Self.indexSelectionKey)
        }
        for (key, value) in defaults.dictionary(forKey: Self.attemptsKey) as? [String: String] ?? [:] {
            guard let model = AssistantModel(rawValue: key), let attempt = UUID(uuidString: value),
                  files[model] != nil, status(of: model) != .installed else { continue }
            attempts[model] = attempt
            statuses[model] = .downloading(.init())
        }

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
        statuses[model, default: .available]
    }

    func installedURL(for model: AssistantModel) -> URL? {
        guard let file = files[model], status(of: model) == .installed,
              Self.length(of: fileURL(for: file)) == file.bytes else { return nil }
        return fileURL(for: file)
    }

    func select(_ model: AssistantModel?) {
        if let model, model == .harrier || installedURL(for: model) == nil { return }
        guard model != selected else { return }
        selected = model
        defaults.set(model?.rawValue, forKey: Self.selectionKey)
        revision = UUID()
    }

    func selectIndex(_ model: AssistantModel?) {
        if let model, model != .harrier || installedURL(for: model) == nil { return }
        guard selectedIndex != model else { return }
        selectedIndex = model
        defaults.set(model?.rawValue, forKey: Self.indexSelectionKey)
        revision = UUID()
    }

    func isSelected(_ model: AssistantModel) -> Bool {
        model == .harrier ? selectedIndex == model : selected == model
    }

    func download(_ model: AssistantModel) {
        guard let file = files[model] else { return }
        switch status(of: model) {
        case .available, .failed: break
        default: return
        }
        do {
            try Self.prepareDirectory(directory)
            let capacity = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage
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
            let resume = try? Data(contentsOf: resumeURL)
            try? FileManager.default.removeItem(at: resumeURL)
            let task = resume.map(session.downloadTask(withResumeData:)) ?? session.downloadTask(with: file.url)
            task.taskDescription = tag.value
            tasks[tag] = task
            task.resume()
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
        if selectedIndex == model { selectIndex(nil) }
        statuses[model] = .available
        receipts[model.rawValue] = nil
        defaults.set(receipts, forKey: Self.receiptsKey)
        Task { await AssistantInference.shared.removeCache(for: file) }
        if model == .harrier, asset.sha256 == model.asset.sha256 {
            Task { await MobileMovieLibraryIndex.shared.removeCachedVectors() }
        }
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
        case let .failed(tag, resume):
            guard currentTag(for: tag.model) == tag, verification[tag] == nil else { return }
            if let resume { try? resume.write(to: resumeURL(for: tag.model), options: .atomic) }
            finish(tag, status: .failed(.download))
        case .backgroundEventsFinished:
            DownloadRelaunch.sessionFinishedEvents(AssistantModelTransfer.sessionID)
        }
    }

    private func validate(_ tag: AssistantTransferTag, file: URL) {
        guard let asset = files[tag.model], verification[tag] == nil else { return }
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
        tasks.removeValue(forKey: tag)?.cancel()
        verification.removeValue(forKey: tag)?.cancel()
        try? FileManager.default.removeItem(at: tag.stagingURL(in: directory))
    }

    private func currentTag(for model: AssistantModel) -> AssistantTransferTag? {
        attempts[model].map { AssistantTransferTag(model: model, attempt: $0) }
    }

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
        var target = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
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
