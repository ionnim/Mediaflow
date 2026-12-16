#if os(iOS) || os(macOS)
import Foundation
import MetricKit

/// MX callbacks run on a background queue. Only the projected Sendable values cross it.
nonisolated final class LegacySubscriber: NSObject, MXMetricManagerSubscriber {
    private let continuation: AsyncStream<[PerformanceReport]>.Continuation

    init(continuation: AsyncStream<[PerformanceReport]>.Continuation) {
        self.continuation = continuation
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        continuation.yield(payloads.map(PerformanceReport.init(metrics:)))
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            var events: [PerformanceReport] = []
            func event(_ kind: PerformanceReport.Kind, _ d: MXDiagnostic) -> PerformanceReport {
                PerformanceReport(source: .MXMetricManager, kind: kind, start: payload.timeStampBegin,
                    end: payload.timeStampEnd, context: .init(version: d.applicationVersion,
                        build: d.metaData.applicationBuildVersion, osVersion: d.metaData.osVersion),
                    indexInPayload: events.count)
            }
            for d in payload.crashDiagnostics ?? [] {
                var report = event(.crash, d)
                if let signal = d.signal { report.add(.signal, signal.doubleValue, .code) }
                if let type = d.exceptionType { report.add(.exceptionType, type.doubleValue, .code) }
                events.append(report)
            }
            for d in payload.hangDiagnostics ?? [] {
                var report = event(.hang, d)
                report.time(.duration, d.hangDuration)
                events.append(report)
            }
            #if os(iOS)
            for d in payload.appLaunchDiagnostics ?? [] {
                var report = event(.slowLaunch, d)
                report.time(.duration, d.launchDuration)
                events.append(report)
            }
            #endif
            for d in payload.cpuExceptionDiagnostics ?? [] {
                var report = event(.cpuException, d)
                report.time(.cpuTime, d.totalCPUTime)
                report.time(.sampledTime, d.totalSampledTime)
                events.append(report)
            }
            for d in payload.diskWriteExceptionDiagnostics ?? [] {
                var report = event(.diskWriteException, d)
                report.bytes(.logicalWrites, d.totalWritesCaused)
                events.append(report)
            }
            continuation.yield(events)
        }
    }
}

private nonisolated extension PerformanceReport {
    init(metrics m: MXMetricPayload) {
        self.init(source: .MXMetricManager, kind: .daily, start: m.timeStampBegin, end: m.timeStampEnd,
                  context: .init(version: m.latestApplicationVersion, build: m.metaData?.applicationBuildVersion,
                                 osVersion: m.metaData?.osVersion, multipleVersions: m.includesMultipleApplicationVersions))
        if let launch = m.applicationLaunchMetrics {
            distribution(.firstDraw, launch.histogrammedTimeToFirstDraw)
            distribution(.optimizedFirstDraw, launch.histogrammedOptimizedTimeToFirstDraw)
            distribution(.extendedLaunch, launch.histogrammedExtendedLaunch)
            distribution(.resume, launch.histogrammedApplicationResumeTime)
        }
        if let ui = m.applicationResponsivenessMetrics { distribution(.hang, ui.histogrammedApplicationHangTime) }
        if let animation = m.animationMetrics {
            ratio(.hitchRatio, animation.hitchTimeRatio)
            ratio(.scrollHitchRatio, animation.scrollHitchTimeRatio)
        }
        if let cpu = m.cpuMetrics { time(.cpuTime, cpu.cumulativeCPUTime) }
        if let gpu = m.gpuMetrics { time(.gpuTime, gpu.cumulativeGPUTime) }
        if let disk = m.diskIOMetrics { bytes(.logicalWrites, disk.cumulativeLogicalWrites) }
        if let memory = m.memoryMetrics {
            bytes(.peakMemory, memory.peakMemoryUsage)
            bytes(.suspendedMemory, memory.averageSuspendedMemory.averageMeasurement)
        }
        if let network = m.networkTransferMetrics {
            bytes(.wifiUpload, network.cumulativeWifiUpload)
            bytes(.wifiDownload, network.cumulativeWifiDownload)
            #if os(iOS)
            bytes(.cellularUpload, network.cumulativeCellularUpload)
            bytes(.cellularDownload, network.cumulativeCellularDownload)
            #endif
        }
        if let exits = m.applicationExitMetrics {
            let f = exits.foregroundExitData
            self.exits(.foreground, normal: f.cumulativeNormalAppExitCount, limit: f.cumulativeMemoryResourceLimitExitCount,
                       access: f.cumulativeBadAccessExitCount, abnormal: f.cumulativeAbnormalExitCount,
                       illegal: f.cumulativeIllegalInstructionExitCount, watchdog: f.cumulativeAppWatchdogExitCount)
            let b = exits.backgroundExitData
            self.exits(.background, normal: b.cumulativeNormalAppExitCount, limit: b.cumulativeMemoryResourceLimitExitCount,
                       access: b.cumulativeBadAccessExitCount, abnormal: b.cumulativeAbnormalExitCount,
                       illegal: b.cumulativeIllegalInstructionExitCount, watchdog: b.cumulativeAppWatchdogExitCount,
                       cpu: b.cumulativeCPUResourceLimitExitCount, pressure: b.cumulativeMemoryPressureExitCount,
                       locked: b.cumulativeSuspendedWithLockedFileExitCount, timeout: b.cumulativeBackgroundTaskAssertionTimeoutExitCount)
        }
        for signpost in m.signpostMetrics ?? [] {
            guard let op = PerformanceOperation(category: signpost.signpostCategory, name: signpost.signpostName),
                  let data = signpost.signpostIntervalData else { continue }
            add(.occurrences, Double(signpost.totalCount), .count, for: op)
            distribution(.duration, data.histogrammedSignpostDuration, for: op)
            if let cpu = data.cumulativeCPUTime { time(.cpuTime, cpu, for: op) }
            if let disk = data.cumulativeLogicalWrites { bytes(.logicalWrites, disk, for: op) }
            if let memory = data.averageMemory { bytes(.averageMemory, memory.averageMeasurement, for: op) }
            if let hitch = data.cumulativeHitchTimeRatio { ratio(.hitchRatio, hitch, for: op) }
        }
    }

    mutating func distribution(_ field: Field, _ histogram: MXHistogram<UnitDuration>, for operation: PerformanceOperation? = nil) {
        let buckets = histogram.bucketEnumerator.compactMap { object -> Bucket? in
            guard let b = object as? MXHistogramBucket<UnitDuration> else { return nil }
            return Bucket(b.bucketStart, b.bucketEnd, b.bucketCount)
        }
        self.histogram(field, buckets, for: operation)
    }

    mutating func ratio(_ field: Field, _ ratio: Measurement<Foundation.Unit>, for operation: PerformanceOperation? = nil) {
        let unit: Unit = ["ms per s", "ms/s"].contains(ratio.unit.symbol) ? .msPerSecond : .ratio
        add(field, ratio.value, unit, for: operation)
    }
}
#endif
