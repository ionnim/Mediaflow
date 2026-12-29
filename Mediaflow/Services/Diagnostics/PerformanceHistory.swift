import Foundation

/// Device scoped. Keep frequent local measurements from rewriting or evicting daily reports.
actor PerformanceHistory {
    static let defaultDirectory = URL.cachesDirectory.appending(path: "MediaflowPerformance")
    static let shared = PerformanceHistory(directory: defaultDirectory)
    static let retention: TimeInterval = 14 * 86400

    private struct Entry: Codable, Sendable {
        let received: Date
        let report: PerformanceReport
    }

    private let directory: URL
    private let byteLimit: Int
    private let countLimit: Int

    init(directory: URL, byteLimit: Int = 256 * 1024, countLimit: Int = 96) {
        self.directory = directory
        self.byteLimit = byteLimit
        self.countLimit = countLimit
    }

    func receive(_ reports: [PerformanceReport], now: Date = Date()) {
        guard !Task.isCancelled, !reports.isEmpty else { return }
        for local in Set(reports.map { $0.kind == .interval }) {
            _ = update(local: local, adding: reports.filter { ($0.kind == .interval) == local }, now: now)
        }
    }

    func snapshot(now: Date = Date()) -> [PerformanceReport] {
        let system = update(local: false, adding: [], now: now)
        let local = update(local: true, adding: [], now: now)
        return (system + local).sorted { $0.end > $1.end }
    }

    private func update(local: Bool, adding reports: [PerformanceReport], now: Date) -> [PerformanceReport] {
        let url = directory.appending(path: local ? "intervals.json" : "system.json")
        let manager = FileManager.default
        do {
            var entries: [Entry] = []
            let exists = manager.fileExists(atPath: url.path)
            if exists, let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= byteLimit {
                let data = try Data(contentsOf: url)
                entries = (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
            }
            let previousCount = entries.count
            entries.removeAll { now.timeIntervalSince($0.received) >= Self.retention }
            var changed = entries.count != previousCount || (exists && entries.isEmpty)
            let encoder = JSONEncoder()
            for report in reports where report.start <= report.end {
                guard !entries.contains(where: { $0.report == report }),
                      let data = try? encoder.encode([Entry(received: now, report: report)]),
                      data.count <= byteLimit else { continue }
                entries.append(Entry(received: now, report: report))
                changed = true
            }
            if entries.count > countLimit {
                entries.removeFirst(entries.count - countLimit)
                changed = true
            }
            if changed {
                if entries.isEmpty {
                    if exists { try manager.removeItem(at: url) }
                } else {
                    var data = try encoder.encode(entries)
                    while data.count > byteLimit {
                        entries.removeFirst()
                        data = try encoder.encode(entries)
                    }
                    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                    try data.write(to: url, options: .atomic)
                }
            }
            return entries.map(\.report)
        } catch {
            // File errors can include the full container path.
            LogTap.shared.note("[Performance] history unavailable")
            return []
        }
    }
}
