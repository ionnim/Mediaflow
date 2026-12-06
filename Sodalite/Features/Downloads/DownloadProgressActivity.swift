#if os(iOS)
import BackgroundTasks
import Foundation

/// The system's progress activity for running downloads (Sodalite#81): a `BGContinuedProcessingTask`,
/// which iOS draws in the Dynamic Island and on the Lock Screen and which keeps the app awake long
/// enough to feed it. The transfers themselves stay on the background URLSession, so the activity
/// is only a view of them. Stopping it pauses what it was showing (Sodalite#202: a stop that let the
/// downloads carry on read as broken); iOS reports its own early end the same way, so that pauses too,
/// and the Downloads tab resumes either.
///
/// It may only start from something the viewer just did (Apple's rule for this task type), so
/// `begin()` is called from the download, resume and retry buttons and nowhere else.
@MainActor
final class DownloadProgressActivity {
    static let identifier = "\(Bundle.main.bundleIdentifier ?? "de.superuser404.Sodalite").downloads.progress"

    private let store: DownloadStore
    private let liveProgress: () -> [String: Double]
    private let pause: ([String]) async -> Void
    private var batch: Set<String> = []
    private lazy var activity = DownloadLiveActivity(identifier: Self.identifier, display: { [weak self] in
        self?.display()
    }, didStop: { [weak self] in
        self?.pauseUnfinished()
    }, didEnd: { [weak self] in
        self?.batch.removeAll()
    })

    init(store: DownloadStore, liveProgress: @escaping () -> [String: Double], pause: @escaping ([String]) async -> Void) {
        self.store = store
        self.liveProgress = liveProgress
        self.pause = pause
    }

    /// Adds whatever is queued or running to the batch, and shows the activity if it is not up yet.
    func begin() {
        batch.formUnion(store.items.values
            .filter { $0.manifest.state == .queued || $0.manifest.state == .downloading }
            .map(\.id))
        activity.begin()
    }

    private func display() -> DownloadLiveActivity.Display? {
        guard let summary = DownloadActivitySummary.make(batch: batch, items: Array(store.items.values),
                                                         liveProgress: liveProgress()) else { return nil }
        let subtitle: String
        if summary.totalBytes > 0 {
            let received = summary.receivedBytes.formatted(.byteCount(style: .file))
            let total = summary.totalBytes.formatted(.byteCount(style: .file))
            subtitle = String(localized: "downloads.activity.subtitle \(summary.finished) \(summary.total) \(received) \(total)")
        } else {
            subtitle = String(localized: "downloads.activity.count \(summary.finished) \(summary.total)")
        }
        let total = summary.totalBytes > 0 ? summary.totalBytes : Int64(summary.total)
        let received = summary.totalBytes > 0 ? summary.receivedBytes : Int64(summary.finished)
        return .init(title: String(localized: "tab.downloads"), subtitle: subtitle,
                     completed: summary.isDone ? total : min(received, total), total: total,
                     completion: summary.isDone ? .success : nil)
    }

    private func pauseUnfinished() {
        let unfinished = batch.filter {
            let state = store.item($0)?.manifest.state
            return state == .queued || state == .downloading
        }
        guard !unfinished.isEmpty else { return }
        LogTap.shared.note("[Downloads] progress activity stopped, pausing \(unfinished.count)")
        Task { await pause(Array(unfinished)) }
    }
}

@MainActor
final class DownloadLiveActivity {
    enum Completion { case success, failure }

    struct Display {
        let title: String
        let subtitle: String
        let completed: Int64
        let total: Int64
        let completion: Completion?
    }

    private let identifier: String
    private let display: () -> Display?
    private let didStop: () -> Void
    private let didEnd: () -> Void
    private var isRegistered = false
    private var isSubmitted = false
    private var task: BGContinuedProcessingTask?
    private var feed: Task<Void, Never>?

    init(identifier: String, display: @escaping () -> Display?, didStop: @escaping () -> Void, didEnd: @escaping () -> Void) {
        self.identifier = identifier
        self.display = display
        self.didStop = didStop
        self.didEnd = didEnd
    }

    func begin() {
        guard !isSubmitted, let display = display(), display.completion == nil else { return }
        register()
        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier, title: display.title, subtitle: display.subtitle)
        // Only now or never: an activity that shows up minutes later describes a queue that moved on.
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
            isSubmitted = true
        } catch {
            LogTap.shared.note("[Downloads] progress activity not shown: \(error)")
            didEnd()
        }
    }

    private func register() {
        guard !isRegistered else { return }
        // @Sendable, or Swift 6 infers this closure main-actor isolated from the class around it,
        // and BackgroundTasks calls it on a queue of its own: the isolation check traps (crashed the
        // first download on the device, 2026-09-29).
        isRegistered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { @Sendable [weak self] task in
            guard let continued = task as? BGContinuedProcessingTask else { task.setTaskCompleted(success: false); return }
            nonisolated(unsafe) let handed = continued
            Task { @MainActor in
                guard let self else { handed.setTaskCompleted(success: false); return }
                self.run(handed)
            }
        }
    }

    private func run(_ task: BGContinuedProcessingTask) {
        self.task = task
        // Called on a system queue too, so not main-actor isolated either.
        let taskID = ObjectIdentifier(task)
        task.expirationHandler = { @Sendable [weak self] in
            Task { @MainActor in self?.stop(taskID) }
        }
        feed = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard let display = self.update() else { self.end(success: true); return }
                if display.completion == nil {
                    try? await Task.sleep(for: .seconds(1))
                } else {
                    try? await Task.sleep(for: Self.finishedHold)
                    guard !Task.isCancelled else { return }
                    // A download started during the hold may have joined the activity.
                    if let display = self.update() {
                        guard let completion = display.completion else { continue }
                        self.end(success: completion == .success)
                    } else {
                        self.end(success: true)
                    }
                    return
                }
            }
        }
    }

    private static let finishedHold: Duration = .seconds(3)

    private func update() -> Display? {
        guard let task, let display = display() else { return nil }
        task.progress.totalUnitCount = display.total
        task.progress.completedUnitCount = display.completed
        task.updateTitle(display.title, subtitle: display.subtitle)
        return display
    }

    private func stop(_ taskID: ObjectIdentifier) {
        guard let task, ObjectIdentifier(task) == taskID else { return }
        didStop()
        end(success: false)
    }

    private func end(success: Bool) {
        feed?.cancel()
        feed = nil
        task?.setTaskCompleted(success: success)
        task = nil
        isSubmitted = false
        didEnd()
    }
}
#endif
