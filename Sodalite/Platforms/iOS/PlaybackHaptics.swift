import AetherEngine
import AVFoundation
import CarPlay
import Combine
import CoreHaptics
import Observation
import UIKit

enum PlaybackHapticStatus: Equatable {
    case off, preparing, active
    case unsupportedHardware, noAudio, remoteAudio, analysisUnavailable, motorUnavailable
    case paused, buffering, seeking, pictureInPicture, externalVideo, carPlay
    case inactive, lowPower, thermal, audioInterrupted

    var keepsItemAudioAttached: Bool {
        switch self {
        case .preparing, .paused, .buffering, .seeking: true
        default: false
        }
    }

    var reason: LocalizedStringResource? {
        switch self {
        case .off, .active: nil
        case .preparing: "player.haptics.preparing"
        case .unsupportedHardware: "player.haptics.unsupportedHardware"
        case .noAudio: "player.haptics.noAudio"
        case .remoteAudio: "player.haptics.remoteAudio"
        case .analysisUnavailable: "player.haptics.analysisUnavailable"
        case .motorUnavailable: "player.haptics.motorUnavailable"
        case .paused: "player.haptics.paused"
        case .buffering: "player.haptics.buffering"
        case .seeking: "player.haptics.seeking"
        case .pictureInPicture: "player.haptics.pictureInPicture"
        case .externalVideo: "player.haptics.externalVideo"
        case .carPlay: "player.haptics.carPlay"
        case .inactive: "player.haptics.inactive"
        case .lowPower: "player.haptics.lowPower"
        case .thermal: "player.haptics.thermal"
        case .audioInterrupted: "player.haptics.audioInterrupted"
        }
    }
}

/// Observes audio from the active playback pipeline while a local iPhone can deliver haptics.
@MainActor
final class PlaybackHaptics {
    static var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }
    static let isSupported = isPhone && CHHapticEngine.capabilitiesForHardware().supportsHaptics
    static let symbol = "iphone.radiowaves.left.and.right"

    private weak var viewModel: PlayerViewModel?
    private let player: AetherEngine
    private var observers: Set<AnyCancellable> = []
    private var clockObserver: AnyCancellable?
    private var itemObserver: AnyCancellable?
    private var input: AudioInput?
    private var analysis: Task<Void, Never>?
    private var wake: Task<Void, Never>?
    private var wakeFor: Double?
    private var timeline = PlaybackHapticTimeline()
    private var enabled = false
    private var appActive = UIApplication.shared.applicationState == .active
    private var audioInterrupted = false
    private var deviceSuspension: PlaybackHapticStatus?
    private var sourceFailure: PlaybackHapticStatus?
    private var retriedEmptyStream = false
    private var lastBuffer: (end: Double, received: ContinuousClock.Instant)?
    private var attachedAt: ContinuousClock.Instant?
    private var lastClock: Reading?
    private var motor: CHHapticEngine?
    private var motorGeneration = 0
    private var motorReady = false
    private var motorRetryAt: ContinuousClock.Instant?
    private var patternPlayer: (any CHHapticPatternPlayer)?
    private var lastPlayedAt: ContinuousClock.Instant?

    init(viewModel: PlayerViewModel) {
        self.viewModel = viewModel
        self.player = viewModel.player
    }

    isolated deinit {
        analysis?.cancel()
        wake?.cancel()
        if input?.route == .remoteBypass { input?.remove() }
    }

    func start() {
        observeHost()
        player.$playbackPhase.removeDuplicates().dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] phase in
                guard let self else { return }
                switch phase {
                case .playing: break
                case .loading, .paused, .seeking, .rebuffering, .stalled:
                    self.suspendAnalysis()
                case .idle, .ended, .error: self.stopAnalysis()
                }
                if phase == .loading || phase == .idle { self.clearSourceFailure() }
                self.refresh()
            }
            .store(in: &observers)
        Publishers.Merge3(
            player.$videoRoute.removeDuplicates().dropFirst().map { _ in () },
            player.$activeAudioTrackIndex.removeDuplicates().dropFirst().map { _ in () },
            player.$currentAVPlayerItem.removeDuplicates(by: { $0 === $1 }).dropFirst().map { _ in () }
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in
            guard let self else { return }
            self.clearSourceFailure()
            self.timingChanged()
        }
        .store(in: &observers)
        player.$isClockHeld.removeDuplicates().dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &observers)

        let notifications: [Notification.Name] = [
            UIApplication.willResignActiveNotification, UIApplication.didBecomeActiveNotification,
            .NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification,
            AVAudioSession.routeChangeNotification, AVAudioSession.interruptionNotification,
            AVAudioSession.mediaServicesWereResetNotification,
            UIScene.willConnectNotification, UIScene.didDisconnectNotification
        ]
        let center = NotificationCenter.default
        Publishers.MergeMany(notifications.map { center.publisher(for: $0) })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in self?.environmentChanged(note) }
            .store(in: &observers)
        updateDeviceSuspension()
        refresh()
    }

    func stop() {
        observers.removeAll()
        stopAnalysis()
        viewModel = nil
    }

    func sourceChanged() {
        stopAnalysis()
        clearSourceFailure()
    }

    private func clearSourceFailure() {
        sourceFailure = nil
        retriedEmptyStream = false
    }

    func timingChanged() {
        suspendAnalysis()
        refresh()
    }

    func refresh() {
        guard let viewModel else { return }
        let preference = viewModel.preferences.device.playbackHapticsEnabled
        if enabled != preference {
            enabled = preference
            clearSourceFailure()
            motorRetryAt = nil
        }
        if let status = suspension() {
            suspendAnalysis(detachingItem: !status.keepsItemAudioAttached)
            show(status)
        } else if let sourceFailure {
            show(sourceFailure)
        } else if analysis == nil {
            if hasCurrentInput, let makeSamples = input?.makeSamples {
                beginAnalysis(makeSamples())
            } else {
                attach()
            }
        }
    }

    private func suspendAnalysis(detachingItem: Bool = false) {
        let canReuseOutput = hasCurrentInput && input?.makeSamples != nil
        stopAnalysis(retainingItem: canReuseOutput)
        if canReuseOutput && detachingItem { input?.remove() }
    }

    private func observeHost() {
        guard let viewModel else { return }
        withObservationTracking {
            _ = viewModel.preferences.device.playbackHapticsEnabled
            _ = viewModel.isScrubbing
            _ = viewModel.isPlayingPreroll
            _ = viewModel.hostLoadActive
            _ = viewModel.hasStartedPlaying
            _ = viewModel.externalPlaybackDestination
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.observeHost()
                self?.refresh()
            }
        }
    }

    private func environmentChanged(_ note: Notification) {
        switch note.name {
        case UIApplication.willResignActiveNotification:
            appActive = false
        case UIApplication.didBecomeActiveNotification:
            appActive = true
            audioInterrupted = false
        case AVAudioSession.mediaServicesWereResetNotification:
            audioInterrupted = false
        case AVAudioSession.interruptionNotification:
            if let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt {
                audioInterrupted = type == AVAudioSession.InterruptionType.began.rawValue
            }
        default: break
        }
        updateDeviceSuspension()
        refresh()
    }

    private func updateDeviceSuspension() {
        let scenes = UIApplication.shared.connectedScenes
        let route = AVAudioSession.sharedInstance().currentRoute
        let system = ProcessInfo.processInfo
        if route.outputs.contains(where: { $0.portType == .carAudio })
            || scenes.contains(where: { $0 is CPTemplateApplicationScene }) {
            deviceSuspension = .carPlay
        } else if scenes.contains(where: { ($0 as? UIWindowScene)?.screen.mirrored != nil }) {
            deviceSuspension = .externalVideo
        } else if system.isLowPowerModeEnabled {
            deviceSuspension = .lowPower
        } else if system.thermalState == .serious || system.thermalState == .critical {
            deviceSuspension = .thermal
        } else {
            deviceSuspension = nil
        }
    }

    private func suspension() -> PlaybackHapticStatus? {
        guard let viewModel, !viewModel.isTearingDown, viewModel.preferences.device.playbackHapticsEnabled else {
            return .off
        }
        if !appActive || UIApplication.shared.applicationState != .active { return .inactive }
        if player.pictureInPictureActive { return .pictureInPicture }
        if viewModel.externalPlaybackDestination != nil || player.currentAVPlayer?.isExternalPlaybackActive == true {
            return .externalVideo
        }
        if let deviceSuspension { return deviceSuspension }
        if audioInterrupted { return .audioInterrupted }
        if viewModel.isScrubbing || player.isSeeking { return .seeking }
        if viewModel.hostLoadActive || viewModel.isPlayingPreroll { return .preparing }
        if player.videoRoute == .remoteBypass {
            if #unavailable(iOS 27) { return .remoteAudio }
        }
        switch player.playbackPhase {
        case .playing:
            guard viewModel.hasStartedPlaying else { return .preparing }
            guard !player.isClockHeld else { return .buffering }
            switch player.videoRoute {
            case .loopback, .software, .remoteBypass: return nil
            case .none, .audio: return .noAudio
            }
        case .paused: return .paused
        case .seeking: return .seeking
        case .rebuffering, .stalled: return .buffering
        case .loading: return .preparing
        case .idle, .ended, .error: return .noAudio
        }
    }

    private func attach() {
        if player.videoRoute == .remoteBypass {
            if #available(iOS 27, *) { attachPlayerItemAudio() }
            return
        }

        let stream = player.installAudioTap(channels: .downmix)
        guard player.audioTapHasDeliverySource else {
            player.removeAudioTap()
            sourceFailure = .noAudio
            show(.noAudio)
            LogTap.shared.note("[PlaybackHaptics] no tap delivery route=\(player.videoRoute.rawValue)")
            return
        }
        input = AudioInput(route: player.videoRoute,
                           isCurrent: { [player] in player.audioTapHasDeliverySource },
                           remove: { [player] in player.removeAudioTap() }, makeSamples: nil)
        beginAnalysis(stream.map { audio in
            PlaybackHapticPCM(buffer: audio.buffer, timestamp: audio.sourceTime, discontinuity: audio.discontinuity)
        })
    }

    @available(iOS 27, *)
    private func attachPlayerItemAudio() {
        guard let avPlayer = player.currentAVPlayer, let item = avPlayer.currentItem, let timebase = item.timebase
        else { show(.preparing); return }
        let reader = PlayerItemHapticAudio(timebase: timebase)
        let output = reader.output
        // AVPlayer can stop delivering when a second output is substituted on the same item.
        // Retain this output across all restarts of analysis, including a toggle off and on.
        let makeSamples = { [weak item] in
            if let item, !item.outputs.contains(where: { $0 === output }) { item.add(output) }
            return reader.samples
        }
        input = AudioInput(route: .remoteBypass, isCurrent: { [player, weak avPlayer, weak item] in
            guard let avPlayer, let item else { return false }
            return player.currentAVPlayer === avPlayer && avPlayer.currentItem === item
        }, remove: { [weak item] in
            if let item, item.outputs.contains(where: { $0 === output }) { item.remove(output) }
        }, makeSamples: makeSamples)

        let center = NotificationCenter.default
        itemObserver = center.publisher(for: AVPlayerItem.mediaSelectionDidChangeNotification, object: item)
            .merge(with: center.publisher(for: AVPlayerItem.timeJumpedNotification, object: item))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.hasCurrentInput else { return }
                self.clearSourceFailure()
                self.timingChanged()
            }
        beginAnalysis(makeSamples())
    }

    private struct AudioInput {
        let route: VideoRoute
        let isCurrent: () -> Bool
        let remove: () -> Void
        let makeSamples: (() -> AsyncStream<PlaybackHapticPCM>)?
    }

    private var hasCurrentInput: Bool {
        guard let input, input.route == player.videoRoute else { return false }
        return input.isCurrent()
    }

    private func beginAnalysis(_ stream: some AsyncSequence<PlaybackHapticPCM, Never> & Sendable) {
        show(.preparing)
        attachedAt = .now
        let generation = timeline.generation
        LogTap.shared.note("[PlaybackHaptics] PCM input attached route=\(player.videoRoute.rawValue)")
        let ticks = player.videoRoute == .remoteBypass ? player.clock.$currentTime : player.clock.$sourceTime
        clockObserver = ticks.dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.checkClock() }
        analysis = Task.detached(priority: .utility) { [weak self] in
            var failure: (any Error)?
            do {
                try Task.checkCancellation()
                let detector = try PlaybackHapticAnalysis()
                var previousEnd: Double?
                var reportedEnd = -Double.infinity
                for await audio in stream {
                    try Task.checkCancellation()
                    guard let end = audio.endTime else { continue }
                    let gap = audio.discontinuity || previousEnd.map { abs($0 - audio.timestamp) > 0.02 } == true
                    if gap {
                        guard await self?.resetForDiscontinuity(generation: generation) == true else { break }
                        detector.reset()
                        reportedEnd = -.infinity
                    }
                    previousEnd = end
                    let events = try detector.consume(audio.buffer, sourceTime: audio.timestamp)
                    if gap || !events.isEmpty || end - reportedEnd >= 0.4 {
                        reportedEnd = end
                        await self?.receive(events, bufferEnd: end, generation: generation)
                    }
                }
            } catch {
                if !Task.isCancelled { failure = error }
            }
            await self?.analysisFinished(generation: generation, failure: failure)
        }
    }

    private func stopAnalysis(retainingItem: Bool = false) {
        if attachedAt != nil {
            timeline.invalidate()
            analysis?.cancel()
        }
        if !retainingItem {
            let previous = input
            input = nil
            itemObserver = nil
            previous?.remove()
        }
        clockObserver = nil
        attachedAt = nil
        lastBuffer = nil
        lastClock = nil
        clearEffects()
        stopMotor()
    }

    private func analysisFinished(generation: Int, failure: (any Error)?) {
        // An analyzer may still be unwinding a model call after cancellation. Until it exits
        // refresh() leaves this slot occupied, so rapid toggles cannot stack background workers.
        analysis = nil
        guard generation == timeline.generation else {
            refresh()
            return
        }
        let deliveredPCM = lastBuffer != nil
        suspendAnalysis(detachingItem: true)
        if let failure = failure as NSError? {
            sourceFailure = .analysisUnavailable
            LogTap.shared.note("[PlaybackHaptics] Sound Analysis error \(failure.domain) code=\(failure.code)")
            refresh()
            return
        }
        // A replaced playback pipeline closes its stream. Playback-phase and item updates
        // bring us back once the successor is ready. An empty stream gets one retry in case
        // the replacement has become ready without a new phase event yet.
        if !deliveredPCM && retriedEmptyStream { sourceFailure = .noAudio }
        retriedEmptyStream = !deliveredPCM
        refresh()
    }

    private func resetForDiscontinuity(generation: Int) -> Bool {
        guard generation == timeline.generation, hasCurrentInput else { return false }
        clearEffects()
        lastClock = nil
        return true
    }

    private func receive(_ events: [PlaybackHapticEvent], bufferEnd: Double, generation: Int) {
        guard generation == timeline.generation, hasCurrentInput,
              suspension() == nil else { return }
        if lastBuffer == nil { LogTap.shared.note("[PlaybackHaptics] received decoded PCM") }
        lastBuffer = (bufferEnd, .now)
        show(motorRetryAt == nil ? .active : .motorUnavailable)
        let reading = readClock()
        // Remote HLS PCM uses item time. The engine's sourceTime can include a subtitle offset.
        let fallback = player.videoRoute == .remoteBypass ? nil : player.sourceTime
        guard let position = reading?.sourceTime ?? fallback else { return }
        timeline.enqueue(events, generation: generation, sourceTime: position,
                         rate: reading?.rate ?? 1)
        drive()
    }

    private func checkClock() {
        guard let attachedAt, suspension() == nil else { return }
        if let lastBuffer {
            if lastBuffer.received.duration(to: .now) > .seconds(6),
               let position = readClock()?.sourceTime, position > lastBuffer.end + 0.5 {
                reportMissingAudio()
                return
            }
        } else if attachedAt.duration(to: .now) > .seconds(6), readClock()?.rate ?? 0 > 0 {
            reportMissingAudio()
            return
        }
        if wake == nil { drive() }
    }

    private func reportMissingAudio() {
        if player.videoRoute == .remoteBypass {
            // Stop polling until the item, track, position or preference changes.
            sourceFailure = .noAudio
            suspendAnalysis(detachingItem: true)
        } else {
            clearEffects()
        }
        show(.noAudio)
    }

    private struct Reading {
        let sourceTime: Double
        let rate: Double
        let instant: ContinuousClock.Instant = .now
    }

    private func readClock() -> Reading? {
        switch player.videoRoute {
        case .software:
            guard let timebase = player.softwarePresentationTimebase else { return nil }
            return Reading(sourceTime: CMTimebaseGetTime(timebase).seconds - player.audioDelaySeconds,
                           rate: CMTimebaseGetEffectiveRate(timebase))
        case .loopback:
            guard let avPlayer = player.currentAVPlayer, avPlayer.timeControlStatus == .playing,
                  let sourceTime = player.presentationAxisMap.sourceSeconds(forItemSeconds: avPlayer.currentTime().seconds)
            else { return nil }
            // The producer has already applied the native audio delay to the cached audio PTS.
            return Reading(sourceTime: sourceTime, rate: Double(avPlayer.rate))
        case .remoteBypass:
            guard let avPlayer = player.currentAVPlayer, avPlayer.timeControlStatus == .playing,
                  let timebase = avPlayer.currentItem?.timebase else { return nil }
            return Reading(sourceTime: CMTimebaseGetTime(timebase).seconds, rate: CMTimebaseGetEffectiveRate(timebase))
        default: return nil
        }
    }

    private func drive() {
        guard attachedAt != nil, hasCurrentInput, suspension() == nil,
              let reading = readClock(), reading.sourceTime.isFinite,
              reading.rate.isFinite, reading.rate > 0 else { return }
        if let lastClock {
            let elapsed = lastClock.instant.duration(to: reading.instant)
            let parts = elapsed.components
            let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
            let expected = lastClock.sourceTime + seconds * lastClock.rate
            if abs(reading.rate - lastClock.rate) > 0.01 || abs(reading.sourceTime - expected) > 0.4 {
                timingChanged()
                return
            }
        }
        lastClock = reading
        while let next = timeline.next(sourceTime: reading.sourceTime, rate: reading.rate) {
            switch next {
            case .wait(let event, let delay):
                prepareMotor()
                scheduleWake(for: event, after: delay)
                return
            case .play(let event):
                prepareMotor()
                guard motorReady else { return }
                timeline.removeFirst()
                play(event, rate: reading.rate)
            }
        }
        cancelWake()
    }

    private func scheduleWake(for event: PlaybackHapticEvent, after delay: Double) {
        guard wakeFor != event.sourceTime else { return }
        cancelWake()
        wakeFor = event.sourceTime
        let generation = timeline.generation
        wake = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay), tolerance: .milliseconds(3))
            guard !Task.isCancelled, let self, self.timeline.generation == generation else { return }
            self.wake = nil
            self.wakeFor = nil
            self.drive()
        }
    }

    private func cancelWake() {
        wake?.cancel()
        wake = nil
        wakeFor = nil
    }

    private func clearEffects() {
        timeline.clear()
        cancelWake()
        try? patternPlayer?.stop(atTime: CHHapticTimeImmediate)
        patternPlayer = nil
    }

    private func prepareMotor() {
        guard motor == nil, motorRetryAt.map({ $0 <= .now }) ?? true else { return }
        do {
            let engine = try CHHapticEngine()
            motorGeneration += 1
            let generation = motorGeneration
            engine.playsHapticsOnly = true
            engine.isAutoShutdownEnabled = true
            engine.stoppedHandler = { [weak self] reason in
                let idle = reason == .idleTimeout
                Task { @MainActor in self?.motorStopped(generation, idle: idle) }
            }
            engine.resetHandler = { [weak self] in
                Task { @MainActor in self?.motorStopped(generation, idle: false) }
            }
            motor = engine
            engine.start { [weak self] error in
                let failed = error != nil
                Task { @MainActor in self?.motorStarted(generation, failed: failed) }
            }
        } catch {
            motorFailed()
        }
    }

    private func motorStarted(_ generation: Int, failed: Bool) {
        guard motor != nil, motorGeneration == generation else { return }
        if failed {
            motorFailed()
        } else {
            motorReady = true
            motorRetryAt = nil
            if suspension() == nil {
                show(.active)
                drive()
            }
        }
    }

    private func motorStopped(_ generation: Int, idle: Bool) {
        guard motor != nil, motorGeneration == generation else { return }
        if idle {
            stopMotor()
        } else {
            motorFailed()
        }
    }

    private func motorFailed() {
        stopMotor()
        clearEffects()
        motorRetryAt = .now.advanced(by: .seconds(2))
        if suspension() == nil { show(.motorUnavailable) }
        LogTap.shared.note("[PlaybackHaptics] Core Haptics stopped or unavailable")
    }

    private func stopMotor() {
        let engine = motor
        motor = nil
        motorReady = false
        patternPlayer = nil
        engine?.stop(completionHandler: nil)
    }

    private func play(_ event: PlaybackHapticEvent, rate: Double) {
        guard let motor, let strength = viewModel?.preferences.device.playbackHapticsStrength,
              lastPlayedAt.map({ $0.duration(to: .now) >= .milliseconds(350) }) ?? true else { return }
        do {
            let pattern = try PlaybackHapticPattern.make(for: event, rate: rate, strength: strength)
            let next = try motor.makePlayer(with: pattern)
            try? patternPlayer?.stop(atTime: CHHapticTimeImmediate)
            try next.start(atTime: CHHapticTimeImmediate)
            patternPlayer = next
            lastPlayedAt = .now
        } catch {
            motorFailed()
        }
    }

    private func show(_ status: PlaybackHapticStatus) {
        guard let viewModel, viewModel.playbackHapticStatus != status else { return }
        viewModel.playbackHapticStatus = status
    }
}
