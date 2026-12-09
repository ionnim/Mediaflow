import AVFAudio
import CoreMedia
import SoundAnalysis
import Synchronization

nonisolated enum PlaybackHapticOnset {
    case impact, sharpImpact, trebleImpact, trebleRise, bassRise, swell, cadence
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

    var onset: PlaybackHapticOnset {
        switch self {
        case .knock, .hammer, .choppingWood, .drawer, .dogBark, .engineKnocking: .impact
        case .firecracker, .fireworks: .sharpImpact
        case .glassClink, .keysJangling, .splash: .trebleImpact
        case .slidingDoor, .chainsaw, .drill: .trebleRise
        case .thunder, .truck, .engineIdling, .motorboat, .subway: .bassRise
        case .crushing, .whoosh, .carHorn, .trainHorn, .siren, .policeSiren, .doorBell, .phoneRing: .swell
        case .walking, .running, .hooves: .cadence
        }
    }

    var repeatInterval: Double {
        switch self {
        case .walking, .running, .hooves: 0.80
        case .thunder, .slidingDoor, .chainsaw, .drill, .truck, .engineIdling, .motorboat, .subway,
             .siren, .policeSiren: 1.15
        default: 0
        }
    }
}

nonisolated struct PlaybackHapticEvent: Equatable, Sendable {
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
    }

    let sourceTime: Double
    let kind: Kind
    let intensity: Float
}

/// A session-local Sound Analysis request and a short PCM envelope on the same frame axis.
/// Owned by one background consumer. Only the observer mailbox is shared with the framework.
nonisolated final class PlaybackHapticAnalysis {
    static let sampleRate = 48_000
    private let request: SNClassifySoundRequest
    private var analyzer: SNAudioStreamAnalyzer?
    private var observer: ResultObserver?
    private var nextFrame: AVAudioFramePosition = 0
    private var envelope = AudioEnvelope()
    private var lastEventTime = -Double.infinity
    private var lastSoundTimes: [PlaybackHapticSound: Double] = [:]

    init() throws {
        request = try SNClassifySoundRequest(classifierIdentifier: .version1)
        request.windowDuration = CMTime(value: Int64(Self.sampleRate), timescale: Int32(Self.sampleRate))
        request.overlapFactor = 0.5
    }

    func reset() {
        analyzer?.removeAllRequests()
        analyzer = nil
        observer = nil
        envelope = AudioEnvelope()
        lastEventTime = -.infinity
        lastSoundTimes.removeAll(keepingCapacity: true)
        nextFrame = 0
    }

    func consume(_ pcm: AVAudioPCMBuffer, sourceTime: Double) throws -> [PlaybackHapticEvent] {
        guard sourceTime.isFinite, pcm.format.sampleRate == Double(Self.sampleRate),
              pcm.format.channelCount == 1, let samples = pcm.floatChannelData?[0],
              pcm.frameLength > 0 else { return [] }

        if analyzer == nil {
            let analyzer = SNAudioStreamAnalyzer(format: pcm.format)
            let observer = ResultObserver(knownClassifications: request.knownClassifications)
            try analyzer.add(request, withObserver: observer)
            self.analyzer = analyzer
            self.observer = observer
        }

        // The tap guarantees contiguous timestamps within a run. Re-anchor on a discontinuity
        // so the classifier's frame positions stay monotonic even after a backward seek.
        envelope.append(samples: UnsafeBufferPointer(start: samples, count: Int(pcm.frameLength)),
                        sourceTime: sourceTime)
        analyzer?.analyze(pcm, atAudioFramePosition: nextFrame)
        nextFrame += Int64(pcm.frameLength)
        return try observer?.takeResults().compactMap(event(for:)) ?? []
    }

    private func event(for prediction: Prediction) -> PlaybackHapticEvent? {
        let frames = envelope.frames.filter { frame in
            prediction.range.contains(frame.time) && frame.time >= lastEventTime + 0.34
        }
        guard let selected = Self.confirmEvent(matches: prediction.matches, frames: frames,
                                               lastSoundTimes: lastSoundTimes) else { return nil }
        lastEventTime = selected.frameTime
        if case .sound(let sound) = selected.event.kind {
            lastSoundTimes[sound] = selected.frameTime
        }
        return selected.event
    }

    private struct Prediction: Sendable {
        let matches: [SoundMatch]
        let range: Range<Double>
    }

    struct SoundMatch: Equatable, Sendable {
        let kind: PlaybackHapticEvent.Kind
        let confidence: Double
    }

    private static let labels: [String: PlaybackHapticEvent.Kind] = {
        var labels: [String: PlaybackHapticEvent.Kind] = [
            "gunshot_gunfire": .crack, "thump_thud": .impact, "slap_smack": .impact,
            "glass_breaking": .shatter, "wood_cracking": .impact, "door_slam": .impact,
            "artillery_fire": .blast, "boom": .blast,
            "vehicle_skidding": .skid, "car_passing_by": .vehicle, "race_car": .vehicle,
            "engine_accelerating_revving": .engine, "engine_starting": .engine,
            "motorcycle": .vehicle, "helicopter": .vehicle, "airplane": .vehicle,
            "aircraft": .vehicle, "train": .vehicle, "train_wheels_squealing": .skid
        ]
        for sound in PlaybackHapticSound.allCases { labels[sound.rawValue] = .sound(sound) }
        return labels
    }()
    private static let background: Set<String> = [
        "speech", "chatter", "music", "singing", "rapping", "percussion", "drum", "clapping"
    ]

    static func supportedLabels(in knownClassifications: [String]) -> [String: PlaybackHapticEvent.Kind] {
        let known = Set(knownClassifications)
        return labels.filter { known.contains($0.key) }
    }

    static func rankedMatches(
        _ classifications: some Sequence<(identifier: String, confidence: Double)>,
        labels: [String: PlaybackHapticEvent.Kind]
    ) -> [SoundMatch] {
        var best: [PlaybackHapticEvent.Kind: Double] = [:]
        var backgroundConfidence = 0.0
        for (identifier, confidence) in classifications {
            if background.contains(identifier) { backgroundConfidence = max(backgroundConfidence, confidence) }
            if let kind = labels[identifier] { best[kind] = max(best[kind, default: 0], confidence) }
        }
        return PlaybackHapticEvent.Kind.allCases.compactMap { kind -> SoundMatch? in
            let (minimum, backgroundRatio): (Double, Double) = switch kind {
            case .impact, .blast, .vehicle: (0.46, 0.88)
            case .crack, .shatter, .engine, .skid: (0.52, 0.88)
            case .sound(let sound): (sound.onset == .cadence ? 0.66 : 0.60, 1.04)
            }
            guard let confidence = best[kind], confidence >= max(minimum, backgroundConfidence * backgroundRatio)
            else { return nil }
            return SoundMatch(kind: kind, confidence: confidence)
        }.sorted { $0.confidence > $1.confidence }
    }

    static func confirmEvent(matches: [SoundMatch], frames: [AudioEnvelope.Frame],
                             lastSoundTimes: [PlaybackHapticSound: Double] = [:])
        -> (event: PlaybackHapticEvent, frameTime: Double)? {
        // A model window can contain multiple labels. Use the strongest allowed one with a
        // matching onset, so a confident but steady sound cannot hide a shorter event.
        for match in matches {
            let onset = match.kind.onset
            let earliest: Double
            if case .sound(let sound) = match.kind, let previous = lastSoundTimes[sound] {
                earliest = previous + sound.repeatInterval
            } else {
                earliest = -.infinity
            }
            let candidates = frames.lazy.compactMap { frame -> (frame: AudioEnvelope.Frame, score: Double, level: Double)? in
                guard frame.time >= earliest, let evidence = frame.evidence(for: onset) else { return nil }
                return (frame, evidence.score, evidence.level)
            }
            guard let peak = candidates.max(by: { $0.score < $1.score }) else { continue }
            var start = peak.frame
            if onset == .cadence {
                // Confirm a second strike in the window and align with the earlier strike.
                let stride = 0.12...0.62
                if let earlier = candidates.last(where: { stride.contains(peak.frame.time - $0.frame.time) }) {
                    start = earlier.frame
                } else if !candidates.contains(where: { stride.contains($0.frame.time - peak.frame.time) }) {
                    continue
                }
            }
            let intensity = Float(min(0.9, max(0.42, 0.32 + peak.level * match.confidence)))
            let event = PlaybackHapticEvent(sourceTime: start.sourceTime, kind: match.kind, intensity: intensity)
            return (event, start.time)
        }
        return nil
    }

    private final class ResultObserver: NSObject, SNResultsObserving, Sendable {
        private struct Results {
            var predictions: [Prediction] = []
            var error: (any Error)?
        }

        private let labels: [String: PlaybackHapticEvent.Kind]
        private let results = Mutex(Results())

        init(knownClassifications: [String]) {
            labels = supportedLabels(in: knownClassifications)
        }

        func request(_ request: any SNRequest, didProduce result: any SNResult) {
            guard let result = result as? SNClassificationResult else { return }
            let start = result.timeRange.start.seconds
            let end = result.timeRange.end.seconds
            guard start.isFinite, end.isFinite, end > start else { return }

            let matches = rankedMatches(result.classifications.lazy.map { ($0.identifier, $0.confidence) },
                                        labels: labels)
            guard !matches.isEmpty else { return }
            results.withLock {
                $0.predictions.append(Prediction(matches: matches, range: start..<end))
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

    /// Full-band RMS, bass and treble energy at 10 ms resolution.
    struct AudioEnvelope {
        struct Frame {
            let time: Double
            let sourceTime: Double
            let level: Double
            let bass: Double
            let treble: Double
            let levelRise: Double
            let bassRise: Double
            let trebleRise: Double
            let edge: Double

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
                    guard bass >= max(0.012, 0.2 * level), bassRise >= 1.65 else { return nil }
                    return (bass * min(4, bassRise), bass * 5)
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
        private static let samplesPerFrame = PlaybackHapticAnalysis.sampleRate / 100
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

        mutating func append(samples: UnsafeBufferPointer<Float>, sourceTime: Double) {
            let decimation = Self.decimation
            let samplesPerFrame = Self.samplesPerFrame
            let sampleRate = Double(PlaybackHapticAnalysis.sampleRate)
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

                let position = samplesSeen + index
                // Sound Analysis uses a contiguous frame count. Preserve the tap's original
                // timestamp separately so small differences at PCM buffer boundaries do not drift.
                if position % samplesPerFrame == 0 { frameSourceTime = sourceTime + Double(index) / sampleRate }
                guard position % samplesPerFrame == samplesPerFrame - decimation else { continue }
                let count = Double(samplesPerFrame / decimation)
                let level = (power / count).squareRoot()
                let lowBand = (bassPower / count).squareRoot()
                let highBand = (treblePower / count).squareRoot()
                frames.append(Frame(
                    time: Double(position - samplesPerFrame + decimation) / sampleRate, sourceTime: frameSourceTime,
                    level: level, bass: lowBand, treble: highBand, levelRise: level / max(0.012, levelBed),
                    bassRise: lowBand / max(0.006, bassBed), trebleRise: highBand / max(0.005, trebleBed),
                    edge: level / max(0.012, previousLevel)
                ))
                levelBed += 0.10 * (level - levelBed)
                bassBed += 0.06 * (lowBand - bassBed)
                trebleBed += 0.08 * (highBand - trebleBed)
                previousLevel = level
                power = 0
                bassPower = 0
                treblePower = 0
            }
            samplesSeen += samples.count
            let excess = frames.count - 200
            if excess > 0 { frames.removeFirst(excess) }
        }
    }
}
