#if os(iOS)
import ActivityKit
import BackgroundTasks
import Foundation

/// Presents the media queue in ActivityKit. URLSession owns the transfers, and each batch is
/// bound to the profile and copies present when the viewer chose to download or resume them.
@MainActor
final class DownloadProgressActivity {
    private struct Copy: Codable, Hashable {
        let itemID: String
        let downloadID: UUID?

        init(_ item: DownloadedItem) {
            itemID = item.id
            downloadID = item.manifest.downloadID
        }
    }

    private struct Batch: Codable {
        let id: UUID
        let profile: ProfileKey
        var copies: Set<Copy>
    }

    private typealias ProgressActivity = Activity<DownloadActivityAttributes>
    private typealias State = DownloadActivityAttributes.ContentState
    private static let batchKey = "downloads.liveActivity.batch"

    private let store: DownloadStore
    private let defaults: UserDefaults
    private let liveProgress: () -> [String: Double]
    private let pause: ([String]) async -> Void
    private var batch: Batch?
    private var activity: ProgressActivity?
    private var lastState: State?
    private var feed: Task<Void, Never>?

    init(store: DownloadStore, defaults: UserDefaults = .standard, liveProgress: @escaping () -> [String: Double],
         pause: @escaping ([String]) async -> Void) {
        self.store = store
        self.defaults = defaults
        self.liveProgress = liveProgress
        self.pause = pause
        if let data = defaults.data(forKey: Self.batchKey), let saved = try? JSONDecoder().decode(Batch.self, from: data),
           let previous = ProgressActivity.activities.first(where: { $0.attributes.batchID == saved.id && Self.isShown($0) }) {
            batch = saved
            activity = previous
            lastState = previous.content.state
        }
        PauseDownloadActivityIntent.onPause = { [weak self] id in await self?.pauseBatch(id) }
    }

    func begin() {
        guard let profile = store.activeProfile else { return }
        let queued = store.items.values.filter(Self.isPending)
        guard !queued.isEmpty else { return }
        if batch?.profile != profile || activity.map(Self.isShown) != true { discard() }

        var updated = batch ?? Batch(id: UUID(), profile: profile, copies: [])
        updated.copies.formUnion(queued.map(Copy.init))
        if activity == nil {
            guard ActivityAuthorizationInfo().areActivitiesEnabled, let state = display(for: updated) else { return }
            do {
                activity = try ProgressActivity.request(attributes: .init(
                    batchID: updated.id, title: String(localized: "tab.downloads"),
                    pauseTitle: String(localized: "downloads.action.pause")
                ), content: .init(state: state, staleDate: nil), pushType: nil)
                lastState = state
            } catch {
                LogTap.shared.note("[Downloads] progress activity not shown: \(error)")
                return
            }
        }
        batch = updated
        if let data = try? JSONEncoder().encode(updated) { defaults.set(data, forKey: Self.batchKey) }
        startFeed()
    }

    func profileDidChange(wasActive: Bool) {
        guard let batch else { return }
        if batch.profile == store.activeProfile { startFeed() }
        else if wasActive || store.activeProfile != nil { discard() }
    }

    /// Also used when the background session wakes the app to report a final event.
    func refresh() async {
        guard let activity, let batch, batch.profile == store.activeProfile else { return }
        guard Self.isShown(activity), let state = display(for: batch) else { discard(); return }
        let activityID = activity.id
        if state.status != .downloading {
            clear()
            let completion = Task { await Self.endActivity(activityID, with: state) }
            await completion.value
        } else if state != lastState {
            lastState = state
            await Self.updateActivity(activityID, with: state)
        }
    }

    private func startFeed() {
        guard feed == nil else { return }
        feed = Task { [weak self] in
            while !Task.isCancelled, let self {
                await self.refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func display(for batch: Batch) -> State? {
        let members = items(in: batch)
        guard let summary = DownloadActivitySummary.make(batch: Set(members.map(\.id)), items: members,
                                                         liveProgress: liveProgress()) else { return nil }
        let subtitle: String
        if summary.totalBytes > 0 {
            let received = summary.receivedBytes.formatted(.byteCount(style: .file))
            let total = summary.totalBytes.formatted(.byteCount(style: .file))
            subtitle = String(localized: "downloads.activity.subtitle \(summary.finished) \(summary.total) \(received) \(total)")
        } else {
            subtitle = String(localized: "downloads.activity.count \(summary.finished) \(summary.total)")
        }
        let fraction = summary.totalBytes > 0 ? Double(summary.receivedBytes) / Double(summary.totalBytes)
            : Double(summary.finished) / Double(summary.total)
        let status: State.Status = summary.isDone ? (summary.finished == summary.total ? .complete : .stopped) : .downloading
        return State(subtitle: subtitle, progress: status == .complete ? 1 : min(max(fraction, 0), 1), status: status)
    }

    private func pauseBatch(_ id: UUID) async {
        guard let batch, batch.id == id, batch.profile == store.activeProfile else { return }
        await pause(items(in: batch).filter(Self.isPending).map(\.id))
        await refresh()
    }

    private func items(in batch: Batch) -> [DownloadedItem] {
        store.items.values.filter { batch.copies.contains(Copy($0)) }
    }

    private static func isPending(_ item: DownloadedItem) -> Bool {
        item.manifest.state == .queued || item.manifest.state == .downloading
    }

    private static func isShown(_ activity: ProgressActivity) -> Bool {
        activity.activityState == .active || activity.activityState == .stale
    }

    private func discard() {
        let previousID = activity?.id
        clear()
        if let previousID { Task { await Self.endActivity(previousID, with: nil) } }
    }

    // ActivityKit's async methods use their own executor. Look up the Activity there by ID so the
    // non-Sendable handle retained by the controller never crosses from the main actor.
    private nonisolated static func updateActivity(_ id: String, with state: State) async {
        guard let activity = ProgressActivity.activities.first(where: { $0.id == id }) else { return }
        await activity.update(.init(state: state, staleDate: nil))
    }

    private nonisolated static func endActivity(_ id: String, with state: State?) async {
        guard let activity = ProgressActivity.activities.first(where: { $0.id == id }) else { return }
        let content = state.map { ActivityContent(state: $0, staleDate: nil) }
        let policy: ActivityUIDismissalPolicy = state == nil ? .immediate : .after(Date().addingTimeInterval(6))
        await activity.end(content, dismissalPolicy: policy)
    }

    private func clear() {
        feed?.cancel()
        feed = nil
        activity = nil
        batch = nil
        lastState = nil
        defaults.removeObject(forKey: Self.batchKey)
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
