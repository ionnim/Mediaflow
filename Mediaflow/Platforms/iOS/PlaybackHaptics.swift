import AetherEngine
import AVFoundation
import AudioToolbox
import CarPlay
import Combine
import CoreHaptics
import CoreMotion
import Observation
import Synchronization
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

enum PlaybackHapticTimingStatus: Equatable {
    case idle, sampling, interrupted, unavailable
    case finished(PlaybackHapticTimingTrace.Report)
}

/// Shared restrictions for playback and the silent first-run preview.
@MainActor
final class PlaybackHapticEnvironment {
    private var appActive = UIApplication.shared.applicationState == .active
    private(set) var audioInterrupted = false
    private(set) var deviceSuspension: PlaybackHapticStatus?

    var isActive: Bool { appActive && UIApplication.shared.applicationState == .active }

    func observe(_ onChange: @escaping @MainActor () -> Void) -> AnyCancellable {
        appActive = UIApplication.shared.applicationState == .active
        updateDeviceSuspension()
        let notifications: [Notification.Name] = [
            UIApplication.willResignActiveNotification, UIApplication.didBecomeActiveNotification,
            .NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification,
            AVAudioSession.routeChangeNotification, AVAudioSession.interruptionNotification,
            AVAudioSession.mediaServicesWereResetNotification,
            UIScene.willConnectNotification, UIScene.didDisconnectNotification
        ]
        let center = NotificationCenter.default
        return Publishers.MergeMany(notifications.map { center.publisher(for: $0) })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                self?.environmentChanged(note)
                onChange()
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
    private var itemFormatTask: Task<Void, Never>?
    private var input: AudioInput?
    private var analysis: Task<Void, Never>?
    private var wake: Task<Void, Never>?
    private var wakeFor: Double?
    private var timeline = PlaybackHapticTimeline()
    private let performance = HapticPerformanceMeasurements()
    #if DEBUG
    private var sceneLog: HapticSceneLog? { viewModel?.hapticSceneRun?.log }
    #endif
    private var enabled = false
    private let environment = PlaybackHapticEnvironment()
    private var sourceFailure: PlaybackHapticStatus?
    private weak var nativeFallbackItem: AVPlayerItem?
    private var usesDiscreteTap: Bool {
        #if DEBUG
        if let trial = viewModel?.hapticSceneRun, trial.probe != nil || trial.monoControl { return false }
        #endif
        return player.videoRoute == .loopback && PlaybackPCM.loopbackMix != .downmix
    }
    private var retriedEmptyStream = false
    private var lastBuffer: (end: Double, received: ContinuousClock.Instant)?
    private var attachedAt: ContinuousClock.Instant?
    private var lastClockCheck: ContinuousClock.Instant?
    private var lastClock: Reading?
    private var motor: CHHapticEngine?
    private var motorGeneration = 0
    private var motorReady = false
    private var motorRetryAt: ContinuousClock.Instant?
    private var playing: [PlayingPattern] = []
    private var timingMeasurement: PlaybackHapticTimingMeasurement?
    private var finishMeasurementTask: Task<Void, Never>?

    init(viewModel: PlayerViewModel) {
        self.viewModel = viewModel
        self.player = viewModel.player
    }

    isolated deinit {
        performance.end(.cancelled, generation: timeline.generation)
        analysis?.cancel()
        wake?.cancel()
        itemFormatTask?.cancel()
        finishMeasurementTask?.cancel()
        timingMeasurement?.stop()
        if input?.makeSamples != nil { input?.remove() }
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
                case .idle, .ended: self.stopAnalysis()
                case .error: self.stopAnalysis(outcome: .failed)
                }
                if phase == .loading || phase == .idle || phase == .seeking { self.clearSourceFailure() }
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

        environment.observe { [weak self] in self?.refresh() }.store(in: &observers)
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

    func beginTimingMeasurement() {
        guard let viewModel, timingMeasurement == nil else { return }
        guard suspension() == nil, lastBuffer != nil, readClock()?.rate ?? 0 > 0 else {
            viewModel.playbackHapticTimingStatus = .unavailable
            return
        }
        let measurement = PlaybackHapticTimingMeasurement()
        timingMeasurement = measurement
        measurement.start(playerMuted: mutedDiagnosticPlayer)
        viewModel.playbackHapticTimingStatus = .sampling
        finishMeasurementTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled else { return }
            self?.finishTimingMeasurement()
        }
    }

    private var mutedDiagnosticPlayer: Bool {
        #if DEBUG
        return viewModel?.hapticSceneRun?.mutedMotion == true && player.volume == 0
        #else
        return false
        #endif
    }

    private func finishTimingMeasurement() {
        guard let measurement = timingMeasurement else { return }
        measurement.stop()
        timingMeasurement = nil
        finishMeasurementTask = nil
        let report = measurement.report(playerMuted: mutedDiagnosticPlayer)
        #if DEBUG
        if let log = sceneLog {
            var window = report.motion.levels
            window["type"] = "motion"
            window["motorMuted"] = motor?.isMutedForHaptics == true ? "1" : "0"
            window["pts"] = String(player.sourceTime)
            window["count"] = String(report.measuredCount)
            window["scheduled"] = String(report.scheduledCount)
            window["eligible"] = String(report.eligibleCount)
            window["samples"] = String(report.sampleCount)
            window["reason"] = report.motion.reason
            window["intervalMs"] = String((report.sampleInterval ?? 0) * 1000)
            log.write(window)
            for row in report.rows {
                guard let motion = row.motion else { continue }
                var fields = motion.levels
                fields["type"] = row.motorOffset == nil ? "motionSkip" : "motionHit"
                fields["pts"] = String(row.sourceTime)
                if case .sound(let sound) = row.kind { fields["kind"] = sound.rawValue }
                else { fields["kind"] = String(describing: row.kind) }
                fields["reason"] = motion.reason
                fields["eligible"] = motion.eligible ? "1" : "0"
                if let delay = row.motorOffset { fields["motorMs"] = String(delay * 1000) }
                log.write(fields)
            }
        }
        #endif
        viewModel?.playbackHapticTimingStatus = .finished(report)
        func milliseconds(_ seconds: Double?) -> String {
            guard let seconds else { return "-" }
            return String(format: "%+.0f", seconds * 1_000)
        }
        LogTap.shared.note("[HapticTiming] route=\(player.videoRoute.rawValue) recognized=\(report.recognizedCount) scheduled=\(report.scheduledCount) eligible=\(report.eligibleCount) measured=\(report.measuredCount) sampleMs=\(milliseconds(report.sampleInterval)) motion=\(report.motion.reason)")
        for row in report.rows.prefix(40) {
            let pts = String(format: "%.3f", row.sourceTime)
            LogTap.shared.note("[HapticTiming] pts=\(pts) kind=\(row.kind) analysisLeadMs=\(milliseconds(row.analysisLead)) commandVsMediaMs=\(milliseconds(row.schedulingOffset)) motorVsMediaMs=\(milliseconds(row.motorOffset)) motion=\(row.motion?.reason ?? "-")")
        }
    }

    private func interruptTimingMeasurement() {
        guard let measurement = timingMeasurement else { return }
        measurement.stop()
        timingMeasurement = nil
        finishMeasurementTask?.cancel()
        finishMeasurementTask = nil
        viewModel?.playbackHapticTimingStatus = .interrupted
    }

    func refresh() {
        guard let viewModel else { return }
        let preference = viewModel.hapticPlaybackEnabled
        if enabled != preference {
            enabled = preference
            clearSourceFailure()
            motorRetryAt = nil
        }
        if let status = suspension() {
            suspendAnalysis(detachingItem: !status.keepsItemAudioAttached)
            // Register before the first HLS buffers are consumed. Wait for the
            // playback clock before pulling any audio or starting an analyzer.
            let route = player.videoRoute
            if #available(iOS 27, *), status == .preparing, enabled, input == nil, !usesDiscreteTap,
               route == .remoteBypass || (route == .loopback && player.activeAudioTrackIndex != nil),
               !viewModel.isPlayingPreroll,
               let av = player.currentAVPlayer, let item = av.currentItem,
               player.currentAVPlayerItem === item, nativeFallbackItem !== item {
                attachPlayerItemAudio(avPlayer: av, item: item, route: route)
            }
            show(status)
        } else if let sourceFailure {
            show(sourceFailure)
        } else if analysis == nil {
            if hasCurrentInput, let makeSamples = input?.makeSamples {
                guard let timebase = player.currentAVPlayer?.currentItem?.timebase else { show(.preparing); return }
                beginAnalysis(makeSamples(timebase))
            } else {
                attach()
            }
        }
    }

    private func suspendAnalysis(detachingItem: Bool = false) {
        // Changing audioMix can itself trigger a time jump and rebuffering.
        // Restart only its consumer, never the mix, during those transitions.
        let canReuseOutput = hasCurrentInput && input?.makeSamples != nil
            && !(detachingItem && input?.isMix == true)
        stopAnalysis(retainingItem: canReuseOutput)
        if canReuseOutput && detachingItem { input?.remove() }
    }

    private func observeHost() {
        guard let viewModel else { return }
        withObservationTracking {
            _ = viewModel.hapticPlaybackEnabled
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

    private func suspension() -> PlaybackHapticStatus? {
        guard let viewModel, !viewModel.isTearingDown, viewModel.hapticPlaybackEnabled else {
            return .off
        }
        if !environment.isActive { return .inactive }
        if player.pictureInPictureActive { return .pictureInPicture }
        if viewModel.externalPlaybackDestination != nil || player.currentAVPlayer?.isExternalPlaybackActive == true {
            return .externalVideo
        }
        if let deviceSuspension = environment.deviceSuspension { return deviceSuspension }
        if environment.audioInterrupted { return .audioInterrupted }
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
        let route = player.videoRoute
        if #available(iOS 27, *), !usesDiscreteTap, route == .remoteBypass || route == .loopback,
           let avPlayer = player.currentAVPlayer, let item = avPlayer.currentItem, let timebase = item.timebase,
           route == .remoteBypass || nativeFallbackItem !== item {
            attachPlayerItemAudio(avPlayer: avPlayer, item: item, route: route, timebase: timebase)
            return
        }
        guard route != .remoteBypass else { show(.preparing); return }

        let selection: AudioTapChannels = usesDiscreteTap ? PlaybackPCM.loopbackMix : .downmix
        performance.begin(generation: timeline.generation)
        guard let hub = viewModel?.playbackPCM else { return }
        let subscription = hub.tap(player, channels: selection)
        guard player.audioTapHasDeliverySource else {
            performance.end(.failed, generation: timeline.generation)
            subscription.stop()
            sourceFailure = .noAudio
            show(.noAudio)
            LogTap.shared.note("[PlaybackHaptics] no tap delivery route=\(player.videoRoute.rawValue)")
            return
        }
        input = AudioInput(route: player.videoRoute,
                           isCurrent: { [player] in player.audioTapHasDeliverySource },
                           remove: subscription.stop, makeSamples: nil)
        beginAnalysis(subscription.stream)
    }

    @available(iOS 27, *)
    private func audioTrack(for item: AVPlayerItem) -> AVAssetTrack? {
        item.tracks.lazy.filter(\.isEnabled).compactMap(\.assetTrack).first { $0.mediaType == .audio }
    }

    @available(iOS 27, *)
    private func nativeFormat(for item: AVPlayerItem) -> AVAudioFormat {
        typealias PCM = PlayerItemHapticAudio.PCMConverter
        #if DEBUG
        if viewModel?.hapticSceneRun?.stereoProbe == true { return PCM.analysisFormat(channelCount: 2) }
        #endif
        if let track = audioTrack(for: item),
           case .loaded(let descriptions) = track.status(of: .formatDescriptions),
           let description = descriptions.first,
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee {
            let layout = CMAudioFormatDescriptionGetChannelLayout(description, sizeOut: nil).map {
                AVAudioChannelLayout(layout: $0)
            }
            return PCM.analysisFormat(channelCount: Int(asbd.mChannelsPerFrame), layout: layout, codec: asbd.mFormatID)
        }
        let track = player.audioTracks.first { $0.id == player.activeAudioTrackIndex }
        let codec: AudioFormatID? = switch track?.codec {
        case "aac": kAudioFormatMPEG4AAC
        case "eac3": kAudioFormatEnhancedAC3
        case "ac3": kAudioFormatAC3
        default: nil
        }
        return PCM.analysisFormat(channelCount: track?.channels ?? 2, codec: codec)
    }

    @available(iOS 27, *)
    private func attachPlayerItemAudio(avPlayer: AVPlayer, item: AVPlayerItem, route: VideoRoute,
                                       timebase: CMTimebase? = nil) {
        // Jellyfin transcodes can play normally while SampleBufferOutput stays
        // empty. Install the selected mix before the initial seek. Setting an
        // audioMix on an already playing item briefly stalls its timebase.
        if route == .remoteBypass, viewModel?.activePlayMethod == .transcode,
           nativeFallbackItem !== item, let mix = PlayerItemHapticMix(item: item) {
            #if DEBUG
            sceneLog?.write(["type": "nativeRead", "stage": "mixAttached", "pts": String(player.sourceTime),
                             "ready": String(item.status.rawValue)])
            #endif
            input = AudioInput(route: route, isCurrent: { [player, weak avPlayer, weak item] in
                guard let avPlayer, let item else { return false }
                return player.currentAVPlayer === avPlayer && avPlayer.currentItem === item
            }, remove: { mix.detach() }, makeSamples: { clock in mix.samples(timebase: clock) }, isMix: true)
            observeItem(item, route: route)
            if let timebase { beginAnalysis(mix.samples(timebase: timebase)) }
            return
        }
        let format = nativeFormat(for: item)
        let reader = PlayerItemHapticAudio(format: format)
        #if DEBUG
        if let log = sceneLog {
            reader.probe = { row in log.write(row) }
            log.write(["type": "nativeInput", "requested": String(format.channelCount),
                       "early": timebase == nil ? "1" : "0", "pts": String(player.sourceTime),
                       "ready": String(item.status.rawValue), "outputs": String(item.outputs.count)])
        }
        #endif
        let output = reader.output
        // AVPlayer can stop delivering when a second output is substituted on the same item.
        // Retain this output across all restarts of analysis, including a toggle off and on.
        let makeSamples = { [player, weak item] (clock: CMTimebase) in
            if let item, !item.outputs.contains(where: { $0 === output }) { item.add(output) }
            return reader.samples(timebase: clock, sourceTime: { route == .loopback
                ? player.presentationAxisMap.sourceSeconds(forItemSeconds: $0) : $0 })
        }
        let track = player.activeAudioTrackIndex
        input = AudioInput(route: route, isCurrent: { [player, weak avPlayer, weak item] in
            guard let avPlayer, let item else { return false }
            // Remote HLS selects audio inside AVPlayer. Its informational track
            // index can arrive AFTER playback starts. Restart the analysis on a
            // change, but never replace the output on the same playing item.
            return player.currentAVPlayer === avPlayer && avPlayer.currentItem === item
                && (route == .remoteBypass || player.activeAudioTrackIndex == track)
        }, remove: { [weak item] in
            if let item, item.outputs.contains(where: { $0 === output }) { item.remove(output) }
        }, makeSamples: makeSamples, nativeFormat: format)

        observeItem(item, route: route)
        if route == .loopback { loadNativeFormat(of: item) }
        if let timebase { beginAnalysis(makeSamples(timebase)) }
        else { item.add(output) }
    }

    @available(iOS 27, *)
    private func observeItem(_ item: AVPlayerItem, route: VideoRoute) {
        let center = NotificationCenter.default
        itemObserver = center.publisher(for: AVPlayerItem.mediaSelectionDidChangeNotification, object: item)
            .merge(with: center.publisher(for: AVPlayerItem.timeJumpedNotification, object: item))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.hasCurrentInput else { return }
                self.clearSourceFailure()
                if route == .remoteBypass || !self.updateNativeFormat(itemID: ObjectIdentifier(item)) {
                    self.timingChanged()
                }
            }
    }

    private nonisolated struct TrackReference: @unchecked Sendable {
        let track: AVAssetTrack
    }

    @available(iOS 27, *)
    private func loadNativeFormat(of item: AVPlayerItem) {
        guard nativeFallbackItem !== item, let track = audioTrack(for: item) else { return }
        if case .loaded = track.status(of: .formatDescriptions) { return }
        let reference = TrackReference(track: track)
        let itemID = ObjectIdentifier(item)
        itemFormatTask = Task.detached(priority: .utility) { [weak self] in
            guard (try? await reference.track.load(.formatDescriptions)) != nil, !Task.isCancelled else { return }
            _ = await self?.updateNativeFormat(itemID: itemID)
        }
    }

    @available(iOS 27, *)
    private func updateNativeFormat(itemID: ObjectIdentifier) -> Bool {
        guard let item = player.currentAVPlayer?.currentItem, ObjectIdentifier(item) == itemID,
              hasCurrentInput, let format = input?.nativeFormat,
              nativeFormat(for: item).channelCount != format.channelCount else { return false }
        stopAnalysis()
        refresh()
        return true
    }

    private struct AudioInput {
        let route: VideoRoute
        let isCurrent: () -> Bool
        let remove: () -> Void
        let makeSamples: ((CMTimebase) -> AsyncStream<PlaybackHapticPCM>)?
        var nativeFormat: AVAudioFormat?
        var isMix = false
    }

    private var hasCurrentInput: Bool {
        guard let input, input.route == player.videoRoute else { return false }
        return input.isCurrent()
    }

    private func beginAnalysis(_ stream: some AsyncSequence<PlaybackHapticPCM, Never> & Sendable) {
        show(.preparing)
        attachedAt = .now
        let generation = timeline.generation
        performance.begin(generation: generation)
        let rate = selectedRate
        let matchTapDownmix = usesDiscreteTap
        let lowLatency = input?.isMix == true
        LogTap.shared.note("[PlaybackHaptics] PCM input attached route=\(player.videoRoute.rawValue)")
        let ticks = player.videoRoute == .remoteBypass ? player.clock.$currentTime : player.clock.$sourceTime
        clockObserver = ticks.dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.checkClock() }
        let trace: (@Sendable ([String: String]) -> Void)?
        #if DEBUG
        if let log = sceneLog {
            trace = { row in log.write(row) }
            timeline.recordDrop = { event, reason in log.event(event, "dropped", ["reason": reason]) }
        } else { trace = nil }
        #else
        trace = nil
        #endif
        analysis = Task.detached(priority: lowLatency ? .userInitiated : .utility) { [weak self] in
            var failure: (any Error)?
            do {
                try Task.checkCancellation()
                let detector = try PlaybackHapticAnalysis(playbackRate: rate, matchTapDownmix: matchTapDownmix,
                                                          lowLatency: lowLatency, trace: trace)
                var previousEnd: Double?
                var previousFormat: AVAudioFormat?
                var reportedEnd = -Double.infinity
                #if DEBUG
                var work = 0.0, duration = 0.0, peak = 0.0
                var buffers = 0
                #endif
                for await audio in stream {
                    try Task.checkCancellation()
                    guard let end = audio.endTime else { continue }
                    let changedFormat = previousFormat.map { $0 != audio.buffer.format } ?? false
                    previousFormat = audio.buffer.format
                    let gap = audio.discontinuity || changedFormat || previousEnd.map { abs($0 - audio.timestamp) > 0.02 } == true
                    if gap {
                        guard await self?.resetForDiscontinuity(generation: generation) == true else { break }
                        detector.reset()
                        reportedEnd = -.infinity
                    }
                    previousEnd = end
                    #if DEBUG
                    let tick = trace == nil ? 0 : ProcessInfo.processInfo.systemUptime
                    #endif
                    let events = try detector.consume(audio.buffer, sourceTime: audio.timestamp)
                    #if DEBUG
                    if let trace {
                        let dt = ProcessInfo.processInfo.systemUptime - tick
                        work += dt
                        duration += end - audio.timestamp
                        peak = max(peak, dt)
                        buffers += 1
                        if duration >= 1 {
                            trace(["type": "work", "pts": String(end), "span": String(duration),
                                   "elapsedMs": String(1000 * work), "peakMs": String(1000 * peak),
                                   "buffers": String(buffers)])
                            work = 0
                            duration = 0
                            peak = 0
                            buffers = 0
                        }
                    }
                    #endif
                    if gap || !events.isEmpty || end - reportedEnd >= 0.4 {
                        let readyAt = events.isEmpty ? nil : ProcessInfo.processInfo.systemUptime
                        reportedEnd = end
                        await self?.receive(events, bufferEnd: end, channels: audio.buffer.format.channelCount,
                                            generation: generation, readyAt: readyAt)
                    }
                }
            } catch {
                if !Task.isCancelled { failure = error }
            }
            await self?.analysisFinished(generation: generation, failure: failure)
        }
    }

    private func stopAnalysis(retainingItem: Bool = false, outcome: PerformanceReport.Outcome = .cancelled) {
        performance.end(outcome, generation: timeline.generation)
        if attachedAt != nil {
            #if DEBUG
            sceneLog?.write(["type": "reset", "reason": "detach", "pts": String(player.sourceTime)])
            #endif
            timeline.invalidate()
            analysis?.cancel()
        }
        if !retainingItem {
            let previous = input
            input = nil
            itemObserver = nil
            itemFormatTask?.cancel()
            itemFormatTask = nil
            previous?.remove()
        }
        clockObserver = nil
        attachedAt = nil
        lastClockCheck = nil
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
        if failure != nil || !deliveredPCM { performance.end(.failed, generation: generation) }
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
        // The first buffer normally marks the beginning of a new stream.
        if lastBuffer != nil {
            performance.end(.cancelled, generation: generation)
            performance.begin(generation: generation)
        }
        #if DEBUG
        sceneLog?.write(["type": "reset", "reason": "pcmGap", "pts": String(player.sourceTime)])
        #endif
        clearEffects()
        lastClock = nil
        return true
    }

    private func receive(_ events: [PlaybackHapticEvent], bufferEnd: Double,
                         channels: AVAudioChannelCount, generation: Int, readyAt: Double?) {
        guard generation == timeline.generation, hasCurrentInput,
              suspension() == nil else { return }
        if lastBuffer == nil { LogTap.shared.note("[PlaybackHaptics] received decoded PCM channels=\(channels)") }
        lastBuffer = (bufferEnd, .now)
        performance.accept(generation: generation, channels: channels)
        show(motorRetryAt == nil ? .active : .motorUnavailable)
        let reading = readClock()
        // Remote HLS PCM uses item time. The engine's sourceTime can include a subtitle offset.
        let fallback = player.videoRoute == .remoteBypass ? nil : player.sourceTime
        guard let position = reading?.sourceTime ?? fallback else { return }
        #if DEBUG
        if let log = sceneLog {
            viewModel?.hapticSceneRun?.channels = Int(channels)
            let speed = max(0.01, reading?.rate ?? selectedRate)
            let now = reading.map { uptime(at: $0.instant) } ?? ProcessInfo.processInfo.systemUptime
            log.write(["type": "pcm", "pts": String(position), "end": String(bufferEnd), "channels": String(channels),
                       "input": input?.isMix == true ? "mix" : input?.nativeFormat != nil ? "item" : channels > 1 ? "discrete" : "tap",
                       "rate": String(speed), "ahead": String(bufferEnd - position)])
            for event in events {
                let lead = now - (readyAt ?? now) + (event.sourceTime - position) / speed
                log.event(event, "recognized", ["leadMs": String(lead * 1000)])
            }
        }
        #endif
        if let timingMeasurement, let reading, reading.rate > 0, let readyAt {
            let uptime = uptime(at: reading.instant)
            for event in events {
                let expectedAt = uptime + (event.sourceTime - reading.sourceTime) / reading.rate
                timingMeasurement.trace.recognize(event, expectedAt: expectedAt, readyAt: readyAt)
            }
        }
        timeline.enqueue(events, generation: generation, sourceTime: position,
                         rate: reading?.rate ?? selectedRate)
        drive()
    }

    private func checkClock() {
        guard let attachedAt, suspension() == nil else { return }
        let now = ContinuousClock.now
        let previousCheck = lastClockCheck ?? attachedAt
        lastClockCheck = now
        if let lastBuffer {
            // A gap in both the clock observer and PCM delivery can be a
            // suspended app. Discard its stale queue, but keep the live tap.
            if input?.isMix == true, previousCheck.duration(to: now) > .seconds(2),
               lastBuffer.received.duration(to: now) > .seconds(2) {
                timingChanged()
                return
            }
            if lastBuffer.received.duration(to: now) > .seconds(6),
               let position = readClock()?.sourceTime, position > lastBuffer.end + 0.5 {
                reportMissingAudio()
                return
            }
        } else if attachedAt.duration(to: .now) > .seconds(firstBufferTimeout),
                  readClock()?.rate ?? 0 > 0 {
            reportMissingAudio()
            return
        }
        if wake == nil { drive() }
    }

    private var firstBufferTimeout: Double {
        if input?.isMix == true { return 3 }
        return input?.nativeFormat == nil ? 6 : 2.5
    }

    private func reportMissingAudio() {
        performance.end(.failed, generation: timeline.generation)
        #if DEBUG
        sceneLog?.write(["type": "audioTimeout", "pts": String(player.sourceTime),
                         "requested": String(input?.nativeFormat?.channelCount ?? 0)])
        #endif
        // Try the alternate source at most once per item. Never install a second
        // sample-buffer output or replace an existing audio mix.
        if input?.isMix == true || (input?.nativeFormat != nil && player.videoRoute == .loopback),
           let item = player.currentAVPlayer?.currentItem, nativeFallbackItem !== item, hasCurrentInput {
            nativeFallbackItem = item
            stopAnalysis()
            refresh()
            return
        }
        // Even a live tap can stop delivering. Release the reader and clock observer
        // until the item, route, track, position or preference changes.
        sourceFailure = .noAudio
        suspendAnalysis(detachingItem: true)
        show(.noAudio)
    }

    private struct Reading {
        let sourceTime: Double
        let rate: Double
        let instant: ContinuousClock.Instant = .now
    }

    private var selectedRate: Double {
        guard let viewModel else { return 1 }
        return viewModel.isHoldingDoubleSpeed ? 2 : Double(PlayerViewModel.speedOptions[viewModel.activeSpeedIndex])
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
            let elapsed = seconds(lastClock.instant.duration(to: reading.instant))
            let expected = lastClock.sourceTime + elapsed * lastClock.rate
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
        interruptTimingMeasurement()
        timeline.clear()
        cancelWake()
        let hasScheduledStart = playing.contains { $0.start > .now }
        for pattern in playing { try? pattern.player.stop(atTime: CHHapticTimeImmediate) }
        playing.removeAll(keepingCapacity: true)
        if hasScheduledStart { stopMotor() }
    }

    private func prepareMotor() {
        guard motor == nil, motorRetryAt.map({ $0 <= .now }) ?? true else { return }
        do {
            let engine = try CHHapticEngine()
            motorGeneration += 1
            let generation = motorGeneration
            engine.playsHapticsOnly = true
            #if DEBUG
            if viewModel?.hapticSceneRun?.mutedMotion == true,
               ProcessInfo.processInfo.environment["MEDIAFLOW_HAPTIC_MOTOR_CONTROL"] == "1" {
                engine.isMutedForHaptics = true
            }
            #endif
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
        playing.removeAll(keepingCapacity: true)
        engine?.stop(completionHandler: nil)
    }

    private struct PlayingPattern {
        let event: PlaybackHapticEvent
        let player: any CHHapticPatternPlayer
        let start: ContinuousClock.Instant
        var end: ContinuousClock.Instant
    }

    private func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    private func uptime(at instant: ContinuousClock.Instant) -> Double {
        ProcessInfo.processInfo.systemUptime + seconds(ContinuousClock.now.duration(to: instant))
    }

    private func ducks(for bed: PlaybackHapticEvent, startingAt start: ContinuousClock.Instant,
                       rate: Double) -> [PlaybackHapticMix.Duck] {
        let scheduled = playing.compactMap {
            PlaybackHapticMix.Duck(event: $0.event, start: seconds(start.duration(to: $0.start)), rate: rate, bed: bed)
        }
        let pending = timeline.pendingAccents.compactMap {
            PlaybackHapticMix.Duck(event: $0, start: ($0.sourceTime - bed.sourceTime) / rate, rate: rate)
        }
        return scheduled + pending
    }

    private func updateEngineDuck(for accent: PlaybackHapticEvent, startingAt start: ContinuousClock.Instant,
                                  rate: Double, motor: CHHapticEngine) {
        guard accent.isBed || PlaybackHapticMix.Duck(event: accent, start: 0, rate: rate) != nil else { return }
        let now = ContinuousClock.now
        let begins = max(now, start.advanced(by: .seconds(-PlaybackHapticMix.attack)))
        for bed in playing where bed.end > begins {
            guard case .engineBed(let sourceDuration, let levels, _) = bed.event.shape,
                  let duck = PlaybackHapticMix.Duck(event: accent, start: seconds(bed.start.duration(to: start)),
                                                    rate: rate, bed: bed.event),
                  duck.ends > 0 else { continue }
            let updateAt = max(bed.start, begins)
            let offset = seconds(bed.start.duration(to: updateAt))
            let duration = min(PlaybackHapticEvent.maximumPatternDuration, sourceDuration / max(0.5, rate))
            guard duration - offset > 0.006 else { continue }
            let curve = PlaybackHapticPattern.bedIntensityCurve(levels: levels, duration: duration, offset: offset,
                                                               ducks: ducks(for: bed.event, startingAt: bed.start, rate: rate))
            let delay = seconds(ContinuousClock.now.duration(to: updateAt))
            try? bed.player.scheduleParameterCurve(curve, atTime: delay > 0 ? motor.currentTime + delay : CHHapticTimeImmediate)
        }
    }

    private func play(_ event: PlaybackHapticEvent, rate: Double) {
        func dropped(_ reason: String) {
            #if DEBUG
            sceneLog?.event(event, "dropped", ["reason": reason])
            #endif
        }
        guard let motor, let strength = viewModel?.preferences.device.playbackHapticsStrength else {
            dropped("noMotor")
            return
        }
        do {
            let now = ContinuousClock.now
            // A finished accent can still be releasing the background gain.
            playing.removeAll { $0.end.advanced(by: .seconds(PlaybackHapticMix.release + 0.08)) <= now }
            guard let clock = readClock(), abs(rate - clock.rate) <= 0.01,
                  let delay = PlaybackHapticTimeline.startDelay(for: event, sourceTime: clock.sourceTime, rate: clock.rate)
            else { dropped("clock"); return }
            let start = clock.instant.advanced(by: .seconds(delay))
            let mixGain = PlaybackHapticMix.foregroundGain(event, overlapping: playing.compactMap {
                $0.start <= start && $0.end > start ? $0.event : nil
            })
            let engineDucks = event.isBed ? ducks(for: event, startingAt: start, rate: rate) : []
            let mixed: PlaybackHapticEvent
            if event.isRoadTexture || event.isLowBody {
                let accents = playing.map(\.event) + timeline.pendingAccents
                if event.isRoadTexture {
                    guard let texture = PlaybackHapticMix.roadTexture(event, accents: accents, rate: rate) else {
                        dropped("duplicateRhythm")
                        return
                    }
                    mixed = texture
                } else {
                    mixed = PlaybackHapticMix.lowBody(event, accents: accents, rate: rate)
                }
            } else {
                mixed = event
            }
            let pattern = try PlaybackHapticPattern.make(for: mixed, rate: rate, strength: strength,
                                                         mixGain: mixGain, engineDucks: engineDucks)
            let end = start.advanced(by: .seconds(max(0.035, pattern.duration)))
            let overlaps = playing.indices.filter {
                playing[$0].event.isBed == event.isBed && playing[$0].event.isRotor == event.isRotor
                    && playing[$0].event.isRoadTexture == event.isRoadTexture
                    && playing[$0].end > start && playing[$0].start < end
            }
            var replace = overlaps.filter {
                event.isBed || PlaybackHapticTimeline.conflicts(playing[$0].event, event, rate: rate)
            }
            if !event.isBed {
                guard replace.allSatisfy({ PlaybackHapticTimeline.prefers(event, over: playing[$0].event) }) else {
                    dropped("playingConflict")
                    return
                }
                let distinct = overlaps.filter { !replace.contains($0) }
                if distinct.count >= (event.isRoadTexture ? 1 : 2),
                   let weakest = distinct.min(by: { PlaybackHapticTimeline.prefers(playing[$1].event, over: playing[$0].event) }) {
                    guard PlaybackHapticTimeline.prefers(event, over: playing[weakest].event) else {
                        dropped("layerLimit")
                        return
                    }
                    replace.append(weakest)
                }
            }
            let next = try motor.makePlayer(with: pattern)
            // Media time selects the frame. The Core Haptics clock schedules the command.
            let remaining = seconds(ContinuousClock.now.duration(to: start))
            let motorTime = remaining > 0 ? motor.currentTime + remaining : CHHapticTimeImmediate
            let commandUptime = !event.isBed && timingMeasurement != nil
                ? ProcessInfo.processInfo.systemUptime + max(0, remaining) : nil
            try next.start(atTime: motorTime)
            #if DEBUG
            if let log = sceneLog {
                let offset = seconds(clock.instant.duration(to: start)) - (event.sourceTime - clock.sourceTime) / clock.rate
                var details = [
                    "offsetMs": String((offset + max(0, -remaining)) * 1000),
                    "duration": String(pattern.duration), "gain": String(mixGain),
                    "intensity": String(strength.intensity(for: event.intensity) * mixGain),
                    "duckCount": String(engineDucks.count), "headroomMs": String(remaining * 1000)]
                if case .engineBed(let span, let levels, _) = mixed.shape {
                    let curve = PlaybackHapticMix.bedCurve(levels: levels, duration: span / rate, ducks: engineDucks)
                    let area = zip(curve, curve.dropFirst()).reduce(0.0) { result, pair in
                        result + (pair.1.time - pair.0.time) * Double(pair.0.level + pair.1.level) * 0.5
                    }
                    details["mixedMean"] = String(area * rate / max(0.001, span))
                }
                log.event(mixed, "scheduled", details)
                for index in replace {
                    log.event(playing[index].event, "interrupted", ["reason": "replace",
                              "cutAt": String(event.sourceTime)])
                }
            }
            #endif
            if let timingMeasurement, let commandUptime {
                let expectedAt = uptime(at: clock.instant) + (event.sourceTime - clock.sourceTime) / clock.rate
                timingMeasurement.trace.schedule(event, expectedAt: expectedAt, scheduledAt: commandUptime)
            }
            for index in replace {
                try? playing[index].player.stop(atTime: motorTime)
                playing[index].end = start
            }
            playing.append(PlayingPattern(event: event, player: next, start: start, end: end))
            updateEngineDuck(for: event, startingAt: start, rate: rate, motor: motor)
        } catch {
            dropped("playError")
            motorFailed()
        }
    }

    private func show(_ status: PlaybackHapticStatus) {
        guard let viewModel, viewModel.playbackHapticStatus != status else { return }
        #if DEBUG
        sceneLog?.write(["type": "status", "pts": String(player.sourceTime), "status": String(describing: status)])
        #endif
        viewModel.playbackHapticStatus = status
    }
}

@MainActor
private final class PlaybackHapticTimingMeasurement {
    private nonisolated final class MotionCapture: Sendable {
        let samples = Mutex<[PlaybackHapticTimingTrace.MotionSample]>([])
        let audiblePlayback = Mutex(false)
    }

    private let motion = CMMotionManager()
    private let capture = MotionCapture()
    private var volumeObservation: NSKeyValueObservation?
    var trace = PlaybackHapticTimingTrace()

    func start(playerMuted: Bool) {
        let audioSession = AVAudioSession.sharedInstance()
        // A loudspeaker can move the phone too. Keep the software trace at any
        // volume and use acceleration only while the media output is silent.
        guard motion.isAccelerometerAvailable else { return }
        guard playerMuted || audioSession.outputVolume == 0 else {
            capture.audiblePlayback.withLock { $0 = true }
            return
        }
        if !playerMuted {
            volumeObservation = audioSession.observe(\.outputVolume, options: [.initial, .new]) { @Sendable [capture] _, change in
                if let volume = change.newValue, volume > 0 {
                    capture.audiblePlayback.withLock { $0 = true }
                }
            }
        }
        let queue = OperationQueue()
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 1
        motion.accelerometerUpdateInterval = 0.005
        // Core Motion calls back on this operation queue. Inheriting MainActor from
        // start() would trap on the first sample in a Swift 6 build.
        motion.startAccelerometerUpdates(to: queue) { @Sendable [capture] data, _ in
            guard let data else { return }
            let acceleration = data.acceleration
            let sample = PlaybackHapticTimingTrace.MotionSample(
                time: data.timestamp, x: acceleration.x, y: acceleration.y, z: acceleration.z
            )
            capture.samples.withLock { samples in
                guard samples.count < 2_600 else { return }
                samples.append(sample)
            }
        }
    }

    func stop() {
        motion.stopAccelerometerUpdates()
        volumeObservation = nil
    }

    func report(playerMuted: Bool) -> PlaybackHapticTimingTrace.Report {
        let samples = capture.samples.withLock { $0 }
        let recent = samples.last.map { abs(ProcessInfo.processInfo.systemUptime - $0.time) < 0.5 } == true
        let audible = capture.audiblePlayback.withLock { $0 }
        let quiet = (playerMuted || AVAudioSession.sharedInstance().outputVolume == 0) && !audible
        let issue: String?
        if !motion.isAccelerometerAvailable { issue = "noSensor" }
        else if !quiet { issue = "audible" }
        else if samples.isEmpty { issue = "noSamples" }
        else if !recent { issue = "staleSamples" }
        else { issue = nil }
        return trace.report(samples: samples, sensorIssue: issue)
    }
}
