import AVFoundation
import AetherEngine
import ShazamKit
import SwiftUI
import Testing
import UIKit
@testable import Mediaflow

@MainActor
struct MusicRecognitionTests {
    private let link = URL(string: "https://music.apple.com/us/album/example/123?i=456")!

    private func samples(silent: Bool = false, gap: Bool = false) throws -> AsyncStream<PlaybackHapticPCM> {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let (stream, sink) = AsyncStream<PlaybackHapticPCM>.makeStream()
        for second in 0..<7 {
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000))
            buffer.frameLength = 48000
            for i in 0..<48000 {
                buffer.floatChannelData![0][i] = 0
                buffer.floatChannelData![1][i] = silent ? 0 : sin(Float(i) * 0.1)
            }
            sink.yield(.init(buffer: buffer, timestamp: Double(second), discontinuity: gap && second == 3))
        }
        sink.finish()
        return stream
    }

    @Test func signatureUsesSixPlayedSecondsAndBothChannels() async throws {
        let song = try #require(RecognizedSong(title: "Test", artist: "Artist", artwork: nil, link: link, musicID: "456"))
        let outcome = await MusicCatalog.identify(try samples(), start: 1, position: { 7 }, captured: {}) { signature in
            #expect(abs(signature.duration - 6) < 0.1)
            return .song(song)
        }
        guard case .song(let result) = outcome else { Issue.record("Missing match"); return }
        #expect(result.link == link)
    }

    @Test func silenceAndGapsSkipCatalog() async throws {
        for gap in [false, true] {
            let outcome = await MusicCatalog.identify(try samples(silent: true, gap: gap), start: 0,
                                                       position: { 7 }, captured: {}) { _ in
                Issue.record("Unexpected catalog request")
                return .missed
            }
            switch outcome {
            case .silent: #expect(!gap)
            case .interrupted: #expect(gap)
            default: Issue.record("Unexpected outcome")
            }
        }
    }

    @Test func cancellationWhileWaitingForPlayback() async throws {
        let stream = try samples()
        let task = Task {
            await MusicCatalog.identify(stream, start: 0, position: { 0 }, captured: {}) { _ in
                Issue.record("Future audio reached catalog")
                return .missed
            }
        }
        try await Task.sleep(for: .milliseconds(80))
        task.cancel()
        if case .song = await task.value { Issue.record("Stale match") }
    }

    @Test func missingLinkAndErrors() {
        #expect(RecognizedSong(title: "Test", artist: nil, artwork: nil, link: nil, musicID: "456") == nil)
        #expect(RecognizedSong(title: "Test", artist: nil, artwork: nil, link: nil, musicID: nil) != nil)
        #expect(RecognizedSong(title: "Test", artist: nil, artwork: nil, link: URL(string: "https://music.apple.com"), musicID: nil) == nil)
        guard case .offline = MusicOutcome.failure(URLError(.notConnectedToInternet) as NSError),
              case .timeout = MusicOutcome.failure(URLError(.timedOut) as NSError),
              case .unauthorized = MusicOutcome.failure(URLError(.userAuthenticationRequired) as NSError)
        else { Issue.record("Incorrect error classification"); return }
    }

    @Test func russianResultLayouts() throws {
        let song = try #require(RecognizedSong(title: "Пример названия композиции", artist: "Исполнитель",
                                              artwork: nil, link: link, musicID: "456"))
        let unlinked = try #require(RecognizedSong(title: "Test", artist: nil, artwork: nil, link: nil, musicID: nil))
        for name in ["MusicBadgeRU", "MusicBadgeEN"] {
            let badge = try #require(UIImage(named: name))
            #expect(badge.size.width > badge.size.height * 3)
        }
        for state: MusicOutcome in [.song(song), .song(unlinked), .missed, .offline, .timeout, .unauthorized, .unavailable] {
            for width in [300.0, 540.0] {
                let view = MusicResultView(outcome: state, retry: {}, close: {})
                    .environment(\.locale, Locale(identifier: "ru")).frame(width: width)
                let size = UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: 800))
                #expect(abs(size.width - width) < 1)
                #expect(size.height > 44 && size.height < 330)
                _ = try #require(ImageRenderer(content: view).uiImage)
            }
        }
    }

    #if targetEnvironment(simulator)
    nonisolated private static let fixture = ProcessInfo.processInfo.environment["MEDIAFLOW_SHAZAM_SAMPLE"]
        .map { URL(fileURLWithPath: $0) }

    @Test(.enabled(if: fixture.map { FileManager.default.isReadableFile(atPath: $0.path) } == true))
    func localMovieWhileSharingTap() async throws {
        let engine = try AetherEngine()
        engine.volume = 0
        defer { engine.stop() }
        _ = try await engine.load(url: try #require(Self.fixture))
        engine.play()
        for _ in 0..<100 {
            if let time = PlaybackPCM.position(engine), time.isFinite, time > 0 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let start = try #require(PlaybackPCM.position(engine))
        let route = engine.videoRoute
        let volume = engine.volume
        let hub = PlaybackPCM()
        let first = hub.tap(engine, channels: .downmix)
        defer { first.stop() }
        let second = try #require(hub.music(engine))
        defer { second.stop() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        let timer = Task {
            try await Task.sleep(until: deadline)
            second.stop()
        }
        defer { timer.cancel() }
        let result = await MusicCatalog.identify(second.stream, start: start, position: {
            ContinuousClock.now < deadline ? PlaybackPCM.position(engine) : nil
        }, captured: { second.stop() }) { signature in
            #expect(abs(signature.duration - 6) < 0.1)
            return .missed
        }
        guard case .missed = result else { Issue.record("No six-second query on \(route.rawValue): \(result)"); return }
        #expect(engine.audioTapHasDeliverySource)
        #expect(volume == 0)
        #expect(engine.volume == volume)
        #expect(engine.videoRoute == route)
        #expect((PlaybackPCM.position(engine) ?? 0) >= start + 5.99)
        first.stop()
        #expect(!engine.audioTapHasDeliverySource)
    }
    #endif
}
