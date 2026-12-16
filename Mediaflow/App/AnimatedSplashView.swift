#if os(iOS) || os(tvOS)
import AVFoundation
import SwiftUI
import UIKit
#if os(iOS)
import CoreHaptics
#endif

/// Plays the local launch video, or shows a still when Reduce Motion is enabled.
struct AnimatedSplashView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hasVideoFrame = false

    let onPlaybackFinished: @MainActor () -> Void

    private func variant(for size: CGSize) -> String {
        #if os(tvOS)
        "TV"
        #else
        guard UIDevice.current.userInterfaceIdiom == .pad else { return "iPhone" }
        return size.width > size.height ? "iPadLandscape" : "iPadPortrait"
        #endif
    }

    var body: some View {
        GeometryReader { geometry in
            let asset = "MediaflowSplash\(variant(for: geometry.size))"
            let movieURL = Bundle.main.url(forResource: asset, withExtension: "mp4")
            #if os(iOS)
            let playsMovie = !reduceMotion && !SilentAutoplayAudio.requiresStillImage
            #else
            let playsMovie = !reduceMotion
            #endif
            ZStack {
                Color(.mediaflowLaunchBackground)
                #if os(tvOS)
                if !playsMovie || movieURL == nil {
                    splashImage(asset + "Still", size: geometry.size)
                }
                #else
                splashImage(asset + (playsMovie ? "First" : "Still"), size: geometry.size)
                #endif

                if playsMovie, let movieURL {
                    SplashMovie(url: movieURL, onReady: { hasVideoFrame = true }, onEnd: onPlaybackFinished)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .opacity(hasVideoFrame ? 1 : 0)
                        #if !os(tvOS)
                        .animation(.easeInOut(duration: 0.35), value: hasVideoFrame)
                        #endif
                }
            }
            .task(id: playsMovie) {
                if playsMovie, movieURL != nil {
                    // Bound the wait if AVPlayer cannot finish the bundled clip.
                    do {
                        try await Task.sleep(for: .seconds(5))
                    } catch {
                        return
                    }
                }
                onPlaybackFinished()
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
        .onChange(of: reduceMotion) { _, _ in
            hasVideoFrame = false
        }
    }

    private func splashImage(_ name: String, size: CGSize) -> some View {
        Image(name)
            .resizable()
            .scaledToFill()
            .frame(width: size.width, height: size.height)
            .clipped()
    }
}

private struct SplashMovie: UIViewRepresentable {
    let url: URL
    let onReady: @MainActor () -> Void
    let onEnd: (@MainActor () -> Void)?
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    #endif

    func makeUIView(context: Context) -> SplashMovieView {
        SplashMovieView(onReady: onReady, onEnd: onEnd)
    }

    func updateUIView(_ view: SplashMovieView, context: Context) {
        view.load(url)
        #if os(iOS)
        view.setHapticsActive(scenePhase == .active)
        #endif
    }

    static func dismantleUIView(_ view: SplashMovieView, coordinator: ()) {
        view.stop()
    }
}

private final class SplashMovieView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    private let player = AVPlayer()
    private var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    private let onEnd: (@MainActor () -> Void)?
    private var loadedURL: URL?
    private var readinessObservation: NSKeyValueObservation?
    private var playbackEndObserver: (any NSObjectProtocol)?
    #if os(iOS)
    private var preparationTask: Task<Void, Never>?
    private var splashHaptics: SplashHaptics?
    private var didPrepareHaptics = false
    private var hapticsAreActive = false
    #endif

    init(onReady: @escaping @MainActor () -> Void, onEnd: (@MainActor () -> Void)?) {
        self.onEnd = onEnd
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        #if os(tvOS)
        player.isMuted = true
        #endif
        player.automaticallyWaitsToMinimizeStalling = false
        player.actionAtItemEnd = .pause
        player.preventsDisplaySleepDuringVideoPlayback = false
        playerLayer.videoGravity = .resizeAspectFill
        readinessObservation = playerLayer.observe(\.isReadyForDisplay) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            Task { @MainActor [weak self] in
                guard let self, readinessObservation != nil else { return }
                readinessObservation = nil
                onReady()
            }
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func load(_ url: URL) {
        guard loadedURL != url else { return }
        // An iPad rotation changes the composition without restarting the intro.
        let time = loadedURL == nil ? CMTime.zero : player.currentTime()
        loadedURL = url
        #if os(iOS)
        preparationTask?.cancel()
        preparationTask = Task { [weak self, player] in
            await SilentAutoplayAudio.prepare(player)
            guard !Task.isCancelled else { return }
            guard !SilentAutoplayAudio.requiresStillImage else {
                self?.onEnd?()
                return
            }
            self?.play(url, from: time)
        }
        #else
        play(url, from: time)
        #endif
    }

    private func play(_ url: URL, from time: CMTime) {
        if playerLayer.player == nil { playerLayer.player = player }
        let item = AVPlayerItem(url: url)
        if let onEnd {
            clearPlaybackEndObserver()
            playbackEndObserver = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
            ) { _ in
                MainActor.assumeIsolated { onEnd() }
            }
        }
        player.replaceCurrentItem(with: item)
        if time > .zero {
            player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        #if os(iOS)
        prepareHaptics()
        #endif
        player.play()
    }

    #if os(iOS)
    func setHapticsActive(_ active: Bool) {
        hapticsAreActive = active
        guard active else {
            splashHaptics?.stop()
            splashHaptics = nil
            return
        }
        prepareHaptics()
    }

    private func prepareHaptics() {
        guard hapticsAreActive, player.currentItem != nil, !didPrepareHaptics,
              UIDevice.current.userInterfaceIdiom == .phone else { return }
        didPrepareHaptics = true
        splashHaptics = SplashHaptics(video: player, layer: playerLayer)
    }
    #endif

    func stop() {
        #if os(iOS)
        preparationTask?.cancel()
        preparationTask = nil
        setHapticsActive(false)
        #endif
        readinessObservation = nil
        clearPlaybackEndObserver()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private func clearPlaybackEndObserver() {
        if let playbackEndObserver {
            NotificationCenter.default.removeObserver(playbackEndObserver)
            self.playbackEndObserver = nil
        }
    }
}

#if os(iOS)
/// One short haptic pattern driven by the local intro's playback position.
private final class SplashHaptics {
    private static let firstCue = 0.20
    private static let latestStart = 0.40

    private let video: AVPlayer
    private weak var layer: AVPlayerLayer?
    private var engine: CHHapticEngine?
    private var patternPlayer: (any CHHapticAdvancedPatternPlayer)?
    private var cueObserver: Any?
    private var playbackObservation: NSKeyValueObservation?

    init?(video: AVPlayer, layer: AVPlayerLayer) {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics,
              let engine = try? CHHapticEngine(audioSession: nil) else { return nil }
        self.video = video
        self.layer = layer
        self.engine = engine
        engine.playsHapticsOnly = true

        // A second cue gives the first frame and the haptic engine a little more time to be ready.
        let cues = [Self.firstCue, 0.32].map { NSValue(time: CMTime(seconds: $0, preferredTimescale: 600)) }
        cueObserver = video.addBoundaryTimeObserver(forTimes: cues, queue: .main) { [weak self] in
            Task { @MainActor [weak self] in self?.playAtVideoTime() }
        }
        engine.start { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, let engine = self.engine else { return }
                guard error == nil,
                      let player = try? engine.makeAdvancedPlayer(with: Self.makePattern()) else {
                    stop()
                    return
                }
                patternPlayer = player
                playAtVideoTime()
            }
        }
    }

    private func playAtVideoTime() {
        guard let cueObserver, let patternPlayer, layer?.isReadyForDisplay == true,
              video.timeControlStatus == .playing,
              UIApplication.shared.applicationState == .active else { return }
        let time = video.currentTime().seconds
        // Bound the delay so an unavailable engine never plays a cue over the next screen.
        guard time >= Self.firstCue else { return }
        guard time <= Self.latestStart else {
            stop()
            return
        }

        video.removeTimeObserver(cueObserver)
        self.cueObserver = nil
        do {
            try patternPlayer.start(atTime: CHHapticTimeImmediate)
            let offset = time - Self.firstCue
            if offset > 1.0 / 60 { try patternPlayer.seek(toOffset: offset) }
        } catch {
            stop()
            return
        }

        // Stop if video is interrupted so the effect doesn't carry on by itself.
        playbackObservation = video.observe(\.timeControlStatus) { [weak self] player, _ in
            guard player.timeControlStatus != .playing else { return }
            Task { @MainActor [weak self] in self?.stop() }
        }
    }

    func stop() {
        if let cueObserver { video.removeTimeObserver(cueObserver) }
        cueObserver = nil
        playbackObservation = nil
        try? patternPlayer?.stop(atTime: CHHapticTimeImmediate)
        patternPlayer = nil
        engine?.stop(completionHandler: nil)
        engine = nil
    }

    private static func makePattern() throws -> CHHapticPattern {
        // Video timestamps: lines build around 0.55s, swing faster around 1.05s,
        // and fade to the white mark at 1.8s. Use a rounded feel throughout.
        let sweepEnd = 1.67
        let settleTime = 1.80
        let wave: [(time: TimeInterval, gain: Float)] = [
            (firstCue, 0), (0.34, 0.28), (0.55, 0.69), (0.78, 0.22),
            (0.93, 0.56), (1.06, 1), (1.22, 0.66), (1.42, 0.31), (sweepEnd, 0),
            // Restore the multiplier in the quiet gap so it doesn't mute the final tap.
            (settleTime - 0.03, 1)
        ]
        let intensity = CHHapticParameterCurve(
            parameterID: .hapticIntensityControl,
            controlPoints: wave.map { .init(relativeTime: $0.time - firstCue, value: $0.gain) },
            relativeTime: 0
        )
        let sweep = CHHapticEvent(eventType: .hapticContinuous, parameters: [
            .init(parameterID: .hapticIntensity, value: 0.64),
            .init(parameterID: .hapticSharpness, value: 0.15)
        ], relativeTime: 0, duration: sweepEnd - firstCue)
        let settle = CHHapticEvent(eventType: .hapticTransient, parameters: [
            .init(parameterID: .hapticIntensity, value: 0.50),
            .init(parameterID: .hapticSharpness, value: 0.18)
        ], relativeTime: settleTime - firstCue)
        return try CHHapticPattern(events: [sweep, settle], parameterCurves: [intensity])
    }
}
#endif
#endif
