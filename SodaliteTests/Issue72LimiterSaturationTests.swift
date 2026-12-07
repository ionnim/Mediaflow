import Foundation
import Testing
@testable import Mediaflow

/// Pins the request order under the Home precompute fan-out. The test owns the active permits and
/// releases one after the requests are queued, so server latency and scheduler jitter are irrelevant.
@Suite(.serialized)
struct Issue72LimiterSaturationTests {
    private static let limit = 6
    private static let backgroundConcurrency = 4 + 4 + 6

    @Test("a tap gets the next permit during Home precompute saturation")
    func tapGetsTheNextPermit() async throws {
        let limiter = AsyncSemaphore(limit: Self.limit)
        for _ in 0..<Self.limit { _ = try await limiter.wait(lane: .interactive) }
        var held = Self.limit
        defer { for _ in 0..<held { limiter.signal(.interactive) } }

        let order = OrderRecorder()
        let queuedBackground = Self.backgroundConcurrency - Self.limit
        let background = (0..<queuedBackground).map {
            waiter($0, priority: .utility, limiter: limiter, recording: order)
        }
        defer { background.forEach { $0.cancel() } }
        try await waitForQueue(queuedBackground, on: limiter)

        let tapID = Self.backgroundConcurrency
        let tap = waiter(tapID, priority: .userInitiated, limiter: limiter, recording: order)
        defer { tap.cancel() }
        try await waitForQueue(queuedBackground + 1, on: limiter)
        limiter.signal(.interactive)
        held -= 1

        await tap.value
        for request in background { await request.value }
        let served = await order.values
        #expect(served.first == tapID)
        #expect(Set(served.dropFirst()) == Set(0..<queuedBackground))
    }

    @Test("requests in the same lane are served in arrival order")
    func servesInArrivalOrder() async throws {
        let limiter = AsyncSemaphore(limit: 1)
        let held = try await limiter.wait()

        let order = OrderRecorder()
        var tasks: [Task<Void, Never>] = []
        defer { tasks.forEach { $0.cancel() } }
        for i in 0..<5 {
            tasks.append(waiter(i, priority: .userInitiated, limiter: limiter, recording: order))
            try await waitForQueue(tasks.count, on: limiter)
        }
        limiter.signal(held)
        for task in tasks { await task.value }
        let seen = await order.values
        #expect(seen == [0, 1, 2, 3, 4])
    }

    @Test("an interactive waiter overtakes background ones already in the queue")
    func interactiveOvertakesBackground() async throws {
        let limiter = AsyncSemaphore(limit: 1)
        let held = try await limiter.wait()

        let order = OrderRecorder()
        var tasks: [Task<Void, Never>] = []
        defer { tasks.forEach { $0.cancel() } }
        for i in 0..<3 {
            tasks.append(waiter(i, priority: .utility, limiter: limiter, recording: order))
            try await waitForQueue(tasks.count, on: limiter)
        }
        tasks.append(waiter(99, priority: .userInitiated, limiter: limiter, recording: order))
        try await waitForQueue(tasks.count, on: limiter)
        limiter.signal(held)
        for task in tasks { await task.value }
        let seen = await order.values
        #expect(seen == [99, 0, 1, 2])
    }

    @Test("two background requests leave capacity for taps and queued requests can be cancelled")
    func backgroundCapacityLeavesSpaceForTaps() async throws {
        let limiter = AsyncSemaphore(limit: Self.limit, backgroundLimit: 2)
        for _ in 0..<2 { _ = try await limiter.wait(lane: .background) }
        var held = 2
        defer { for _ in 0..<held { limiter.signal(.background) } }

        let order = OrderRecorder()
        let queued = waiter(1, priority: .utility, limiter: limiter, recording: order)
        let cancelled = waiter(2, priority: .utility, limiter: limiter, recording: order)
        defer { queued.cancel(); cancelled.cancel() }
        try await waitForQueue(2, on: limiter)
        cancelled.cancel()
        await cancelled.value
        #expect(limiter.pendingCount == 1)

        let tap = waiter(99, priority: .userInitiated, limiter: limiter, recording: order)
        defer { tap.cancel() }
        let tapFinished = await Deadline.race(.seconds(5)) {
            await tap.value
            return true
        }
        try #require(tapFinished == true)
        #expect(await order.values == [99])
        #expect(limiter.pendingCount == 1)

        limiter.signal(.background)
        held -= 1
        await queued.value
        #expect(await order.values == [99, 1])
    }

    private func waiter(_ id: Int, priority: TaskPriority, limiter: AsyncSemaphore,
                        recording order: OrderRecorder) -> Task<Void, Never> {
        Task(priority: priority) {
            guard let lane = try? await limiter.wait() else { return }
            defer { limiter.signal(lane) }
            await order.record(id)
        }
    }

    private func waitForQueue(_ count: Int, on limiter: AsyncSemaphore) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while limiter.pendingCount < count && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(limiter.pendingCount == count, "Expected \(count) waiting requests")
    }
}

private actor OrderRecorder {
    private(set) var values: [Int] = []
    func record(_ value: Int) { values.append(value) }
}
