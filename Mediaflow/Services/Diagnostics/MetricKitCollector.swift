#if os(iOS) || os(macOS)
import Foundation
import MetricKit

/// Owned by the process, never a scene or a profile. No synchronous payload enumeration on launch.
nonisolated final class MetricKitCollector: Sendable {
    static let shared = MetricKitCollector(history: .shared)
    private let task: Task<Void, Never>

    init(history: PerformanceHistory) {
        task = Task.detached(priority: .utility) {
            _ = await history.snapshot() // also expire old reports on quiet launches
            guard !Task.isCancelled else { return }
            #if compiler(>=6.4)
            if #available(iOS 27, macOS 27, *) {
                let manager = MetricManager()
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        for await report in manager.metricReports {
                            guard !Task.isCancelled else { break }
                            await Self.receive(report, into: history)
                        }
                    }
                    group.addTask {
                        for await report in manager.diagnosticReports {
                            guard !Task.isCancelled else { break }
                            await Self.receive(report, into: history)
                        }
                    }
                }
                return
            }
            #endif
            let (stream, continuation) = AsyncStream<[PerformanceReport]>.makeStream()
            let subscriber = LegacySubscriber(continuation: continuation)
            let manager = MXMetricManager.shared
            manager.add(subscriber)
            defer {
                manager.remove(subscriber)
                continuation.finish()
            }
            for await reports in stream {
                guard !Task.isCancelled else { break }
                await history.receive(reports)
            }
        }
    }

    deinit { task.cancel() }

    #if compiler(>=6.4)
    @available(iOS 27, macOS 27, *)
    static func receive(_ report: DiagnosticReport, into history: PerformanceHistory) async {
        guard !Task.isCancelled, let event = PerformanceReport(diagnostic: report) else { return }
        await history.receive([event])
    }

    @available(iOS 27, macOS 27, *)
    static func receive(_ report: MetricReport, into history: PerformanceHistory) async {
        guard !Task.isCancelled, !report.intervalEntries.isEmpty else { return }
        let env = report.environment
        var record = PerformanceReport(source: .MetricManager, kind: .daily,
            start: report.timeRange.start, end: report.timeRange.end,
            context: .init(version: env?.latestApplicationVersion, build: env?.applicationBuildVersion,
                           osVersion: env?.osVersion.number, multipleVersions: env?.includesMultipleApplicationVersions))
        // No StateReporting domains are registered. Adding state slices would double-count.
        for value in report.intervalEntries.fullDayEntry.values { record.include(value) }
        await history.receive([record])
    }
    #endif
}

#if compiler(>=6.4)
@available(iOS 27, macOS 27, *)
private nonisolated extension PerformanceReport {
    init?(diagnostic report: DiagnosticReport) {
        let env = report.environment
        let context = Context(version: env.applicationVersion, build: env.applicationBuildVersion,
                              osVersion: env.osVersion.number)
        func event(_ kind: Kind) -> Self {
            Self(source: .MetricManager, kind: kind, start: report.timeRange.start,
                 end: report.timeRange.end, context: context)
        }
        switch report.result {
        case .crash(let crash):
            self = event(.crash)
            if let signal = crash.signal { add(.signal, Double(signal), .code) }
            if let type = crash.exceptionType { add(.exceptionType, Double(type), .code) }
        case .hang(let hang):
            self = event(.hang)
            time(.duration, hang.hangDuration)
        case .appLaunch(let launch):
            self = event(.slowLaunch)
            time(.duration, launch.launchDuration)
        case .cpuException(let cpu):
            self = event(.cpuException)
            time(.cpuTime, cpu.totalCPUTime)
            time(.sampledTime, cpu.totalSampledTime)
        case .diskWriteException(let disk):
            self = event(.diskWriteException)
            bytes(.logicalWrites, disk.totalBytesWritten)
        #if os(iOS)
        case .memoryException: self = event(.memoryException)
        #endif
        @unknown default: return nil
        }
    }

    mutating func include(_ result: MetricResult) {
        switch result {
        case .cpuTime(let m): time(.cpuTime, m.value)
        case .gpuTime(let m): time(.gpuTime, m.value)
        case .logicalDiskWrites(let m): bytes(.logicalWrites, m.value)
        case .totalWiFiDownload(let m): bytes(.wifiDownload, m.value)
        case .totalWiFiUpload(let m): bytes(.wifiUpload, m.value)
        #if os(iOS)
        case .peakMemory(let m): bytes(.peakMemory, m.value)
        case .suspendedMemory(let m): bytes(.suspendedMemory, m.value.average)
        case .totalCellularDownload(let m): bytes(.cellularDownload, m.value)
        case .totalCellularUpload(let m): bytes(.cellularUpload, m.value)
        #endif
        case .timeToFirstDraw(let m): distribution(.firstDraw, m.histogram)
        case .optimizedTimeToFirstDraw(let m): distribution(.optimizedFirstDraw, m.histogram)
        case .extendedLaunch(let m): distribution(.extendedLaunch, m.histogram)
        case .applicationResumeTime(let m): distribution(.resume, m.histogram)
        case .hangTime(let m): distribution(.hang, m.histogram)
        case .hitchTime(let m):
            add(.hitchRatio, m.ratio.converted(to: .baseUnit()).value, .msPerSecond)
            time(.hitchTime, m.totalHitchTime)
            time(.animationTime, m.totalAnimationTime)
        case .foregroundTermination(let m):
            exits(.foreground, normal: m.normalTerminationCount, limit: m.memoryLimitTerminationCount,
                  access: m.badAccessTerminationCount, abnormal: m.abnormalTerminationCount,
                  illegal: m.illegalInstructionTerminationCount, watchdog: m.watchdogTerminationCount)
        case .backgroundTermination(let m):
            exits(.background, normal: m.normalTerminationCount, limit: m.memoryLimitTerminationCount,
                  access: m.badAccessTerminationCount, abnormal: m.abnormalTerminationCount,
                  illegal: m.illegalInstructionTerminationCount, watchdog: m.watchdogTerminationCount,
                  cpu: m.highCPUTerminationCount, pressure: m.systemPressureTerminationCount,
                  locked: m.fileLockTerminationCount, timeout: m.taskTimeoutTerminationCount)
        case .signpostInterval(let m):
            guard let op = PerformanceOperation(category: m.signpostCategory, name: m.signpostName) else { return }
            add(.occurrences, Double(m.totalCount), .count, for: op)
            distribution(.duration, m.signpostDuration, for: op)
            if let value = m.cpuTime { time(.cpuTime, value, for: op) }
            if let value = m.logicalWrites { bytes(.logicalWrites, value, for: op) }
            if let value = m.averageMemory { bytes(.averageMemory, value.average, for: op) }
            if let value = m.hitchTimeRatio { add(.hitchRatio, value.converted(to: .baseUnit()).value, .msPerSecond, for: op) }
            if let value = m.totalHitchTime { time(.hitchTime, value, for: op) }
            if let value = m.totalAnimationTime { time(.animationTime, value, for: op) }
        default: break
        }
    }

    mutating func distribution(_ field: Field, _ histogram: Histogram<UnitDuration>, for operation: PerformanceOperation? = nil) {
        self.histogram(field, histogram.buckets.compactMap { Bucket($0.lowerBound, $0.upperBound, $0.count) }, for: operation)
    }
}
#endif
#endif
