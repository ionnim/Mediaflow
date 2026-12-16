import AVFoundation
import Combine
import CoreHaptics

/// The bundled clip has no audio to analyse. Author events at the edit's frame
/// positions and let the movie player's timeline and pattern renderer handle them.
nonisolated struct FirstRunHapticTrack {
    private typealias Cue = FirstRunSoundCue

    private static let accents: [PlaybackHapticEvent] = {
        let ignition = Cue.ignition
        var hits: [PlaybackHapticEvent] = []
        for index in [6, 9, 12, 15] {
            hits.append(.init(sourceTime: ignition.time(at: index), kind: .impact,
                              intensity: ignition.levels[index], shape: .strikes([
                                  .init(offset: 0, level: 1),
                                  .init(offset: 2 / Cue.framesPerSecond, level: 0.48)
                              ])))
        }
        // The close-up jolts when both plumes flare. Give that hit a sharper edge
        // than the wide shot's liftoff. Let the body decay as the mixer restores thrust.
        for cue in [Cue.engines, Cue.liftoff] {
            hits.append(.init(sourceTime: cue.time, kind: .blast, intensity: 1, shape: .explosion(
                duration: 6 / Cue.framesPerSecond, levels: [0.78, 0.77, 0.64, 0.34, 0],
                attackSharpness: cue.frame == Cue.engines.frame ? 0.86 : 0.76
            )))
        }
        return hits
    }()

    static let events: [PlaybackHapticEvent] = {
        // Interpolate through both camera cuts. Only the fades to black reach zero.
        let last = Cue.frameCount - 1
        let points = [(frame: 0, level: Float.zero)] + Cue.samples + [(frame: last, level: Float.zero)]
        var levels = [Float](repeating: 0, count: Cue.frameCount)
        for (start, end) in zip(points, points.dropFirst()) {
            for frame in start.frame..<end.frame {
                let t = Float(frame - start.frame) / Float(end.frame - start.frame)
                levels[frame] = start.level + (end.level - start.level) * t
            }
        }

        // Vary the texture faster than the thrust. Index by absolute frame so that
        // neither the camera cuts nor the short playback patterns reset the vibration.
        let turbulence: [Float] = [0.08, 0.2, 0.11, 0.29, 0.16, 0.1, 0.25, 0.13, 0.31, 0.19, 0.09]
        let sharpness = levels.indices.map { 0.06 + turbulence[$0 % turbulence.count] * levels[$0] }
        var events = accents
        // Ten frames leave room for the mixer's extra control points.
        let framesPerBlock = 10
        for start in stride(from: 0, to: last, by: framesPerBlock) {
            let end = min(start + framesPerBlock, last)
            // Raise the sustained output from the block containing the plume
            // through the final fade. Keep the existing strength scaling.
            let thrust: Float = end > Cue.engines.frame ? 0.96 : 0.86
            events.append(.init(sourceTime: Double(start) / Cue.framesPerSecond, kind: .engine,
                                intensity: thrust, shape: .engineBed(
                                    duration: Double(end - start) / Cue.framesPerSecond,
                                    levels: Array(levels[start...end]), sharpness: Array(sharpness[start...end])
                                )))
        }
        return events.sorted { $0.sourceTime < $1.sourceTime }
    }()

    static func pattern(for event: PlaybackHapticEvent, strength: PlaybackHapticStrength) throws -> CHHapticPattern {
        // Use the movie mixer's short dips to leave room for each strike. Keep the
        // dip anchored to the video even when resuming in the middle of a block.
        let dips: [PlaybackHapticMix.Duck] = event.isEngineBed ? accents.compactMap {
            PlaybackHapticMix.Duck(event: $0, start: $0.sourceTime - event.sourceTime, rate: 1)
        } : []
        return try PlaybackHapticPattern.make(for: event, rate: 1, strength: strength, engineDucks: dips)
    }

    private var timeline = PlaybackHapticTimeline()
    private var lastTime: Double?

    mutating func due(at time: Double) -> [PlaybackHapticEvent] {
        guard time.isFinite, time >= 0, time < FirstRunSoundCue.duration else { return [] }
        // AVPlayerLooper returns to item time zero. Ignore sub-frame clock jitter.
        if time + 1 / FirstRunSoundCue.framesPerSecond < (lastTime ?? .infinity) {
            timeline.clear()
            timeline.enqueue(Self.events, generation: timeline.generation, sourceTime: time, rate: 1)
        }
        lastTime = time
        var events: [PlaybackHapticEvent] = []
        while case .play(let event) = timeline.next(sourceTime: time, rate: 1) {
            timeline.removeFirst()
            events.append(event)
        }
        return events
    }
}

/// Owned by the video layer. This preview never changes the playback preference
/// and never opens an audio track or starts a full playback session.
@MainActor
final class FirstRunSoundHaptics {
    private weak var layer: AVPlayerLayer?
    private var video: AVPlayer?
    private var strength: PlaybackHapticStrength = .medium
    private var timeObserver: Any?
    private var observers: Set<AnyCancellable> = []
    private let environment = PlaybackHapticEnvironment()
    private var track = FirstRunHapticTrack()
    private var engine: CHHapticEngine?
    private var ready = false
    private var generation = 0
    private var playing: [(end: TimeInterval, player: any CHHapticPatternPlayer)] = []

    isolated deinit { stop() }

    func connect(to layer: AVPlayerLayer, strength: PlaybackHapticStrength?) {
        guard let strength, PlaybackHaptics.isSupported, let player = layer.player else {
            stop()
            return
        }
        guard video !== player || self.layer !== layer || self.strength != strength else { return }
        stop()
        video = player
        self.layer = layer
        self.strength = strength
        environment.observe { [weak self] in self?.updatePlayback() }.store(in: &observers)
        player.publisher(for: \.timeControlStatus)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updatePlayback() }
            .store(in: &observers)
        let interval = CMTime(value: 1, timescale: CMTimeScale(FirstRunSoundCue.framesPerSecond))
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.playDueEvents() }
        }
    }

    func stop() {
        if let timeObserver { video?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        observers.removeAll()
        video = nil
        layer = nil
        stopMotor()
    }

    private var canPlay: Bool {
        guard let video, video.timeControlStatus == .playing, video.rate == 1,
              !video.isExternalPlaybackActive, layer?.player === video else { return false }
        return environment.isActive && environment.deviceSuspension == nil && !environment.audioInterrupted
    }

    private func updatePlayback() {
        guard canPlay else {
            stopMotor()
            return
        }
        guard engine == nil, let motor = try? CHHapticEngine(audioSession: nil) else { return }
        engine = motor
        let current = generation
        motor.playsHapticsOnly = true
        motor.stoppedHandler = { [weak self] _ in
            Task { @MainActor in self?.motorStopped(current) }
        }
        motor.resetHandler = { [weak self] in
            Task { @MainActor in self?.motorStopped(current) }
        }
        motor.start { [weak self] error in
            let failed = error != nil
            Task { @MainActor in
                guard let self, self.generation == current else { return }
                guard !failed, self.canPlay else { self.stopMotor(); return }
                self.ready = true
                self.playDueEvents()
            }
        }
    }

    private func motorStopped(_ current: Int) {
        guard generation == current else { return }
        stopMotor()
    }

    private func stopMotor() {
        generation += 1
        ready = false
        track = FirstRunHapticTrack()
        for pattern in playing { try? pattern.player.stop(atTime: CHHapticTimeImmediate) }
        playing.removeAll()
        engine?.stop(completionHandler: nil)
        engine = nil
    }

    private func playDueEvents() {
        guard ready, let engine, let video else { return }
        guard canPlay, layer?.isReadyForDisplay == true else { return }
        for event in track.due(at: video.currentTime().seconds) {
            do {
                let pattern = try FirstRunHapticTrack.pattern(for: event, strength: strength)
                let player = try engine.makePlayer(with: pattern)
                guard let delay = PlaybackHapticTimeline.startDelay(
                    for: event, sourceTime: video.currentTime().seconds, rate: 1
                ) else { continue }
                let now = engine.currentTime
                playing.removeAll { $0.end <= now }
                try player.start(atTime: delay > 0 ? now + delay : CHHapticTimeImmediate)
                playing.append((now + delay + pattern.duration, player))
            } catch {
                stopMotor()
                return
            }
        }
    }
}
