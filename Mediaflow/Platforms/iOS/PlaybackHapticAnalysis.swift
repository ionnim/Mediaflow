import AVFAudio
import Accelerate
import AudioToolbox
import CoreMedia
import Foundation
import SoundAnalysis
import Synchronization

nonisolated enum PlaybackHapticOnset {
    case impact, sharpImpact, trebleImpact, trebleRise, bassRise, swell, cadence

    var hasDistinctStrikes: Bool {
        switch self {
        case .impact, .sharpImpact, .trebleImpact, .cadence: true
        case .trebleRise, .bassRise, .swell: false
        }
    }
}

/// Each added sound uses its Sound Analysis identifier as the key for its own pattern.
nonisolated enum PlaybackHapticSound: String, CaseIterable, Sendable {
    case knock, hammer, crushing
    case choppingWood = "chopping_wood"
    case glassClink = "glass_clink"
    case keysJangling = "keys_jangling"
    case drawer = "drawer_open_close"
    case slidingDoor = "door_sliding"
    case walking = "person_walking"
    case running = "person_running"
    case hooves = "horse_clip_clop"
    case dogBark = "dog_bark"
    case thunder, firecracker, fireworks
    case whoosh = "whoosh_swoosh_swish"
    case splash = "liquid_splashing"
    case chainsaw, drill, truck
    case airplane, helicopter, train
    case engineIdling = "engine_idling"
    case engineKnocking = "engine_knocking"
    case motorboat = "motorboat_speedboat"
    case subway = "subway_metro"
    case carHorn = "car_horn"
    case trainHorn = "train_horn"
    case siren
    case policeSiren = "police_siren"
    case doorBell = "door_bell"
    case phoneRing = "telephone_bell_ringing"
    case bicycleBell = "bicycle_bell"
    case trainWhistle = "train_whistle"
    case foghorn
    case airHorn = "air_horn"
    case ambulanceSiren = "ambulance_siren"
    case fireEngineSiren = "fire_engine_siren"
    case reverseBeeps = "reverse_beeps"
    case saw, lawnMower = "lawn_mower", waterfall, fireCrackle = "fire_crackle"

    var onset: PlaybackHapticOnset {
        switch self {
        case .knock, .hammer, .choppingWood, .drawer, .dogBark, .engineKnocking: .impact
        case .firecracker, .fireworks, .fireCrackle: .sharpImpact
        case .glassClink, .keysJangling, .splash: .trebleImpact
        case .slidingDoor, .chainsaw, .drill, .saw, .bicycleBell: .trebleRise
        case .thunder, .truck, .airplane, .helicopter, .train, .engineIdling, .motorboat, .subway, .lawnMower: .bassRise
        case .crushing, .whoosh, .carHorn, .trainHorn, .siren, .policeSiren, .doorBell, .phoneRing,
             .trainWhistle, .foghorn, .airHorn, .ambulanceSiren, .fireEngineSiren, .reverseBeeps, .waterfall: .swell
        case .walking, .running, .hooves: .cadence
        }
    }

    var repeatInterval: Double {
        switch self {
        case .walking, .running, .hooves: 0.80
        case .thunder, .slidingDoor, .chainsaw, .drill, .truck, .airplane, .helicopter, .train,
             .engineIdling, .motorboat, .subway, .siren, .policeSiren, .ambulanceSiren, .fireEngineSiren,
             .lawnMower, .waterfall: 1.15
        default: 0
        }
    }
}

nonisolated struct PlaybackHapticEvent: Equatable, Sendable {
    static let maximumPatternDuration = 0.42
    static let crackRelease = 0.035

    enum Kind: Hashable, CaseIterable, Sendable {
        case impact, crack, shatter, blast, vehicle, engine, skid
        case sound(PlaybackHapticSound)

        static let allCases: [Self] = [.impact, .crack, .shatter, .blast, .vehicle, .engine, .skid]
            + PlaybackHapticSound.allCases.map(Self.sound)

        var onset: PlaybackHapticOnset {
            switch self {
            case .impact, .blast: .impact
            case .crack: .sharpImpact
            case .shatter: .trebleImpact
            case .skid: .trebleRise
            case .vehicle, .engine: .bassRise
            case .sound(let sound): sound.onset
            }
        }

        var priority: Int {
            switch self {
            case .blast, .sound(.thunder), .sound(.fireworks): 2
            default: onset.hasDistinctStrikes && onset != .cadence ? 1 : 0
            }
        }
    }

    enum Shape: Equatable, Sendable {
        struct Strike: Equatable, Sendable {
            let offset: Double
            let level: Float
            var sharpness: Float? = nil
        }

        case contour(Contour)
        case explosion(duration: Double, levels: [Float], attackSharpness: Float)
        case strikes([Strike])
        case engineBed(duration: Double, levels: [Float], sharpness: [Float])
    }

    let sourceTime: Double
    let kind: Kind
    let intensity: Float
    let shape: Shape?
    let pan: Float?
    let isCompactBlast: Bool

    var isBed: Bool {
        if case .engineBed = shape { return true }
        return false
    }

    var isEngineBed: Bool { isBed && kind == .engine }
    var isRotor: Bool { isBed && kind == .sound(.helicopter) }

    var isContinuation: Bool {
        if case .contour(let contour) = shape { return contour.isContinuation }
        return false
    }

    var priority: Int { isContinuation ? -1 : kind.priority }

    var lastCrackOffset: Double {
        guard kind == .crack, case .strikes(let strikes) = shape else { return 0 }
        return strikes.last?.offset ?? 0
    }

    init(sourceTime: Double, kind: Kind, intensity: Float, shape: Shape? = nil, pan: Float? = nil,
         isCompactBlast: Bool = false) {
        self.sourceTime = sourceTime
        self.kind = kind
        self.intensity = intensity
        self.shape = shape
        self.pan = pan
        self.isCompactBlast = isCompactBlast
    }
}

/// Session-local classification and PCM envelopes on a shared decoded frame axis.
/// Owned by one background consumer. Only the observer mailbox is shared with the framework.
nonisolated final class PlaybackHapticAnalysis {
    static let sampleRate = 48_000
    private static let renderTapStep = 0.25
    private static let decodedStep = 0.5
    // Seconds of playback. Leave a small margin over the scheduler's minimum gap.
    static let minimumCrackGap = 0.047
    static let maximumCrackRunGap = 0.105
    private let playbackRate: Double
    private let matchTapDownmix: Bool
    private let lowLatency: Bool
    private let trace: (@Sendable ([String: String]) -> Void)?
    private var nextSignalTime = 0.0
    private let mix: Classifier
    private var effects: Classifier?
    private var effectsEnvelope = AudioEnvelope()
    private var pendingEffects: [Prediction] = []
    private var centreSource: Projection?
    private lazy var spectrum = MotorSpectrum()
    #if DEBUG
    private var surroundProbe: Projection?
    private static let traceTones = ProcessInfo.processInfo.environment["MEDIAFLOW_HAPTIC_TONES"] == "1"
    #endif
    private var renderer = SceneRenderer()
    private var nextFrame: AVAudioFramePosition = 0
    private var envelope = AudioEnvelope()
    private var lastDetections: [PlaybackHapticEvent.Kind: Detection] = [:]
    private var lastSoundTimes: [PlaybackHapticSound: Double] = [:]
    private var scene = SceneContext()
    private var engineBed = EngineBed()
    private var rotor = Rotor()
    private var fire = FireScene()
    private var early = EarlyAttacks()
    private var compactSelection = CompactBlastSelection()
    private var channelFormat: AVAudioFormat?
    private var channels = ChannelGroups()

    init(playbackRate: Double = 1, matchTapDownmix: Bool = false, lowLatency: Bool = false,
         trace: (@Sendable ([String: String]) -> Void)? = nil) throws {
        self.playbackRate = playbackRate
        self.matchTapDownmix = matchTapDownmix
        self.lowLatency = lowLatency
        self.trace = trace
        mix = try Classifier(tracing: trace != nil, lowLatency: lowLatency)
    }

    func reset() {
        mix.reset()
        effects?.reset()
        effects = nil
        pendingEffects.removeAll()
        effectsEnvelope = AudioEnvelope()
        centreSource = nil
        #if DEBUG
        surroundProbe = nil
        #endif
        renderer = SceneRenderer()
        envelope = AudioEnvelope()
        lastDetections.removeAll(keepingCapacity: true)
        lastSoundTimes.removeAll(keepingCapacity: true)
        scene = SceneContext()
        engineBed = EngineBed()
        rotor = Rotor()
        fire = FireScene()
        early = EarlyAttacks()
        compactSelection = CompactBlastSelection()
        channelFormat = nil
        channels = ChannelGroups()
        nextFrame = 0
        nextSignalTime = 0
    }

    func consume(_ pcm: AVAudioPCMBuffer, sourceTime: Double) throws -> [PlaybackHapticEvent] {
        guard sourceTime.isFinite, pcm.format.sampleRate == Double(Self.sampleRate),
              (1...8).contains(pcm.format.channelCount), !pcm.format.isInterleaved,
              let samples = pcm.floatChannelData, pcm.frameLength > 0 else { return [] }

        if channelFormat != pcm.format {
            if channelFormat != nil { reset() }
            channelFormat = pcm.format
            channels = ChannelGroups(format: pcm.format, matchTapDownmix: matchTapDownmix)
            if channels.hasSeparateEffects || channels.hasStereoDifference {
                effects = try? Classifier(tracing: trace != nil, lowLatency: lowLatency)
            }
            if !lowLatency && matchTapDownmix, channels.hasSeparateEffects, channels.centre.count == 1 {
                centreSource = try? Projection(indices: channels.centre, tracing: trace != nil)
                #if DEBUG
                if trace != nil && Self.featureTrace && Self.traceTones, !channels.surroundLeft.isEmpty,
                   channels.surroundLeft.count == channels.surroundRight.count {
                    surroundProbe = try? Projection(indices: channels.surroundLeft + channels.surroundRight, tracing: true)
                }
                #endif
            }
        }
        let mono = try channels.mono(pcm, samples: samples)
        do { try centreSource?.append(pcm, samples: samples, start: nextFrame, sourceTime: sourceTime) }
        catch { centreSource = nil }
        #if DEBUG
        do { try surroundProbe?.append(pcm, samples: samples, start: nextFrame, sourceTime: sourceTime) }
        catch { surroundProbe = nil }
        #endif

        // Run the requests on the existing PCM consumer. No waiting for a missing
        // secondary result and no second tap or network reader.
        if let effects {
            do {
                let focus = try channels.mono(pcm, samples: samples, effectsOnly: true)
                effectsEnvelope.append(samples: UnsafeBufferPointer(start: focus.floatChannelData?[0],
                                       count: Int(focus.frameLength)), sourceTime: sourceTime)
                pendingEffects += try effects.analyze(focus, at: nextFrame)
                if pendingEffects.count > 4 { pendingEffects.removeFirst(pendingEffects.count - 4) }
            } catch {
                effects.reset()
                self.effects = nil
                pendingEffects.removeAll()
            }
        }

        // The tap guarantees contiguous timestamps within a run. Re-anchor on a discontinuity
        // so the classifier's frame positions stay monotonic even after a backward seek.
        let analysisSamples = UnsafeBufferPointer(start: mono.floatChannelData?[0], count: Int(pcm.frameLength))
        envelope.append(samples: analysisSamples, sourceTime: sourceTime, spatialSamples: samples, channels: channels)
        // On the render tap a label can arrive after the attack has passed.
        // Only use context established by earlier windows, never extrapolate a beat.
        let attacks = lowLatency ? early.scan(envelope.frames, rate: playbackRate) : []
        if let trace {
            for hit in attacks {
                trace(["type": "early", "kind": String(describing: hit.kind), "pts": Self.decimal(hit.sourceTime),
                       "ready": Self.decimal(sourceTime + Double(pcm.frameLength) / Double(Self.sampleRate))])
            }
        }
        let predictions = try mix.analyze(mono, at: nextFrame)
        nextFrame += Int64(pcm.frameLength)
        if let trace { traceSignals(trace) }
        return attacks + predictions.flatMap(events(for:))
    }

    private final class Classifier {
        private let request: SNClassifySoundRequest
        private let tracing: Bool
        private var analyzer: SNAudioStreamAnalyzer?
        private var observer: ResultObserver?

        init(tracing: Bool, lowLatency: Bool) throws {
            self.tracing = tracing
            request = try SNClassifySoundRequest(classifierIdentifier: .version1)
            // Keep a full second of context for engines under music. With ~440 ms
            // of PCM lead on the render tap, update every 250 ms instead of 500.
            request.windowDuration = CMTime(value: 1, timescale: 1)
            let step = lowLatency ? PlaybackHapticAnalysis.renderTapStep : PlaybackHapticAnalysis.decodedStep
            request.overlapFactor = 1 - step / request.windowDuration.seconds
        }

        func reset() {
            analyzer?.removeAllRequests()
            analyzer = nil
            observer = nil
        }

        func analyze(_ buffer: AVAudioPCMBuffer, at frame: AVAudioFramePosition) throws -> [Prediction] {
            if analyzer == nil {
                let analyzer = SNAudioStreamAnalyzer(format: buffer.format)
                let observer = ResultObserver(knownClassifications: request.knownClassifications, tracing: tracing)
                try analyzer.add(request, withObserver: observer)
                self.analyzer = analyzer
                self.observer = observer
            }
            analyzer?.analyze(buffer, atAudioFramePosition: frame)
            return try observer?.takeResults() ?? []
        }
    }

    // Discrete projections reuse the decoded track and the same serial consumer.
    // A missing projection never blocks the normal classifier or PCM delivery.
    private final class Projection {
        let indices: [Int]
        var envelope = AudioEnvelope()
        var pending: [Prediction] = []
        let classifier: Classifier

        let format: AVAudioFormat

        init(indices: [Int], tracing: Bool) throws {
            guard !indices.isEmpty, let format = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate),
                                                               channels: 1) else { throw CocoaError(.coderInvalidValue) }
            self.indices = indices
            self.format = format
            classifier = try Classifier(tracing: tracing, lowLatency: false)
        }

        func append(_ pcm: AVAudioPCMBuffer, samples: UnsafePointer<UnsafeMutablePointer<Float>>,
                    start: AVAudioFramePosition, sourceTime: Double) throws {
            guard let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: pcm.frameLength),
                  let out = mono.floatChannelData?[0] else { throw CocoaError(.coderInvalidValue) }
            mono.frameLength = pcm.frameLength
            let n = vDSP_Length(pcm.frameLength)
            var scale = 1 / Float(indices.count).squareRoot()
            vDSP_vclr(out, 1, n)
            for index in indices { vDSP_vsma(samples[index], 1, &scale, out, 1, out, 1, n) }
            envelope.append(samples: UnsafeBufferPointer(start: out, count: Int(n)), sourceTime: sourceTime)
            pending += try classifier.analyze(mono, at: start)
            if pending.count > 4 { pending.removeFirst(pending.count - 4) }
        }

        func take(_ range: Range<Double>) -> Prediction? {
            defer { pending.removeAll { $0.range.upperBound <= range.upperBound } }
            return pending.first { $0.range == range }
        }
    }

    // Only attach location and LFE evidence to a projection on the same
    // frame axis. Missing or delayed auxiliary buffers degrade to the mix.
    private func aligned(_ frames: [Frame]) -> [Frame] {
        guard !frames.isEmpty, frames.count == envelope.frames.count,
              frames.first?.time == envelope.frames.first?.time,
              frames.last?.sourceTime == envelope.frames.last?.sourceTime else { return [] }
        var result = frames
        for i in result.indices { result[i].spatial = envelope.frames[i].spatial }
        return result
    }

    private func events(for prediction: Prediction) -> [PlaybackHapticEvent] {
        let window = prediction.range
        let background = scene.update(prediction.backgroundConfidence, at: window.upperBound)
        let music = scene.music(prediction.music, at: window.upperBound)
        var focus = pendingEffects.first { $0.range == window }
        pendingEffects.removeAll { $0.range.upperBound <= window.upperBound }
        let sideFrames = aligned(effectsEnvelope.frames)
        let centre = centreSource?.take(window)
        // A stereo difference also contains ambience and wide music. Require
        // independent evidence in the original L/R bands before using its labels.
        if channels.hasStereoDifference, let side = focus,
           side.speech >= 0.6 || (side.music >= 0.65 && !side.motor.corroborated)
            || !Self.hasDirectionalStereoSignal(sideFrames, in: window) {
            focus = nil
        }
        let useSides = !sideFrames.isEmpty && (focus?.engineConfidence ?? 0) > prediction.engineConfidence
            && ((focus?.engineConfidence ?? 0) >= max(0.54, music) || focus?.motor.corroborated == true
                || (music >= 0.5 && focus?.motor.supported == true && !prediction.motor.corroborated))
        let primary = useSides ? focus ?? prediction : prediction
        let inspectCentre = centre?.motor.canIsolate(over: primary.engineConfidence,
                                                    background: music, localMusic: centre?.music ?? 0) == true
        let centreFrames = aligned(centreSource?.envelope.frames ?? [])
        let useCentre = inspectCentre && !centreFrames.isEmpty
        let roadSource = useCentre ? centre ?? primary : primary
        let roadFrames = useCentre ? centreFrames : useSides ? sideFrames : envelope.frames
        let roadPitch = useCentre ? centreSource?.envelope.pitch : useSides ? effectsEnvelope.pitch : envelope.pitch
        let roadBackground = useCentre ? roadSource.backgroundConfidence
            : useSides ? max(music, primary.backgroundConfidence) : background
        let roadMusic = useCentre ? roadSource.music : music
        let engineConfidence = roadSource.engineConfidence
        let motor = roadSource.motor
        let roadEvidence = centre.map { candidate in
            var evidence = RoadEvidence(frames: envelope.frames, in: window, mix: prediction.motor, effects: focus?.motor,
                                        centre: candidate.motor, centreMusic: candidate.music)
            if evidence.canTrack, let history = centreSource?.envelope.pitch,
               engineBed.nearVehicle(at: window.upperBound) || evidence.moving {
                evidence.tone = spectrum?.track(centre: history, sides: effectsEnvelope.pitch, end: window.upperBound)
            }
            return evidence
        }
        let loudAction = [prediction.blast, focus?.blast, centre?.blast].compactMap { $0 }
            .contains { $0.gun > 0.35 || $0.artillery > 0.38 || $0.boom > 0.48 }
        let bed = engineBed.events(frames: roadFrames, in: window, confidence: engineConfidence,
                                   background: roadBackground, rate: playbackRate, pitch: roadPitch, motor: motor,
                                   music: roadMusic, evidence: roadEvidence, loudAction: loudAction)
        let enginePresent = engineBed.isPresent || !bed.isEmpty
        // A single classifier peak is not enough to start rotor vibration.
        // Resolve aircraft on the same mix so it cannot double the rotor as
        // a generic vehicle, or suppress the next independent impact.
        let primaryRotor = max(prediction.motor.helicopter, focus?.motor.helicopter ?? 0)
        let centreRotor = (centre?.speech ?? 1) < 0.40 ? centre?.motor.helicopter ?? 0 : 0
        let useRotorCentre = !centreFrames.isEmpty && centreRotor >= max(0.50, primaryRotor)
            && (primaryRotor >= 0.15 || rotor.isActive)
        let useRotorSides = !sideFrames.isEmpty && (focus?.motor.helicopter ?? 0) > prediction.motor.helicopter
        let rotorBed = rotor.events(frames: useRotorCentre ? centreFrames : useRotorSides ? sideFrames : envelope.frames,
                                    in: window, confidence: useRotorCentre ? centreRotor : primaryRotor, rate: playbackRate,
                                    background: useRotorCentre ? centre?.backgroundConfidence ?? 0
                                        : useRotorSides ? focus?.backgroundConfidence ?? 0 : background,
                                    corroborated: centreRotor >= 0.62 && primaryRotor >= 0.38 && !lowLatency,
                                    centre: !lowLatency && (centre?.music ?? 1) < 0.50 && (centre?.speech ?? 1) < 0.32
                                        ? centreFrames : [],
                                    jointLabel: centreRotor >= 0.35 && primaryRotor >= 0.40)
        let matches = Self.filterMusic(prediction.matches, music: music)
        var detections = Self.confirmEvents(matches: matches, frames: envelope.frames,
                                            in: window, after: lastDetections, rate: playbackRate,
                                            lastSoundTimes: lastSoundTimes, background: background,
                                            enginePresent: enginePresent && !useSides && !useCentre, blast: prediction.blast)
        let beforeSpeech = detections.count
        if prediction.speech >= 0.6 && channels.hasSeparateEffects {
            detections.removeAll { detection in
                Self.dialogueDominates(envelope.frames, at: detection.frameTime)
            }
        }
        let speechDrops = beforeSpeech - detections.count
        var compact = detections.filter(\.compactBlast)
        detections.removeAll(where: \.compactBlast)
        var sideDuplicates = 0
        var transport = matches
        if let focus, !sideFrames.isEmpty {
            let sideMatches = Self.filterMusic(focus.matches, music: max(music, focus.music))
                .filter { $0.confidence >= max(0.62, music * 0.9) }
            transport += sideMatches
            let sideEvents = Self.confirmEvents(matches: sideMatches, frames: sideFrames, in: window,
                                                after: lastDetections, rate: playbackRate, lastSoundTimes: lastSoundTimes,
                                                background: max(music, focus.backgroundConfidence),
                                                enginePresent: enginePresent && useSides && !useCentre, blast: focus.blast)
            for var detection in sideEvents {
                detection.source = .effects
                if detection.compactBlast {
                    compact.append(detection)
                    continue
                }
                guard !detections.contains(where: {
                    PlaybackHapticTimeline.conflicts($0.event, detection.event, rate: playbackRate)
                }) else {
                    sideDuplicates += 1
                    continue
                }
                detections.append(detection)
            }
        }
        if let centre, !centreFrames.isEmpty, centre.speech < 0.40 {
            let local = centre.matches.filter { match in
                guard match.confidence >= max(0.57, centre.music) else { return false }
                switch match.kind {
                case .skid: return enginePresent || motor.specific > 0.3 || match.confidence > 0.84
                case .shatter, .sound(.crushing), .sound(.splash): return match.confidence >= 0.71
                default: return false
                }
            }
            for var detection in Self.confirmEvents(matches: local, frames: centreFrames, in: window,
                                                    after: lastDetections, rate: playbackRate,
                                                    lastSoundTimes: lastSoundTimes,
                                                    background: centre.backgroundConfidence) {
                let event = detection.event
                if detections.contains(where: {
                    $0.event.kind == event.kind && abs($0.frameTime - detection.frameTime) < 0.35 * playbackRate
                }) { continue }
                detection.source = .centre
                detections.append(detection)
            }
        }
        if enginePresent {
            detections.removeAll {
                switch $0.event.kind {
                case .vehicle: return !$0.event.isRoadTexture && motor.specific > 0.27
                case .sound(.chainsaw), .sound(.lawnMower), .sound(.saw), .sound(.drill):
                    return motor.corroborated
                default: return false
                }
            }
        }
        if !channels.lfe.isEmpty, !lowLatency, prediction.speech < 0.58,
           (enginePresent || motor.specific >= 0.32 || prediction.blast.paired || focus?.blast.paired == true),
           let onset = LowImpact.strongest(envelope.frames, in: window) {
            let attack = envelope.frames[onset.start]
            let crest = envelope.frames[onset.peak]
            let spacing = PlaybackHapticTimeline.repeatSpacing(for: .impact) * playbackRate
            let previousHit = max(lastDetections[.impact]?.frameTime ?? -.infinity,
                                  lastDetections[.blast]?.frameTime ?? -.infinity)
            let moving = motor.passingSource || centre?.motor.passingSource == true
            let sharp = !moving || envelope.frames[onset.start...onset.peak].contains {
                $0.edge > 1.65 && $0.treble > max(0.03, $0.trebleBed * 1.55)
            }
            if sharp, attack.time >= previousHit + spacing,
               !detections.contains(where: {
                   $0.event.kind == .blast && abs($0.frameTime - attack.time) < spacing
               }) {
                let body = Self.explosionShape(in: envelope.frames, from: onset.start, peak: onset.peak)
                let event = Event(sourceTime: attack.sourceTime, kind: .impact,
                                  intensity: LowImpact.force(crest, lowExcess: onset.excess),
                                  shape: body, pan: attack.pan(for: .bassRise))
                detections.removeAll {
                    ($0.event.kind == .impact && abs($0.frameTime - attack.time) < spacing)
                        || ($0.event.priority == 0 && abs($0.frameTime - attack.time) < 0.12 * playbackRate)
                }
                detections.append(Detection(event: event, frameTime: attack.time))
            }
        }
        if channels.hasSeparateEffects, !lowLatency {
            if let centre, let focus, max(centre.speech, prediction.speech) < 0.53,
               let hit = Contact.detect(in: envelope.frames, window: window, mix: prediction.blast,
                                        effects: focus.blast, centre: centre.blast, moving: roadEvidence?.moving == true,
                                        after: lastDetections, rate: playbackRate),
               !detections.contains(where: {
                   $0.event.priority > 0 && $0.event.kind != .sound(.glassClink)
                       && abs($0.frameTime - hit.frameTime) < 0.18 * playbackRate
               }) {
                detections.removeAll {
                    $0.event.kind == .sound(.glassClink) && abs($0.frameTime - hit.frameTime) < 0.12 * playbackRate
                }
                detections.append(hit)
            }
            fire.resolve(&detections, in: envelope.frames, window: window,
                         mix: prediction.blast, effects: focus?.blast, centre: centre?.blast,
                         after: lastDetections[.crack], rate: playbackRate,
                         engine: enginePresent && engineBed.confirmation != "underAction")
        }
        let lastCrack = lastDetections[.crack]
        let lastImpact = lastDetections[.impact]
        detections.sort { $0.frameTime < $1.frameTime }
        for detection in detections {
            lastDetections[detection.event.kind] = detection
            if case .sound(let sound) = detection.event.kind {
                lastSoundTimes[sound] = detection.frameTime
            }
        }
        // Never let an inferred blast change the next primary onset search.
        // Give both mixes and the following update a chance to confirm the hit.
        if let extra = compactSelection.take(compact, primary: detections, in: window, rate: playbackRate,
                                             step: lowLatency ? Self.renderTapStep : Self.decodedStep) {
            detections.append(extra)
            detections.sort { $0.frameTime < $1.frameTime }
        }
        // Keep detector history independent of the tactile treatment. A
        // combined attack must still suppress repeats in the next window.
        if !lowLatency, !centreFrames.isEmpty, engineBed.drivingScene(at: window.upperBound),
           let focus, let centre, max(prediction.speech, centre.speech) < 0.40, focus.blast.gun < 0.40 {
            Contact.combineBody(&detections, in: envelope.frames, lastCrack: lastCrack,
                                lastImpact: lastImpact, rate: playbackRate)
        }
        var output = renderer.render(detections: detections, bed: bed + rotorBed, shifts: engineBed.shifts,
                                     frames: envelope.frames, sideFrames: sideFrames, centreFrames: centreFrames,
                                     roadFrames: roadFrames,
                                     pitch: roadPitch, in: window, matches: transport, rate: playbackRate,
                                     engine: enginePresent, background: roadBackground, music: music,
                                     motorPass: motor.passingSource, roadMusic: roadMusic,
                                     centrePass: (centre?.music ?? 1) < 0.65 &&
                                        (centre?.motor.passingSource == true ||
                                         ((prediction.motor.passingSource || focus?.motor.passingSource == true)
                                            && (centre?.motor.specific ?? 0) > 0.20)),
                                     centreSpeech: centre?.speech ?? 0, roadMotion: roadEvidence?.moving ?? false,
                                     wet: roadEvidence?.spray == true && !loudAction &&
                                        engineBed.drivingScene(at: window.upperBound))
        if lowLatency {
            early.observe(end: window.upperBound, detections: detections, matches: transport,
                          motor: enginePresent && engineBed.confirmation != "none",
                          interference: max(prediction.speech, prediction.blast.competing), music: prediction.music)
            output = output.flatMap { early.reconcile($0, rate: playbackRate) }
        }
        if let trace {
            traceWindow(trace, prediction: prediction, focus: focus, centre: centre, frames: roadFrames,
                        useSides: useSides && !useCentre, useCentre: useCentre,
                        background: roadBackground, music: roadMusic, engine: engineConfidence, present: enginePresent,
                        matches: transport, detections: detections, output: output, speechDrops: speechDrops,
                        duplicates: sideDuplicates)
        }
        return output
    }

    // A speech label alone must not silence an independent off-centre hit.
    // Test the local crest, preserving a coincident discrete LFE attack.
    static func dialogueDominates(_ frames: [Frame], at start: Double) -> Bool {
        let local = frames.lazy.filter { $0.time >= start && $0.time < start + 0.045 }
        guard let spatial = local.max(by: { $0.level < $1.level })?.spatial,
              spatial.centre > max(0.045, spatial.front * 2.8, spatial.surround * 2.8) else { return false }
        return !local.contains {
            guard let channels = $0.spatial else { return false }
            return channels.lfe >= max(0.045, 2 * channels.lfeBed)
        }
    }

    private static func filterMusic(_ matches: [SoundMatch], music: Double) -> [SoundMatch] {
        matches.filter { match in
            switch match.kind {
            case .sound(.foghorn), .sound(.trainHorn), .sound(.trainWhistle), .sound(.airHorn),
                 .sound(.carHorn), .sound(.bicycleBell), .sound(.doorBell):
                return music < 0.45 || match.confidence >= 0.94
            default: return true
            }
        }
    }

    private struct Prediction: Sendable {
        let matches: [SoundMatch]
        let range: Range<Double>
        let backgroundConfidence: Double
        let engineConfidence: Double
        let motor: MotorCues
        let blast: BlastCues
        let music: Double
        let speech: Double
        let top: String?
    }

    // Sample the signal independently of classifier successes and failures. Only
    // derived scalar measurements leave this worker. Each 100 ms slice is written
    // once, including silence, even though classifier windows overlap.
    private static let traceLocale = Locale(identifier: "en_US_POSIX")
    private static func decimal(_ value: Double) -> String {
        String(format: "%.5f", locale: traceLocale, value)
    }

    #if DEBUG
    // Only the four explicitly requested local scene runs have a trace sink.
    // Store scalar features, never waveform samples or transform coefficients.
    static let featureTrace = ProcessInfo.processInfo.environment["MEDIAFLOW_HAPTIC_FEATURES"] == "1"

    static func packFeatures(_ frames: ArraySlice<Frame>, effects: ArraySlice<Frame>,
                             mainPitch: EnginePitchHistory, sidePitch: EnginePitchHistory,
                             bands: ArraySlice<Frame>? = nil) -> String? {
        guard let first = frames.first, frames.count == 20,
              effects.count == frames.count, effects.first?.time == first.time else { return nil }
        // Little-endian Float32, 25 fields per 5 ms, pitch every fifth frame.
        // A missing direction is 2 (outside the actual -1...1 range).
        var packed = [Float]()
        packed.reserveCapacity(frames.count * 25)
        for (i, pair) in zip(frames, effects).enumerated() {
            let (mix, fx) = pair
            packed.append(Float(mix.sourceTime - first.sourceTime))
            for f in [mix, fx] {
                packed.append(Float(f.level))
                packed.append(Float(f.bass))
                packed.append(Float(f.treble))
                packed.append(Float(f.levelBed))
                packed.append(Float(f.bassBed))
                packed.append(Float(f.trebleBed))
                packed.append(Float(f.edge))
            }
            if let bands, bands.count == frames.count {
                let pos = bands[bands.startIndex + i].spatial
                packed.append(Float(pos?.frontHigh ?? 0))
                packed.append(Float(pos?.surroundHigh ?? 0))
                packed.append(Float(pos?.frontBass ?? 0))
                packed.append(Float(pos?.surroundBass ?? 0))
                packed.append(Float(pos?.sidePeak ?? 0))
                packed.append(Float(pos?.sideHigh ?? 0))
                packed.append(0)
                packed.append(0)
            } else {
                let pos = mix.spatial
                packed.append(Float(pos?.front ?? 0))
                packed.append(Float(pos?.centre ?? 0))
                packed.append(Float(pos?.surround ?? 0))
                packed.append(Float(pos?.lfe ?? 0))
                packed.append(Float(pos?.lfeBed ?? 0))
                packed.append(pos?.pan ?? 2)
                packed.append(pos?.bassPan ?? 2)
                packed.append(pos?.treblePan ?? 2)
            }
            let measure = i.isMultiple(of: 5)
            packed.append(measure ? Float(mainPitch.frequency(at: mix.time) ?? 0) : 0)
            packed.append(measure ? Float(sidePitch.frequency(at: mix.time) ?? 0) : 0)
        }
        return packed.withUnsafeBytes { Data($0).base64EncodedString() }
    }
    #endif

    private func traceSignals(_ trace: @Sendable ([String: String]) -> Void) {
        let frames = envelope.frames
        let dt = AudioEnvelope.frameDuration
        let count = 20
        guard let last = frames.last, last.time + dt >= nextSignalTime + dt * Double(count) - 0.000_001,
              var index = frames.firstIndex(where: { $0.time >= nextSignalTime - 0.000_001 }) else { return }
        while index + count <= frames.count {
            let slice = frames[index..<(index + count)]
            index += count
            nextSignalTime = frames[index - 1].time + dt
            guard let first = slice.first, let peak = slice.max(by: { $0.level < $1.level }),
                  let edge = slice.max(by: { $0.edge < $1.edge }) else { continue }
            func rms(_ read: (Frame) -> Double) -> String {
                var sum = 0.0
                for frame in slice {
                    let value = read(frame)
                    sum += value * value
                }
                return Self.decimal((sum / Double(slice.count)).squareRoot())
            }
            let curb = slice.filter { $0.isCurbCandidate }
            let impacts = slice.filter { $0.isEngineImpactCandidate }
            var row = [
                "type": "signal", "pts": Self.decimal(first.sourceTime),
                "end": Self.decimal(frames[index - 1].sourceTime + dt),
                "rms": rms { $0.level }, "bass": rms { $0.bass }, "treble": rms { $0.treble },
                "rmsFloor": rms { $0.levelBed }, "bassFloor": rms { $0.bassBed },
                "trebleFloor": rms { $0.trebleBed },
                "peak": Self.decimal(peak.level), "peakPts": Self.decimal(peak.sourceTime),
                "edge": Self.decimal(edge.edge), "edgePts": Self.decimal(edge.sourceTime),
                "bassPeak": Self.decimal(slice.map(\.effectsBass).max() ?? 0),
                "treblePeak": Self.decimal(slice.map(\.treble).max() ?? 0),
                "impulseHits": String(slice.count { $0.evidence(for: .impact) != nil }),
                "curbHits": String(curb.count), "impactHits": String(impacts.count)
            ]
            if !curb.isEmpty { row["curbPts"] = curb.map { Self.decimal($0.sourceTime) }.joined(separator: ",") }
            if !impacts.isEmpty { row["impactPts"] = impacts.map { Self.decimal($0.sourceTime) }.joined(separator: ",") }
            if first.spatial != nil {
                row["front"] = rms { $0.spatial?.front ?? 0 }
                if !channels.centre.isEmpty { row["centre"] = rms { $0.spatial?.centre ?? 0 } }
                if !channels.lfe.isEmpty { row["lfe"] = rms { $0.spatial?.lfe ?? 0 } }
                if !channels.surroundLeft.isEmpty || !channels.surroundRight.isEmpty {
                    row["surround"] = rms { $0.spatial?.surround ?? 0 }
                }
                let pan = slice.compactMap { $0.spatial?.pan }
                if !pan.isEmpty { row["pan"] = Self.decimal(Double(pan.reduce(0, +)) / Double(pan.count)) }
            }
            if let pitch = envelope.pitch.frequency(at: frames[index - count / 2].time) {
                row["pitchHz"] = Self.decimal(pitch)
            }
            #if DEBUG
            if Self.featureTrace, effectsEnvelope.frames.count == frames.count,
               let data = Self.packFeatures(slice, effects: effectsEnvelope.frames[slice.indices],
                                            mainPitch: envelope.pitch, sidePitch: effectsEnvelope.pitch) {
                row["features5"] = data
                row["frame5"] = String(Int((first.time / dt).rounded()))
                if let centre = centreSource?.envelope, let rear = surroundProbe?.envelope,
                   centre.frames.count == frames.count, rear.frames.count == frames.count {
                    row["layers5"] = Self.packFeatures(centre.frames[slice.indices], effects: rear.frames[slice.indices],
                                                        mainPitch: centre.pitch, sidePitch: rear.pitch, bands: slice)
                    if let spectrum {
                        var features = [Float]()
                        for offset in [0.05, 0.1] {
                            for history in [envelope.pitch, effectsEnvelope.pitch, centre.pitch, rear.pitch] {
                                features += spectrum.summary(history, end: first.time + offset)
                            }
                        }
                        row["tones"] = features.withUnsafeBytes { Data($0).base64EncodedString() }
                    }
                }
            }
            #endif
            trace(row)
        }
    }

    private func traceWindow(_ trace: @Sendable ([String: String]) -> Void,
                             prediction: Prediction, focus: Prediction?, centre: Prediction?, frames: [Frame],
                             useSides: Bool, useCentre: Bool,
                             background: Double, music: Double, engine: Double, present: Bool,
                             matches: [SoundMatch], detections: [Detection], output: [PlaybackHapticEvent],
                             speechDrops: Int, duplicates: Int) {
        guard let anchor = frames.last else { return }
        let window = prediction.range
        let samples = frames.filter { window.contains($0.time) }
        let first = samples.first ?? anchor
        let last = samples.last ?? anchor
        let gate = EngineBed.threshold(background: background)
        let curbs = samples.count { $0.isCurbCandidate }
        let impacts = samples.count { $0.isEngineImpactCandidate }
        var bedDuration = 0.0
        var bedPeak: Float = 0
        var curbTaps = 0
        var pass = false
        for event in output {
            switch event.shape {
            case .engineBed(let duration, let levels, _) where event.isEngineBed:
                bedDuration += duration
                bedPeak = max(bedPeak, levels.max() ?? 0)
            case .strikes(let taps) where event.kind == .vehicle:
                curbTaps += taps.count
            case .contour(let wave) where wave.texture == .pass:
                pass = true
            default: break
            }
        }
        let terrainState: String
        if curbTaps > 0 { terrainState = "emitted" }
        else if let rejection = renderer.roadRejection { terrainState = rejection }
        else if !present { terrainState = "noEngine" }
        else if background >= 0.60 { terrainState = "background" }
        else if music >= 0.50 { terrainState = "music" }
        else if pass { terrainState = "pass" }
        else if detections.contains(where: { $0.event.kind == .crack || $0.event.kind == .shatter }) {
            terrainState = "competingRhythm"
        } else { terrainState = curbs == 0 ? "noImpulse" : "rhythmOrSpacing" }
        // These are pre-scheduler decisions. No claim is made that an acoustic
        // candidate is a real collision, or that a rendered event moved the phone.
        let impactState: String
        if output.contains(where: { !$0.isContinuation && $0.kind == .impact }) { impactState = "emitted" }
        else if !present { impactState = "noEngine" }
        else if background >= 0.72 { impactState = "background" }
        else { impactState = impacts == 0 ? "noImpulse" : "tailOrSpacing" }
        func label(_ kind: PlaybackHapticEvent.Kind) -> String {
            if case .sound(let sound) = kind { return sound.rawValue }
            return String(describing: kind)
        }
        var row = [
            "type": "window", "pts": Self.decimal(first.sourceTime + window.lowerBound - first.time),
            "end": Self.decimal(last.sourceTime + window.upperBound - last.time),
            "channels": String(channelFormat?.channelCount ?? 0), "frames": String(samples.count),
            "engine": Self.decimal(engine), "engineGate": Self.decimal(gate),
            "engineConfirmed": engineBed.confirmation == "none" ? "0" : "1",
            "engineReason": engineBed.confirmation,
            "enginePresent": present ? "1" : "0", "useSides": useSides ? "1" : "0",
            "mixEngine": Self.decimal(prediction.engineConfidence),
            "speech": Self.decimal(prediction.speech), "music": Self.decimal(music),
            "background": Self.decimal(background), "rawMusic": Self.decimal(prediction.music),
            "bedMs": Self.decimal(bedDuration * 1000), "bedPeak": Self.decimal(Double(bedPeak)),
            "shifts": String(engineBed.shifts.count), "curbHits": String(curbs),
            "curbTaps": String(curbTaps), "impactHits": String(impacts),
            "terrainState": terrainState, "impactState": impactState,
            "speechDrops": String(speechDrops), "sideDuplicates": String(duplicates),
            "matched": matches.map { label($0.kind) }.joined(separator: ","),
            "detected": detections.map { label($0.event.kind) }.joined(separator: ","),
            "emitted": output.filter { !$0.isContinuation && !$0.isBed }.map { label($0.kind) }.joined(separator: ",")
        ]
        row["useCentre"] = useCentre ? "1" : "0"
        row["fireEvidence"] = fire.evidence
        if let tone = engineBed.tone {
            row["motorPartialHz"] = Self.decimal(tone.end)
            row["motorPartialStartHz"] = Self.decimal(tone.start)
            row["motorPartialLevel"] = Self.decimal(tone.strength)
        }
        let motor = useCentre ? centre?.motor ?? prediction.motor : useSides ? focus?.motor ?? prediction.motor : prediction.motor
        row["race"] = Self.decimal(motor.race)
        row["rev"] = Self.decimal(motor.rev)
        row["passing"] = Self.decimal(motor.passing)
        row["pickupMs"] = Self.decimal(engineBed.pickupDuration * 1000)
        row["compactBlasts"] = String(detections.count(where: { $0.compactBlast }))
        if let compact = detections.first(where: \.compactBlast) {
            row["compactPTS"] = Self.decimal(compact.event.sourceTime)
        }
        row["rotorHz"] = Self.decimal(rotor.isActive ? rotor.frequency : 0)
        if rotor.recoveredSeconds > 0 { row["rotorPickupMs"] = Self.decimal(rotor.recoveredSeconds * 1000) }
        row["helicopter"] = Self.decimal(max(prediction.motor.helicopter, focus?.motor.helicopter ?? 0))
        row["passBlocked"] = background >= 0.68 && !motor.passingSource ? "1" : "0"
        row["top"] = prediction.top
        row["fxTop"] = focus?.top
        #if DEBUG
        if Self.featureTrace {
            row["start5"] = String(Int((window.lowerBound / AudioEnvelope.frameDuration).rounded()))
            row["end5"] = String(Int((window.upperBound / AudioEnvelope.frameDuration).rounded()))
            row["seen5"] = String(Int((anchor.time / AudioEnvelope.frameDuration).rounded()))
            row["centreTop"] = centre?.top
            row["rearTop"] = surroundProbe?.take(window)?.top
        }
        #endif
        if let focus { row["fxEngine"] = Self.decimal(focus.engineConfidence) }
        trace(row)
    }

    struct SceneContext {
        private var musicLevel = 0.0
        private var lastMusicTime = 0.0
        private var background = 0.0
        private var lastWindowEnd: Double?

        mutating func music(_ confidence: Double, at time: Double) -> Double {
            musicLevel = max(confidence, musicLevel - max(0, time - lastMusicTime) * 0.16)
            lastMusicTime = time
            return musicLevel
        }

        mutating func update(_ confidence: Double, at time: Double) -> Double {
            let elapsed = max(0, time - (lastWindowEnd ?? time))
            background = max(confidence, background - elapsed * 0.44)
            lastWindowEnd = max(time, lastWindowEnd ?? time)
            return background
        }
    }

    // Keep distinct vehicle labels before they collapse into .vehicle or
    // disappear under the music threshold. Scores are correlated, never summed.
    struct MotorCues: Sendable {
        var race = 0.0
        var rev = 0.0
        var passing = 0.0
        var motorcycle = 0.0
        var generic = 0.0
        var speech = 0.0
        var helicopter = 0.0
        var truck = 0.0
        var skid = 0.0
        var splash = 0.0
        var water = 0.0
        var dominant = 0.0

        var specific: Double { max(race, rev, passing, motorcycle) }
        var supported: Bool {
            speech < 0.40 && specific >= 0.30 &&
                max(min(race, rev), min(passing, max(race, rev)), min(motorcycle, rev)) >= 0.15
        }
        // A faint approach is only used retrospectively, after confirmation.
        var approach: Bool {
            supported || (speech < 0.40 && max(race, rev) >= 0.20 && min(race, rev) >= 0.15)
        }
        var movingEngine: Bool {
            supported && paired && min(race, rev, passing) >= 0.15
        }
        var paired: Bool {
            max(min(race, rev), min(passing, max(race, rev)), min(motorcycle, rev)) >= 0.22
        }
        var corroborated: Bool {
            speech < 0.6 && paired && specific >= 0.38 &&
                (generic >= 0.23 || min(race, rev, passing) >= 0.20 || specific >= 0.50)
        }
        var passingSource: Bool {
            speech < 0.6 && passing >= 0.30 && max(race, rev, motorcycle) >= 0.30
        }
    }

    struct EngineBed {
        private var source = SourceMemory()
        private var coveredUntil = -Double.infinity
        private var confirmedUntil = -Double.infinity
        private var lastAnchor = -Double.infinity
        private var lastVehicle = -Double.infinity
        private var lastSpin = -Double.infinity
        private var lastMask = -Double.infinity
        private var filledUntil = -Double.infinity
        private var blockedUntil = -Double.infinity
        private var weakApproachEnd: Double?
        private var previousMovingEngine = false
        private(set) var pickupDuration = 0.0
        private(set) var tone: EngineTone?
        func nearVehicle(at end: Double) -> Bool { end - lastVehicle <= 3.5 }
        func drivingScene(at end: Double) -> Bool { end - lastVehicle <= 7 }
        private(set) var confirmation = "none"
        private var level: Float = 0
        private var renderedLevel: Float = 0
        private var texture: Float = 0.2
        private var frequency: Double?
        private var pitchSamples = 0
        private var lastPitchTime = -Double.infinity
        private var lastShift = -Double.infinity
        private var slope: Float = 0
        private var lastAcceleration = -Double.infinity
        private(set) var shifts: [PlaybackHapticEvent] = []
        var isPresent: Bool { level > 0.035 }

        static func threshold(background: Double) -> Double { max(0.42, background * 0.75) }

        /// Preserve the quiet end. Above the knee a loud surround mix still
        /// has room for rising revs and for an independent foreground attack.
        static func driveLevel(energy: Double) -> Float {
            let linear = max(0, (energy - 0.018) * 11)
            let knee = 0.55
            guard linear > knee else { return Float(linear) }
            let extra = linear - knee
            return Float(knee + (1 - knee) * extra / (1 - knee + extra))
        }

        // Inspect only the uncovered part of a borderline window. Three
        // consecutive pitch estimates must glide in one direction. A fixed
        // bass note, a single note change or an octave jump cannot open the gate.
        private static func gliding(_ pitch: EnginePitchHistory?, end: Double, start: Double) -> Bool {
            guard let pitch, end - start >= 0.30 else { return false }
            var previous: Double?
            var direction = 0
            for index in 0..<4 {
                guard let hz = pitch.frequency(at: end - 0.28 + Double(index) * 0.08), hz >= 75 else {
                    previous = nil
                    direction = 0
                    continue
                }
                defer { previous = hz }
                guard let previous else { continue }
                let delta = hz / previous - 1
                let current = (0.012...0.115).contains(abs(delta)) ? (delta > 0 ? 1 : -1) : 0
                if current != 0 && current == direction { return true }
                direction = current
            }
            return false
        }

        mutating func events(frames: [AudioEnvelope.Frame], in window: Range<Double>, confidence: Double,
                             background: Double, rate: Double, pitch: EnginePitchHistory? = nil,
                             motor: MotorCues = MotorCues(), music: Double = 0,
                             evidence: RoadEvidence? = nil, loudAction: Bool = false) -> [PlaybackHapticEvent] {
            confirmation = "none"
            pickupDuration = 0
            tone = evidence?.tone
            shifts.removeAll(keepingCapacity: true)
            let speed = max(0.5, rate)
            let frameDuration = AudioEnvelope.frameDuration
            let history = frames
            let samples = frames.filter { window.contains($0.time) }
            var frames = samples.filter { $0.time >= coveredUntil - 0.000_001 }
            guard let first = frames.first else { return [] }
            if first.time - coveredUntil > 0.05 {
                source = SourceMemory()
                lastAnchor = -.infinity
                lastVehicle = -.infinity
                lastSpin = -.infinity
                lastMask = -.infinity
                filledUntil = -.infinity
                blockedUntil = -.infinity
                weakApproachEnd = nil
                previousMovingEngine = false
                confirmedUntil = -.infinity
                level = 0
                renderedLevel = 0
                frequency = nil
                pitchSamples = 0
                lastShift = -.infinity
                slope = 0
                lastAcceleration = -.infinity
            }

            if confidence >= Self.threshold(background: background) {
                confirmation = "label"
            } else if motor.corroborated {
                confirmation = "vehicleLabels"
            } else if motor.speech < 0.6 && motor.specific >= 0.18 {
                let recent = isPresent && window.upperBound - lastAnchor <= 1.5
                if recent && motor.paired {
                    confirmation = "context"
                } else if (recent || motor.specific >= 0.35),
                          Self.gliding(pitch, end: window.upperBound, start: samples.first?.time ?? first.time) {
                    confirmation = recent ? "context" : "pitch"
                }
            }
            // Music can eclipse the label even while the motor remains audible.
            // Require ongoing energy plus vehicle evidence or a matching pitch
            // after a verified vehicle. A bass line alone never starts a bed.
            let masked = music >= 0.5 && motor.speech < 0.4
            let sustained = masked && frames.count >= 40 && frames.count(where: {
                $0.levelBed > 0.035 && $0.effectsBassBed > 0.012 && $0.level > 0.018
            }) * 2 >= frames.count
            let anchored = confirmation == "label" || confirmation == "vehicleLabels" || confirmation == "pitch"
            let end = window.upperBound
            let hz = pitch?.frequency(at: end - 0.065)
            let sinceVehicle = end - lastVehicle
            if anchored && motor.specific >= 0.25 {
                lastVehicle = end
                source.confirm(frames, end: end, hz: hz)
            }
            if evidence?.wheelspin == true, anchored { lastSpin = end }
            if loudAction { lastMask = end }
            if confirmation == "none", sustained, isPresent, window.upperBound - lastVehicle <= 1.5 {
                let followsPitch: Bool = {
                    guard let frequency, let pitch, frequency >= 75, first.time - lastPitchTime < 0.12 else { return false }
                    let start = min(first.time, window.upperBound - 0.30)
                    return [0.06, 0.17, 0.28].allSatisfy { offset in
                        guard let hz = pitch.frequency(at: start + offset) else { return false }
                        return (0.85...1.18).contains(hz / frequency)
                    }
                }()
                if motor.supported || followsPitch || (motor.specific >= 0.16 && motor.generic >= 0.16) {
                    confirmation = "masked"
                }
            }
            if confirmation == "none", isPresent, motor.speech < 0.40, motor.helicopter < 0.46,
               frames.count(where: { $0.effectsBass > 0.013 }) * 2 >= frames.count,
               source.follows(frames, end: end, hz: hz, lifetime: 1.25) {
                confirmation = "tracking"
            }
            if confirmation == "none", let tone, nearVehicle(at: end), isPresent,
               tone.strength > 0.019 && (tone.count >= 7 || abs(tone.end / tone.start - 1) > 0.017) {
                confirmation = "partials"
            }
            if confirmation == "none", isPresent, sinceVehicle <= 2.0, evidence?.masked == true {
                confirmation = "coast"
            }
            // A collision or a fusillade may temporarily hide a spinning
            // vehicle. Follow its sustained low layer, not isolated LFE hits.
            if confirmation == "none", isPresent, evidence?.steadyBass == true,
               end - lastSpin <= 5.5, end - lastMask <= 2 {
                confirmation = "underAction"
            }
            if confirmation == "none", evidence?.rolling == true, sinceVehicle <= 7 {
                confirmation = "rolling"
            }
            // Two overlapping windows agree on the engine, revs AND a pass.
            // Open a soft layer once on entry. This never renews lastVehicle
            // or starts again while the same weak scores persist.
            let moving = sustained && motor.movingEngine
            let jointOnset = moving && previousMovingEngine && weakApproachEnd != nil
            if jointOnset && confirmation == "none" { confirmation = "approach" }
            // In the last step shared by two successive windows recover only
            // a previously silent, corroborated approach in that overlap. The
            // scheduler still trims elapsed samples on a short-lead route.
            if anchored || jointOnset, motor.speech < 0.4, motor.specific >= 0.25,
               let end = weakApproachEnd, abs(first.time - end) < 0.01 {
                let overlap = min(0.5, window.upperBound - first.time)
                let pickup = samples.filter { $0.time >= end - overlap && $0.time < end - 0.000_001 }
                pickupDuration = Double(pickup.count) * frameDuration
                frames.insert(contentsOf: pickup, at: 0)
            }
            weakApproachEnd = nil
            // The new anchor resolves the other side of a short gap. Read
            // only unplayed, acoustically supported frames still in the ring.
            // The timeline independently trims any elapsed playback time.
            let underAction = evidence?.steadyBass == true && end - lastSpin <= 7.5
            if let evidence, evidence.moving, anchored, sinceVehicle <= (underAction ? 7.5 : 3.75),
               let start = frames.first?.time, start - filledUntil > 0.01,
               start - filledUntil <= 2.35, filledUntil >= blockedUntil - 0.001 {
                let gap = history.filter { $0.time >= filledUntil - 0.000_001 && $0.time < start - 0.000_001 }
                if let head = gap.first, abs(head.time - filledUntil) < 0.01 {
                    pickupDuration += Double(gap.count) * frameDuration
                    frames.insert(contentsOf: gap, at: 0)
                }
            }
            if evidence?.allowPickup != true { blockedUntil = end }
            // Weak evidence can bridge short gaps, but cannot renew itself.
            if confirmation != "none" {
                if anchored { lastAnchor = window.upperBound }
                confirmedUntil = max(confirmedUntil, window.upperBound + 0.24)
            }
            let newSamplesStart = first.time
            let blockSize = max(1, Int((0.25 * speed / frameDuration).rounded()))
            var events: [PlaybackHapticEvent] = []
            for start in stride(from: 0, to: frames.count, by: blockSize) {
                let part = frames[start..<min(start + blockSize, frames.count)]
                guard let first = part.first, let last = part.last else { continue }
                coveredUntil = last.time + frameDuration
                let duration = coveredUntil - first.time
                let steps = max(1, Int((duration / 0.025).rounded()))
                let step = duration / speed / Double(steps)
                let rise = Float(1 - exp(-step / 0.075))
                let fall = Float(1 - exp(-step / 0.10))
                var levels = [renderedLevel]
                var sharpness = [texture]
                for point in 1...steps {
                    let index = start + (part.count - 1) * point / steps
                    let frame = frames[index]
                    // The running floors describe sustained energy while foreground
                    // attacks keep their own pattern. The quiet limit gives a natural release.
                    let energy = max(frame.levelBed * 0.72, frame.effectsBassBed * 1.65)
                    let gain: Float = confirmation == "underAction" ? 0.48
                        : confirmation == "coast" || confirmation == "rolling" ? 0.58
                        : confirmation == "masked" || confirmation == "approach" || confirmation == "tracking"
                        || frame.time < newSamplesStart - 0.000_001 ? 0.72 : 1
                    var target = frame.time < confirmedUntil ? Self.driveLevel(energy: energy) * gain : 0
                    if confirmation == "partials", let tone {
                        target = Float(min(0.75, sqrt(tone.strength * 5.4)))
                    }
                    level += (target - level) * (target > level ? rise : fall)
                    if level < 0.018 { level = 0 }
                    // Track the signal for the next window, but never let a
                    // switch from the isolated motor to louder music increase
                    // the release, invent a gear change or brighten its tail.
                    if confirmation == "none" {
                        renderedLevel = min(renderedLevel * (target > 0 ? 1 : 1 - 0.55 * fall), level)
                        levels.append(renderedLevel)
                        sharpness.append(texture)
                        continue
                    }
                    let brightness = Float(min(1, frame.trebleBed / max(0.012, frame.levelBed)))
                    let previousShift = lastShift
                    let tracked = self.tone.flatMap { track -> Double? in
                        let relative = frame.time - (end - 0.5)
                        guard relative >= 0 else { return nil }
                        return track.start + (track.end - track.start) * min(1, relative / 0.45)
                    }
                    let tone = target > 0.11 ? followPitch(pitch, at: frame.time, tracked: tracked) : nil
                    if previousShift != lastShift, frame.time - lastAcceleration < 0.4,
                       confirmation != "partials", confirmation != "coast",
                       level > 0.24, background < 0.65 {
                        shifts.append(.init(sourceTime: frame.sourceTime, kind: .engine, intensity: 0.25 + 0.17 * level,
                                            shape: .strikes([.init(offset: 0, level: 1)]), pan: frame.pan(for: .bassRise)))
                    }
                    let desiredTexture = tone.map { 0.12 + $0 * 0.52 } ?? (0.14 + brightness * 0.45)
                    // Modulate the bed only by measured changes. A level tone has
                    // no road texture. Bright acceleration and braking feel distinct.
                    let motion = tone == nil || background >= 0.65 ? 0 : slope
                    let grit = Float(min(1, max(-1, frame.treble / max(0.012, frame.trebleBed) - 1)))
                    let road = target > 0.2 && background < 0.65 && frame.edge < 1.65 ? grit : 0
                    let whine = max(0, motion) * brightness
                    let textureTarget = desiredTexture + 0.20 * whine + 0.13 * road + min(0, motion) * 0.09
                    texture += (min(0.95, max(0.08, textureTarget)) - texture) * rise
                    let recovery = Float(min(1, max(0, (frame.time - lastShift - 0.035) / 0.12)))
                    let gearGain = 0.45 + recovery * 0.55
                    let revGain = tone.map { 0.78 + $0 * 0.34 } ?? 1
                    let drivingGain = 1 + 0.11 * road + 0.16 * motion + 0.08 * whine
                    renderedLevel = min(1, level * revGain * gearGain * drivingGain)
                    levels.append(renderedLevel)
                    sharpness.append(texture)
                }
                guard levels.contains(where: { $0 > 0.035 }) else { continue }
                filledUntil = coveredUntil
                let meanPan = part.compactMap { $0.pan(for: .bassRise) }
                let pan = meanPan.isEmpty ? nil : meanPan.reduce(0, +) / Float(meanPan.count)
                events.append(PlaybackHapticEvent(sourceTime: first.sourceTime, kind: .engine, intensity: 0.32,
                    shape: .engineBed(duration: duration, levels: levels, sharpness: sharpness),
                    pan: pan))
            }
            if events.isEmpty && confirmation == "none" && sustained && motor.approach
                && !(moving && previousMovingEngine) {
                weakApproachEnd = window.upperBound
            }
            previousMovingEngine = moving
            return events
        }

        private mutating func followPitch(_ history: EnginePitchHistory?, at time: Double, tracked: Double?) -> Float? {
            if time - lastPitchTime > 0.12 {
                frequency = nil
                pitchSamples = 0
                slope = 0
                lastAcceleration = -.infinity
            }
            if let history, let heard = tracked ?? history.frequency(at: time) {
                if let frequency {
                    let ratio = heard / frequency
                    if pitchSamples >= 4, (0.60...0.83).contains(ratio), time - lastShift > 0.30,
                       let following = history.frequency(at: time + 0.035),
                       (0.88...1.14).contains(following / heard) {
                        lastShift = time
                        slope = 0
                        self.frequency = heard
                    } else {
                        let change = (0.84...1.18).contains(ratio) ? Float((ratio - 1) * 10) : 0
                        slope += (min(1, max(-1, change)) - slope) * 0.28
                        if slope > 0.24 { lastAcceleration = time }
                        self.frequency = frequency + (heard - frequency) * ((0.57...1.8).contains(ratio) ? 0.32 : 0.10)
                    }
                } else {
                    frequency = heard
                }
                pitchSamples = min(pitchSamples + 1, 8)
                lastPitchTime = time
            }
            return frequency.map { Float(min(1, max(0, log2($0 / 55) / 3.3))) }
        }
    }

    /// Store a short band-limited history. Pitch estimation runs only in an engine scene.
    struct EnginePitchHistory {
        private static let rate = 4_000
        fileprivate static let stride = PlaybackHapticAnalysis.sampleRate / rate
        private var samples = [Float](repeating: 0, count: 4 * rate)
        private var count = 0

        mutating func append(_ sample: Float) {
            samples[count % samples.count] = sample
            count += 1
        }

        func recent(at time: Double, count length: Int) -> [Float] {
            let end = min(count, Int((time * Double(Self.rate)).rounded()))
            let start = end - length
            guard start >= max(0, count - samples.count) else { return [] }
            return (start..<end).map { samples[$0 % samples.count] }
        }

        func frequency(at time: Double) -> Double? {
            let minLag = 6
            let maxLag = 88
            let width = 168
            let end = min(count, Int(((time + 0.018) * Double(Self.rate)).rounded()))
            let start = end - width - maxLag
            guard start >= max(0, count - samples.count) else { return nil }
            let values = (start..<end).map { samples[$0 % samples.count] }
            let power = values.suffix(width).reduce(Float(0)) { $0 + $1 * $1 }
            guard power >= Float(width) * 0.00006 else { return nil }
            var scores = [Float](repeating: 0, count: maxLag + 1)
            for lag in (minLag - 1)...maxLag {
                var product: Float = 0
                var delayedPower: Float = 0
                for index in maxLag..<values.count {
                    let delayed = values[index - lag]
                    product += values[index] * delayed
                    delayedPower += delayed * delayed
                }
                scores[lag] = product / max(0.00001, (power * delayedPower).squareRoot())
            }
            let peaks = (minLag..<maxLag).filter { scores[$0] >= scores[$0 - 1] && scores[$0] > scores[$0 + 1] }
            guard let strongest = peaks.map({ scores[$0] }).max(), strongest >= 0.68,
                  let lag = peaks.first(where: { scores[$0] >= max(0.68, strongest * 0.92) }) else { return nil }
            let curvature = scores[lag - 1] - 2 * scores[lag] + scores[lag + 1]
            let correction = abs(curvature) > 0.0001 ? 0.5 * (scores[lag - 1] - scores[lag + 1]) / curvature : 0
            return Double(Self.rate) / (Double(lag) + Double(correction))
        }
    }

    struct SoundMatch: Equatable, Sendable {
        let kind: PlaybackHapticEvent.Kind
        let confidence: Double
    }

    struct BlastCues: Sendable {
        var boom = 0.0
        var burst = 0.0
        var competing = 0.0
        var gun = 0.0
        var fireworks = 0.0
        var artillery = 0.0
        var contact = 0.0
        var secondary = 0.0
        var glass = 0.0
        var paired: Bool { min(boom, burst) >= 0.30 && max(boom, burst) >= 0.48 }
        var candidate: Bool { competing < 0.46 && (paired || max(boom, burst) >= 0.58) }
    }

    private static let labels: [String: PlaybackHapticEvent.Kind] = {
        var labels: [String: PlaybackHapticEvent.Kind] = [
            "gunshot_gunfire": .crack, "thump_thud": .impact, "slap_smack": .impact,
            "glass_breaking": .shatter, "wood_cracking": .impact, "door_slam": .impact,
            "artillery_fire": .blast, "boom": .blast, "eruption": .blast, "bowling_impact": .impact,
            "vehicle_skidding": .skid, "car_passing_by": .vehicle, "race_car": .vehicle,
            "engine_accelerating_revving": .engine, "engine_starting": .engine,
            "motorcycle": .vehicle, "aircraft": .vehicle, "train_wheels_squealing": .skid,
            "bus": .sound(.truck), "rail_transport": .sound(.train), "railroad_car": .sound(.train),
            "thunderstorm": .sound(.thunder)
        ]
        for sound in PlaybackHapticSound.allCases { labels[sound.rawValue] = .sound(sound) }
        return labels
    }()
    private static let background: Set<String> = [
        "speech", "chatter", "music", "singing", "rapping", "percussion", "drum", "clapping"
    ]
    private static let engineLabels: Set<String> = [
        "engine", "engine_idling", "engine_accelerating_revving", "engine_starting",
        "race_car", "car_passing_by", "motorcycle", "truck", "bus", "motorboat_speedboat"
    ]

    static func supportedLabels(in knownClassifications: [String]) -> [String: PlaybackHapticEvent.Kind] {
        let known = Set(knownClassifications)
        return labels.filter { known.contains($0.key) }
    }

    static func classifyWindow(
        _ classifications: some Sequence<(identifier: String, confidence: Double)>,
        labels: [String: PlaybackHapticEvent.Kind]
    ) -> (matches: [SoundMatch], backgroundConfidence: Double, engineConfidence: Double, motor: MotorCues, blast: BlastCues) {
        var best: [PlaybackHapticEvent.Kind: Double] = [:]
        var backgroundConfidence = 0.0
        var engineConfidence = 0.0
        var motor = MotorCues()
        var blast = BlastCues()
        for (identifier, confidence) in classifications {
            motor.dominant = max(motor.dominant, confidence)
            switch identifier {
            case "boom": blast.boom = confidence
            case "door_slam", "wood_cracking", "slap_smack", "thump_thud", "bowling_impact",
                 "crushing", "glass_breaking":
                blast.secondary = max(blast.secondary, min(confidence, blast.contact))
                blast.contact = max(blast.contact, confidence)
                if identifier == "glass_breaking" { blast.glass = confidence }
            case "truck", "bus": motor.truck = max(motor.truck, confidence)
            case "vehicle_skidding": motor.skid = confidence
            case "water": motor.water = confidence
            case "liquid_sloshing", "liquid_splashing": motor.splash = max(motor.splash, confidence)
            case "gunshot_gunfire": blast.gun = confidence
            case "firecracker", "fireworks": blast.fireworks = max(blast.fireworks, confidence)
            case "artillery_fire", "eruption":
                blast.burst = max(blast.burst, confidence)
                if identifier == "artillery_fire" { blast.artillery = confidence }
            case "speech", "drum", "drum_kit", "percussion", "clapping", "singing":
                blast.competing = max(blast.competing, confidence)
            default: break
            }
            if background.contains(identifier) { backgroundConfidence = max(backgroundConfidence, confidence) }
            if identifier == "speech" { motor.speech = confidence }
            if identifier == "helicopter" { motor.helicopter = confidence }
            if engineLabels.contains(identifier) {
                engineConfidence = max(engineConfidence, confidence)
                switch identifier {
                case "race_car": motor.race = confidence
                case "engine_accelerating_revving": motor.rev = confidence
                case "car_passing_by": motor.passing = confidence
                case "motorcycle": motor.motorcycle = confidence
                case "engine": motor.generic = confidence
                default: break
                }
            }
            if let kind = labels[identifier] { best[kind] = max(best[kind, default: 0], confidence) }
        }
        if motor.helicopter >= 0.46 && motor.specific < 0.40 { best[.vehicle] = nil }
        let matches = PlaybackHapticEvent.Kind.allCases.compactMap { kind -> SoundMatch? in
            let (minimum, backgroundRatio): (Double, Double) = switch kind {
            case .impact, .blast, .vehicle, .sound(.airplane), .sound(.helicopter), .sound(.train): (0.46, 0.88)
            case .crack, .shatter, .engine, .skid: (0.52, 0.88)
            case .sound(let sound): (sound.onset == .cadence ? 0.66 : 0.60, 1.04)
            }
            guard let confidence = best[kind], confidence >= max(minimum, backgroundConfidence * backgroundRatio)
            else { return nil }
            return SoundMatch(kind: kind, confidence: confidence)
        }.sorted { $0.confidence > $1.confidence }
        return (matches, backgroundConfidence, engineConfidence, motor, blast)
    }

    struct Detection {
        enum Source { case mix, effects, centre }
        let event: PlaybackHapticEvent
        let frameTime: Double
        var source = Source.mix
        var compactBlast: Bool { event.isCompactBlast }
    }

    /// Two independent, expiring anchors on the analysis clock. Delivered
    /// attacks are reconciled on the source clock, including taps inside a burst.
    struct EarlyAttacks {
        private var gunUntil = -Double.infinity
        private var carUntil = -Double.infinity
        private var underScore = false
        private var scanned = -Double.infinity
        private var previousShot: Detection?
        private var previousImpact = -Double.infinity
        private var sent: [Double] = []

        mutating func observe(end: Double, detections: [Detection], matches: [SoundMatch],
                              motor: Bool, interference: Double, music: Double = 0) {
            underScore = music >= 0.48
            guard interference < 0.53 else {
                gunUntil = -.infinity
                carUntil = -.infinity
                return
            }
            if underScore { carUntil = -.infinity }
            else if motor { carUntil = end + 0.52 }
            if music > 0.72 { gunUntil = -.infinity }
            if let shot = detections.last(where: { $0.event.kind == .crack }) {
                let last = shot.frameTime + shot.event.lastCrackOffset
                if last > (previousShot.map { $0.frameTime + $0.event.lastCrackOffset } ?? -.infinity) {
                    previousShot = shot
                }
                if last > end - 0.45 && matches.contains(where: {
                    $0.kind == .crack && $0.confidence >= max(0.62, music + 0.13)
                }) {
                    gunUntil = min(end + 0.57, last + 0.70)
                }
            }
            if let hit = detections.last(where: { $0.event.kind == .impact || $0.event.kind == .blast }) {
                previousImpact = max(previousImpact, hit.frameTime)
            }
        }

        mutating func scan(_ history: [Frame], rate: Double) -> [Event] {
            guard let newest = history.last, newest.time > scanned else { return [] }
            let old = scanned
            defer { scanned = newest.time }
            sent.removeAll { newest.sourceTime - $0 > 2 }
            let gun = newest.time <= gunUntil
            guard gun || newest.time <= carUntil else { return [] }
            let frames = Array(history.suffix(32))
            let end = newest.time + AudioEnvelope.frameDuration
            if gun {
                let start = max(end - 0.10, old - 0.03)
                let shots = confirmCracks(in: frames, window: start..<end, after: previousShot,
                                          rate: rate, prominence: underScore ? 2.25 : 1.65, fast: true)
                guard let last = shots.last else { return [] }
                previousShot = last
                for shot in shots {
                    if case .strikes(let taps) = shot.event.shape {
                        sent += taps.map { shot.event.sourceTime + $0.offset }
                    }
                }
                return shots.map(\.event)
            }
            // A bass impact needs a short body as well as an edge. Wait 25 ms
            // for that evidence, leaving the actual tail to the second pass.
            for i in frames.indices where i + 5 < frames.count {
                let f = frames[i]
                guard frames[i + 5].time > old, f.time > previousImpact + 0.20 * max(0.5, rate),
                      f.isEngineImpactCandidate, f.edge >= 2.1, f.treble > max(0.014, f.trebleBed * 1.6),
                      frames[i...i + 5].count(where: { $0.effectsBass > max(0.025, f.effectsBassBed * 1.45) }) >= 4,
                      !dialogueDominates(frames, at: f.time) else { continue }
                let first = frames[startOfRise(in: frames, peak: i, onset: .impact, earliest: f.time - 0.025)]
                previousImpact = f.time
                sent.append(first.sourceTime)
                let strength = intensity(energy: f.effectsBass * 4.2, contrast: f.level / f.levelBed)
                return [Event(sourceTime: first.sourceTime, kind: .impact, intensity: strength, pan: f.pan(for: .impact))]
            }
            return []
        }

        func reconcile(_ event: Event, rate: Double) -> [Event] {
            guard !sent.isEmpty, !event.isBed, !event.isRoadTexture else { return [event] }
            func emitted(_ offset: Double) -> Bool {
                sent.contains { abs($0 - event.sourceTime - offset) < 0.043 * max(0.5, rate) }
            }
            switch event.shape {
            case .strikes(let taps):
                // An early command in the middle must split the run. Otherwise
                // the scheduler rejects both sides as overlapping that command.
                return taps.split(whereSeparator: { emitted($0.offset) }).compactMap { run in
                    guard let first = run.first else { return nil }
                    return Event(sourceTime: event.sourceTime + first.offset, kind: event.kind, intensity: event.intensity,
                                 shape: .strikes(run.map { .init(offset: $0.offset - first.offset, level: $0.level,
                                                                sharpness: $0.sharpness) }),
                                 pan: event.pan)
                }
            case .contour(let wave):
                let refined = Event.Contour(texture: wave.texture, isContinuation: wave.isContinuation || emitted(0),
                    duration: wave.duration, levels: wave.levels, sharpness: wave.sharpness,
                    taps: wave.taps.filter { !emitted($0.offset) })
                return [Event(sourceTime: event.sourceTime, kind: event.kind, intensity: event.intensity,
                              shape: .contour(refined), pan: event.pan, isCompactBlast: event.isCompactBlast)]
            default: return emitted(0) ? [] : [event]
            }
        }
    }

    struct CompactBlastSelection {
        private var pending: Detection?
        private var lastTime = -Double.infinity

        mutating func take(_ candidates: [Detection], primary: [Detection], in window: Range<Double>,
                           rate: Double, step: Double = 0.5) -> Detection? {
            let spacing = max(0.24, 0.20 * rate)
            let prior = pending
            pending = nil
            var accepted: Detection?
            let cutoff = window.upperBound - step
            for candidate in ([prior].compactMap { $0 } + candidates).sorted(by: { $0.frameTime < $1.frameTime }) {
                let time = candidate.frameTime
                guard time >= window.lowerBound - 0.001, time < window.upperBound,
                      time - lastTime >= spacing,
                      !primary.contains(where: {
                          let distance = time - $0.frameTime
                          return distance >= -spacing && distance <= spacing + $0.event.lastCrackOffset
                      }) else { continue }
                if time >= cutoff {
                    if pending == nil { pending = candidate }
                } else if accepted == nil {
                    lastTime = time
                    accepted = candidate
                }
            }
            return accepted
        }
    }

    static func confirmEvents(matches: [SoundMatch], frames: [AudioEnvelope.Frame],
                              in window: Range<Double> = (-Double.infinity)..<Double.infinity,
                              after previous: [PlaybackHapticEvent.Kind: Detection] = [:], rate: Double = 1,
                              lastSoundTimes: [PlaybackHapticSound: Double] = [:], background: Double = 0,
                              enginePresent: Bool = false, blast: BlastCues = BlastCues())
        -> [Detection] {
        var detections: [Detection] = []
        func add(_ candidate: Detection) {
            let competing = detections.filter { PlaybackHapticTimeline.conflicts($0.event, candidate.event, rate: rate) }
            // These labels refer to the same part of the waveform. Prefer the leading
            // confidence unless a distinctive foreground attack competes with a swell.
            guard competing.allSatisfy({ candidate.event.kind.priority > $0.event.kind.priority &&
                ($0.event.kind == .engine || candidate.event.kind == .blast || candidate.event.kind == .crack)
            }) else { return }
            detections.removeAll { old in PlaybackHapticTimeline.conflicts(old.event, candidate.event, rate: rate) }
            detections.append(candidate)
        }

        for match in matches.prefix(6) {
            if match.kind == .sound(.helicopter) { continue } // Rotor owns the continuous layer.
            let previous = previous[match.kind]
            let prominence = minimumProminence(for: match, background: background)
            if match.kind == .crack {
                let cracks = confirmCracks(in: frames, window: window, after: previous,
                                            rate: rate, prominence: prominence)
                for crack in cracks { add(crack) }
                continue
            }

            let onset = match.kind.onset
            if enginePresent, match.kind == .vehicle || match.kind == .sound(.engineIdling) { continue }
            var earliest = max(window.lowerBound, previous.map {
                $0.frameTime + PlaybackHapticTimeline.repeatSpacing(for: match.kind) * rate
            } ?? -.infinity)
            if case .sound(let sound) = match.kind, let previous = lastSoundTimes[sound] {
                earliest = max(earliest, previous + sound.repeatInterval)
            }
            let candidates = frames.indices.compactMap { index -> (index: Int, score: Double, level: Double)? in
                let frame = frames[index]
                guard frame.time >= earliest, frame.time < window.upperBound,
                      let evidence = frame.evidence(for: onset) else { return nil }
                let band = frame.band(for: onset)
                guard band.level >= band.bed * prominence else { return nil }
                return (index, evidence.score, evidence.level)
            }
            guard let peak = candidates.max(by: { $0.score < $1.score }) else { continue }
            let peakTime = frames[peak.index].time
            var anchor = peak.index
            if onset == .cadence {
                // Confirm a second strike in the window and align with the earlier strike.
                let stride = 0.12...0.62
                if let earlier = candidates.last(where: { stride.contains(peakTime - frames[$0.index].time) }) {
                    anchor = earlier.index
                } else if !candidates.contains(where: { stride.contains(frames[$0.index].time - peakTime) }) {
                    continue
                }
            } else if match.kind != .blast, onset.hasDistinctStrikes,
                      let earlier = candidates.last(where: {
                          $0.level >= peak.level * 0.35 && (0.055...0.19).contains(peakTime - frames[$0.index].time)
                      }) {
                anchor = earlier.index
            }

            let start = startOfRise(in: frames, peak: anchor, onset: onset, earliest: earliest)
            let crest = frames[peak.index]
            let band = crest.band(for: onset)
            let lowImpact = match.kind == .blast || match.kind == .impact && crest.effectsBass >= 0.028
            let intensity = lowImpact && crest.spatial != nil ? LowImpact.force(crest)
                : intensity(energy: lowImpact ? max(peak.level, crest.effectsBass * 3.8) : peak.level,
                            contrast: band.level / band.bed)
            let shape: PlaybackHapticEvent.Shape? = if match.kind == .blast {
                explosionShape(in: frames, from: start, peak: peak.index)
            } else if lowImpact {
                heavyImpactShape(in: frames, start: start, peak: peak.index)
                    ?? strikeShape(in: frames, start: start, anchor: anchor, peak: peak.index,
                                   candidates: candidates.map(\.index), onset: onset)
            } else if onset.hasDistinctStrikes {
                strikeShape(in: frames, start: start, anchor: anchor, peak: peak.index,
                            candidates: candidates.map(\.index), onset: onset)
            } else {
                nil
            }
            let event = PlaybackHapticEvent(sourceTime: frames[start].sourceTime, kind: match.kind,
                                           intensity: intensity, shape: shape, pan: crest.pan(for: lowImpact ? .bassRise : onset))
            add(Detection(event: event, frameTime: frames[start].time))
        }
        // A crash in a racing mix is not always named by the classifier. Keep a strongly
        // corroborated low impact as an accent when the engine scene is already established.
        if enginePresent, background < 0.72,
           let impact = impactOverEngine(in: frames, window: window, after: previous[.impact], rate: rate,
                                         masked: background >= 0.50 || blast.competing >= 0.42) {
            add(impact)
        }
        // Recover a masked, isolated onset only. The previous classification
        // overlaps this window and may already own the same rise.
        if blast.candidate, background < 0.70 || blast.paired,
           !detections.contains(where: { $0.event.kind == .blast }),
           !matches.contains(where: { $0.kind == .crack }),
           let quiet = compactBlast(in: frames, window: window, cues: blast,
                                    previous: previous[.blast], other: detections + previous.values, rate: rate) {
            add(quiet)
        }
        return detections.sorted { $0.event.sourceTime < $1.event.sourceTime }
    }

    private static func compactBlast(in frames: [Frame], window: Range<Double>, cues: BlastCues,
                                     previous: Detection?, other: [Detection], rate: Double) -> Detection? {
        let spacing = max(0.24, 0.20 * rate)
        let earliest = max(window.lowerBound, (previous?.frameTime ?? -.infinity) + spacing)
        var best: (Detection, Double)?
        for i in frames.indices {
            let peak = frames[i]
            guard peak.time >= earliest, peak.time < window.upperBound,
                  peak.edge >= 1.32, peak.level >= max(0.024, peak.levelBed * 1.24),
                  !other.contains(where: {
                      let distance = peak.time - $0.frameTime
                      return distance >= -spacing && distance <= spacing + $0.event.lastCrackOffset
                  }) else { continue }
            // A sharp onset followed by 25+ ms of low-frequency body, not
            // a single click. Under one ambiguous label require discrete LFE.
            let body = frames[i...].prefix(18)
            let lfe = body.contains { frame in
                guard let s = frame.spatial else { return false }
                return s.lfe >= max(0.019, s.lfeBed * 2.0)
            }
            guard cues.paired || lfe else { continue }
            let floor = peak.effectsBassBed
            let low = body.map(\.effectsBass)
            guard let crest = low.max(), crest >= max(0.016, floor * 1.78),
                  low.count(where: { $0 >= max(0.012, floor * 1.32) }) >= 5 else { continue }
            let energy = low.reduce(0.0) { $0 + max(0, $1 - floor) } / Double(low.count)
            guard energy > (best?.1 ?? 0.004) else { continue }
            let start = startOfRise(in: frames, peak: i, onset: .impact, earliest: earliest)
            let first = frames[start]
            guard !dialogueDominates(frames, at: first.time),
                  !other.contains(where: {
                      let distance = first.time - $0.frameTime
                      return distance >= -spacing && distance <= spacing + $0.event.lastCrackOffset
                  }) else { continue }
            let force = Float(min(0.58, 0.29 + 0.75 * energy.squareRoot()))
            let event = PlaybackHapticEvent(sourceTime: first.sourceTime, kind: .blast,
                intensity: force, shape: explosionShape(in: frames, from: start, peak: i),
                pan: peak.pan(for: .bassRise), isCompactBlast: true)
            best = (Detection(event: event, frameTime: first.time), energy)
        }
        return best?.0
    }

    private static func impactOverEngine(in frames: [AudioEnvelope.Frame], window: Range<Double>,
                                         after previous: Detection?, rate: Double, masked: Bool) -> Detection? {
        let earliest = max(window.lowerBound, previous.map {
            $0.frameTime + PlaybackHapticTimeline.repeatSpacing(for: .impact) * rate
        } ?? -.infinity)
        let candidates = frames.indices.filter {
            let frame = frames[$0]
            guard frame.time >= earliest, frame.time < window.upperBound, frame.isEngineImpactCandidate else { return false }
            if masked, let s = frame.spatial {
                // A loud kick in the score is often the largest bass rise in
                // the mix. Require a second, independent physical cue.
                return s.lfe >= max(0.060, s.lfeBed * 2.2)
                    || (frame.treble > max(0.04, frame.trebleBed * 2.1) && frame.edge > 2.35)
            }
            return true
        }
        guard let peak = candidates.max(by: { frames[$0].effectsBass < frames[$1].effectsBass }) else { return nil }
        let start = startOfRise(in: frames, peak: peak, onset: .impact, earliest: earliest)
        guard let shape = heavyImpactShape(in: frames, start: start, peak: peak) else { return nil }
        let crest = frames[peak]
        let force = crest.spatial != nil ? LowImpact.force(crest)
            : intensity(energy: crest.effectsBass * 4.2, contrast: crest.level / crest.levelBed)
        let event = PlaybackHapticEvent(sourceTime: frames[start].sourceTime, kind: .impact,
                                       intensity: force, shape: shape, pan: crest.pan(for: .bassRise))
        return Detection(event: event, frameTime: frames[start].time)
    }

    private static func minimumProminence(for match: SoundMatch, background: Double) -> Double {
        // A recent music or speech window raises the bar for ambiguous sounds.
        guard background >= 0.55, match.confidence < 0.80, match.confidence < background + 0.08 else { return 0 }
        return (match.kind.priority == 2 ? 1.8 : 2.4) + (background - 0.55) * 1.5
    }

    private static func intensity(energy: Double, contrast: Double) -> Float {
        let energy = min(1, (energy / 0.85).squareRoot())
        let contrast = min(1, max(0, (contrast - 1) / 7))
        return Float(0.23 + energy * 0.46 + contrast * 0.22)
    }

    struct CrackAttack {
        let start: Int
        var peak: Int
        var intensity: Float
    }

    private static func confirmCracks(in frames: [AudioEnvelope.Frame], window: Range<Double>,
                                      after previous: Detection?, rate: Double, prominence: Double,
                                      fast: Bool = false) -> [Detection] {
        var attacks: [CrackAttack] = []
        // Scan the overlap as well, so an earlier crest can rule out a second hit on its tail.
        for index in frames.indices where window.contains(frames[index].time) {
            let frame = frames[index]
            let previousTreble = index > 0 ? frames[index - 1].treble : frame.trebleBed
            let bright = frame.treble >= max(0.016, frame.level * 0.18, frame.trebleBed * 1.32,
                                             previousTreble * 1.48, frame.trebleBed * prominence)
            let sharp = frame.evidence(for: .sharpImpact) != nil && frame.level >= frame.levelBed * prominence
            guard bright || sharp else { continue }
            if fast {
                guard frame.treble >= max(0.012, frame.trebleBed * 1.45),
                      (bright && frame.edge > 1.16) || (sharp && frame.edge > 1.65),
                      !dialogueDominates(frames, at: frame.time) else { continue }
            }

            let band = frame.band(for: sharp ? .sharpImpact : .trebleImpact)
            let force = intensity(energy: max(2.8 * (sharp ? frame.level : 0), 4.2 * frame.treble),
                                  contrast: band.level / band.bed)
            let start = startOfRise(in: frames, peak: index, onset: bright ? .trebleImpact : .sharpImpact,
                                    earliest: max(window.lowerBound, frame.time - 0.02), fraction: 0.5)
            if let last = attacks.last {
                let crest = frames[last.peak]
                let valley = index - last.peak > 1 && frames[(last.peak + 1)..<index].contains { sample in
                    sample.treble < min(crest.treble, frame.treble) * 0.70
                        || sample.level < min(crest.level, frame.level) * 0.70
                }
                if !valley || frames[start].time - frames[last.start].time < 0.024 {
                    if force > last.intensity {
                        attacks[attacks.count - 1].peak = index
                        attacks[attacks.count - 1].intensity = force
                    }
                    continue
                }
            }
            attacks.append(CrackAttack(start: start, peak: index, intensity: force))
        }

        return groupCracks(attacks, in: frames, after: previous, rate: rate)
    }

    static func groupCracks(_ attacks: [CrackAttack], in frames: [Frame],
                            after previous: Detection?, rate: Double) -> [Detection] {
        let speed = max(0.5, rate)
        let minGap = minimumCrackGap * speed
        let maxGap = maximumCrackRunGap * speed
        let maxSpan = (PlaybackHapticEvent.maximumPatternDuration - PlaybackHapticEvent.crackRelease) * speed
        var latestTime = previous.map { detection in
            detection.event.sourceTime + (detection.event.kind == .crack
                ? detection.event.lastCrackOffset + minGap
                : PlaybackHapticTimeline.minimumSpacing * speed)
        } ?? -.infinity

        var detections: [Detection] = []
        var run: [CrackAttack] = []
        for attack in attacks {
            let time = frames[attack.start].sourceTime
            guard time + 0.000_001 >= latestTime else { continue }
            if let first = run.first, let last = run.last,
               run.count >= 9 || time - frames[last.start].sourceTime > maxGap || time - frames[first.start].sourceTime > maxSpan {
                detections.append(crackDetection(in: frames, run: run))
                run.removeAll(keepingCapacity: true)
            }
            run.append(attack)
            latestTime = time + minGap
        }
        if !run.isEmpty { detections.append(crackDetection(in: frames, run: run)) }
        return detections
    }

    private static func crackDetection(in frames: [AudioEnvelope.Frame], run: [CrackAttack]) -> Detection {
        let first = frames[run[0].start]
        let strongest = run.map(\.intensity).max() ?? 1
        let strikes = run.map { attack in
            PlaybackHapticEvent.Shape.Strike(offset: frames[attack.start].sourceTime - first.sourceTime,
                                             level: attack.intensity / strongest,
                                             sharpness: FireScene.sharpness(frames, at: attack.peak))
        }
        let event = PlaybackHapticEvent(sourceTime: first.sourceTime, kind: .crack,
                                       intensity: strongest, shape: .strikes(strikes),
                                       pan: frames[run[0].peak].pan(for: .trebleImpact))
        return Detection(event: event, frameTime: first.time)
    }

    private static func startOfRise(in frames: [AudioEnvelope.Frame], peak: Int, onset: PlaybackHapticOnset,
                                    earliest: Double, fraction: Double = 0.18) -> Int {
        // Walk back along the same rise. A quiet frame or a new playback run ends the search.
        let peakFrame = frames[peak]
        let limit = max(earliest, peakFrame.time - (onset.hasDistinctStrikes ? 0.12 : 0.18))
        let minimum = peakFrame.band(for: onset).level * fraction
        var index = peak
        while index > 0 {
            let previous = frames[index - 1]
            let spacing = frames[index].sourceTime - previous.sourceTime
            guard previous.time >= limit, spacing > 0, spacing <= 0.025 else { break }
            let band = previous.band(for: onset)
            guard band.level >= max(minimum, band.bed * 1.25) else { break }
            index -= 1
        }
        return index
    }

    private static func heavyImpactShape(in frames: [AudioEnvelope.Frame], start: Int,
                                         peak: Int) -> PlaybackHapticEvent.Shape? {
        guard case .explosion(let duration, let levels, _) = explosionShape(in: frames, from: start, peak: peak),
              duration > 0.115 else { return nil }
        return .explosion(duration: duration, levels: levels, attackSharpness: 0.76)
    }

    private static func explosionShape(in frames: [AudioEnvelope.Frame], from start: Int,
                                       peak: Int) -> PlaybackHapticEvent.Shape {
        func energy(_ frame: AudioEnvelope.Frame) -> Double { max(frame.level, frame.effectsBass * 1.6) }
        let initial = frames[start]
        let crest = frames[peak]
        let reference = energy(crest)
        let floor = min(reference * 0.7, max(initial.levelBed, initial.effectsBassBed * 1.6) * 1.2)
        let audible = max(floor, reference * 0.14)
        var end = peak
        for index in (peak + 1)..<frames.count {
            let frame = frames[index]
            guard frame.time <= initial.time + 0.4, frame.time - frames[end].time < 0.04 else { break }
            if energy(frame) >= audible { end = index }
        }
        let duration = min(PlaybackHapticEvent.maximumPatternDuration, max(0.065, frames[end].time - initial.time + 0.025))
        var levels: [Float] = (0..<4).map { point in
            let offset = duration * Double(point) / 4
            let time = initial.time + offset
            guard time <= frames[end].time,
                  let index = frames[start...end].lastIndex(where: { $0.time <= time }) else { return 0 }
            return Float(min(1, max(0, (energy(frames[index]) - floor) / max(0.001, reference - floor))))
        }
        levels.append(0)
        let sharpness = Float(min(0.68, 0.33 + 0.5 * crest.treble / max(0.023, crest.level)))
        return .explosion(duration: duration, levels: levels, attackSharpness: sharpness)
    }

    private static func strikeShape(in frames: [AudioEnvelope.Frame], start: Int, anchor: Int, peak: Int,
                                    candidates: [Int], onset: PlaybackHapticOnset) -> PlaybackHapticEvent.Shape? {
        let time = frames[start].sourceTime
        let reference = max(0.001, frames[peak].band(for: onset).level)
        var strikes = [PlaybackHapticEvent.Shape.Strike(offset: 0,
            level: Float(min(1, max(0.42, frames[anchor].band(for: onset).level / reference))))]
        var lastTime = time
        for index in candidates where index > anchor {
            let frame = frames[index]
            if frame.sourceTime - time > 0.32 || strikes.count == 4 { break }
            let level = frame.band(for: onset).level / reference
            guard frame.sourceTime - lastTime >= 0.055, level >= 0.32 else { continue }
            let onsetIndex = startOfRise(in: frames, peak: index, onset: onset, earliest: frames[start].time)
            let strikeTime = frames[onsetIndex].sourceTime
            guard strikeTime - lastTime >= 0.05 else { continue }
            strikes.append(.init(offset: strikeTime - time, level: Float(min(1, level))))
            lastTime = strikeTime
        }
        return strikes.count > 1 ? .strikes(strikes) : nil
    }

    private final class ResultObserver: NSObject, SNResultsObserving, Sendable {
        private struct Results {
            var predictions: [Prediction] = []
            var error: (any Error)?
        }

        private let labels: [String: PlaybackHapticEvent.Kind]
        private let tracing: Bool
        private let results = Mutex(Results())

        init(knownClassifications: [String], tracing: Bool) {
            self.tracing = tracing
            labels = supportedLabels(in: knownClassifications)
        }

        func request(_ request: any SNRequest, didProduce result: any SNResult) {
            guard let result = result as? SNClassificationResult else { return }
            let start = result.timeRange.start.seconds
            let end = result.timeRange.end.seconds
            guard start.isFinite, end.isFinite, end > start else { return }

            let window = classifyWindow(result.classifications.lazy.map { ($0.identifier, $0.confidence) },
                                        labels: labels)
            let speech = result.classifications.first { $0.identifier == "speech" }?.confidence ?? 0
            let music = result.classifications.first { $0.identifier == "music" }?.confidence ?? 0
            var count = 8
            #if DEBUG
            if tracing && PlaybackHapticAnalysis.featureTrace {
                count = max(count, result.classifications.prefix(64).prefix { $0.confidence >= 0.02 }.count)
            }
            #endif
            let top = tracing ? result.classifications.prefix(count).map {
                $0.identifier + ":" + decimal($0.confidence)
            }.joined(separator: ",") : nil
            results.withLock {
                $0.predictions.append(Prediction(matches: window.matches, range: start..<end,
                                                 backgroundConfidence: window.backgroundConfidence,
                                                 engineConfidence: window.engineConfidence, motor: window.motor,
                                                 blast: window.blast, music: music,
                                                 speech: speech, top: top))
                if $0.predictions.count > 4 { $0.predictions.removeFirst() }
            }
        }

        func request(_ request: any SNRequest, didFailWithError error: any Error) {
            results.withLock { $0.error = error }
        }

        func takeResults() throws -> [Prediction] {
            try results.withLock {
                if let error = $0.error { throw error }
                defer { $0.predictions.removeAll(keepingCapacity: true) }
                return $0.predictions
            }
        }
    }

    static func hasDirectionalStereoSignal(_ frames: [Frame], in window: Range<Double>) -> Bool {
        var duration = 0.0
        for frame in frames where window.contains(frame.time) {
            guard let spatial = frame.spatial else { continue }
            // Require at least 15 ms of audible difference with a measurable
            // imbalance. A phase-inverted copy has width but no direction.
            if (frame.bass >= 0.012 && abs(spatial.bassPan ?? 0) >= 0.18)
                || (frame.treble >= 0.010 && abs(spatial.treblePan ?? 0) >= 0.22) {
                duration += AudioEnvelope.frameDuration
                if duration >= 0.015 { return true }
            }
        }
        return false
    }

    struct ChannelGroups {
        private(set) var left: [Int] = []
        private(set) var right: [Int] = []
        private(set) var centre: [Int] = []
        private(set) var lfe: [Int] = []
        private(set) var main: [Int] = []
        private(set) var surroundLeft: [Int] = []
        private(set) var surroundRight: [Int] = []
        private(set) var frontLeft: [Int] = []
        private(set) var frontRight: [Int] = []
        private var hasCentre = false
        private var tapWeights: [Float] = []
        var hasSeparateEffects: Bool { hasCentre && !frontLeft.isEmpty && !frontRight.isEmpty }
        private(set) var hasStereoDifference = false

        init() {}

        init(format: AVAudioFormat, matchTapDownmix: Bool = false) {
            let count = Int(format.channelCount)
            let labels = Self.labels(in: format.channelLayout)
            if count == 2, labels.count != count {
                frontLeft = [0]
                frontRight = [1]
                left = [0]
                right = [1]
                main = [0, 1]
                hasStereoDifference = !matchTapDownmix
                return
            }
            for index in 0..<count {
                switch labels.indices.contains(index) ? labels[index] : kAudioChannelLabel_Unknown {
                case kAudioChannelLabel_LeftSurround, kAudioChannelLabel_LeftSurroundDirect,
                     kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_LeftSideSurround:
                    surroundLeft.append(index)
                    left.append(index)
                case kAudioChannelLabel_RightSurround, kAudioChannelLabel_RightSurroundDirect,
                     kAudioChannelLabel_RearSurroundRight, kAudioChannelLabel_RightSideSurround:
                    surroundRight.append(index)
                    right.append(index)
                case kAudioChannelLabel_Left, kAudioChannelLabel_LeftCenter, kAudioChannelLabel_LeftWide:
                    frontLeft.append(index)
                    left.append(index)
                case kAudioChannelLabel_Right, kAudioChannelLabel_RightCenter, kAudioChannelLabel_RightWide:
                    frontRight.append(index)
                    right.append(index)
                case kAudioChannelLabel_Center:
                    hasCentre = true
                    centre.append(index)
                case kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LFE2: lfe.append(index)
                default: centre.append(index)
                }
            }
            main = (left + right + centre).sorted()
            hasStereoDifference = count == 2 && !matchTapDownmix && frontLeft.count == 1 && frontRight.count == 1
            // The Float32 loopback tap's mono reference is a weighted sum.
            // Averaging five channels instead loses ~12 dB on our 5.1 clips.
            // Only match layouts delivered by the discrete decoder. Keep the
            // AVPlayer path and unknown layouts at their original gain.
            if matchTapDownmix, frontLeft.count == 1, frontRight.count == 1,
               count == 2 || ([6, 8].contains(count) && hasSeparateEffects && centre.count == 1
                               && lfe.count == 1 && surroundLeft.count == surroundRight.count
                               && main.count == count - 1) {
                tapWeights = Array(repeating: 0.5, count: count)
                for c in frontLeft + frontRight { tapWeights[c] = Float(0.5).squareRoot() }
                for c in centre { tapWeights[c] = 1 }
                for c in lfe { tapWeights[c] = 0 }
            }
        }

        private static func labels(in layout: AVAudioChannelLayout?) -> [AudioChannelLabel] {
            guard let layout else { return [] }
            func descriptions(_ pointer: UnsafePointer<AudioChannelLayout>) -> [AudioChannelLabel] {
                let count = Int(pointer.pointee.mNumberChannelDescriptions)
                guard (1...8).contains(count),
                      let offset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)
                else { return [] }
                let first = UnsafeRawPointer(pointer).advanced(by: offset).assumingMemoryBound(to: AudioChannelDescription.self)
                return (0..<count).map { first[$0].mChannelLabel }
            }
            if layout.layoutTag == kAudioChannelLayoutTag_UseChannelDescriptions { return descriptions(layout.layout) }
            let isBitmap = layout.layoutTag == kAudioChannelLayoutTag_UseChannelBitmap
            let property = isBitmap ? kAudioFormatProperty_ChannelLayoutForBitmap : kAudioFormatProperty_ChannelLayoutForTag
            var value = isBitmap ? layout.layout.pointee.mChannelBitmap.rawValue : layout.layoutTag
            let specifierSize = UInt32(MemoryLayout.size(ofValue: value))
            var size: UInt32 = 0
            guard AudioFormatGetPropertyInfo(property, specifierSize, &value, &size) == noErr, size > 0 else { return [] }
            let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioChannelLayout>.alignment)
            defer { raw.deallocate() }
            guard AudioFormatGetProperty(property, specifierSize, &value, &size, raw) == noErr else { return [] }
            return descriptions(raw.assumingMemoryBound(to: AudioChannelLayout.self))
        }

        func mono(_ pcm: AVAudioPCMBuffer, samples: UnsafePointer<UnsafeMutablePointer<Float>>,
                  effectsOnly: Bool = false) throws -> AVAudioPCMBuffer {
            guard pcm.format.channelCount > 1 else { return pcm }
            guard let format = AVAudioFormat(standardFormatWithSampleRate: pcm.format.sampleRate, channels: 1),
                  let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: pcm.frameLength),
                  let output = mono.floatChannelData?[0] else { throw CocoaError(.coderInvalidValue) }
            mono.frameLength = pcm.frameLength
            if effectsOnly && hasStereoDifference {
                // Keep common speech, music and in-phase bass on the primary
                // (L+R)/2 path. Only the auxiliary classifier gets (L-R)/2.
                // Both use the unmodified L/R channels for pan. No synthetic LFE.
                let frames = vDSP_Length(pcm.frameLength)
                var half: Float = 0.5
                vDSP_vsub(samples[frontRight[0]], 1, samples[frontLeft[0]], 1, output, 1, frames)
                vDSP_vsmul(output, 1, &half, output, 1, frames)
                return mono
            }
            let inputs = effectsOnly && hasSeparateEffects ? left + right : (main.isEmpty ? [0] : main)
            if !tapWeights.isEmpty {
                // Removing dialogue must not renormalize the other channels.
                // LFE is measured separately in the spatial envelope.
                let frames = vDSP_Length(pcm.frameLength)
                vDSP_vclr(output, 1, frames)
                for channel in inputs {
                    var weight = tapWeights[channel]
                    vDSP_vsma(samples[channel], 1, &weight, output, 1, output, 1, frames)
                }
                return mono
            }
            let scale = 1 / Float(inputs.count)
            for index in 0..<Int(pcm.frameLength) {
                var sample: Float = 0
                for channel in inputs { sample += samples[channel][index] }
                output[index] = sample * scale
            }
            return mono
        }
    }

    /// Full-band RMS, bass and treble energy at 5 ms resolution.
    struct AudioEnvelope {
        static let frameDuration = 0.005

        struct Spatial {
            let pan: Float?
            let bassPan: Float?
            let treblePan: Float?
            let lfe: Double
            let lfeBed: Double
            var front: Double = 0
            var surround: Double = 0
            var centre: Double = 0
            var frontHigh: Double = 0
            var surroundHigh: Double = 0
            var frontBass: Double = 0
            var surroundBass: Double = 0
            var sidePeak: Double = 0
            var sideHigh: Double = 0

            var depth: Double? {
                guard front + surround >= 0.02 else { return nil }
                return (front - surround) / (front + surround)
            }
        }

        struct Frame {
            let time: Double
            let sourceTime: Double
            let level: Double
            let bass: Double
            let treble: Double
            let levelBed: Double
            let bassBed: Double
            let trebleBed: Double
            let edge: Double
            var spatial: Spatial?

            var effectsBass: Double { max(bass, 0.73 * (spatial?.lfe ?? 0)) }
            var effectsBassBed: Double { max(bassBed, 0.73 * (spatial?.lfeBed ?? 0)) }

            var isEngineImpactCandidate: Bool {
                level >= 0.105 && level >= 1.65 * levelBed &&
                    effectsBass >= max(0.048, 2 * effectsBassBed) && edge >= 1.6
            }

            var isCurbCandidate: Bool {
                edge > 1.46 && level > max(0.043, levelBed * 1.33) &&
                    bass > max(0.013, bassBed * 1.26) && treble < level * 0.55
            }

            func pan(for onset: PlaybackHapticOnset) -> Float? {
                switch onset {
                case .bassRise, .cadence: spatial?.bassPan
                case .sharpImpact, .trebleImpact, .trebleRise: spatial?.treblePan
                case .impact, .swell: spatial?.pan
                }
            }

            private var levelRise: Double { level / levelBed }
            private var bassRise: Double { effectsBass / effectsBassBed }
            private var trebleRise: Double { treble / trebleBed }

            func band(for onset: PlaybackHapticOnset) -> (level: Double, bed: Double) {
                switch onset {
                case .impact, .sharpImpact, .swell: (level, levelBed)
                case .trebleImpact, .trebleRise: (treble, trebleBed)
                case .bassRise, .cadence: (effectsBass, effectsBassBed)
                }
            }

            func evidence(for onset: PlaybackHapticOnset) -> (score: Double, level: Double)? {
                let impulse = level >= 0.023 && levelRise >= 1.65 && edge >= 1.24
                switch onset {
                case .impact, .sharpImpact:
                    guard impulse, onset != .sharpImpact || edge >= 1.38 else { return nil }
                    return (level * min(4, levelRise) * min(2, edge), level * 2.8)
                case .trebleImpact:
                    guard impulse, treble >= max(0.010, 0.27 * level), trebleRise >= 1.8 else { return nil }
                    return (treble * min(4, trebleRise) * min(2, edge), treble * 3.5)
                case .trebleRise:
                    guard treble >= max(0.014, 0.22 * level), trebleRise >= 1.7 else { return nil }
                    return (treble * min(4, trebleRise), treble * 3.5)
                case .bassRise:
                    guard level >= 0.015, effectsBass >= max(0.012, 0.2 * level), bassRise >= 1.65 else { return nil }
                    return (effectsBass * min(4, bassRise), effectsBass * 5)
                case .swell:
                    guard level >= 0.024, levelRise >= 1.65, max(bassRise, trebleRise) >= 1.5 else { return nil }
                    return (level * min(4, levelRise), level * 3)
                case .cadence:
                    guard level >= 0.019, levelRise >= 1.45, edge >= 1.16,
                          bass >= max(0.006, 0.21 * level), bassRise >= 1.45 else { return nil }
                    return (bass * min(4, bassRise) * min(2, edge), bass * 4)
                }
            }
        }

        private static let decimation = 3
        private static let samplesPerFrame = PlaybackHapticAnalysis.sampleRate / 200
        private(set) var frames: [Frame] = []
        private var samplesSeen = 0
        private var power = 0.0
        private var bassPower = 0.0
        private var treblePower = 0.0
        private var low = 0.0
        private var sub = 0.0
        private var belowTreble = 0.0
        private var frameSourceTime = 0.0
        private var levelBed = 0.012
        private var bassBed = 0.006
        private var trebleBed = 0.005
        private var previousLevel = 0.012
        private var earlierLevel = 0.012
        private var left = Side()
        private var right = Side()
        private var surroundLeft = Side()
        private var surroundRight = Side()
        private var centrePower = 0.0
        private var lfePower = 0.0
        private var lfeBed = 0.006
        private(set) var pitch = EnginePitchHistory()

        private struct Side {
            var energy = 0.0
            var bass = 0.0
            var treble = 0.0
            var low = 0.0
            var belowTreble = 0.0

            mutating func add(_ sample: Double) {
                low += 0.035 * (sample - low)
                belowTreble += 0.32 * (sample - belowTreble)
                let high = sample - belowTreble
                energy += sample * sample
                bass += low * low
                treble += high * high
            }

            mutating func clear() {
                energy = 0
                bass = 0
                treble = 0
            }
        }

        mutating func append(samples: UnsafeBufferPointer<Float>, sourceTime: Double,
                             spatialSamples: UnsafePointer<UnsafeMutablePointer<Float>>? = nil,
                             channels: ChannelGroups = ChannelGroups()) {
            let decimation = Self.decimation
            let samplesPerFrame = Self.samplesPerFrame
            let sampleRate = Double(PlaybackHapticAnalysis.sampleRate)
            let hasSpatial = !channels.left.isEmpty && !channels.right.isEmpty
            func group(_ indices: [Int], at index: Int, in samples: UnsafePointer<UnsafeMutablePointer<Float>>) -> Double {
                guard !indices.isEmpty else { return 0 }
                var total = 0.0
                for channel in indices {
                    let value = samples[channel][index]
                    if value.isFinite { total += Double(value) }
                }
                return total / Double(indices.count).squareRoot()
            }
            for index in stride(from: (decimation - samplesSeen % decimation) % decimation,
                                to: samples.count, by: decimation) {
                let value = samples[index]
                let sample = value.isFinite ? Double(value) : 0
                low += 0.05 * (sample - low)
                sub += 0.012 * (sample - sub)
                belowTreble += 0.32 * (sample - belowTreble)
                let bass = low - sub
                let treble = sample - belowTreble
                power += sample * sample
                bassPower += bass * bass
                treblePower += treble * treble
                if let spatialSamples, hasSpatial {
                    left.add(group(channels.frontLeft, at: index, in: spatialSamples))
                    right.add(group(channels.frontRight, at: index, in: spatialSamples))
                    if !channels.surroundLeft.isEmpty { surroundLeft.add(group(channels.surroundLeft, at: index, in: spatialSamples)) }
                    if !channels.surroundRight.isEmpty { surroundRight.add(group(channels.surroundRight, at: index, in: spatialSamples)) }
                    let centre = group(channels.centre, at: index, in: spatialSamples)
                    let lfe = group(channels.lfe, at: index, in: spatialSamples)
                    centrePower += centre * centre
                    lfePower += lfe * lfe
                }

                let position = samplesSeen + index
                if position % EnginePitchHistory.stride == 0 { pitch.append(Float(belowTreble - sub)) }
                // Sound Analysis uses a contiguous frame count. Preserve the tap's original
                // timestamp separately so small differences at PCM buffer boundaries do not drift.
                if position % samplesPerFrame == 0 { frameSourceTime = sourceTime + Double(index) / sampleRate }
                guard position % samplesPerFrame == samplesPerFrame - decimation else { continue }
                let count = Double(samplesPerFrame / decimation)
                let level = (power / count).squareRoot()
                let lowBand = (bassPower / count).squareRoot()
                let highBand = (treblePower / count).squareRoot()
                let lfe = (lfePower / count).squareRoot()
                func pan(_ left: Double, _ right: Double, centre: Double) -> Float? {
                    let total = left + right + centre
                    guard total / count >= 0.000_1 else { return nil }
                    return Float((right - left) / total)
                }
                let spatial = hasSpatial ? Spatial(
                    pan: pan(left.energy + surroundLeft.energy, right.energy + surroundRight.energy, centre: centrePower),
                    bassPan: pan(left.bass + surroundLeft.bass, right.bass + surroundRight.bass, centre: centrePower * 0.22),
                    treblePan: pan(left.treble + surroundLeft.treble, right.treble + surroundRight.treble, centre: centrePower * 0.22),
                    lfe: lfe, lfeBed: max(0.006, lfeBed),
                    front: ((left.energy + right.energy) / count).squareRoot(),
                    surround: ((surroundLeft.energy + surroundRight.energy) / count).squareRoot(),
                    centre: (centrePower / count).squareRoot(),
                    frontHigh: ((left.treble + right.treble) / count).squareRoot(),
                    surroundHigh: ((surroundLeft.treble + surroundRight.treble) / count).squareRoot(),
                    frontBass: ((left.bass + right.bass) / count).squareRoot(),
                    surroundBass: ((surroundLeft.bass + surroundRight.bass) / count).squareRoot(),
                    sidePeak: (max(left.energy, right.energy, surroundLeft.energy, surroundRight.energy) / count).squareRoot(),
                    sideHigh: (max(left.treble, right.treble, surroundLeft.treble, surroundRight.treble) / count).squareRoot()
                ) : nil
                frames.append(Frame(
                    time: Double(position - samplesPerFrame + decimation) / sampleRate, sourceTime: frameSourceTime,
                    level: level, bass: lowBand, treble: highBand, levelBed: max(0.012, levelBed),
                    bassBed: max(0.006, bassBed), trebleBed: max(0.005, trebleBed),
                    edge: level / max(0.012, min(previousLevel, earlierLevel)), spatial: spatial
                ))
                levelBed += 0.051 * (level - levelBed)
                bassBed += 0.031 * (lowBand - bassBed)
                trebleBed += 0.041 * (highBand - trebleBed)
                lfeBed += 0.031 * (lfe - lfeBed)
                earlierLevel = previousLevel
                previousLevel = level
                power = 0
                bassPower = 0
                treblePower = 0
                left.clear()
                right.clear()
                surroundLeft.clear()
                surroundRight.clear()
                centrePower = 0
                lfePower = 0
            }
            samplesSeen += samples.count
            let excess = frames.count - 700
            if excess > 0 { frames.removeFirst(excess) }
        }
    }
}
