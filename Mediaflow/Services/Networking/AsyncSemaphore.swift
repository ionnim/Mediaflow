import Foundation

/// Counting semaphore for async/await. Caps HTTP requests and gives interactive waiters priority,
/// with arrival order within each lane. Cancelled waiters release their place in the queue.
nonisolated final class AsyncSemaphore: @unchecked Sendable {
    enum Lane: Equatable, Sendable {
        case interactive, background

        /// Explicit request intent survives priority escalation when another task awaits shared work.
        @TaskLocal static var requestContext: Lane?

        static var current: Lane {
            requestContext ?? (Task.currentPriority <= .utility ? .background : .interactive)
        }
    }

    private struct Waiter {
        let id: UInt64
        let lane: Lane
        let continuation: CheckedContinuation<Void, Error>
    }

    private let backgroundLimit: Int
    private let capacity: Int
    private var available: Int
    private var backgroundInFlight = 0
    private var waiters: [Waiter] = []
    private var nextID: UInt64 = 0
    private let lock = NSLock()

    var pendingCount: Int { lock.withLock { waiters.count } }

    var hasInteractiveWork: Bool {
        lock.withLock { available + backgroundInFlight < capacity || waiters.contains { $0.lane == .interactive } }
    }

    init(limit: Int, backgroundLimit: Int? = nil) {
        precondition(limit > 0, "AsyncSemaphore needs at least one permit")
        let backgroundLimit = backgroundLimit ?? limit
        precondition((1...limit).contains(backgroundLimit), "Invalid background permit limit")
        self.backgroundLimit = backgroundLimit
        self.capacity = limit
        self.available = limit
    }

    /// Acquire a permit, suspending until this lane has room. Release the returned lane exactly once.
    func wait(lane: Lane = .current) async throws -> Lane {
        let id = nextWaiterID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if available > 0, lane == .interactive || backgroundInFlight < backgroundLimit {
                    acquire(lane)
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiters.append(Waiter(id: id, lane: lane, continuation: continuation))
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            if let idx = waiters.firstIndex(where: { $0.id == id }) {
                let waiter = waiters.remove(at: idx)
                lock.unlock()
                waiter.continuation.resume(throwing: CancellationError())
            } else {
                lock.unlock()
            }
        }
        return lane
    }

    /// Release a permit and admit the oldest eligible waiter, with interactive requests first.
    func signal(_ lane: Lane) {
        let next = lock.withLock { () -> Waiter? in
            available += 1
            if lane == .background { backgroundInFlight -= 1 }
            let interactive = waiters.firstIndex { $0.lane == .interactive }
            let background = backgroundInFlight < backgroundLimit ? waiters.indices.first : nil
            guard let index = interactive ?? background else { return nil }
            let waiter = waiters.remove(at: index)
            acquire(waiter.lane)
            return waiter
        }
        next?.continuation.resume()
    }

    private func acquire(_ lane: Lane) {
        available -= 1
        if lane == .background { backgroundInFlight += 1 }
    }

    private func nextWaiterID() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let id = nextID
        nextID += 1
        return id
    }
}
