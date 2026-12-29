import Accelerate
import Foundation

extension PlaybackHapticAnalysis.MotorCues {
    // Films often pan the score wide but keep the car, gear changes and
    // dialogue in the centre. Do not select it just because it is louder.
    nonisolated func canIsolate(over primary: Double, background: Double, localMusic: Double) -> Bool {
        guard speech < 0.40, helicopter < 0.46, specific >= 0.32,
              (supported || specific >= 0.55 || generic >= 0.25),
              localMusic < 0.56 || (corroborated && (primary >= 0.18 || specific >= 0.78)) else { return false }
        return specific > primary || (background >= 0.48 && localMusic + 0.14 <= background
                                      && specific >= primary * 0.65)
    }
}

extension PlaybackHapticAnalysis {
    /// Quiet blade pulses can precede a confident label. Keep at most eight
    /// seconds of candidate envelopes, never PCM. A periodic sound on its own
    /// cannot produce output. Both the class and the same measured pulse train
    /// must return with independent support from the centre and front pair.
    nonisolated struct RotorHistory {
        struct Pulse {
            let time: Double
            let sourceTime: Double
            let hz: Double
            let phase: Double
            let supported: Bool
            let body: [Float]

            func cycles(at t: Double) -> Double { phase + (t - time) * hz }

            func matches(_ other: Self) -> Bool {
                let delta = cycles(at: other.time) - other.phase
                return hz == other.hz && abs(delta - delta.rounded()) < 0.16
            }

            func events(before end: Double, after start: Double, attack: Bool, release: Bool) -> [Event] {
                (0..<2).compactMap { part in
                    let from = time + Double(part) * 0.25
                    guard from >= start - 0.0001, from + 0.25 <= end + 0.0001 else { return nil }
                    let levels = (0...25).map { i in
                        let wave = 0.67 + 0.33 * cos(2 * .pi * cycles(at: from + Double(i) * 0.01))
                        let index = part * 25 + i
                        let fadeIn = attack ? min(1, Double(index) / 4) : 1
                        let fadeOut = release ? min(1, Double(50 - index) / 6) : 1
                        return body[index] * Float(wave * fadeIn * fadeOut)
                    }
                    guard levels.contains(where: { $0 > 0.06 }) else { return nil }
                    let shape = Event.Shape.engineBed(duration: 0.25, levels: levels,
                                                      sharpness: levels.map { 0.12 + 0.15 * $0 })
                    return Event(sourceTime: sourceTime + Double(part) * 0.25, kind: .sound(.helicopter),
                                 intensity: 0.22, shape: shape)
                }
            }
        }

        private var pulses: [Pulse] = []

        // Goertzel on a one-second, triangular-windowed amplitude envelope.
        // Return cycles relative to its first sample, including the phase
        // correction for the final resonator sample.
        private static func component(_ values: [Double], hz: Double) -> (level: Double, phase: Double) {
            let cycles = hz * AudioEnvelope.frameDuration
            let angle = cycles * 2 * .pi
            let c = cos(angle)
            var a = 0.0, b = 0.0
            for value in values {
                let next = value + 2 * c * a - b
                b = a
                a = next
            }
            let x = a - c * b, y = sin(angle) * b
            return (hypot(x, y), atan2(y, x) / (2 * .pi) - cycles * Double(values.count - 1))
        }

        private static func normalized(_ values: [Double]) -> [Double]? {
            let mean = values.reduce(0, +) / Double(values.count)
            guard mean > 0.008 else { return nil }
            let scale = 2.0 / Double(values.count - 1)
            let signal = values.enumerated().map { i, value in (value - mean) * (1 - abs(Double(i) * scale - 1)) }
            let norm = (signal.reduce(0) { $0 + $1 * $1 } * Double(values.count)).squareRoot()
            guard norm > Double(values.count) * 0.001 else { return nil }
            return signal.map { $0 / norm }
        }

        mutating func observe(_ centre: [Frame], end: Double, supported: Bool) {
            pulses.removeAll { $0.time < end - 8 }
            guard let last = centre.lastIndex(where: { $0.time < end - 0.0001 }), last >= 199 else { return }
            let samples = centre[(last - 199)...last]
            guard let first = samples.first, abs(first.time - (end - 1)) < 0.001,
                  let middle = Self.normalized(samples.map(\.treble)),
                  let front = Self.normalized(samples.map { $0.spatial?.frontHigh ?? 0 }) else { return }
            var best = (hz: 0.0, level: 0.18, phase: 0.0)
            for hz in stride(from: 12.0, through: 26.0, by: 0.5) {
                let peak = Self.component(middle, hz: hz)
                if peak.level > best.level { best = (hz, peak.level, peak.phase) }
            }
            guard best.hz > 0 else { return }
            let sides = Self.component(front, hz: best.hz)
            let delta = best.phase - sides.phase
            guard sides.level > 0.065, abs(delta - delta.rounded()) < 0.12 else { return }
            let slice = Array(samples.dropFirst(50).prefix(100))
            let energy = slice.map { min(1, max(0, (min($0.level * 0.85, $0.bass * 2.4) - 0.009) * 13)) }
            let body: [Float] = (0...50).map { i in
                let j = min(99, i * 2)
                let local = energy[max(0, j - 5)...min(99, j + 5)]
                return Float(local.reduce(0, +) / Double(local.count))
            }
            let pulse = Pulse(time: slice[0].time, sourceTime: slice[0].sourceTime, hz: best.hz,
                              phase: best.phase + 0.25 * best.hz, supported: supported, body: body)
            if let prior = pulses.last, pulse.time - prior.time < 0.499 { return }
            pulses.append(pulse)
            if pulses.count > 16 { pulses.removeFirst() }
        }

        mutating func confirmed(at end: Double, before start: Double, after covered: Double)
            -> (events: [Event], anchor: Pulse)? {
            defer { pulses.removeAll(keepingCapacity: true) }
            let stable = pulses.filter { a in
                pulses.contains { b in abs(abs(a.time - b.time) - 0.5) < 0.001 && a.matches(b) }
            }
            guard let anchor = stable.last(where: { $0.supported && end - $0.time <= 3.5 }) else { return nil }
            let aligned = stable.filter { $0.matches(anchor) && $0.time >= end - 8 }
            var events = [Event]()
            for (i, pulse) in aligned.enumerated() {
                let attack = i == 0 || pulse.time - aligned[i - 1].time > 0.501
                let release = i == aligned.count - 1 || aligned[i + 1].time - pulse.time > 0.501
                events += pulse.events(before: start, after: covered, attack: attack, release: release)
            }
            guard let last = aligned.last, last.time + 0.5 >= start - 0.5 else { return nil }
            return (events, last)
        }
    }

    /// Evidence for a *continuation*, never a new sound. The labels can
    /// disappear in a loud mix. Keep a weak bed only in a driving scene,
    /// while either discrete bass or a separate centre remains audible.
    nonisolated struct RoadEvidence {
        let moving: Bool
        let masked: Bool
        let allowPickup: Bool
        let canTrack: Bool
        let steadyBass: Bool
        let wheelspin: Bool
        let rolling: Bool
        let spray: Bool
        var tone: EngineTone?

        init(frames: [Frame], in range: Range<Double>, mix: MotorCues, effects: MotorCues?,
             centre: MotorCues?, centreMusic: Double) {
            let samples = frames.suffix(360).filter { $0.time >= range.upperBound - 0.50 && range.contains($0.time) }
            let scores = [mix, effects, centre].compactMap { $0 }
            let specific = scores.map(\.specific).max() ?? 0
            let truck = scores.map(\.truck).max() ?? 0
            let engine = scores.map(\.generic).max() ?? 0
            let talk = max(mix.speech, centre?.speech ?? 0) >= 0.58
            var sound = 0, direct = 0, low = 0, pressure = 0
            for frame in samples {
                guard let pos = frame.spatial else { continue }
                if pos.front >= 0.037 && pos.surround >= 0.02 { sound += 1 }
                if pos.centre >= max(0.044, 0.45 * pos.front) { direct += 1 }
                if pos.lfe >= 0.015 { low += 1 }
                if pos.lfe >= 0.026 && pos.lfe < 0.16 { pressure += 1 }
            }
            let sustained = samples.count >= 60 && sound * 2 > samples.count
            let bass = sustained && low * 2 > samples.count
            let independent = sustained && !talk && centreMusic < 0.58 && direct * 2 > samples.count
            let competing = scores.contains { $0.helicopter > 0.46 }
            canTrack = !competing && max(mix.speech, centre?.speech ?? 0) < 0.38 && centreMusic < 0.82
                && samples.count >= 60 && direct > 12
            moving = !competing && !talk && sustained && specific >= 0.30
            wheelspin = moving && scores.contains { $0.skid >= 0.52 }
            steadyBass = !talk && !competing && sustained && pressure * 5 >= samples.count * 4
            rolling = !competing && independent && (truck >= 0.40 ||
                (truck >= 0.28 && specific >= 0.18) ||
                (engine >= 0.27 && specific >= 0.21 && scores.contains {
                    $0.generic >= 0.22 && $0.specific >= 0.16 && max($0.specific, $0.generic) >= $0.dominant * 0.60
                }))
            let water = scores.map(\.water).max() ?? 0
            spray = independent && !competing && water >= 0.25
                && ((water >= 0.40 && truck >= 0.30) || scores.contains { $0.splash >= 0.30 })
            masked = !competing && ((bass && (!talk || specific > 0.12))
                       || (independent && specific >= 0.10))
            allowPickup = !competing && (independent || (bass && !talk))
        }
    }

    /// A discrete centre may carry harmonics of an engine that is masked by
    /// wide music. A harmonic track can reinforce a car, never start one.
    nonisolated struct EngineTone {
        let start: Double
        let end: Double
        let strength: Double
        let count: Int

        struct Peak {
            let hz: Double
            let level: Double
        }

        // Look for low-order partials exclusive to the centre. Allow a missing
        // fundamental (for example the 3rd and 5th harmonics are often clear).
        static func candidates(centre: [Peak], sides: [Peak]) -> [Peak] {
            let peaks = centre.filter { peak in
                peak.level >= 0.012 && peak.hz > 65 && !sides.contains {
                    abs($0.hz - peak.hz) <= max(9, peak.hz * 0.012) && $0.level >= peak.level * 0.4
                }
            }
            var matches = [Peak]()
            for (i, a) in peaks.enumerated() {
                for b in peaks.dropFirst(i + 1) {
                    let lo = min(a.hz, b.hz), hi = max(a.hz, b.hz)
                    guard hi > 330 else { continue }
                    for (n, m) in ratios {
                        let hz = (lo + hi) / (n + m)
                        if (80...485).contains(hz), abs(hi * n / m - lo) < max(5, lo * 0.014) {
                            matches.append(Peak(hz: hz, level: sqrt(a.level * b.level)))
                            break
                        }
                    }
                }
            }
            return matches
        }

        private static let ratios: [(Double, Double)] = [
            (1, 2), (1, 3), (1, 4), (1, 5), (2, 3), (2, 5), (3, 4), (3, 5), (4, 5)
        ]

        /// Track a slowly moving partial across half a second. Adjacent
        /// spectra overlap, so require observations on both sides of the run.
        static func follow(_ columns: [[Peak]]) -> Self? {
            guard columns.count == 10 else { return nil }
            var best: Self?
            for i in 0..<4 {
                for first in columns[i] {
                    var previous = first, last = i
                    var level = first.level, count = 1
                    for j in (i + 1)..<columns.count {
                        let skipped = j - last
                        guard skipped <= 3 else { break }
                        let tolerance = max(5, previous.hz * 0.047) * sqrt(Double(skipped))
                        guard let next = columns[j].min(by: {
                            abs($0.hz - previous.hz) < abs($1.hz - previous.hz)
                        }), abs(next.hz - previous.hz) <= tolerance else { continue }
                        previous = next
                        last = j
                        count += 1
                        level += next.level
                    }
                    guard count >= 6, last >= 7, last - i >= 6 else { continue }
                    let strength = level / Double(count)
                    if let best, best.count > count || (best.count == count && best.strength >= strength) { continue }
                    best = Self(start: first.hz, end: previous.hz, strength: strength, count: count)
                }
            }
            return best
        }
    }

    /// The pitch history is already decimated to 4 kHz. A 128 ms Hann
    /// window with zero padding lets us estimate partials every 50 ms.
    nonisolated final class MotorSpectrum {
        private let transform: vDSP_DFT_Setup
        private let width = 512
        private var window = [Float](repeating: 0, count: 512)
        private var input = [Float](repeating: 0, count: 1024)
        private let zeros = [Float](repeating: 0, count: 1024)
        private var real = [Float](repeating: 0, count: 1024)
        private var imaginary = [Float](repeating: 0, count: 1024)
        private var power = [Float](repeating: 0, count: 411)

        init?() {
            guard let setup = vDSP_DFT_zop_CreateSetup(nil, 1024, .FORWARD) else { return nil }
            transform = setup
            vDSP_hann_window(&window, 512, Int32(vDSP_HANN_NORM))
        }

        deinit { vDSP_DFT_DestroySetup(transform) }

        func track(centre: EnginePitchHistory, sides: EnginePitchHistory, end: Double) -> EngineTone? {
            let columns = (0..<10).map { i in
                let time = end - Double(9 - i) * 0.05
                return EngineTone.candidates(centre: peaks(centre, end: time), sides: peaks(sides, end: time))
            }
            return EngineTone.follow(columns)
        }

        func peaks(_ history: EnginePitchHistory, end: Double) -> [EngineTone.Peak] {
            let values = history.recent(at: end, count: width)
            guard values.count == width else { return [] }
            vDSP_vmul(values, 1, window, 1, &input, 1, 512)
            vDSP_DFT_Execute(transform, input, zeros, &real, &imaginary)
            for i in power.indices { power[i] = real[i] * real[i] + imaginary[i] * imaginary[i] }
            var maxima = [Int]()
            for i in 8...409 where power[i] > 0.0001 && power[i] > power[i - 1] && power[i] >= power[i + 1] {
                maxima.append(i)
            }
            maxima.sort { power[$0] > power[$1] }
            return maxima.prefix(8).map { i in
                let l = log(max(1e-8, power[i - 1])), r = log(max(1e-8, power[i + 1]))
                let delta = 0.5 * (l - r) / min(-1e-5, l - 2 * log(power[i]) + r)
                return EngineTone.Peak(hz: Double((Float(i) + delta) * 4000 / 1024),
                                       level: Double(power[i].squareRoot() / 128))
            }
        }

        #if DEBUG
        // Only aggregate band energy and sparse maxima, without phase or PCM.
        func summary(_ history: EnginePitchHistory, end: Double) -> [Float] {
            let frequencies = peaks(history, end: end)
            guard !frequencies.isEmpty else { return [Float](repeating: 0, count: 24) }
            let edges = [7, 15, 25, 40, 64, 100, 160, 256, 410]
            var result = [Float]()
            for (a, b) in zip(edges, edges.dropFirst()) {
                result.append(power[a..<b].reduce(0, +).squareRoot() / 256)
            }
            for peak in frequencies {
                result.append(Float(peak.hz))
                result.append(Float(peak.level))
            }
            while result.count < 24 { result.append(0) }
            return result
        }
        #endif
    }

    /// Resolve a firearm label into measured attacks. A broad classifier
    /// window establishes context, not a firing rate or a synthetic rhythm.
    nonisolated struct FireScene {
        private var lastConfirmed = -Double.infinity
        private(set) var evidence = "none"

        fileprivate struct Crest {
            let index: Int
            let score: Double
            let force: Float
        }

        // Use the loudest individual non-dialogue channel in each band.
        // Opposite-polarity attacks can disappear in both mono projections.
        fileprivate static func crest(in frames: [Frame], at i: Int) -> Crest? {
            guard i >= 12, let pos = frames[i].spatial, pos.sidePeak >= 0.035, pos.sideHigh >= 0.016 else { return nil }
            let before = frames[max(0, i - 22)..<(i - 2)]
            var previousHigh = 0.0, previousPeak = 0.0
            for f in before {
                previousHigh += f.spatial?.sideHigh ?? 0
                previousPeak += f.spatial?.sidePeak ?? 0
            }
            previousHigh /= Double(before.count)
            previousPeak /= Double(before.count)
            let high = (0.009 + pos.sideHigh) / (0.009 + previousHigh)
            let body = (0.025 + pos.sidePeak) / (0.025 + previousPeak)
            let valley = min(frames[i - 1].spatial?.sideHigh ?? 0, frames[i - 2].spatial?.sideHigh ?? 0)
            guard high >= 1.18, body >= 1.36 || pos.sideHigh >= max(0.012, valley * 1.36) else { return nil }
            let mix = frames[i].treble
            let snap = mix > 0.06 && mix >= max(frames[i - 1].treble, frames[i - 2].treble) * 1.58
            let edge = log2(high) * sqrt(pos.sideHigh) + 0.45 * max(0, log2(body)) * sqrt(pos.sidePeak)
                + (snap ? 0.12 * sqrt(mix) : 0)
            guard edge >= 0.21 else { return nil }
            let pressure = sqrt(min(1, max(0, pos.sidePeak - previousPeak) * 2.8))
            let force = Float(0.25 + 0.34 * pressure + 0.30 * min(1, edge * 0.82))
            return Crest(index: i, score: edge, force: force)
        }

        /// A dry glass strike is bright. A pressure wave following the same
        /// attack feels rounder. Do not let a steady motor supply that weight.
        static func sharpness(_ frames: [Frame], at peak: Int) -> Float? {
            guard frames.indices.contains(peak), let layout = frames[peak].spatial,
                  layout.centre > 0 || layout.surround > 0 || layout.lfe > 0 else { return nil }
            var high = 0.0, level = 0.0, body = 0.0
            for frame in frames[peak...].prefix(6) {
                guard let pos = frame.spatial else { continue }
                high = max(high, pos.sideHigh)
                level = max(level, pos.sidePeak)
                body = max(body, frame.bass - frame.bassBed, 0.8 * (pos.lfe - pos.lfeBed))
            }
            guard level > 0.035 else { return nil }
            let brightness = min(1, max(0, (high / level - 0.1) * 2.5))
            return Float(0.80 + 0.18 * brightness - 0.21 * min(1, body / 0.18))
        }

        mutating func resolve(_ detections: inout [Detection], in frames: [Frame], window: Range<Double>,
                              mix: BlastCues, effects: BlastCues? = nil, centre: BlastCues? = nil,
                              after previous: Detection?, rate: Double, engine: Bool = false) {
            evidence = "none"
            let cues = [mix, effects, centre].compactMap { $0 }
            let best = cues.map(\.gun).max() ?? 0
            let agreement = cues.count(where: { $0.gun >= 0.24 }) >= 2
            let recent = window.upperBound - lastConfirmed <= 1.1
            let named = detections.contains { $0.event.kind == .crack }
            let explosive = cues.contains { $0.artillery >= 0.30 || $0.boom >= 0.52 }
            let fireworks = cues.contains { $0.fireworks >= max(0.45, best) }
            guard !fireworks else { return }
            if named || (agreement && best >= 0.61) {
                evidence = "direct"
            } else if best >= 0.31 && explosive && agreement && (!engine || recent || best >= 0.5) {
                evidence = "joint"
            } else if recent && best >= 0.22 && (agreement || explosive) {
                evidence = "follow"
            } else { return }

            let speed = max(0.5, rate)
            let gap = minimumCrackGap * speed
            let extend = evidence == "follow" ? 0.0 : 0.24
            let minimum = previous.map { $0.frameTime + $0.event.lastCrackOffset + gap } ?? -.infinity
            let first = max(minimum, window.lowerBound - extend)
            var candidates = [Crest]()
            for i in frames.indices {
                guard frames[i].time >= first, frames[i].time < window.upperBound,
                      let crest = Self.crest(in: frames, at: i) else { continue }
                candidates.append(crest)
            }
            // Select the strongest crest in each refractory interval. Taking
            // the first threshold crossing often spends the tap on a quiet
            // precursor and suppresses the loud impact 10–30 ms later.
            var chosen = [Crest]()
            for crest in candidates.sorted(by: { $0.score > $1.score }) {
                let t = frames[crest.index].sourceTime
                if chosen.allSatisfy({ abs(frames[$0.index].sourceTime - t) >= gap }) {
                    chosen.append(crest)
                }
            }
            guard let peak = chosen.first, named || peak.score >= (recent ? 0.47 : 0.52) || chosen.count >= 3 else { return }
            let spatial = (effects?.gun ?? 0) >= 0.18 && max(mix.gun, centre?.gun ?? 0) >= 0.18
            if !recent && best < 0.88 && !spatial {
                // A lone collision or firework sometimes scores as gunfire in
                // the centre and full mix. Do not turn it into automatic fire.
                chosen = [peak]
            }
            if (agreement && best >= 0.4) || best >= 0.88 { lastConfirmed = window.upperBound }
            chosen.sort { $0.index < $1.index }
            let attacks = chosen.map { CrackAttack(start: $0.index, peak: $0.index, intensity: $0.force) }
            let hits = groupCracks(attacks, in: frames, after: previous, rate: rate)
            guard !hits.isEmpty else { return }
            detections.removeAll { existing in
                if existing.event.kind == .crack { return true }
                guard let overlap = hits.first(where: {
                    PlaybackHapticTimeline.conflicts($0.event, existing.event, rate: rate)
                }) else { return false }
                if existing.event.kind == .blast {
                    return !frames.contains { frame in
                        guard frame.time >= overlap.frameTime - 0.04, frame.time < overlap.frameTime + 0.09,
                              let band = frame.spatial else { return false }
                        return band.lfe >= max(0.085, band.lfeBed * 2)
                    }
                }
                return true
            }
            detections.append(contentsOf: hits)
        }
    }

    /// Hard contacts may have very little LFE. Require either related labels
    /// in a clean projection or a moving vehicle plus a pressure pulse in
    /// two different projections. Only a broadband edge can time the impact.
    nonisolated enum Contact {
        /// A hard contact can be classified as two events: a sharp crack and
        /// the pressure that follows it. Keep the attack time and let the
        /// renderer trace one moving body through the whole sound. Require a
        /// sustained centre and bass between the two, never a salvo, a second
        /// LFE attack, or a gap of silence.
        static func combineBody(_ detections: inout [Detection], in frames: [Frame],
                                lastCrack: Detection?, lastImpact: Detection?, rate: Double) {
            guard detections.contains(where: { $0.event.kind == .blast && !$0.compactBlast }) else { return }
            let shots = detections.filter { $0.event.kind == .crack }
            let isolation = 0.22 * max(1, rate)
            for hit in shots where !hit.event.isBurst {
                let t = hit.frameTime
                if let prior = lastCrack,
                   t - prior.frameTime - prior.event.lastCrackOffset < isolation { continue }
                if let prior = lastImpact, t - prior.frameTime < 0.18 * rate { continue }
                guard !shots.contains(where: { other in
                    other.frameTime != t && other.frameTime < t + isolation &&
                        other.frameTime + other.event.lastCrackOffset > t - isolation
                }), let i = detections.firstIndex(where: { body in
                    body.event.kind == .blast && !body.compactBlast &&
                        (0.04...0.15).contains(body.frameTime - t)
                }) else { continue }
                let body = detections[i]
                let bridge = frames.filter { $0.time >= t && $0.time <= body.frameTime }
                guard bridge.count >= 8, let edge = bridge.first,
                      edge.level > 1.35 * edge.levelBed, edge.effectsBass > 1.2 * edge.effectsBassBed else { continue }
                guard bridge.allSatisfy({ frame in
                    guard let s = frame.spatial else { return false }
                    return s.lfe < max(0.085, s.lfeBed * 2)
                }), bridge.count(where: { frame in
                    (frame.spatial?.centre ?? 0) > 0.12 && frame.level > 0.16 && frame.effectsBass > 0.07
                }) * 4 >= 3 * bridge.count, let onset = detections.firstIndex(where: {
                    $0.event.kind == .crack && $0.frameTime == t
                }) else { continue }
                let impact = Event(sourceTime: hit.event.sourceTime, kind: .impact,
                                   intensity: max(hit.event.intensity, body.event.intensity),
                                   pan: hit.event.pan ?? body.event.pan)
                detections[onset] = Detection(event: impact, frameTime: t, source: .centre)
                detections.remove(at: i)
            }
        }

        static func detect(in frames: [Frame], window: Range<Double>, mix: BlastCues, effects: BlastCues,
                           centre: BlastCues, moving: Bool, after previous: [Event.Kind: Detection],
                           rate: Double) -> Detection? {
            let cues = [mix, effects, centre]
            guard !cues.contains(where: { $0.fireworks >= 0.40 || $0.gun > 0.60 }) else { return nil }
            let named = cues.contains { $0.contact >= 0.54 && $0.secondary >= 0.23 && $0.competing < 0.44 }
            let collision = moving && mix.competing < 0.44 && centre.competing < 0.42
                && min(mix.boom, mix.artillery) >= 0.25 && max(effects.artillery, effects.boom) >= 0.22
            let physical = moving && cues.allSatisfy {
                $0.competing < 0.30 && $0.gun < 0.22 && $0.artillery < 0.20
            }
            guard named || collision || physical else { return nil }
            let last = [Event.Kind.impact, .blast, .shatter, .crack].compactMap { previous[$0] }
                .map { $0.frameTime + $0.event.lastCrackOffset }.max() ?? -.infinity
            let earliest = max(window.lowerBound, last + 0.18 * rate)
            var best: FireScene.Crest?
            for i in frames.indices where frames[i].time >= earliest && frames[i].time < window.upperBound {
                guard let pos = frames[i].spatial, pos.sidePeak >= (named ? 0.11 : 0.23),
                      pos.sideHigh >= 0.04, frames[i].level > max(0.10, frames[i].levelBed * 1.28),
                      let attack = FireScene.crest(in: frames, at: i),
                      attack.score > (best?.score ?? 0.40) else { continue }
                if !named && !collision {
                    guard attack.score > 0.72, pos.sidePeak >= 0.30, pos.sideHigh > 0.08,
                          frames[i].level > 2.4 * frames[i].levelBed,
                          pos.surround > 0.09, pos.front > 0.10 else { continue }
                }
                best = attack
            }
            guard let best else { return nil }
            let frame = frames[best.index]
            let glass = cues.contains { $0.glass > 0.52 }
            let event = Event(sourceTime: frame.sourceTime, kind: glass ? .shatter : .impact,
                              intensity: best.force * (named ? 0.92 : 0.77), pan: frame.pan(for: .trebleImpact))
            return Detection(event: event, frameTime: frame.time)
        }
    }

    /// A discrete low-frequency channel can carry a collision even when the
    /// midrange is already full of revs and music. An LFE peak is evidence for
    /// timing and force only, never permission to start vibrating on its own.
    nonisolated struct LowImpact {
        let start: Int
        let peak: Int
        let excess: Double

        static func force(_ frame: Frame, lowExcess: Double = 0) -> Float {
            let weight = max(lowExcess * 0.73, frame.effectsBass - frame.effectsBassBed)
            let edge = max(0, frame.level - frame.levelBed)
            let contrast = max(frame.level / max(0.012, frame.levelBed),
                               frame.effectsBass / max(0.006, frame.effectsBassBed))
            let mass = min(1, max(0, weight / 0.32))
            let bite = min(1, edge / 0.60)
            let rise = min(1, max(0, log2(contrast) / 3.5))
            return Float(0.19 + 0.31 * sqrt(mass) + 0.22 * sqrt(bite) + 0.20 * rise)
        }

        static func strongest(_ frames: [Frame], in range: Range<Double>) -> Self? {
            var best: Self?
            for i in frames.indices where i >= 12 && range.contains(frames[i].time) {
                guard let band = frames[i].spatial, band.lfe >= max(0.115, 2.55 * band.lfeBed),
                      band.lfe >= (frames[i - 1].spatial?.lfe ?? 0) else { continue }
                let before = frames[max(0, i - 26)..<(i - 4)]
                let floor = before.reduce(0.0) { $0 + ($1.spatial?.lfe ?? 0) } / Double(before.count)
                guard band.lfe >= max(0.12, floor * 3.1) else { continue }
                let body = frames[i...].prefix(12).prefix { $0.time < range.upperBound }
                guard let peak = body.indices.max(by: {
                    (frames[$0].spatial?.lfe ?? 0) < (frames[$1].spatial?.lfe ?? 0)
                }), let crest = frames[peak].spatial?.lfe,
                   body.count(where: { ($0.spatial?.lfe ?? 0) >= max(0.06, floor * 1.65) }) >= 4
                else { continue }
                let excess = crest - floor
                guard excess > (best?.excess ?? 0.13) else { continue }
                var start = i
                while start > 0, i - start < 7, range.contains(frames[start - 1].time),
                      (frames[start - 1].spatial?.lfe ?? 0) > max(0.035, floor * 1.7, crest * 0.24) {
                    start -= 1
                }
                best = Self(start: start, peak: peak, excess: excess)
            }
            return best
        }
    }
}
