import Foundation
import os
#if os(iOS) || os(macOS)
import MetricKit
#endif

/// Both the emission list and the allowlist for MetricKit's arbitrary signpost names.
nonisolated enum PerformanceOperation: String, CaseIterable, Codable, Sendable {
    case recapOpen = "YearRecapOpenToCover"
    case recapReport = "YearRecapReport"
    case recapRequests = "YearRecapSeerr"
    case recapReady = "YearRecapOpenToSwipe"
    case coldHome = "ColdStartToHomeReady"
    case catalog = "CatalogOpenToCards"
    case play = "PlayRequestToFrameEvidence"
    case seek = "SeekBeganToLanded"
    case hapticStartup = "HapticsStartToFirstPCM"
    case hapticMono = "HapticsAnalysisMono"
    case hapticMulti = "HapticsAnalysisMulti"
    case downloads = "DownloadsOpenToList"
    case profile = "ProfileSwitchToShellReady"

    static let category = "MediaflowPerformance"

    init?(category: String, name: String) {
        guard category == Self.category else { return nil }
        self.init(rawValue: name)
    }

    var name: StaticString {
        switch self {
        case .recapOpen: "YearRecapOpenToCover"
        case .recapReport: "YearRecapReport"
        case .recapRequests: "YearRecapSeerr"
        case .recapReady: "YearRecapOpenToSwipe"
        case .coldHome: "ColdStartToHomeReady"
        case .catalog: "CatalogOpenToCards"
        case .play: "PlayRequestToFrameEvidence"
        case .seek: "SeekBeganToLanded"
        case .hapticStartup: "HapticsStartToFirstPCM"
        case .hapticMono: "HapticsAnalysisMono"
        case .hapticMulti: "HapticsAnalysisMulti"
        case .downloads: "DownloadsOpenToList"
        case .profile: "ProfileSwitchToShellReady"
        }
    }

    var definition: String {
        switch self {
        case .recapOpen: "Annual presentation to a visible cover."
        case .recapReport: "Personal annual API request and validation."
        case .recapRequests: "Personal request pages and watched matches."
        case .recapReady: "Annual presentation to interactive slides."
        case .coldHome: "App initialization to foreground Home content for a restored profile, after the launch cover."
        case .catalog: "Visible connected Discover to first presentable cards, including cached cards."
        case .play: "Play request to AVKit layer readiness or engine frame evidence. Display composition is not observable."
        case .seek: "Engine seek began to matching landed event. A stall at the landing deadline counts as a failure."
        case .hapticStartup: "Active haptic analysis startup to first accepted decoded PCM, including silent audio."
        case .hapticMono: "20 seconds of playback with active single-channel haptic analysis. Process-wide resources."
        case .hapticMulti: "20 seconds of playback with active multi-channel haptic analysis. Process-wide resources."
        case .downloads: "Downloads request to grouped list appearance, including an empty list. Excludes disk usage."
        case .profile: "Remembered profile activation after authentication to visible tabs for that profile. Excludes row loading."
        }
    }

    static let log: OSLog = {
        #if os(iOS) || os(macOS)
        #if compiler(>=6.4)
        if #available(iOS 27, macOS 27, *) { return MetricManager.logHandle(category: category) }
        #endif
        return MXMetricManager.makeLogHandle(category: category)
        #else
        return OSLog(subsystem: AppBrand.loggingSubsystem, category: category)
        #endif
    }()

    func emit(_ type: OSSignpostType, id: OSSignpostID) {
        #if os(iOS) || os(macOS)
        // The default format carries MetricKit's resource snapshot. Do not replace it with text.
        mxSignpost(type, log: Self.log, name: name, signpostID: id)
        #else
        os_signpost(type, log: Self.log, name: name, signpostID: id)
        #endif
    }
}

@MainActor
final class PerformanceSpan {
    let operation: PerformanceOperation
    private let id = OSSignpostID(log: PerformanceOperation.log)
    private let start = Date()
    private let clock = ContinuousClock.now
    private var timeout: Task<Void, Never>?
    private var deliver: (@MainActor (PerformanceReport) -> Void)?
    private(set) var outcome: PerformanceReport.Outcome?
    var isOpen: Bool { outcome == nil }

    fileprivate init(_ operation: PerformanceOperation, deliver: @escaping @MainActor (PerformanceReport) -> Void) {
        self.operation = operation
        self.deliver = deliver
        operation.emit(.begin, id: id)
        // A missing callback (e.g. a discarded presentation) must never reach the next session.
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(120))
            if !Task.isCancelled { self?.finish(.failed) }
        }
    }

    func finish(_ outcome: PerformanceReport.Outcome) {
        guard let deliver else { return }
        let elapsed = clock.duration(to: .now).components
        operation.emit(.end, id: id)
        self.deliver = nil
        self.outcome = outcome
        timeout?.cancel()
        let ms = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
        var record = PerformanceReport(source: .local, kind: .interval, start: start,
                                       end: start.addingTimeInterval(ms / 1000), context: .current,
                                       operation: operation, outcome: outcome)
        record.add(.duration, ms, .ms)
        deliver(record)
    }
}

/// One current attempt per operation. Callers with asynchronous completions keep their own
/// span, so a late callback can only close the attempt that actually issued it.
@MainActor
final class PerformanceIntervals {
    static let shared = PerformanceIntervals(deliver: record)

    private static func record(_ report: PerformanceReport) {
        if let name = report.operation, let outcome = report.outcome, let ms = report.values.first?.value {
            LogTap.shared.note("[Performance] \(name.rawValue) \(outcome.rawValue) \(Int(ms.rounded())) ms")
        }
        Task(priority: .utility) { await PerformanceHistory.shared.receive([report]) }
    }

    private var active: [PerformanceOperation: PerformanceSpan] = [:]
    var hasActiveOperation: Bool { active.values.contains(where: \.isOpen) }
    private let deliver: @MainActor (PerformanceReport) -> Void
    private var launched = false
    private var targetProfile: ProfileKey?

    init(deliver: @escaping @MainActor (PerformanceReport) -> Void) { self.deliver = deliver }

    @discardableResult
    func begin(_ operation: PerformanceOperation) -> PerformanceSpan {
        active[operation]?.finish(.cancelled)
        let span = PerformanceSpan(operation, deliver: deliver)
        active[operation] = span
        return span
    }

    func finish(_ operation: PerformanceOperation, _ outcome: PerformanceReport.Outcome) {
        active[operation]?.finish(outcome)
    }

    func cancelAll() {
        for span in active.values { span.finish(.cancelled) }
        targetProfile = nil
    }

    func launch() {
        guard !launched else { return }
        launched = true
        begin(.coldHome)
        #if os(iOS) || os(macOS)
        _ = MetricKitCollector.shared
        #else
        Task(priority: .utility) { _ = await PerformanceHistory.shared.snapshot() }
        #endif
    }

    func switchProfile(to profile: ProfileKey) -> PerformanceSpan {
        cancelAll()
        targetProfile = profile
        return begin(.profile)
    }

    func pendingSwitch(to serverID: String?) -> PerformanceSpan? {
        guard let targetProfile, targetProfile.serverID == serverID else { return nil }
        return active[.profile]
    }

    func sessionChanged(to profile: ProfileKey?) {
        guard profile != nil, profile == targetProfile else { cancelAll(); return }
        for span in active.values where span.operation != .profile { span.finish(.cancelled) }
    }

    func shellReady(for profile: ProfileKey) {
        guard targetProfile == profile else { return }
        targetProfile = nil
        finish(.profile, .success)
    }
}

/// One successful startup and one resource window per player. Allow a native
/// output fallback and an interrupted attempt without logging every seek.
@MainActor
final class HapticPerformanceMeasurements {
    private let intervals: PerformanceIntervals
    private var generation: Int?
    private var attempts = 0
    private var receivedPCM = false
    private var sampled = false
    private var startup: PerformanceSpan?
    private var sample: PerformanceSpan?
    private var deadline: Task<Void, Never>?
    private var lastPCM: ContinuousClock.Instant?

    init(intervals: PerformanceIntervals = .shared) { self.intervals = intervals }

    func begin(generation: Int) {
        guard self.generation != generation else { return }
        if let old = self.generation { end(.cancelled, generation: old) }
        guard !sampled, attempts < 3 else { return }
        attempts += 1
        self.generation = generation
        if !receivedPCM { startup = intervals.begin(.hapticStartup) }
    }

    func accept(generation: Int, channels: UInt32, now: ContinuousClock.Instant = .now) {
        guard self.generation == generation, channels > 0 else { return }
        if let startup {
            guard startup.isOpen else { end(.cancelled, generation: generation); return }
            startup.finish(.success)
            self.startup = nil
            receivedPCM = true
        }
        let operation: PerformanceOperation = channels == 1 ? .hapticMono : .hapticMulti
        lastPCM = now
        if let sample {
            if sample.operation != operation || !sample.isOpen { end(.cancelled, generation: generation) }
            return
        }
        let span = intervals.begin(operation)
        sample = span
        deadline = Task { [weak self, weak span] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            // A PCM discontinuity can restart analysis within the same generation.
            guard let self, let span, self.sample === span else { return }
            self.finishWindow(generation: generation)
        }
    }

    func finishWindow(generation: Int, now: ContinuousClock.Instant = .now) {
        guard self.generation == generation, let sample, let lastPCM else { return }
        guard sample.isOpen, lastPCM.duration(to: now) < .seconds(3) else {
            end(.failed, generation: generation)
            return
        }
        sampled = true
        end(.success, generation: generation)
    }

    func end(_ outcome: PerformanceReport.Outcome, generation: Int) {
        guard self.generation == generation else { return }
        deadline?.cancel()
        deadline = nil
        startup?.finish(outcome)
        sample?.finish(outcome)
        startup = nil
        sample = nil
        lastPCM = nil
        self.generation = nil
    }
}
