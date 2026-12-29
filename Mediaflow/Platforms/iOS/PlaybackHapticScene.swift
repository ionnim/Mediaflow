import Foundation

extension PlaybackHapticEvent {
    /// Source-time samples of one part of a longer sound. Only the leading part
    /// competes as a new accent. Later parts can yield to a new foreground sound.
    nonisolated struct Contour: Equatable, Sendable {
        enum Texture: Equatable, Sendable {
            case pass, metal, body, muted, glass, crush, scrape, shock, skid, spray
        }

        let texture: Texture
        let isContinuation: Bool
        let duration: Double
        let levels: [Float]
        let sharpness: [Float]
        let taps: [Shape.Strike]
    }
}

extension PlaybackHapticAnalysis {
    typealias Frame = AudioEnvelope.Frame
    typealias Event = PlaybackHapticEvent

    /// Signature of the last verified part of one layer. Never learn from a
    /// bridge. Otherwise a gradual change into a score can keep a source alive.
    nonisolated struct SourceMemory {
        private struct Signature {
            let level, weight, brightness: Double
            let pan, depth, hz: Double?

            init?(_ frames: [Frame], hz: Double?) {
                let part = frames.suffix(36)
                guard part.count >= 20 else { return nil }
                let total = part.reduce(0.0) { $0 + $1.level }
                guard total > Double(part.count) * 0.024 else { return nil }
                level = total / Double(part.count)
                weight = part.reduce(0.0) { $0 + $1.effectsBass } / total
                brightness = part.reduce(0.0) { $0 + $1.treble } / total
                func mean(_ values: [Double]) -> Double? {
                    values.count >= 12 ? values.reduce(0, +) / Double(values.count) : nil
                }
                pan = mean(part.compactMap { $0.spatial?.bassPan.map(Double.init) })
                depth = mean(part.compactMap { $0.spatial?.depth })
                self.hz = hz
            }
        }

        private var anchor: Signature?
        private var time = -Double.infinity

        mutating func confirm(_ frames: [Frame], end: Double, hz: Double?) {
            anchor = Signature(frames, hz: hz)
            time = end
        }

        func follows(_ frames: [Frame], end: Double, hz: Double?, lifetime: Double) -> Bool {
            guard end > time, end - time <= lifetime, let a = anchor,
                  let b = Signature(frames, hz: hz),
                  (0.32...2.6).contains(b.level / a.level),
                  abs(a.weight - b.weight) < 0.22, abs(a.brightness - b.brightness) < 0.15 else { return false }
            if let p = a.pan, let q = b.pan, abs(p - q) > 0.58 { return false }
            if let p = a.depth, let q = b.depth, abs(p - q) > 0.64 { return false }
            if let f = a.hz, let g = b.hz { return (0.80...1.24).contains(g / f) }
            // Muffled or unpitched motors need an actual spatial cue.
            guard let p = a.pan, let q = b.pan else { return false }
            return abs(p) > 0.19 && abs(p - q) < 0.26 && a.weight > 0.18
        }
    }

    /// Two adjacent labels open a quiet layer. Track the pulse rate in the
    /// amplitude envelope, not the much faster carrier in the PCM waveform.
    nonisolated struct Rotor {
        private var source = SourceMemory()
        private var history = RotorHistory()
        private(set) var recoveredSeconds = 0.0
        private var previousEnd = -Double.infinity
        private var previousScore = 0.0
        private var lastConfirmed = -Double.infinity
        private var coveredUntil = -Double.infinity
        private var phase = 0.0
        private var envelope = 0.0
        private var rendered: Float = 0
        private(set) var frequency = 11.0
        private(set) var isActive = false

        static func pulseRate(in frames: [Frame]) -> Double? {
            modulation(in: frames)?.rate
        }

        private static func modulation(in frames: [Frame]) -> (rate: Double, signal: [Double])? {
            guard frames.count >= 80 else { return nil }
            // A rotor often survives best in the diffuse rear channels. Test
            // their measured modulation before falling back to the full mix.
            let rear = frames.map { min(0.35, $0.spatial?.surround ?? 0) }
            if let rate = pulseRate(energy: rear) { return (rate, rear) }
            let energy = frames.map { min(0.35, $0.bass + 0.20 * $0.level) }
            return pulseRate(energy: energy).map { ($0, energy) }
        }

        private static func pulseRate(energy: [Double]) -> Double? {
            let mean = energy.reduce(0, +) / Double(energy.count)
            guard mean > 0.008 else { return nil }
            let values = energy.map { $0 - mean }
            var best = 0.52
            var period: Int?
            var scores = [Double]()
            for lag in 8...26 {
                var cross = 0.0, early = 0.0, late = 0.0
                for i in lag..<values.count {
                    let a = values[i - lag], b = values[i]
                    early += a * a
                    late += b * b
                    cross += a * b
                }
                scores.append(cross / max(0.0005, sqrt(early * late)))
            }
            for i in 1..<(scores.count - 1) {
                guard scores[i] > best, scores[i] > scores[i - 1], scores[i] >= scores[i + 1] else { continue }
                best = scores[i]
                period = i + 8
            }
            return period.map { 1 / (AudioEnvelope.frameDuration * Double($0)) }
        }

        mutating func events(frames: [Frame], in window: Range<Double>, confidence: Double,
                             rate: Double, background: Double, corroborated: Bool = false,
                             centre: [Frame] = [], jointLabel: Bool = false) -> [Event] {
            let end = window.upperBound
            recoveredSeconds = 0
            guard end > previousEnd else { return [] }
            if end - previousEnd > 0.65 { self = Rotor() }
            if !isActive && !centre.isEmpty && 0.25 <= Event.maximumPatternDuration * rate {
                history.observe(centre, end: end, supported: jointLabel)
            }
            let score = confidence >= max(0.46, 0.85 * background) ? confidence : 0
            defer { previousEnd = end; previousScore = score }
            let confirmed = score > 0 && (isActive || (previousScore > 0 && max(score, previousScore) >= 0.60))
            guard confirmed || isActive else { return [] }
            // When the second window confirms the same helicopter on two
            // projections, recover the shared approach from available PCM.
            let pickup = confirmed && !isActive && corroborated && previousScore > 0
                ? min(0.5, max(0, end - previousEnd)) : 0
            let samples = frames.filter { $0.time >= window.lowerBound - pickup && $0.time < end }
            let earlier = pickup > 0
                ? history.confirmed(at: end, before: window.lowerBound - pickup, after: coveredUntil) : nil
            if confirmed { history = RotorHistory() }
            let modulation = Self.modulation(in: samples)
            let measured = modulation?.rate
            let bridged = !confirmed && isActive && (confidence > 0.14 || background >= 0.50)
                && measured != nil && source.follows(samples, end: end, hz: measured, lifetime: 0.65)
            if confirmed || bridged {
                if let measured {
                    frequency += (measured - frequency) * (isActive ? 0.28 : 1)
                }
                if confirmed {
                    source.confirm(samples, end: end, hz: measured)
                    lastConfirmed = end
                }
            }
            let dt = AudioEnvelope.frameDuration
            let fresh = samples.filter { $0.time >= coveredUntil - 0.000_001 }
            if let anchor = earlier?.anchor, let first = fresh.first {
                frequency = anchor.hz
                phase = anchor.cycles(at: first.time - dt)
            } else if !isActive, let modulation, let first = fresh.first {
                // Align the first crest with measured blade pulses. Retain the
                // phase across subsequent buffers even when the score varies.
                var real = 0.0, imaginary = 0.0
                let mean = modulation.signal.reduce(0, +) / Double(modulation.signal.count)
                for (sample, energy) in zip(samples, modulation.signal) {
                    let value = energy - mean
                    let angle = 2 * Double.pi * modulation.rate * (sample.time - first.time)
                    real += value * cos(angle)
                    imaginary -= value * sin(angle)
                }
                phase = atan2(imaginary, real) / (2 * .pi) - dt * modulation.rate
            }
            let block = max(1, Int((0.25 * max(0.5, rate) / dt).rounded()))
            var output = earlier?.events ?? []
            recoveredSeconds = Double(output.count) * 0.25
            for start in stride(from: 0, to: fresh.count, by: block) {
                let part = fresh[start..<min(start + block, fresh.count)]
                guard let first = part.first else { continue }
                var levels = [rendered]
                for (i, sample) in part.enumerated() {
                    let body = min(sample.level * 0.85, sample.bass * 2.4)
                    let gain = bridged ? 0.72 : (sample.time < lastConfirmed + 0.10 ? 1.0 : 0)
                    let target = gain * min(1, max(0, (body - 0.009) * 13))
                    envelope += (target - envelope) * (target > envelope ? 0.085 : 0.051)
                    phase = (phase + dt * frequency).truncatingRemainder(dividingBy: 1)
                    rendered = Float(envelope * (0.72 + 0.28 * cos(2 * .pi * phase)))
                    if (i + 1).isMultiple(of: 2) || i == part.count - 1 { levels.append(rendered) }
                    coveredUntil = sample.time + dt
                }
                guard levels.contains(where: { $0 > 0.035 }) else { continue }
                let shape = Event.Shape.engineBed(duration: Double(part.count) * dt, levels: levels,
                                                  sharpness: levels.map { 0.12 + 0.15 * $0 })
                output.append(Event(sourceTime: first.sourceTime, kind: .sound(.helicopter),
                                    intensity: 0.34, shape: shape, pan: first.pan(for: .bassRise)))
            }
            isActive = (confirmed || bridged) && envelope > 0.025
            if !isActive { envelope = 0; rendered = 0; phase = 0; frequency = 11 }
            return output
        }
    }

    /// A time-weighted 30 s history of actual haptic activity. A silent dialogue
    /// or a loud soundtrack with no confirmed effects contributes zero load.
    nonisolated struct DynamicRange {
        private struct Slice {
            let end: Double
            let duration: Double
            let load: Double
        }
        private var history: [Slice] = []
        private var lastTime: Double?
        private(set) var pressure: Float = 0

        mutating func process(_ events: [Event], in window: Range<Double>) -> [Event] {
            let now = window.upperBound
            let dt = min(1, now - max(lastTime ?? window.lowerBound, window.lowerBound))
            guard dt > 0 else { return [] }
            lastTime = now
            history.removeAll { $0.end <= now - 30 }
            let previous = history.reduce(0.0) { $0 + min($1.duration, $1.end - (now - 30)) * $1.load } / 30
            var activity = 0.0
            let output = events.map { event in
                let peak = Double(event.intensity)
                if case .engineBed(let duration, let levels, _) = event.shape {
                    activity += Double(levels.max() ?? 0) * duration * 0.72
                } else if case .contour(let wave) = event.shape {
                    activity += peak * wave.duration * Double(wave.levels.max() ?? 0)
                    if !event.isContinuation { activity += 0.18 * peak }
                } else {
                    activity += (0.32 + event.lastCrackOffset) * peak
                }
                // Strong, rare events keep headroom even during a sustained chase.
                let reserve = event.isBed || event.isContinuation ? 0 : min(1, max(0, (event.intensity - 0.52) / 0.30))
                let reduction: Float = event.isBed ? 0.29 : 0.38
                let gain = 1 - pressure * reduction * (1 - reserve)
                return Event(sourceTime: event.sourceTime, kind: event.kind, intensity: event.intensity * gain,
                             shape: event.shape, pan: event.pan, isCompactBlast: event.isCompactBlast)
            }
            let load = min(1, activity / dt)
            history.append(Slice(end: now, duration: dt, load: load))
            // A 250 ms render step needs 120 slices. Drop by elapsed source
            // time above, keeping only a defensive cap against malformed steps.
            if history.count > 128 { history.removeFirst(history.count - 128) }
            let target = min(1, previous * 1.65) * min(1, load * 4)
            let smoothing = 1 - exp(-dt / (target > Double(pressure) ? 2.4 : 1.6))
            pressure += (Float(target) - pressure) * Float(smoothing)
            return output
        }
    }

    /// Extended sounds use small independently scheduled blocks. Never wait for
    /// a complete tail before emitting the attack, and never synthesize missing PCM.
    nonisolated struct SceneRenderer {
        private var dynamics = DynamicRange()
        private var tails: [Response] = []
        private var lastPass = -Double.infinity
        private var centrePassUntil = -Double.infinity
        private var rollingUntil = -Double.infinity
        private var lastCurb = -Double.infinity
        private var roadPeriod: Double?
        private var roadExpiry = -Double.infinity
        private var wetUntil = -Double.infinity
        private var lastSpray = -Double.infinity
        private(set) var roadRejection: String?

        mutating func render(detections: [Detection], bed: [Event], shifts: [Event],
                             frames: [Frame], sideFrames: [Frame] = [], centreFrames: [Frame] = [],
                             roadFrames: [Frame]? = nil,
                             pitch: EnginePitchHistory? = nil, in window: Range<Double>,
                             matches: [SoundMatch], rate: Double, engine: Bool,
                             background: Double, music: Double, motorPass: Bool = false,
                             roadMusic: Double? = nil, centrePass: Bool = false,
                             centreSpeech: Double = 0, roadMotion: Bool = false, wet: Bool = false) -> [Event] {
            let road = roadFrames ?? frames
            var output = bed
            // A paired passing-car label lets us inspect motion through music.
            // The same approach, retreat and spatial or Doppler checks still apply.
            if centreSpeech >= 0.40 { centrePassUntil = -.infinity }
            else if centrePass { centrePassUntil = window.upperBound + 0.55 }
            let nextPass = lastPass + (centreFrames.isEmpty ? 0 : 0.88 * rate)
            var pass = window.upperBound <= centrePassUntil
                ? Self.centredPass(frames, in: window, after: nextPass, rate: rate) : []
            let spatialMotion = centreFrames.isEmpty || roadMotion || motorPass
            if pass.isEmpty && spatialMotion && (background < 0.68 || motorPass) {
                pass = Self.passBy(road, pitch: pitch, in: window, after: nextPass,
                                   matches: matches, engine: engine || motorPass, rate: rate,
                                   permitPitch: centreFrames.isEmpty || music < 0.50)
            }
            if let last = pass.last, case .contour(let end) = last.shape {
                lastPass = last.sourceTime + end.duration
                output += pass
            }
            roadRejection = nil
            if centreSpeech >= 0.4 || !engine { rollingUntil = -.infinity }
            else if roadMotion { rollingUntil = window.upperBound + 0.52 }
            let rolling = roadMotion || window.upperBound <= rollingUntil
            if engine && background < 0.60 && (roadMusic ?? music) < 0.5 && (pass.isEmpty || rolling) {
                if pass.isEmpty { output += shifts }
                if let texture = surface(road, in: window, rate: rate, detections: detections,
                                         multichannel: !centreFrames.isEmpty, moving: rolling, speech: centreSpeech) {
                    output.append(texture)
                }
            } else { roadPeriod = nil }

            // Do not let a previous rumble absorb a new collision. The two
            // latest independently confirmed sounds can have a sustained tail.
            let accents = detections.flatMap { detection -> [Double] in
                let event = detection.event
                if event.kind == .crack, case .strikes(let taps) = event.shape {
                    return taps.map { event.sourceTime + $0.offset }
                }
                return [event.sourceTime]
            }
            if wet { wetUntil = window.upperBound + 1 }
            if centreSpeech >= 0.40 || detections.contains(where: {
                $0.event.kind == .crack || $0.event.kind == .sound(.splash)
            }) { wetUntil = -.infinity }
            if window.upperBound <= wetUntil {
                let spray = Self.spray(centreFrames, in: window, after: lastSpray, rate: rate, accents: accents)
                if let last = spray.last { lastSpray = last.sourceTime }
                output += spray
            }
            var continuing: [Response] = []
            func samples(for source: Detection.Source) -> [Frame] {
                switch source {
                case .mix: frames
                case .effects: sideFrames
                case .centre: centreFrames
                }
            }
            for var tail in tails where music < 0.72 || (tail.source == .centre && centreSpeech < 0.40) {
                let samples = samples(for: tail.source)
                let until = detections.first { $0.event.kind == tail.event.kind }?.frameTime ?? window.upperBound
                output += tail.read(samples, until: until, rate: rate, accents: accents)
                if tail.active && until >= window.upperBound { continuing.append(tail) }
            }
            for detection in detections {
                let event = detection.event
                if event.sourceTime <= lastPass && event.kind.isMovingSource { continue }
                if event.kind == .engine && shifts.contains(where: { abs($0.sourceTime - event.sourceTime) < 0.20 }) { continue }
                let samples = samples(for: detection.source)
                guard var response = Response(detection, frames: samples) else {
                    output.append(event)
                    continue
                }
                let blocks = response.read(samples, until: window.upperBound, rate: rate, accents: accents)
                if blocks.isEmpty { output.append(event) } else { output += blocks }
                if response.active && !blocks.isEmpty { continuing.append(response) }
            }
            tails = Array(continuing.suffix(2))
            return dynamics.process(output.sorted { $0.sourceTime < $1.sourceTime }, in: window)
        }

        /// A car heading towards the camera often stays centred. In that case
        /// look for the centre swelling and receding *relative* to the room.
        /// A jump in gain on the whole mix cannot qualify as an approach.
        static func centredPass(_ frames: [Frame], in window: Range<Double>, after last: Double,
                                rate: Double) -> [Event] {
            let samples = frames.filter {
                $0.time >= window.lowerBound - 0.45 && $0.time < window.upperBound && $0.sourceTime > last + 0.12
            }
            let width = 8
            guard samples.count >= 7 * width else { return [] }
            var centre = [Double](), focus = [Double]()
            for i in stride(from: 0, to: samples.count - width + 1, by: width) {
                var room = 0.02 * Double(width), direct = 0.0
                for frame in samples[i..<(i + width)] {
                    guard let s = frame.spatial else { return [] }
                    direct += s.centre
                    room += s.front + s.surround
                }
                centre.append(direct / Double(width))
                focus.append(direct / room)
            }
            guard let peak = centre.indices.max(by: { centre[$0] < centre[$1] }),
                  peak >= 3, peak + 3 < centre.count, centre[peak] > 0.14, focus[peak] >= 0.62 else { return [] }
            let height = centre[peak], near = focus[peak]
            func away(_ i: Int) -> Bool { centre[i] < height * 0.74 && focus[i] < near * 0.66 }
            guard centre[peak - 1] + centre[peak + 1] >= height * 0.90,
                  min(centre[peak - 1], centre[peak + 1]) >= height * 0.25,
                  let a = (max(0, peak - 12)...(peak - 3)).last(where: away),
                  let b = ((peak + 3)...min(peak + 12, centre.count - 1)).first(where: away) else { return [] }
            let span = Array(samples[(a * width)..<((b + 1) * width)])
            let closest = samples[peak * width + width / 2]
            let contrast = 1 - (centre[a] + centre[b]) / (2 * height)
            let force = Float(min(0.75, 0.18 + height * 0.96 + contrast * 0.26))
            let event = Event(sourceTime: span[0].sourceTime, kind: .vehicle, intensity: force, pan: closest.spatial?.pan)
            return blocks(span, event: event, texture: .pass, elapsed: 0, rate: rate, ended: true) { frame, _ in
                let distance = frame.time - closest.time
                let near = max(0, 1 - abs(distance) / 0.16)
                let level = min(1, (frame.spatial?.centre ?? 0) / height)
                let gain = 0.55 * level + 0.45 * near
                return (Float(gain), Float(0.18 + 0.35 * near + (distance < 0 ? 0.15 : 0)))
            }
        }

        /// A pass needs an approach and a retreat plus independent spatial
        /// motion or a pitch fall. A stationary rev or a gear drop alone is insufficient.
        static func passBy(_ frames: [Frame], pitch: EnginePitchHistory?, in window: Range<Double>,
                           after last: Double, matches: [SoundMatch], engine: Bool, rate: Double,
                           permitPitch: Bool = true) -> [Event] {
            guard let label = matches.first(where: { $0.kind.isMovingSource })?.kind ?? (engine ? .vehicle : nil)
            else { return [] }
            let samples = frames.filter {
                $0.time >= window.lowerBound - 0.28 && $0.time < window.upperBound && $0.sourceTime > last + 0.06
            }
            let width = 8
            guard samples.count >= 7 * width else { return [] }
            let groups = stride(from: 0, to: samples.count - width + 1, by: width).map { samples[$0..<($0 + width)] }
            let energy = groups.map { group in
                group.reduce(0.0) { $0 + max($1.level, $1.effectsBass * 1.35) } / Double(width)
            }
            guard let peak = energy.indices.max(by: { energy[$0] < energy[$1] }),
                  peak >= 3, peak + 3 < groups.count, energy[peak] > 0.044 else { return [] }
            let height = energy[peak]
            let start = (max(0, peak - 9)..<peak).last { energy[$0] < height * 0.28 } ?? max(0, peak - 9)
            let end = ((peak + 1)...min(groups.count - 1, peak + 9)).first { energy[$0] < height * 0.28 }
                ?? min(groups.count - 1, peak + 9)
            guard peak - start >= 3, end - peak >= 3, energy[start] < height * 0.65, energy[end] < height * 0.65,
                  energy[peak - 1] > height * 0.48, energy[peak + 1] > height * 0.48 else { return [] }
            let before = groups[peak - 2]
            let after = groups[peak + 2]
            func change(_ feature: (Frame) -> Double?) -> Double {
                let a = before.compactMap(feature)
                let b = after.compactMap(feature)
                guard a.count >= width / 2 && b.count >= width / 2 else { return 0 }
                return abs(a.reduce(0, +) / Double(a.count) - b.reduce(0, +) / Double(b.count))
            }
            let across = change { $0.spatial?.pan.map(Double.init) } > 0.55
            let depth = change { $0.spatial?.depth } > 0.55
            let centre = samples[peak * width + width / 2]
            var drop = false
            if permitPitch && !across && !depth, let early = pitch?.frequency(at: centre.time - 0.08),
               let late = pitch?.frequency(at: centre.time + 0.08) {
                drop = (0.65...0.94).contains(late / early)
            }
            guard across || depth || drop else { return [] }
            let force = Float(min(0.75, 0.32 + height * 1.6))
            let positions = Array(samples[(start * width)..<((end + 1) * width)])
            let event = Event(sourceTime: positions[0].sourceTime, kind: label, intensity: force, pan: centre.spatial?.pan)
            let duration = Double(positions.count) * AudioEnvelope.frameDuration
            return blocks(positions, event: event, texture: .pass, elapsed: 0, rate: rate, ended: true) { frame, elapsed in
                let relative = max(frame.level, frame.effectsBass * 1.35) / height
                let near = max(0, 1 - abs(frame.time - centre.time) / 0.085)
                let gain = min(1, relative * 0.74 + 0.26 * near)
                return (Float(gain), Float(0.26 + 0.39 * near + 0.12 * (1 - elapsed / duration)))
            }
        }

        /// Regular low-mid impacts on top of a verified engine. Each tap uses
        /// the original PCM onset. Do not quantize to a synthetic repeating rate.
        /// A rhythmic centre (voices, switches in a cabin) is poor evidence
        /// of road contact. Require energy outside it near most of the taps.
        static func spatialSupport(_ event: Event, in frames: [Frame]) -> Bool {
            guard case .strikes(let taps) = event.shape else { return false }
            var supported = 0
            var cursor = 0
            for tap in taps {
                let time = event.sourceTime + tap.offset
                while cursor < frames.count, frames[cursor].sourceTime < time - 0.055 { cursor += 1 }
                var front = 0.0, rear = 0.0, bass = 0.0, count = 0
                for frame in frames[cursor...] {
                    if frame.sourceTime >= time + 0.035 { break }
                    guard let pos = frame.spatial else { continue }
                    front += pos.front
                    rear += pos.surround
                    bass += pos.lfe
                    count += 1
                }
                guard count > 3 else { continue }
                front /= Double(count)
                rear /= Double(count)
                bass /= Double(count)
                let wide = rear >= min(0.045, max(0.02, front / 3))
                if (wide && (bass > 0.015 || front > 0.08)) || (front > 0.13 && bass > 0.04) {
                    supported += 1
                }
            }
            return supported * 2 >= taps.count && supported >= min(2, taps.count)
        }

        /// A wheel entering water leaves a brief bright wash rather than
        /// regular kerb taps. Keep its onset and measured, uneven decay.
        static func spray(_ frames: [Frame], in window: Range<Double>, after last: Double, rate: Double,
                          accents: [Double]) -> [Event] {
            let speed = max(0.5, rate)
            let samples = frames.filter { window.contains($0.time) && $0.sourceTime > last + 0.70 * speed }
            guard let start = samples.indices.first(where: { i in
                let f = samples[i]
                return f.treble >= max(0.045, 1.56 * f.trebleBed) && f.level >= max(0.09, f.levelBed * 1.15)
                    && (f.spatial?.surroundHigh ?? 0) > 0.014 && f.edge >= 1.18
                    && !accents.contains { abs($0 - f.sourceTime) < 0.075 * speed }
            }) else { return [] }
            let part = Array(samples[start...].prefix(max(1, Int(58 * speed))))
            guard let first = part.first, part.count >= 16,
                  part.count(where: { $0.treble > 0.032 }) * 2 >= part.count else { return [] }
            let peak = part.map(\.treble).max() ?? 0.045
            let intensity = Float(min(0.45, 0.16 + 0.55 * sqrt(peak)))
            let event = Event(sourceTime: first.sourceTime, kind: .sound(.splash), intensity: intensity,
                              pan: first.pan(for: .trebleImpact))
            return blocks(part, event: event, texture: .spray, elapsed: 0, rate: rate, ended: true,
                          accents: accents) { frame, elapsed in
                let texture = min(1, frame.treble / max(0.01, peak))
                return (Float(texture * exp(-elapsed * 4 / speed)), Float(0.48 + 0.38 * texture))
            }
        }

        private mutating func surface(_ samples: [Frame], in window: Range<Double>, rate: Double,
                                      detections: [Detection], multichannel: Bool, moving: Bool,
                                      speech: Double) -> Event? {
            let competing = detections.flatMap { d -> [Double] in
                if d.event.kind == .shatter { return [d.frameTime] }
                guard d.event.kind == .crack else { return [] }
                if case .strikes(let hits) = d.event.shape { return hits.map { d.frameTime + $0.offset } }
                return [d.frameTime]
            }
            if !competing.isEmpty {
                roadPeriod = nil
                guard moving && multichannel else { return nil }
            }
            let frames = competing.isEmpty ? samples : samples.filter { f in
                window.contains(f.time) && !competing.contains { abs(f.time - $0) < 0.055 * rate }
            }
            let regular = Self.curb(frames, in: window, after: lastCurb, rate: rate,
                                    previousPeriod: roadPeriod, expiry: roadExpiry)
            let allowRough = moving && speech < 0.32
            guard let event = regular ?? (allowRough ? Self.roughSurface(frames, in: window, after: lastCurb, rate: rate) : nil),
                  case .strikes(let taps) = event.shape, let end = taps.last else { return nil }
            if multichannel && (speech >= 0.50 || !Self.spatialSupport(event, in: samples)) {
                roadRejection = speech >= 0.50 ? "speech" : "noSpatialSupport"
                roadPeriod = nil
                return nil
            }
            lastCurb = event.sourceTime + end.offset
            if regular == nil {
                roadPeriod = nil
            } else if taps.count >= 3 {
                roadPeriod = end.offset - taps[taps.count - 2].offset
                roadExpiry = lastCurb + 0.29
            }
            return event
        }

        static func curb(_ frames: [Frame], in window: Range<Double>, after last: Double, rate: Double,
                         previousPeriod: Double? = nil, expiry: Double = -.infinity) -> Event? {
            var run: [Frame] = []
            let minGap = max(0.036, 0.043 * rate)
            let span = 0.36 * rate
            for frame in frames where window.contains(frame.time) && frame.sourceTime > last + minGap {
                guard frame.isCurbCandidate else { continue }
                if let prior = run.last {
                    let dt = frame.sourceTime - prior.sourceTime
                    if dt < minGap { continue }
                    let rhythm = run.count > 1 ? prior.sourceTime - run[run.count - 2].sourceTime : dt
                    if dt > 0.14 || abs(dt - rhythm) > 0.24 * rhythm {
                        if run.count >= 3 { break }
                        run = dt <= 0.14 ? [prior] : []
                    }
                }
                if let first = run.first, frame.sourceTime - first.sourceTime > span { break }
                run.append(frame)
                if run.count >= 7 { break }
            }
            guard let first = run.first, let peak = run.map(\.level).max() else { return nil }
            // A train straddling a window can finish with just one or two
            // measured taps. A short continuation cannot extend this deadline.
            if run.count < 3 {
                guard let period = previousPeriod, let end = run.last, end.sourceTime <= expiry,
                      abs(first.sourceTime - last - period) < 0.22 * period,
                      run.count == 1 || abs(end.sourceTime - first.sourceTime - period) < 0.22 * period else { return nil }
            }
            let taps = run.map {
                let brightness = min(1, $0.treble / max(0.01, $0.level))
                return Event.Shape.Strike(offset: $0.sourceTime - first.sourceTime, level: Float($0.level / peak),
                                          sharpness: Float(0.24 + brightness * 0.45))
            }
            return Event(sourceTime: first.sourceTime, kind: .vehicle, intensity: Float(min(0.48, 0.18 + peak)),
                         shape: .strikes(taps), pan: first.pan(for: .bassRise))
        }

        /// Loose surfaces have irregular short broadband attacks. Require a
        /// group under a verified moving vehicle and give each its own colour.
        /// A single clunk or a high-frequency hiss is insufficient.
        static func roughSurface(_ frames: [Frame], in window: Range<Double>, after last: Double, rate: Double) -> Event? {
            var run = [Frame]()
            let speed = max(0.5, rate)
            for f in frames where window.contains(f.time) && f.sourceTime > last + 0.10 * speed {
                guard f.edge >= 1.32, f.level >= max(0.038, f.levelBed * 1.18),
                      f.treble >= max(0.017, 1.30 * f.trebleBed), f.bass >= max(0.009, 0.88 * f.bassBed)
                else { continue }
                if let previous = run.last, let first = run.first {
                    let gap = (f.sourceTime - previous.sourceTime) / speed
                    if gap < 0.044 { continue }
                    if gap > 0.16 || f.sourceTime - first.sourceTime > 0.34 * speed {
                        if run.count >= 3 { break }
                        run.removeAll(keepingCapacity: true)
                    }
                }
                run.append(f)
                if run.count >= 6 { break }
            }
            guard run.count >= 3, let first = run.first, first.sourceTime > last + 0.36 * speed else { return nil }
            let excess = run.map { max(0, $0.treble - $0.trebleBed) }
            guard let peak = excess.max(), peak > 0.021 else { return nil }
            let taps = zip(run, excess).map { frame, value in
                let high = min(1, frame.treble / max(0.015, frame.level))
                return Event.Shape.Strike(offset: frame.sourceTime - first.sourceTime,
                    level: Float(0.30 + 0.70 * sqrt(value / peak)), sharpness: Float(0.61 + 0.33 * high))
            }
            return Event(sourceTime: first.sourceTime, kind: .vehicle,
                         intensity: Float(min(0.38, 0.16 + 0.65 * sqrt(peak))),
                         shape: .strikes(taps), pan: first.pan(for: .trebleImpact))
        }

        struct Response {
            let event: Event
            let source: Detection.Source
            let texture: Event.Contour.Texture
            private let start: Double
            private let floor: Double
            private let reference: Double
            private let limit: Double
            private let bassFloor: Double
            private var next: Double
            private var lastAudible: Double
            private var lastTap = -Double.infinity
            private(set) var active = true

            init?(_ detection: Detection, frames: [Frame]) {
                let event = detection.event
                switch event.kind {
                case .impact, .blast, .shatter, .skid, .sound(.crushing): break
                default: return nil
                }
                let start = detection.frameTime
                let attack = frames.filter { $0.time >= start && $0.time < start + 0.095 }
                guard let first = attack.first, let peak = attack.max(by: { $0.level < $1.level }) else { return nil }
                self.event = event
                self.start = start
                self.next = start
                lastAudible = start
                source = detection.source

                bassFloor = max(0.010, first.effectsBassBed * 1.15, peak.effectsBass * 0.095)
                let brightness = peak.treble / max(0.012, peak.level)
                let weight = peak.effectsBass / max(0.012, peak.level)
                let ringing = attack.filter { $0.time > peak.time + 0.015 && $0.treble > max(first.trebleBed * 1.55, peak.treble * 0.2) }
                let texture: Event.Contour.Texture
                switch event.kind {
                case .blast: texture = .shock
                case .skid: texture = .skid
                case .shatter: texture = .glass
                case .sound(.crushing): texture = .crush
                default:
                    if brightness > 0.44 && ringing.count >= 9 && weight < 0.18 {
                        texture = .scrape
                    } else if brightness > 0.32 && (ringing.count >= 2 || peak.edge > 3.2) {
                        texture = .metal
                    } else if weight > 0.29 && brightness > 0.18 {
                        texture = .crush
                    } else if weight >= 0.21 && peak.level >= 0.07 {
                        texture = .body
                    } else {
                        texture = .muted
                    }
                }
                self.texture = texture
                switch texture {
                case .shock: limit = detection.compactBlast ? 0.28 : 1.65
                case .skid, .scrape: limit = 1.40
                case .crush: limit = 0.96
                case .glass: limit = 0.65
                case .metal, .body: limit = 0.56
                case .muted: limit = 0.105
                case .pass, .spray: return nil
                }
                let crest = attack.reduce(0.0) { max($0, Self.energy($1, texture)) }
                let baseline = Self.energy(first, texture, background: true)
                floor = min(baseline * 1.15, crest * 0.68)
                reference = max(0.008, crest - floor)
            }

            private static func energy(_ frame: Frame, _ texture: Event.Contour.Texture,
                                       background: Bool = false) -> Double {
                let level = background ? frame.levelBed : frame.level
                let high = background ? frame.trebleBed : frame.treble
                let bass = background ? frame.effectsBassBed : frame.effectsBass
                switch texture {
                case .shock, .body: return max(level * 0.63, bass * 1.75)
                case .glass, .scrape, .skid: return high
                case .metal: return max(high, level * 0.42)
                case .crush: return max(bass * 1.4, high * 1.5, level * 0.78)
                default: return level
                }
            }

            mutating func read(_ frames: [Frame], until end: Double, rate: Double, accents: [Double]) -> [Event] {
                guard active else { return [] }
                var part: [Frame] = []
                let epsilon = 0.000_1
                let gap: Double = switch texture {
                case .glass: 0.105
                case .skid, .scrape, .shock, .crush: 0.065
                default: 0.035
                }
                for frame in frames where frame.time >= next - epsilon && frame.time < end - epsilon {
                    let elapsed = frame.time - start
                    if frame.time - next > 0.015 || elapsed >= limit {
                        active = false
                        break
                    }
                    let level = Self.energy(frame, texture)
                    // Speech or music following a blast cannot carry its low tail.
                    let hasBody = texture != .shock || elapsed < 0.22 || frame.effectsBass >= bassFloor
                    let audible = hasBody && level > floor + reference * 0.105
                    if audible { lastAudible = frame.time }
                    if frame.time - lastAudible > gap {
                        active = false
                        break
                    }
                    part.append(frame)
                    next = frame.time + AudioEnvelope.frameDuration
                }
                guard let first = part.first else {
                    if end > next + 0.02 { active = false }
                    return []
                }
                let elapsed = first.time - start
                let result = blocks(part, event: event, texture: texture, elapsed: elapsed,
                                    rate: rate, ended: !active, previousTap: lastTap, accents: accents) { frame, age in
                    let value = min(1, max(0, (Self.energy(frame, texture) - floor) / reference))
                    let bright = min(1, frame.treble / max(0.01, frame.level))
                    let decay = min(1, (limit - age) / 0.09)
                    let level: Double
                    let sharpness: Double
                    switch texture {
                    case .shock:
                        level = value * (age < 0.09 ? 1 : 0.74) * exp(-age * 0.62)
                        sharpness = 0.10 + 0.25 * bright
                    case .metal:
                        level = value * 0.55
                        sharpness = 0.66 + 0.31 * bright
                    case .body:
                        level = value * 0.86
                        sharpness = 0.18 + 0.26 * bright
                    case .crush:
                        level = value * 0.83
                        sharpness = 0.32 + 0.55 * bright
                    case .glass:
                        level = value * 0.31
                        sharpness = 0.75 + 0.23 * bright
                    case .skid, .scrape:
                        let slip = max(0, min(1, frame.treble / max(0.01, frame.trebleBed) - 1))
                        level = value * (0.50 + slip * 0.20)
                        sharpness = 0.39 + 0.38 * bright + 0.19 * slip
                    case .muted, .pass, .spray:
                        level = value * 0.40
                        sharpness = 0.16
                    }
                    return (Float(level * decay), Float(sharpness))
                }
                for block in result {
                    if case .contour(let wave) = block.shape, let tap = wave.taps.last {
                        lastTap = block.sourceTime + tap.offset
                    }
                }
                return result
            }
        }

        // Limit each player to a fraction of a second even on slow playback.
        // Taps preserve individual PTS, while continuous texture is sampled at ~20 ms.
        private static func blocks(_ samples: [Frame], event: Event, texture: Event.Contour.Texture,
                                   elapsed: Double, rate: Double, ended: Bool,
                                   previousTap: Double = -.infinity, accents: [Double] = [],
                                   value: (Frame, Double) -> (Float, Float)) -> [Event] {
            guard !samples.isEmpty else { return [] }
            let frame = AudioEnvelope.frameDuration
            let maxCount = max(1, Int(0.32 * max(0.5, rate) / frame))
            let blockCount = (samples.count + maxCount - 1) / maxCount
            let count = (samples.count + blockCount - 1) / blockCount
            var events: [Event] = []
            var lastTap = previousTap
            let percussive = texture != .pass && texture != .skid
            for index in stride(from: 0, to: samples.count, by: count) {
                let end = min(index + count, samples.count)
                let first = samples[index]
                let duration = Double(end - index) * frame
                let continuation = index > 0 || elapsed > 0.0001
                let steps = min(24, max(1, Int((duration / 0.020).rounded())))
                var levels: [Float] = []
                var sharpness: [Float] = []
                var taps: [Event.Shape.Strike] = []
                for step in 0...steps {
                    let anchor = min(samples.count - 1, index + (end - index) * step / steps)
                    let bin = max(1, (end - index + steps - 1) / steps)
                    let bucket = samples[anchor..<min(samples.count, anchor + bin)]
                    var level: Float = 0
                    var colour: Float = 0
                    for sample in bucket {
                        let point = value(sample, elapsed + sample.time - samples[0].time)
                        level = max(level, point.0)
                        colour += point.1
                    }
                    levels.append(level)
                    sharpness.append(colour / Float(bucket.count))
                }
                if ended && end == samples.count { levels[steps] = 0 }
                if !continuation && percussive {
                    taps.append(.init(offset: 0, level: texture == .muted ? 0.62 : 1))
                    lastTap = first.sourceTime
                    levels[0] = texture == .muted ? 0.66 : 1
                }
                if percussive && texture != .muted {
                    for sample in samples[index..<end] {
                        let offset = sample.sourceTime - first.sourceTime
                        guard (0..<duration).contains(offset), taps.count < 4,
                              sample.sourceTime - lastTap >= max(0.045, 0.052 * rate),
                              sample.edge > 1.72, sample.level > max(0.036, sample.levelBed * 1.56),
                              !accents.contains(where: { abs($0 - sample.sourceTime) < 0.042 * rate }) else { continue }
                        let point = value(sample, elapsed + sample.time - samples[0].time)
                        guard point.0 > 0.14 else { continue }
                        taps.append(.init(offset: offset, level: min(0.72, point.0 + 0.22)))
                        lastTap = sample.sourceTime
                    }
                }
                guard !taps.isEmpty || levels.contains(where: { $0 > 0.025 }) else { continue }
                let shape = Event.Contour(texture: texture, isContinuation: continuation, duration: duration,
                                          levels: levels, sharpness: sharpness, taps: taps)
                events.append(Event(sourceTime: first.sourceTime, kind: event.kind, intensity: event.intensity,
                                    shape: .contour(shape), pan: first.spatial?.pan ?? event.pan,
                                    isCompactBlast: event.isCompactBlast))
            }
            return events
        }
    }
}

private extension PlaybackHapticEvent.Kind {
    nonisolated var isMovingSource: Bool {
        switch self {
        case .vehicle, .engine, .sound(.truck), .sound(.train), .sound(.airplane),
             .sound(.motorboat), .sound(.whoosh): true
        default: false
        }
    }
}
