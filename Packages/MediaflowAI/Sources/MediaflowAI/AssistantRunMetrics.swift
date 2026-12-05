import Darwin
import Foundation

public enum AssistantExecution: Equatable, Sendable { case accelerated, cpu }
public enum AssistantCandidatePacking: Equatable, Sendable {
    case adaptive, fixedGroups, compact, detailed
}

public final class AssistantRunMetrics: @unchecked Sendable {
    public enum Stage: String, CaseIterable, Sendable {
        case catalogue, preferences, indexCache, indexLoad, indexCompute, indexSave
        case shortlist, ranking, modelLoad, context, tokenize, profileCache, profilePrefill, prefill, generation, verify
    }

    public struct Snapshot: Sendable {
        public fileprivate(set) var stage: Stage?
        public fileprivate(set) var milliseconds: [Stage: Double] = [:]
        public fileprivate(set) var elapsed: Double = 0
        public fileprivate(set) var movies = 0
        public fileprivate(set) var catalogueFromCache: Bool?
        public fileprivate(set) var vectors = 0
        public fileprivate(set) var encoded = 0
        public fileprivate(set) var candidates = 0
        public fileprivate(set) var passes = 0
        public fileprivate(set) var passCandidates = 0
        public fileprivate(set) var candidateEntries = 0
        public fileprivate(set) var inputTokens = 0
        public fileprivate(set) var reusedProfileTokens = 0
        public fileprivate(set) var profileCacheBytes = 0
        public fileprivate(set) var outputTokens = 0
        public fileprivate(set) var contextTokens = 0
        public fileprivate(set) var modelBytes: Int64 = 0
        public fileprivate(set) var indexBackend: String?
        public fileprivate(set) var rankingBackend: String?
        public fileprivate(set) var cpuPercent: Double?
        public fileprivate(set) var peakBytes: UInt64?
        public fileprivate(set) var baselineBytes: UInt64?
        public fileprivate(set) var thermalState: Int = 0
        fileprivate var passInputTokens = 0
        fileprivate var passTokensRead = 0
        fileprivate var finishedEntries = 0

        public var readCandidateEntries: Int {
            let inProgress = passCandidates * passTokensRead / max(1, passInputTokens)
            return finishedEntries + inProgress
        }
    }

    private let lock = NSLock()
    private let start = ContinuousClock.now
    private let measuresResources: Bool
    private let initialCPU: Double?
    private var data = Snapshot()
    private var activeStages: [(stage: Stage, started: ContinuousClock.Instant)] = []
    private var finished = false

    public init(measuresResources: Bool = true) {
        self.measuresResources = measuresResources
        initialCPU = measuresResources ? Self.cpuSeconds() : nil
        sample()
    }

    public var snapshot: Snapshot { lock.withLock { data } }

    public func begin(_ stage: Stage) -> ContinuousClock.Instant {
        let started = ContinuousClock.now
        lock.withLock {
            guard !finished else { return }
            activeStages.append((stage, started))
            data.stage = stage
        }
        return started
    }

    public func end(_ stage: Stage, since start: ContinuousClock.Instant) {
        let milliseconds = Self.seconds(start.duration(to: .now)) * 1_000
        lock.withLock {
            guard !finished else { return }
            data.milliseconds[stage, default: 0] += milliseconds
            if let index = activeStages.lastIndex(where: { $0.stage == stage && $0.started == start }) {
                activeStages.remove(at: index)
            }
            data.stage = activeStages.last?.stage
        }
        sample()
    }

    public func catalogue(movies: Int, fromCache: Bool? = nil) {
        lock.withLock {
            data.movies = movies
            data.catalogueFromCache = fromCache
        }
    }
    public func index(vectors: Int) { lock.withLock { data.vectors = vectors } }
    public func didEncodeMovie() { lock.withLock { data.encoded += 1 } }
    public func index(backend: String) { lock.withLock { data.indexBackend = backend } }
    public func ranking(candidates: Int) { lock.withLock { data.candidates = candidates } }

    public func ranking(backend: String, bytes: Int64 = 0, context: Int = 0) {
        lock.withLock {
            data.rankingBackend = backend
            data.contextTokens = context
            data.modelBytes = bytes
        }
    }

    public func pass(candidates: Int, inputTokens: Int = 0) {
        lock.withLock {
            data.passes += 1
            data.passCandidates = candidates
            data.candidateEntries += candidates
            data.inputTokens += inputTokens
            data.passInputTokens = inputTokens
            data.passTokensRead = 0
        }
    }

    public func didReadTokens(_ count: Int) { lock.withLock { data.passTokensRead += count } }

    public func profileCache(bytes: Int, reusedTokens: Int = 0) {
        lock.withLock {
            data.profileCacheBytes = bytes
            data.reusedProfileTokens += reusedTokens
        }
    }

    public func didReadPass() {
        lock.withLock {
            data.finishedEntries += data.passCandidates
            data.passTokensRead = 0
        }
    }

    public func generatedToken() { lock.withLock { data.outputTokens += 1 } }

    public func sample() {
        let footprint = measuresResources ? Self.footprint() : nil
        let elapsed = Self.seconds(start.duration(to: .now))
        let cpu = measuresResources ? Self.cpuSeconds() : nil
        let thermal = measuresResources ? ProcessInfo.processInfo.thermalState.rawValue : 0
        lock.withLock {
            guard !finished else { return }
            data.elapsed = elapsed
            if let footprint {
                if data.baselineBytes == nil { data.baselineBytes = footprint }
                data.peakBytes = max(data.peakBytes ?? 0, footprint)
            }
            if let cpu, let initialCPU, elapsed > 0.05 {
                data.cpuPercent = max(0, (cpu - initialCPU) / elapsed * 100)
            }
            data.thermalState = max(data.thermalState, thermal)
        }
    }

    public func finish() {
        sample()
        lock.withLock {
            activeStages.removeAll()
            data.stage = nil
            finished = true
        }
    }

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    private static func cpuSeconds() -> Double? {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return nil }
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
    }

    private static func footprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? info.phys_footprint : nil
    }
}
