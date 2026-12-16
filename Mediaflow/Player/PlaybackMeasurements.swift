import AetherEngine
import AVFoundation
import Foundation

/// The source view can disappear as soon as the player is presented. Transfer ownership once.
@MainActor
final class PlayMeasurement {
    private var pending: PerformanceSpan? = PerformanceIntervals.shared.begin(.play)

    func take() -> PerformanceSpan? {
        defer { pending = nil }
        return pending
    }

    func cancel() { take()?.finish(.cancelled) }
}

@MainActor
final class PlaybackMeasurements {
    var play: PerformanceSpan?
    private var seek: (id: UInt64, span: PerformanceSpan)?
    private var frameCheck: Task<Void, Never>?
    weak var nativeLayer: AVPlayerLayer?
    private weak var loadedPlayer: AVPlayer?

    // On UIKit the engine's own native layer is detached. Use the existing AVKit KVO on
    // the layer actually bound to this load, even if its initial notification preceded load().
    func checkNativeLayer() {
        guard play?.isOpen == true, let layer = nativeLayer, let loadedPlayer,
              layer.player === loadedPlayer, layer.isReadyForDisplay else { return }
        play?.finish(.success)
    }

    func loaded(_ player: AetherEngine) {
        guard let play, play.isOpen else { return }
        #if !os(macOS)
        if player.playbackBackend == .native {
            loadedPlayer = player.currentAVPlayer
            checkNativeLayer()
            return
        }
        #endif
        // Startup only. Software counters are cumulative, so never use this for a seek.
        frameCheck = Task { [weak player] in
            for _ in 0..<200 {
                guard !Task.isCancelled, play.isOpen, let player else { return }
                if await player.hasRenderedVideoFrame() {
                    if !Task.isCancelled { play.finish(.success) }
                    return
                }
                do { try await Task.sleep(for: .milliseconds(75)) } catch { return }
            }
            play.finish(.failed)
        }
    }

    func observe(_ event: SeekEvent, intervals: PerformanceIntervals = .shared) {
        switch event.outcome {
        case .began:
            seek?.span.finish(.cancelled)
            seek = (event.id, intervals.begin(.seek))
        case .rejected:
            break // No accepted seek, hence no interval.
        case .landed, .stalled, .superseded:
            guard let seek, seek.id == event.id else { return }
            if case .landed = event.outcome { seek.span.finish(.success) }
            else { seek.span.finish(event.outcome == .superseded ? .cancelled : .failed) }
            // Stalled is a missed landing deadline. A later recovery cannot close a new attempt.
            self.seek = nil
        }
    }

    func end(_ outcome: PerformanceReport.Outcome) {
        frameCheck?.cancel()
        frameCheck = nil
        play?.finish(outcome)
        play = nil
        seek?.span.finish(outcome)
        seek = nil
        loadedPlayer = nil
        nativeLayer = nil
    }
}
