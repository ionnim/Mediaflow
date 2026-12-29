#if !os(macOS)
// BGTaskScheduler does not exist on macOS, where a Mac app that is not frontmost keeps running.
import Foundation
import BackgroundTasks
import OSLog

/// Keep registration and submission off actor-isolated callbacks.
/// `nonisolated`: BGTaskScheduler calls the launch and expiration handlers on its own queue, and
/// MainActor-isolated closures would trap in the runtime executor check there (TestFlight crash
/// 2026-07-10). The handler hops to the main actor itself.
nonisolated struct BackgroundRefreshTask: Sendable {
    let identifier: String
    var earliestInterval: TimeInterval = 30 * 60

    private static let submissions = DispatchQueue(label: "Mediaflow.refresh", qos: .utility)

    /// A standalone poll can reschedule itself. The iOS coordinator schedules the next
    /// request up front, even if the current pass later runs out of time.
    func register(handle: @escaping @MainActor @Sendable () async -> Bool) {
        registerOperation {
            if await handle() { schedule() }
            return !Task.isCancelled
        }
    }

    func registerOperation(_ operation: @escaping @MainActor @Sendable () async -> Bool) {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { bgTask in
            nonisolated(unsafe) let bgTask = bgTask
            let work = Task { @MainActor in
                let finished = await operation()
                bgTask.setTaskCompleted(success: finished && !Task.isCancelled)
            }
            bgTask.expirationHandler = { work.cancel() }
        }
    }

    private static func report(_ error: Error?) {
        guard let error else { return }
        Logger(subsystem: AppBrand.bundleIdentifier, category: "Refresh")
            .error("Background refresh submission failed (code \((error as NSError).code))")
    }

    func schedule() {
        Self.submissions.async {
            let request = BGAppRefreshTaskRequest(identifier: identifier)
            request.earliestBeginDate = Date(timeIntervalSinceNow: earliestInterval)
            if #available(iOS 27, tvOS 27, *) {
                BGTaskScheduler.shared.submitTaskRequest(request) { Self.report($0) }
            } else {
                do { try BGTaskScheduler.shared.submit(request) }
                catch { Self.report(error) }
            }
        }
    }

    func cancel() {
        Self.submissions.async { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier) }
    }

    /// A cold background launch restores the session (and the Seerr connection) on its own schedule,
    /// so a handler waits a bounded moment for what it needs instead of ending the chain on the first
    /// look (PTD-204). Returns the condition's last answer.
    @MainActor
    static func waitFor(
        timeout: Duration = .seconds(20),
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(500))
        }
        return condition()
    }
}
#endif
