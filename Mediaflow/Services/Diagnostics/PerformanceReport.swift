import Foundation

/// This is the entire on-disk and export schema. Never archive MetricKit payloads, errors,
/// state labels, stacks, arbitrary signposts or LogTap lines.
nonisolated struct PerformanceReport: Codable, Equatable, Sendable {
    enum Source: String, Codable { case MetricManager, MXMetricManager, local }
    enum Kind: String, Codable, CaseIterable {
        case daily, interval, crash, hang, slowLaunch, cpuException, diskWriteException, memoryException
    }
    enum Outcome: String, Codable { case success, cancelled, failed, empty }
    enum Platform: String, Codable { case iOS, iPadOS, macOS, tvOS }

    struct Context: Codable, Equatable {
        let version: String?
        let build: String?
        let osVersion: String?
        let multipleVersions: Bool?

        init(version: String?, build: String?, osVersion: String?, multipleVersions: Bool? = nil) {
            self.version = Self.number(version)
            self.build = Self.number(build)
            // MXMetaData may prefix the version with a platform and append an OS build.
            var os = osVersion ?? ""
            for prefix in ["iPhone OS ", "iOS ", "iPadOS ", "macOS ", "Mac OS X "] where os.hasPrefix(prefix) {
                os.removeFirst(prefix.count)
                break
            }
            self.osVersion = Self.number(os.components(separatedBy: " (").first)
            self.multipleVersions = multipleVersions
        }

        private static func number(_ string: String?) -> String? {
            guard let string, !string.isEmpty, string.utf8.count <= 24,
                  string.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) else { return nil }
            let parts = string.split(separator: ".", omittingEmptySubsequences: false)
            return parts.count <= 3 && parts.allSatisfy { !$0.isEmpty } ? string : nil
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(version: try c.decodeIfPresent(String.self, forKey: .version),
                      build: try c.decodeIfPresent(String.self, forKey: .build),
                      osVersion: try c.decodeIfPresent(String.self, forKey: .osVersion),
                      multipleVersions: try c.decodeIfPresent(Bool.self, forKey: .multipleVersions))
        }

        static let current: Self = {
            let env = LogExportSession.Environment.current
            return Self(version: env.appVersion, build: env.build, osVersion: env.systemVersion)
        }()
    }

    struct Bucket: Codable, Equatable {
        let lower: Double
        let upper: Double
        let count: Int

        init?(_ lower: Measurement<UnitDuration>, _ upper: Measurement<UnitDuration>, _ count: Int) {
            self.lower = lower.converted(to: .milliseconds).value
            self.upper = upper.converted(to: .milliseconds).value
            self.count = count
            guard count > 0, self.lower.isFinite, self.upper.isFinite else { return nil }
        }
    }

    enum Field: String, Codable {
        case firstDraw, optimizedFirstDraw, extendedLaunch, resume, hang, hitchRatio, scrollHitchRatio
        case hitchTime, animationTime, cpuTime, gpuTime, peakMemory, suspendedMemory, logicalWrites
        case wifiUpload, wifiDownload, cellularUpload, cellularDownload
        case normal, memoryLimit, highCPU, pressure, badAccess, abnormal, illegalInstruction, watchdog
        case lockedFile, taskTimeout, duration, occurrences, averageMemory, signal, exceptionType, sampledTime
    }

    enum Unit: String, Codable { case ms, bytes, count, ratio, msPerSecond = "ms/s", code }
    enum Phase: String, Codable { case foreground, background }

    struct Value: Codable, Equatable {
        let field: Field
        let unit: Unit
        var value: Double?
        var buckets: [Bucket]?
        var operation: PerformanceOperation?
        var phase: Phase?
    }

    let source: Source
    let kind: Kind
    let start: Date
    let end: Date
    let context: Context
    var operation: PerformanceOperation?
    var outcome: Outcome?
    /// Two equal events in a single legacy payload must survive replay deduplication.
    var indexInPayload: Int?
    var values: [Value] = []

    mutating func add(_ field: Field, _ value: Double, _ unit: Unit, for operation: PerformanceOperation? = nil) {
        guard value.isFinite else { return }
        values.append(Value(field: field, unit: unit, value: value, operation: operation))
    }

    mutating func time(_ field: Field, _ duration: Measurement<UnitDuration>, for operation: PerformanceOperation? = nil) {
        add(field, duration.converted(to: .milliseconds).value, .ms, for: operation)
    }

    mutating func bytes(_ field: Field, _ size: Measurement<UnitInformationStorage>, for operation: PerformanceOperation? = nil) {
        add(field, size.converted(to: .bytes).value, .bytes, for: operation)
    }

    mutating func histogram(_ field: Field, _ buckets: [Bucket], for operation: PerformanceOperation? = nil) {
        values.append(Value(field: field, unit: .ms, buckets: buckets, operation: operation))
    }

    mutating func exits(_ phase: Phase, normal: Int, limit: Int, access: Int, abnormal: Int,
                        illegal: Int, watchdog: Int, cpu: Int? = nil, pressure: Int? = nil,
                        locked: Int? = nil, timeout: Int? = nil) {
        let counts: [(Field, Int?)] = [(.normal, normal), (.memoryLimit, limit), (.badAccess, access),
            (.abnormal, abnormal), (.illegalInstruction, illegal), (.watchdog, watchdog),
            (.highCPU, cpu), (.pressure, pressure), (.lockedFile, locked), (.taskTimeout, timeout)]
        for (field, count) in counts {
            if let count { values.append(Value(field: field, unit: .count, value: Double(count), phase: phase)) }
        }
    }
}

nonisolated struct PerformanceAttachment: Sendable {
    let data: Data
    init(_ snapshot: PerformanceExport) throws { data = try snapshot.json() }
}

nonisolated struct PerformanceExport: Encodable, Sendable {
    static let filename = "mediaflow-performance.json"
    let schema = 1
    let platform: PerformanceReport.Platform
    #if targetEnvironment(simulator)
    let simulator = true
    #else
    let simulator = false
    #endif
    let exportedAt: Date
    let currentBuild = PerformanceReport.Context.current
    let category = PerformanceOperation.category
    let operations: [PerformanceOperation]
    let intervalDefinitions: [String: String]
    let systemReporting: String?
    let supportedDiagnostics: [PerformanceReport.Kind]
    let reports: [PerformanceReport]
    #if os(iOS)
    var interfaceHistory: [InterfaceTrace]?
    #endif

    init(reports: [PerformanceReport], platform: PerformanceReport.Platform, now: Date = Date()) {
        self.platform = platform
        self.exportedAt = now
        self.reports = reports
        operations = PerformanceOperation.allCases.filter {
            switch $0 {
            case .downloads: platform != .tvOS
            case .hapticStartup, .hapticMono, .hapticMulti: platform == .iOS
            default: true
            }
        }
        intervalDefinitions = Dictionary(uniqueKeysWithValues: operations.map { ($0.rawValue, $0.definition) })
        systemReporting = platform == .tvOS ? nil :
            "Aggregates arrive at most daily per source and can mix outcomes. Diagnostics arrive as available. Missing data is not zero."
        var kinds: [PerformanceReport.Kind] = [.crash, .hang, .slowLaunch, .cpuException, .diskWriteException]
        #if os(iOS)
        if #available(iOS 27, *) { kinds.append(.memoryException) }
        #elseif os(macOS)
        if #unavailable(macOS 27) { kinds.removeAll { $0 == .slowLaunch } }
        #endif
        supportedDiagnostics = platform == .tvOS ? [] : kinds
    }

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var value = encoder.singleValueContainer()
            try value.encode(date.ISO8601Format(.init(includingFractionalSeconds: true)))
        }
        return try encoder.encode(self)
    }
}
