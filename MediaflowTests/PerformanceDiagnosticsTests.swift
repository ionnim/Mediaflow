import AetherEngine
import Foundation
import Testing
@testable import Mediaflow
#if os(iOS) && compiler(>=6.4)
import MetricKit
#endif

@MainActor
struct PerformanceDiagnosticsTests {
    @Test func hapticIntervalsUseAcceptedChannelsAndIgnoreSupersededCallbacks() {
        var records: [PerformanceReport] = []
        let intervals = PerformanceIntervals { records.append($0) }
        let metrics = HapticPerformanceMeasurements(intervals: intervals)
        let start = ContinuousClock.now
        metrics.accept(generation: 0, channels: 1)
        #expect(records.isEmpty)
        metrics.begin(generation: 1)
        metrics.begin(generation: 1)
        metrics.end(.failed, generation: 1)
        metrics.begin(generation: 2)
        metrics.accept(generation: 1, channels: 6)
        metrics.accept(generation: 2, channels: 0)
        #expect(records.map(\.outcome) == [.failed])
        metrics.accept(generation: 2, channels: 1, now: start)
        metrics.end(.cancelled, generation: 2)
        metrics.begin(generation: 3)
        metrics.accept(generation: 3, channels: 6, now: start)
        metrics.finishWindow(generation: 2)
        metrics.end(.cancelled, generation: 2)
        for i in 1...39 {
            metrics.accept(generation: 3, channels: 6, now: start.advanced(by: .milliseconds(i * 500)))
        }
        metrics.finishWindow(generation: 3, now: start.advanced(by: .seconds(20)))
        metrics.end(.cancelled, generation: 3)
        #expect(records.map(\.operation) == [.hapticStartup, .hapticStartup, .hapticMono, .hapticMulti])
        #expect(records.map(\.outcome) == [.failed, .success, .cancelled, .success])
    }

    @Test func hapticIntervalsBoundRetriesAndRejectStalePCMAndCancelledProfiles() {
        var records: [PerformanceReport] = []
        let intervals = PerformanceIntervals { records.append($0) }
        let metrics = HapticPerformanceMeasurements(intervals: intervals)
        let start = ContinuousClock.now
        metrics.begin(generation: 1)
        metrics.accept(generation: 1, channels: 2, now: start)
        metrics.finishWindow(generation: 1, now: start.advanced(by: .seconds(20)))
        metrics.begin(generation: 1)
        metrics.accept(generation: 1, channels: 1)
        intervals.cancelAll()
        metrics.accept(generation: 1, channels: 1)
        for generation in 2...50 {
            metrics.begin(generation: generation)
            metrics.accept(generation: generation, channels: 1)
            metrics.end(.cancelled, generation: generation)
        }
        #expect(records.map(\.outcome) == [.success, .failed, .cancelled, .cancelled])
        #expect(records.map(\.operation) == [.hapticStartup, .hapticMulti, .hapticMono, .hapticMono])
        for platform: PerformanceReport.Platform in [.iOS, .iPadOS, .tvOS, .macOS] {
            let export = PerformanceExport(reports: [], platform: platform)
            for operation: PerformanceOperation in [.hapticStartup, .hapticMono, .hapticMulti] {
                #expect(export.operations.contains(operation) == (platform == .iOS))
            }
        }
    }

    private func folder() -> URL {
        URL.temporaryDirectory.appending(path: "performance-test-\(UUID().uuidString)")
    }

    #if os(iOS)
    @Test func overlappingInterfaceOperationsHaveMatchingEndTimes() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let diagnostics = InterfaceDiagnostics(journal: InterfaceJournal(directory: url))
        let first = diagnostics.begin(.route)
        let second = diagnostics.begin(.route)
        second()
        first()
        diagnostics.mark(.background)
        let snapshot = await diagnostics.journal.snapshot()
        let events = try #require(snapshot.first).events.filter { $0.action == .route }
        #expect(events.compactMap(\.operationID) == [1, 2, 2, 1])
        #expect(events.prefix(2).allSatisfy { $0.elapsedMS == nil })
        #expect(events.suffix(2).allSatisfy { ($0.elapsedMS ?? -1) >= 0 })
    }

    @Test func quietTurnsShareOneCheckAndSuspensionIsNotAHang() {
        var window = InterfaceWatch.Window()
        var delays: [Int] = []
        for i in 0..<120 {
            let start = UInt64(i) * 8_000_000
            let scheduled = window.begin(start)
            #expect(scheduled == (i == 0))
            let duration = window.end(start + 1_000_000)
            #expect(duration == nil)
        }
        let next = window.check(1_000_000_000) { delays.append($0) }
        #expect(next == nil && delays.isEmpty)
        let scheduled = window.begin(1_100_000_000)
        #expect(scheduled)
        window.suspend()
        let afterResume = window.check(100_000_000_000) { delays.append($0) }
        #expect(afterResume == nil && delays.isEmpty)
    }

    @Test func delayedTurnSharesDeadlineAndReportsOnceBeforeRecovery() {
        var window = InterfaceWatch.Window()
        var delays: [Int] = []
        _ = window.begin(0)
        _ = window.end(100_000)
        let another = window.begin(900_000_000)
        #expect(!another)
        let next = window.check(1_000_000_000) { delays.append($0) }
        #expect(next == 900_000_000 && delays.isEmpty)
        let done = window.check(1_950_000_000) { delays.append($0) }
        #expect(done == nil && delays == [1050])
        let recovered = window.end(4_240_000_000)
        #expect(recovered == 3340)
        let duplicate = window.end(4_250_000_000)
        #expect(duplicate == nil)
    }

    @Test func interfaceJournalCoalescesAndPreservesAnUnfinishedDelayAcrossLaunches() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let file = url.appending(path: "interface.json")
        let now = Date()
        let first = InterfaceJournal(directory: url)
        for _ in 0..<64 { first.record(.init(action: .home, time: now)) }
        let burst = await first.snapshot()
        #expect(burst.first?.events.count == 32)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        first.record(.init(action: .requests, time: now, operationID: 1))
        first.record(.init(action: .mainLoopBusy, time: now, elapsedMS: 1023))
        _ = await first.snapshot() // queue barrier only, not a flush
        let saved = try Data(contentsOf: file)
        #expect(saved.count <= 64 * 1024)
        let next = InterfaceJournal(directory: url)
        next.record(.init(action: .launch, time: now))
        let history = await next.snapshot()
        #expect(history.count == 2)
        let trace = try #require(history.last?.lastDelay)
        #expect(trace.count == 32)
        #expect(trace.suffix(2).map(\.action) == [.requests, .mainLoopBusy])
        #expect(trace.last?.elapsedMS == 1023)
        var export = PerformanceExport(reports: [], platform: .iOS)
        export.interfaceHistory = history
        let text = String(decoding: try export.json(), as: UTF8.self)
        #expect(text.contains("interfaceHistory") && text.contains("mainLoopBusy"))
        #expect(!text.contains(url.path) && !text.contains("callStack"))
        next.record(.init(action: .background, time: now))
        _ = await next.snapshot()
    }

    @Test func interfaceHistoryBoundsSessionsExpiresAndRecoversAfterInvalidFile() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let file = url.appending(path: "interface.json")
        try Data(#"[{"action":"TEST_ONLY"}]"#.utf8).write(to: file)
        let now = Date()
        for i in 0..<6 {
            let journal = InterfaceJournal(directory: url)
            let time = now.addingTimeInterval(Double(i))
            journal.record(.init(action: .background, time: time))
            let snapshot = await journal.snapshot(now: time)
            #expect(snapshot.count == min(i + 1, 4))
        }
        let later = now.addingTimeInterval(PerformanceHistory.retention + 10)
        let journal = InterfaceJournal(directory: url)
        journal.record(.init(action: .background, time: later))
        let history = await journal.snapshot(now: later)
        #expect(history.count == 1)
        #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("TEST_ONLY"))
    }
    #endif

    private func daily(_ second: Double) -> PerformanceReport {
        let start = Date(timeIntervalSinceReferenceDate: second)
        var record = PerformanceReport(source: .MetricManager, kind: .daily, start: start,
                                       end: start.addingTimeInterval(86400), context: .current)
        record.time(.cpuTime, Measurement(value: 2, unit: .seconds))
        return record
    }

    @Test func emptyReplayExpiryAndLimitsSurviveRestart() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let history = PerformanceHistory(directory: url, byteLimit: 2048, countLimit: 3)
        let now = Date()
        #expect(await history.snapshot().isEmpty)
        let empty = PerformanceExport(reports: [], platform: .tvOS)
        #expect(empty.supportedDiagnostics.isEmpty)
        #expect(!empty.operations.contains(.downloads))
        #expect(empty.systemReporting == nil)
        #expect(try JSONSerialization.jsonObject(with: empty.json()) is [String: Any])
        let first = daily(1)
        await history.receive([first, first], now: now)
        await history.receive([first], now: now)
        #expect(await history.snapshot() == [first])
        await history.receive([daily(2), daily(3), daily(4)], now: now)
        #expect(await history.snapshot() == [daily(4), daily(3), daily(2)])
        // Use the size of three real records, including the envelope, as the exact limit.
        let file = url.appending(path: "system.json")
        let limit = try Data(contentsOf: file).count
        var large = daily(5)
        large.add(.wifiUpload, 200, .bytes)
        let reloaded = PerformanceHistory(directory: url, byteLimit: limit, countLimit: 3)
        await reloaded.receive([large], now: now)
        let saved = await reloaded.snapshot()
        #expect(saved == [large, daily(4)])
        let data = try Data(contentsOf: file)
        #expect(data.count <= limit)
        var oversize = daily(6)
        for _ in 0..<100 { oversize.add(.wifiDownload, 100, .bytes) }
        await reloaded.receive([oversize])
        #expect(await reloaded.snapshot() == saved)
        #expect(await reloaded.snapshot(now: now.addingTimeInterval(PerformanceHistory.retention + 1)).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.appending(path: "system.json").path))
    }

    @Test func supersededAttemptsAndLateSeekEventsCloseExactlyOnce() {
        var records: [PerformanceReport] = []
        let intervals = PerformanceIntervals { records.append($0) }
        let first = intervals.begin(.catalog)
        let second = intervals.begin(.catalog)
        first.finish(.success)
        second.finish(.success)
        second.finish(.failed)
        let player = PlaybackMeasurements()
        func seek(_ id: UInt64, _ outcome: SeekEvent.Outcome) {
            player.observe(SeekEvent(id: id, origin: .programmatic, outcome: outcome, target: 77), intervals: intervals)
        }
        seek(1, .began)
        seek(1, .stalled)
        seek(2, .began)
        seek(1, .landed(renderedTime: 77))
        seek(2, .superseded)
        seek(3, .began)
        seek(3, .landed(renderedTime: 77))
        seek(4, .began)
        player.end(.cancelled)
        intervals.cancelAll()
        #expect(records.map(\.outcome) == [.cancelled, .success, .failed, .cancelled, .success, .cancelled])
        #expect(records.allSatisfy { $0.values.first?.unit == .ms && ($0.values.first?.value ?? -1) >= 0 })
        for op in PerformanceOperation.allCases {
            #expect(PerformanceOperation(category: PerformanceOperation.category, name: op.name.description) == op)
        }
    }

    @Test func switchOnlyFinishesForTargetShell() {
        var records: [PerformanceReport] = []
        let intervals = PerformanceIntervals { records.append($0) }
        let a = ProfileKey(serverID: "test", userID: "one")
        let b = ProfileKey(serverID: "test", userID: "two")
        intervals.begin(.play)
        _ = intervals.switchProfile(to: b)
        intervals.shellReady(for: a)
        #expect(records.map(\.outcome) == [.cancelled])
        intervals.sessionChanged(to: b)
        intervals.shellReady(for: b)
        intervals.shellReady(for: b)
        #expect(records.map(\.outcome) == [.cancelled, .success])
        _ = intervals.switchProfile(to: a)
        intervals.sessionChanged(to: nil)
        #expect(records.last?.outcome == .cancelled)
    }

    @Test func performanceDownloadCannotServeLogOrUntrustedMetadata() throws {
        let secret = "https://private.invalid/Users/secret?token=TEST_ONLY"
        let context = PerformanceReport.Context(version: secret, build: "192.0.2.1", osVersion: "/Users/secret")
        let report = PerformanceReport(source: .MXMetricManager, kind: .crash, start: .now, end: .now, context: context)
        let attachment = try PerformanceAttachment(PerformanceExport(reports: [report], platform: .tvOS))
        let file = folder()
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(secret.utf8).write(to: file)
        let persisted = try #require(PersistedLogFile(urls: [file]))
        let session = LogExportSession(lines: [secret], persistedLog: persisted, performance: attachment)
        func get(_ path: String, at date: Date = Date()) -> LogExportResponse {
            session.response(to: "GET /\(session.token)/\(path) HTTP/1.1\r\n\r\n", now: date)
        }
        let download = get(PerformanceExport.filename)
        #expect(download.status == 200)
        #expect(download.contentType == "application/json")
        #expect(download.body == attachment.data)
        #expect(get(LogExportSession.persistedLogName).status == 404)
        #expect(get(LogExportSession.sessionLogName).status == 404)
        #expect(get(PerformanceExport.filename, at: session.expiresAt).status == 410)
        #expect(session.persistedLog == nil)
        let output = String(decoding: download.body, as: UTF8.self)
        #expect(!output.contains("secret") && !output.contains("192.0.2.1") && !output.contains("TEST_ONLY"))
        #expect(!String(decoding: get("").body, as: UTF8.self).contains("secret"))
        #expect(PerformanceOperation(category: PerformanceOperation.category, name: secret) == nil)
    }

    #if os(iOS) && compiler(>=6.4)
    @Test func syntheticSDKDeliveryUsesProductionHandlers() async throws {
        guard #available(iOS 27, *) else { return }
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let history = PerformanceHistory(directory: url)
        // SDK Codable fixtures, never received from a real device.
        let environment = """
        "regionFormat":"US","osVersion":{"platform":"iOS","number":"27.2","buildNumber":"24"},
        "deviceType":"TEST_ONLY","platformArchitecture":"arm64","lowPowerModeEnabled":false,
        "isTestFlightApp":false,"bundleIdentifier":"TEST_ONLY","applicationBuildVersion":"12"
        """
        let metrics = """
        {"timeRange":{"begin":818760000,"end":818846400},
        "environment":{\(environment),"latestApplicationVersion":"1.0","includesMultipleApplicationVersions":true,
        "hasExceededStateLimit":false},"stateEntries":[],"intervalEntries":[{"duration":{"value":86400,"unit":"s"},
        "states":[],"values":[{"cpuTimeMetric":{"value":{"value":3,"unit":"s"}}},
        {"signpostIntervalMetric":{"signpostName":"TEST_ONLY","signpostCategory":"MediaflowPerformance",
        "totalCount":5,"signpostDuration":{"buckets":[]}}},
        {"signpostIntervalMetric":{"signpostName":"SeekBeganToLanded","signpostCategory":"MediaflowPerformance",
        "totalCount":3,"signpostDuration":{"buckets":[{"lowerBound":{"value":1,"unit":"s"},
        "upperBound":{"value":2,"unit":"s"},"count":3}]}}}]}]}
        """
        let diagnostic = """
        {"timeRange":{"begin":818760000,"end":818760004},
        "environment":{\(environment),"applicationVersion":"1.0","signpostData":[],"states":[]},
        "hangDiagnostic":{"callStackTree":{"callStackThreads":[],"callStackPerThread":false,"binaryInfo":[]},
        "hangDuration":{"value":4,"unit":"s"}}}
        """
        let day = try JSONDecoder().decode(MetricReport.self, from: Data(metrics.utf8))
        let event = try JSONDecoder().decode(DiagnosticReport.self, from: Data(diagnostic.utf8))
        let cancelled = Task { @MainActor in await MetricKitCollector.receive(day, into: history) }
        cancelled.cancel()
        await cancelled.value
        #expect(await history.snapshot().isEmpty)
        for _ in 0..<2 {
            await MetricKitCollector.receive(day, into: history)
            await MetricKitCollector.receive(event, into: history)
        }
        let reports = await history.snapshot()
        #expect(reports.map(\.kind) == [.daily, .hang])
        #expect(reports.first?.context.multipleVersions == true)
        #expect(reports.first?.context.build == "12")
        #expect(reports.first?.values.first?.value == 3000)
        #expect(reports.first?.values.last?.operation == .seek)
        #expect(reports.first?.values.last?.buckets?.first?.lower == 1000)
        #expect(reports.last?.values.first?.value == 4000)
        let json = try PerformanceExport(reports: reports, platform: .iOS).json()
        let text = String(decoding: json, as: UTF8.self)
        #expect(!text.contains("TEST_ONLY") && !text.contains("callStack") && !text.contains("bundleIdentifier"))
    }
    #endif
}

#if os(iOS)
import SwiftUI
import XCTest

/// A hosted screen, including the empty library, works without signing into a server.
/// The XCTest metrics include window creation and teardown. Only the signpost ends at list readiness.
nonisolated final class DownloadsPresentationMetricsTests: XCTestCase {
    @MainActor
    func testListPresentation() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let options = XCTMeasureOptions()
        options.iterationCount = 1
        measure(metrics: [XCTClockMetric(), XCTMemoryMetric()], options: options) {
            let window = UIWindow(windowScene: scene)
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            let span = PerformanceIntervals.shared.begin(.downloads)
            let visible = expectation(description: "Downloads list appeared")
            window.rootViewController = UIHostingController(rootView: DownloadsView().onAppear {
                visible.fulfill()
            })
            window.isHidden = false
            wait(for: [visible], timeout: 5)
            XCTAssertEqual(span.outcome, .success)
        }
    }
}
#endif

#if os(tvOS)
import UIKit
import XCTest

/// Exercise the production host, engine and observer with the existing six-second local fixture.
/// Test with the player's default backend. A seek must emit its own evidence after startup.
nonisolated final class VideoPresentationMetricsTests: XCTestCase {
    @MainActor
    func testFrameAndSeek() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "preroll-fixture", withExtension: "mp4"))
        let item = try JSONDecoder().decode(JellyfinItem.self, from: Data(
            #"{"Id":"sample","Name":"Fixture","Type":"Movie","RunTimeTicks":60000000}"#.utf8))
        let source = try JSONDecoder().decode(PlaybackMediaSource.self, from: Data(
            #"{"Id":"src","Container":"mp4","MediaStreams":[{"Index":0,"Type":"Video","Codec":"h264"},{"Index":1,"Type":"Audio","Codec":"aac"}]}"#.utf8))
        var manifest = DownloadManifest(itemID: item.id, seriesID: nil, seasonID: nil, quality: .original,
            route: .original, mediaSourceID: "src", audioStreamIndex: nil, playSessionID: nil, state: .complete, createdAt: Date())
        manifest.mediaFileName = file.lastPathComponent
        let download = DownloadedItem(manifest: manifest,
            snapshot: DownloadSnapshot(item: item, series: nil, season: nil, source: source),
            directory: file.deletingLastPathComponent())
        let suite = "test.performance.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let engine = try AetherEngine()
        let service = RecordingPlaybackService()
        let window = UIWindow(windowScene: scene)
        let opened = Date()
        let request = PlayMeasurement()
        let vm = PlayerViewModel(item: item, startFromBeginning: true, playbackService: service, userID: "test",
            preferences: PlaybackPreferences(store: defaults), localDownload: download, engine: engine)
        let span = try XCTUnwrap(request.take())
        vm.measurements.play = span
        window.rootViewController = PlayerHostController(viewModel: vm, theme: .default, onDismiss: {})
        defer {
            vm.stopPlayback()
            window.isHidden = true
            window.rootViewController = nil
        }
        window.isHidden = false
        let deadline = ContinuousClock.now + .seconds(15)
        while span.isOpen, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        guard span.outcome == .success else { return XCTFail("No video frame evidence") }
        await vm.loadTask?.value
        XCTAssertTrue(service.playbackInfoRequests.isEmpty)
        let started = Date()
        await engine.seek(to: 3, exact: true)
        let limit = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < limit {
            let recent = await PerformanceHistory.shared.snapshot()
            if let seek = recent.first(where: { $0.operation == .seek && $0.start >= started }) {
                XCTAssertEqual(seek.outcome, .success)
                let play = try XCTUnwrap(recent.first { $0.operation == .play && $0.start >= opened })
                XCTAssertEqual(play.outcome, .success)
                // Attach only this test's two measurements, never the device's previous history.
                let report = try PerformanceAttachment(PerformanceExport(reports: [seek, play], platform: .tvOS))
                let attachment = XCTAttachment(data: report.data, uniformTypeIdentifier: "public.json")
                attachment.name = PerformanceExport.filename
                attachment.lifetime = .keepAlways
                add(attachment)
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("No completed seek interval")
    }
}
#endif
