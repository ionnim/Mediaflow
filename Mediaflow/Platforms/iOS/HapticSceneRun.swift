#if DEBUG
import Foundation
import UIKit
import AetherEngine
import AVFAudio
import AVFoundation
import CryptoKit
import Darwin
import Synchronization

/// Only a local development launch can select one of these four read-only trials.
/// There is no URL handler, arbitrary file path, server URL or credential input.
nonisolated enum HapticSceneClip: String, CaseIterable {
    case start = "f1-1", pass = "f1-2", town = "bond-1", gravel = "bond-2"

    var range: Range<Double> {
        switch self {
        case .start: 150..<330
        case .pass: 800..<870
        case .town: 1145..<1360
        case .gravel: 6275..<6480
        }
    }
}

/// Writes are serialized off the render and audio paths. Cap the pending work even
/// when storage is slow. The final state is published after all data has been written.
nonisolated final class HapticSceneLog: Sendable {
    private let queue = DispatchQueue(label: "Mediaflow.hapticTrace", qos: .utility)
    private let pending = Mutex(0)
    private let handle: FileHandle
    private let status: URL
    private let runID: String
    private let failed = Mutex(false)
    private let finished = Mutex(false)

    init?(clip: HapticSceneClip, id: UUID) {
        runID = id.uuidString
        let folder = URL.cachesDirectory.appending(path: "HapticScenes", directoryHint: .isDirectory)
        let log = folder.appending(path: clip.rawValue + ".jsonl")
        status = folder.appending(path: clip.rawValue + ".state")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: log, options: .atomic)
            handle = try FileHandle(forWritingTo: log)
        } catch { return nil }
        write(["type": "start", "clip": clip.rawValue, "start": String(clip.range.lowerBound),
               "end": String(clip.range.upperBound), "id": id.uuidString, "schema": "1"], state: "launching")
    }

    func write(_ row: [String: String], state: String? = nil) {
        let final = row["type"] == "finish"
        guard !finished.withLock({ done in
            defer { if final { done = true } }
            return done
        }) else { return }
        guard pending.withLock({ count in
            if count >= 512 && !final { return false }
            count += 1
            return true
        }) else {
            failed.withLock { $0 = true }
            return
        }
        let stamp = ProcessInfo.processInfo.systemUptime
        queue.async { [self] in
            defer { pending.withLock { $0 -= 1 } }
            var fields = row
            fields["uptime"] = String(stamp)
            if final && failed.withLock({ $0 }) { fields["reason"] = "incompleteTrace" }
            do {
                var data = try JSONSerialization.data(withJSONObject: fields)
                data.append(10)
                try handle.write(contentsOf: data)
                if final { try handle.close() }
            } catch { failed.withLock { $0 = true } }
            if let state {
                let value = failed.withLock { $0 } ? "failed incompleteTrace" : state
                try? Data((runID + " " + value).utf8).write(to: status, options: .atomic)
            }
        }
    }

    func event(_ event: PlaybackHapticEvent, _ stage: String, _ details: [String: String] = [:]) {
        let kind: String
        if case .sound(let sound) = event.kind { kind = sound.rawValue }
        else { kind = event.isEngineBed ? "engineBed" : String(describing: event.kind) }
        var values = details
        values["type"] = "event"
        values["pts"] = String(event.sourceTime)
        values["kind"] = kind
        if event.kind == .blast { values["compactBlast"] = event.isCompactBlast ? "1" : "0" }
        values["state"] = stage
        values["level"] = String(event.intensity)
        if let pan = event.pan { values["pan"] = String(pan) }
        values["phase"] = event.isRotor ? "rotor" : event.isEngineBed ? "bed" : event.isContinuation ? "tail" : "accent"
        switch event.shape {
        case .engineBed(let duration, let levels, _):
            values["peak"] = String(levels.max() ?? 0)
            values["mean"] = String(levels.reduce(0,+) / Float(max(1,levels.count)))
            values["span"] = String(duration)
        case .strikes(let taps):
            values["shape"] = event.kind == .vehicle ? "curb" : event.kind == .engine ? "shift" : "strikes"
            values["taps"] = String(taps.count)
            values["offsets"] = taps.map { String($0.offset) }.joined(separator: ",")
            values["levels"] = taps.map { String($0.level) }.joined(separator: ",")
            if event.isRoadTexture {
                values["surface"] = taps.contains { ($0.sharpness ?? 0) > 0.60 } ? "rough" : "regular"
            }
            if taps.contains(where: { $0.sharpness != nil }) {
                values["sharpness"] = taps.map { $0.sharpness.map { String($0) } ?? "" }.joined(separator: ",")
            }
        case .contour(let wave):
            values["shape"] = String(describing: wave.texture)
            values["span"] = String(wave.duration)
            values["taps"] = String(wave.taps.count)
            values["tapOffsets"] = wave.taps.map { String($0.offset) }.joined(separator: ",")
            values["peak"] = String(wave.levels.max() ?? 0)
            values["mean"] = String(wave.levels.reduce(0, +) / Float(max(1, wave.levels.count)))
        default: break
        }
        write(values)
    }
}

@MainActor
final class HapticSceneRun {
    static let shared: HapticSceneRun? = {
        let env = ProcessInfo.processInfo.environment
        guard let clip = HapticSceneClip(rawValue: env["MEDIAFLOW_HAPTIC_CLIP"] ?? ""),
              let id = UUID(uuidString: env["MEDIAFLOW_HAPTIC_RUN"] ?? ""),
              let log = HapticSceneLog(clip: clip, id: id) else { return nil }
        return HapticSceneRun(clip, log: log)
    }()

    let log: HapticSceneLog
    private let clip: HapticSceneClip
    let probe = ProcessInfo.processInfo.environment["MEDIAFLOW_HAPTIC_INPUT_PROBE"]
    let monoControl = ProcessInfo.processInfo.environment["MEDIAFLOW_HAPTIC_MONO"] == "1"
    private let switchTo4Mbps = ProcessInfo.processInfo.environment["MEDIAFLOW_HAPTIC_SWITCH_4MBPS"] == "1"
    private let pairedQuality: StreamingQuality? = {
        switch ProcessInfo.processInfo.environment["MEDIAFLOW_HAPTIC_PAIR"] {
        case "original": .original
        case "mbps4": .mbps4
        default: nil
        }
    }()
    var stereoProbe: Bool { probe == "stereo" }
    // The disabled half of a performance comparison must skip the complete
    // analysis path. Muting the haptic engine alone still incurs its cost.
    var effectsOff: Bool {
        pairedQuality == .original && ProcessInfo.processInfo.environment["MEDIAFLOW_HAPTIC_OFF"] == "1"
    }
    var mutedMotion: Bool {
        pairedQuality == .original && ProcessInfo.processInfo.environment["MEDIAFLOW_HAPTIC_MUTED_MOTION"] == "1"
    }
    var itemID: String?
    var isResolving = false
    var isF1: Bool { clip == .start || clip == .pass }
    private(set) var finished = false
    private var attached = false
    private var pts: Double = 0
    var channels = 0
    private var previousCPU: (wall: Double, cpu: Double)?
    private let initialIdle: Bool

    private init(_ clip: HapticSceneClip, log: HapticSceneLog) {
        self.clip = clip
        self.log = log
        initialIdle = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(75))
            guard let self, !attached else { return }
            fail("noPlayer")
        }
    }

    func note(_ code: String) {
        log.write(["type": "note", "reason": code], state: code)
    }

    func recordEnvironment(serverVersion: String?) {
        let bundle = Bundle.main
        var fields = ["type": "environment", "iOS": UIDevice.current.systemVersion,
                      "effectsOff": effectsOff ? "1" : "0",
                      "app": bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
                      "build": bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""]
        // Only retain a numeric version from server discovery. No endpoint,
        // server name, account, device identifier or extra network request.
        if let version = serverVersion,
           version.wholeMatch(of: /[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,4}/) != nil {
            fields["jellyfinCached"] = version
        }
        log.write(fields)
    }

    func fail(_ reason: String) { finish(reason) }

    func recordPlaybackError(_ info: PlaybackErrorInfo?) {
        // Never export the free-form message, URL or unrecognised error domain.
        var fields = ["type": "playbackError", "pts": String(pts), "kind": info?.kind.rawValue ?? "unknown"]
        if let code = info?.underlyingCode { fields["code"] = String(code) }
        if let domain = info?.underlyingDomain,
           [NSURLErrorDomain, NSOSStatusErrorDomain, "AVFoundationErrorDomain", "CoreMediaErrorDomain"].contains(domain) {
            fields["domain"] = domain
        }
        log.write(fields)
    }

    private func finish(_ reason: String) {
        guard !finished else { return }
        finished = true
        UIApplication.shared.isIdleTimerDisabled = initialIdle
        log.write(["type": "finish", "pts": String(pts), "reason": reason],
                  state: reason == "complete" || reason == "inputProbe" ? "complete" : "failed " + reason)
    }

    func attach(_ vm: PlayerViewModel, close: @escaping @MainActor () -> Void) {
        guard itemID == vm.item.id, !attached, !finished else { return }
        attached = true
        vm.hapticSceneRun = self
        let savedVolume = mutedMotion ? vm.player.volume : nil
        if savedVolume != nil { vm.player.volume = 0 }
        // Keep the original stream's decoded lookahead outside the measured interval.
        // This override belongs to the player instance only, never to preferences.
        let preRoll: Double = switchTo4Mbps ? 18 : 12
        // Keep both sides of the comparison available after matching musical
        // and transient landmarks across independent HLS start positions.
        let stopAt = clip.range.upperBound + (pairedQuality == nil ? 0 : 6)
        if let pairedQuality { vm.streamingQuality = pairedQuality }
        if switchTo4Mbps { vm.streamingQuality = .original }
        vm.resumeOverrideSeconds = clip.range.lowerBound - preRoll
        note("opening")
        Task { [weak vm] in
            defer {
                if let savedVolume, let vm, vm.player.volume == 0 { vm.player.volume = savedVolume }
            }
            let began = ProcessInfo.processInfo.systemUptime
            var lastSample = -Double.infinity
            var measurement = -Double.infinity
            var first: Double?
            var requested = false
            var resumed = false
            while !finished {
                try? await Task.sleep(for: .milliseconds(150))
                guard let vm, !vm.isTearingDown else { fail("dismissed"); return }
                let now = ProcessInfo.processInfo.systemUptime
                let t = vm.player.sourceTime
                if vm.errorMessage != nil { fail("playbackError"); break }
                if now - began > clip.range.upperBound - clip.range.lowerBound + 105 { fail("timeout"); break }
                if vm.hasStartedPlaying, t.isFinite, t > 0, !vm.isPlayingPreroll {
                    if savedVolume != nil && vm.player.volume != 0 { fail("playerNotMuted"); break }
                    pts = t
                    if first == nil && t >= clip.range.lowerBound - preRoll - 3 { first = t }
                    if switchTo4Mbps {
                        if vm.hostLoadActive || vm.player.isSeeking { continue }
                        if !requested, let first, t >= first + 4 {
                            guard t < clip.range.lowerBound, vm.activePlayMethod != .transcode,
                                  vm.effectiveStreamingQuality == .original, vm.pickerQualities.contains(.mbps4)
                            else { fail("noOriginalOrCap"); break }
                            log.write(["type": "qualitySwitch", "stage": "requested", "pts": String(t),
                                       "mode": vm.activePlayMethod.rawValue, "route": vm.player.videoRoute.rawValue,
                                       "quality": StreamingQuality.mbps4.rawValue, "channels": String(channels)],
                                      state: "switching")
                            requested = true
                            channels = 0
                            previousCPU = nil
                            vm.selectStreamingQuality(.mbps4)
                            continue
                        }
                        if requested {
                            guard vm.activePlayMethod == .transcode, vm.effectiveStreamingQuality == .mbps4
                            else { fail("notTranscoded"); break }
                            if !resumed {
                                guard t <= clip.range.lowerBound + 1 else { fail("lateStart"); break }
                                log.write(["type": "qualitySwitch", "stage": "resumed", "pts": String(t),
                                           "mode": vm.activePlayMethod.rawValue, "route": vm.player.videoRoute.rawValue,
                                           "quality": vm.effectiveStreamingQuality.rawValue, "channels": String(channels)])
                                resumed = true
                                lastSample = -.infinity
                            }
                        } else if t >= clip.range.lowerBound {
                            fail("noQualitySwitch")
                            break
                        }
                    }
                    if now - lastSample >= 0.96 || t >= stopAt {
                        sample(vm, now: now)
                        lastSample = now
                    }
                    if probe != nil, t >= clip.range.lowerBound + 2 {
                        finish("inputProbe")
                        break
                    }
                    if t >= stopAt {
                        finish((first ?? t) <= clip.range.lowerBound + 1 ? "complete" : "lateStart")
                        break
                    }
                    if t >= clip.range.lowerBound - 0.5, now - measurement > 12.25,
                       vm.playbackHapticStatus == .active,
                       savedVolume != nil || AVAudioSession.sharedInstance().outputVolume == 0 {
                        vm.beginPlaybackHapticTimingMeasurement()
                        measurement = now
                    }
                }
                if first == nil && now - began > 60 { fail("noPosition"); break }
            }
            close()
        }
    }

    private func sample(_ vm: PlayerViewModel, now: Double) {
        let p = vm.player
        var row: [String: String] = [
            "type": "play", "pts": String(pts), "route": p.videoRoute.rawValue,
            "channels": String(channels), "mode": vm.activePlayMethod.rawValue,
            "quality": vm.effectiveStreamingQuality.rawValue,
            "strength": vm.preferences.device.playbackHapticsStrength.rawValue,
            "status": String(describing: vm.playbackHapticStatus),
            "thermal": String(ProcessInfo.processInfo.thermalState.rawValue),
            "volume": String(AVAudioSession.sharedInstance().outputVolume),
            "rate": String(PlayerViewModel.speedOptions[vm.activeSpeedIndex]),
            "delay": String(p.audioDelaySeconds),
            "track": vm.hapticSceneTrackIndex.map(String.init) ?? "unknown"
        ]
        if p.videoRoute == .remoteBypass {
            // AVPlayer schedules the HLS mix on item time. The engine can
            // separately resolve the mapping to the movie using subtitle cues.
            row["clockMapped"] = p.sourceTimeFollowsPicture ? "1" : "0"
            row["clockDelta"] = String(p.currentTime - p.sourceTime)
            if let time = p.currentAVPlayer?.currentTime().seconds, time.isFinite {
                row["itemTime"] = String(time)
            }
        }
        if let language = vm.heardAudioLanguage, language.count <= 12, language.allSatisfy({ $0.isLetter || $0 == "-" }) {
            row["language"] = language
        }
        if let track = p.audioTracks.first(where: { $0.id == p.activeAudioTrackIndex }) {
            if track.channels > 0 { row["sourceChannels"] = String(track.channels) }
            row["audioCodec"] = track.codec
        }
        if !vm.mediaSourceID.isEmpty {
            row["source"] = SHA256.hash(data: Data(vm.mediaSourceID.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        }
        let session = AVAudioSession.sharedInstance()
        row["playerVolume"] = String(p.volume)
        row["output"] = session.currentRoute.outputs.first?.portType.rawValue
        row["outputLatency"] = String(session.outputLatency)
        row["ioBufferDuration"] = String(session.ioBufferDuration)
        row["videoWidth"] = String(p.sourceVideoWidth)
        row["videoHeight"] = String(p.sourceVideoHeight)
        // Compare the same clip across quality changes without persisting URLs or raw access logs.
        if let telemetry = p.diagnostics.liveTelemetry {
            if let dropped = telemetry.droppedFrameCount { row["droppedFrames"] = String(dropped) }
            row["bufferDepth"] = vm.preferences.networkBufferDepth.rawValue
            row["bufferAhead"] = String(max(0, p.bufferedPosition - p.currentTime))
            if let seconds = StatsOverlayView.cachedBehind(playhead: p.currentTime, ranges: p.residentRanges) {
                row["cachedBehind"] = String(seconds)
            }
            if let seconds = telemetry.forwardBufferSeconds { row["playerAhead"] = String(seconds) }
            if let bytes = telemetry.cachedBytes { row["cachedBytes"] = String(bytes) }
            if let bytes = telemetry.networkTransferredBytes { row["consumerBytes"] = String(bytes) }
            if let speed = telemetry.networkThroughputMbps { row["consumerMbps"] = String(speed) }
            if p.videoRoute != .remoteBypass { row["sourceBytes"] = String(telemetry.demuxerBytesFetched) }
            let cache = p.diagnostics.sessionCacheStatus
            if cache.capability == .active {
                row["cacheBudget"] = String(cache.effectiveBudgetBytes)
                row["forwardSegments"] = String(cache.forwardWindowSegments)
                row["forwardBytes"] = String(cache.currentForwardBytes)
                row["producerParked"] = String(cache.producerParked)
            }
        }
        var usage = rusage()
        if getrusage(RUSAGE_SELF, &usage) == 0 {
            let time = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
                + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
            if let old = previousCPU, now > old.wall { row["cpu"] = String(100 * (time - old.cpu) / (now - old.wall)) }
            previousCPU = (now, time)
            row["maxRSS"] = String(Double(usage.ru_maxrss) / 1_048_576)
        }
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        if status == KERN_SUCCESS { row["memory"] = String(Double(info.phys_footprint) / 1_048_576) }
        log.write(row, state: "play \(Int(pts)) \(p.videoRoute.rawValue) \(channels) \(vm.playbackHapticStatus)")
    }
}
#endif
