import CoreFoundation
import Foundation
import Synchronization

/// Only fixed identifiers belong here. Never pass an item, profile, library name, URL or error.
nonisolated struct InterfaceTrace: Codable, Equatable, Sendable {
    enum Action: String, Codable, Sendable {
        case launch, returning, active, inactive, background
        case home, mediaLibrary, liveTV, music, catalog, search, downloads, settings, profiles
        case titleAppeared, titleDisappeared, catalogDetailAppeared, catalogDetailDisappeared
        case settingsAppeared, settingsDisappeared
        case playerAppeared, playerDisappeared
        case restore, localNetwork, watchlist, requests, liveStreams, cloud, route
        case mainLoopBusy, mainLoopRecovered
    }

    struct Event: Codable, Equatable, Sendable {
        let action: Action
        let time: Date
        var operationID: Int?
        var elapsedMS: Int?
    }

    let context: PerformanceReport.Context
    let launched: Date
    var events: [Event] = []
    // Keep the last slow turn even if the viewer keeps using the app for hours afterwards.
    var lastDelay: [Event]?

    mutating func append(_ event: Event) {
        if events.count >= 32 { events.removeFirst() }
        events.append(event)
        if event.action == .mainLoopBusy || event.action == .mainLoopRecovered {
            lastDelay = events
        }
    }
}

/// All mutable state, encoding and file access are confined to this utility queue.
/// The caller never waits for a write, including during application suspension.
nonisolated final class InterfaceJournal: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Mediaflow.interface.history", qos: .utility)
    private let customDirectory: URL?
    private var directory: URL { customDirectory ?? PerformanceHistory.defaultDirectory }
    private var file: URL { directory.appending(path: "interface.json") }
    private var sessions: [InterfaceTrace] = []
    private var scheduled = false
    private var dirty = false
    private static let byteLimit = 64 * 1024

    init(directory: URL? = nil) { customDirectory = directory }

    func record(_ event: InterfaceTrace.Event) {
        queue.async { [self] in
            if sessions.isEmpty {
                sessions = [InterfaceTrace(context: .current, launched: event.time)]
                if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                   size <= Self.byteLimit, let data = try? Data(contentsOf: file),
                   let history = try? JSONDecoder().decode([InterfaceTrace].self, from: data) {
                    sessions += history.prefix(3).filter {
                        $0.events.count <= 32 && ($0.lastDelay?.count ?? 0) <= 32
                            && event.time.timeIntervalSince($0.launched) < PerformanceHistory.retention
                    }
                }
            }
            sessions[0].append(event)
            dirty = true
            switch event.action {
            case .mainLoopBusy, .background:
                flush()
            default:
                // One trailing write per burst, never a timer when the app is quiet.
                guard !scheduled else { return }
                scheduled = true
                queue.asyncAfter(deadline: .now() + 3) { [self] in
                    scheduled = false
                    flush()
                }
            }
        }
    }

    private func flush() {
        guard dirty else { return }
        guard let data = try? JSONEncoder().encode(sessions), data.count <= Self.byteLimit else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            dirty = false
        } catch { /* Best effort only. Preserve the previous file and retry on the next event. */ }
    }

    func snapshot(now: Date = Date()) async -> [InterfaceTrace] {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: sessions.filter {
                    now.timeIntervalSince($0.launched) < PerformanceHistory.retention
                })
            }
        }
    }
}

/// The observer times work between waking and going back to sleep. Waiting for input is
/// normal. No display link, periodic main-queue ping, stack sampling or per-turn task.
nonisolated final class InterfaceWatch: Sendable {
    private static let threshold: UInt64 = 1_000_000_000
    private let journal: InterfaceJournal
    private let pending = Mutex(Window())

    nonisolated struct Window: Sendable {
        private var start: UInt64?
        private var scheduled = false

        mutating func begin(_ now: UInt64) -> Bool {
            guard start == nil else { return false }
            start = now
            guard !scheduled else { return false }
            scheduled = true
            return true
        }

        // If a later turn shares an earlier deadline, wait only for its remaining time.
        mutating func check(_ now: UInt64, report: (Int) -> Void) -> UInt64? {
            guard let start else { scheduled = false; return nil }
            let elapsed = now - start
            if elapsed < InterfaceWatch.threshold { return InterfaceWatch.threshold - elapsed }
            scheduled = false
            report(Int(elapsed / 1_000_000))
            return nil
        }

        mutating func end(_ now: UInt64) -> Int? {
            guard let start else { return nil }
            self.start = nil
            let elapsed = now - start
            return elapsed >= InterfaceWatch.threshold ? Int(elapsed / 1_000_000) : nil
        }

        mutating func suspend() { start = nil }
    }

    init(journal: InterfaceJournal) { self.journal = journal }

    func begin() {
        if pending.withLock({ $0.begin(DispatchTime.now().uptimeNanoseconds) }) {
            check(after: Self.threshold)
        }
    }

    private func check(after nanos: UInt64) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .nanoseconds(Int(nanos))) { [self] in
            let remaining = pending.withLock { state in
                state.check(DispatchTime.now().uptimeNanoseconds) { ms in
                    journal.record(.init(action: .mainLoopBusy, time: Date(), elapsedMS: ms))
                }
            }
            if let remaining { check(after: remaining) }
        }
    }

    func end() {
        if let ms = pending.withLock({ $0.end(DispatchTime.now().uptimeNanoseconds) }) {
            journal.record(.init(action: .mainLoopRecovered, time: Date(), elapsedMS: ms))
        }
    }

    func suspend() { pending.withLock { $0.suspend() } }
}

@MainActor
final class InterfaceDiagnostics {
    static let shared = InterfaceDiagnostics()
    let journal: InterfaceJournal
    private lazy var watch = InterfaceWatch(journal: journal)
    private var observer: CFRunLoopObserver?
    private var sequence = 0

    init(journal: InterfaceJournal = InterfaceJournal()) { self.journal = journal }

    func mark(_ action: InterfaceTrace.Action) {
        journal.record(.init(action: action, time: Date()))
        switch action {
        case .launch, .returning, .active:
            guard observer == nil else { return }
            let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
            observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { [watch] _, activity in
                if activity == .afterWaiting { watch.begin() } else { watch.end() }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            watch.begin()
        case .background:
            if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
            observer = nil
            watch.suspend()
        default: break
        }
    }

    func tab(_ tab: ShellTab) {
        // A pinned tab can carry a private identifier. Retain only its generic category.
        mark(tab.appTab.flatMap { InterfaceTrace.Action(rawValue: $0.rawValue) } ?? .mediaLibrary)
    }

    /// The matching id also distinguishes overlapping or cancelled passes.
    func begin(_ action: InterfaceTrace.Action) -> () -> Void {
        sequence &+= 1
        let id = sequence
        let start = DispatchTime.now()
        journal.record(.init(action: action, time: Date(), operationID: id))
        return { [journal] in
            let elapsed = DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds
            journal.record(.init(action: action, time: Date(), operationID: id, elapsedMS: Int(elapsed / 1_000_000)))
        }
    }
}
