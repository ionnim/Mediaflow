import CoreHaptics

nonisolated enum PlaybackHapticMix {
    static let attack = 0.022
    static let release = 0.135

    /// Compress the less prominent foreground sound only while another
    /// command overlaps it. Preserve contrast for spatially separated hits.
    static func foregroundGain(_ event: PlaybackHapticEvent, overlapping: [PlaybackHapticEvent]) -> Float {
        guard !event.isBed, !event.isRoadTexture else { return 1 }
        var masking: Float = 0
        for other in overlapping where !other.isBed && !other.isRoadTexture && !other.isContinuation {
            guard other.priority > event.priority ||
                    (other.priority == event.priority && other.intensity >= event.intensity) else { continue }
            let distance = abs((event.pan ?? 0) - (other.pan ?? 0))
            let similar = other.kind.onset == event.kind.onset
            let weight: Float = event.isBurst && other.isLowBody ? 0.14
                : event.isContinuation ? 0.62 : (similar ? 0.46 : 0.30)
            let spatial: Float = distance > 0.70 ? 0.55 : 1
            masking = max(masking, weight * spatial * other.intensity)
        }
        return max(0.40, 1 - masking)
    }

    /// Keep a blast's low body under a salvo. A transient at the same instant
    /// belongs to the shot only. Shape the rumble between its actual taps,
    /// including when the burst was queued after the blast was classified.
    static func lowBody(_ event: PlaybackHapticEvent, accents: [PlaybackHapticEvent],
                        rate: Double) -> PlaybackHapticEvent {
        guard event.isLowBody, case .contour(let wave) = event.shape else { return event }
        let speed = max(0.5, rate)
        let shots = accents.flatMap { other -> [Double] in
            guard other.isBurst, case .strikes(let taps) = other.shape else { return [] }
            let start = other.sourceTime - event.sourceTime
            guard start + other.lastCrackOffset >= -0.06 * speed, start <= wave.duration + 0.04 * speed else { return [] }
            return taps.map { start + $0.offset }
        }
        guard !shots.isEmpty else { return event }
        let taps = wave.taps.filter { tap in !shots.contains { abs($0 - tap.offset) < 0.043 * speed } }
        let step = wave.duration / Double(max(1, wave.levels.count - 1))
        let body = wave.levels.enumerated().map { index, level in
            let t = step * Double(index)
            let gain = shots.reduce(1.0) { gain, onset in
                let delta = (t - onset) / speed
                return min(gain, 0.38 + 0.62 * abs(delta) / (delta < 0 ? 0.024 : 0.058))
            }
            return level * Float(gain)
        }
        let mixed = PlaybackHapticEvent.Contour(texture: wave.texture, isContinuation: wave.isContinuation,
            duration: wave.duration, levels: body, sharpness: wave.sharpness, taps: taps)
        return PlaybackHapticEvent(sourceTime: event.sourceTime, kind: event.kind, intensity: event.intensity,
                                   shape: .contour(mixed), pan: event.pan, isCompactBlast: event.isCompactBlast)
    }

    /// Duck only the road taps that would mask an attack. Preserve their original
    /// offsets and restore the road over the next 90 ms, including between attacks.
    static func roadTexture(_ road: PlaybackHapticEvent, accents: [PlaybackHapticEvent],
                            rate: Double) -> PlaybackHapticEvent? {
        guard road.isRoadTexture, case .strikes(let taps) = road.shape else { return road }
        let speed = max(0.5, rate)
        var shots = [Double]()
        let attacks: [Double] = accents.flatMap { accent -> [Double] in
            guard !accent.isRoadTexture, !accent.isBed, !accent.isContinuation else { return [] }
            let start = (accent.sourceTime - road.sourceTime) / speed
            guard start >= -PlaybackHapticEvent.maximumPatternDuration - 0.09,
                  start <= (taps.last?.offset ?? 0) / speed + 0.04 else { return [] }
            if case .strikes(let strikes) = accent.shape {
                if accent.isBurst {
                    shots += strikes.map { accent.sourceTime - road.sourceTime + $0.offset }
                }
                return strikes.map { start + $0.offset / speed }
            }
            return [start]
        }
        guard !attacks.isEmpty else { return road }
        // Adjacent classifier windows may report the same salvo as road
        // texture. Reject only a full duplicate, within two 5 ms source
        // frames, after all pending and playing bursts are known.
        if taps.count >= 3, shots.count >= taps.count,
           taps.allSatisfy({ tap in shots.contains { abs($0 - tap.offset) <= 0.010_001 } }) {
            return nil
        }
        let values = taps.map { tap in
            let time = tap.offset / speed
            let gain = attacks.reduce(1.0) { previous, attack in
                let delta = time - attack
                let distance = delta < 0 ? -delta / 0.04 : delta / 0.09
                return min(previous, 0.22 + 0.78 * distance)
            }
            return PlaybackHapticEvent.Shape.Strike(offset: tap.offset, level: tap.level * Float(gain),
                                                    sharpness: tap.sharpness)
        }
        return PlaybackHapticEvent(sourceTime: road.sourceTime, kind: road.kind, intensity: road.intensity,
                                   shape: .strikes(values), pan: road.pan)
    }

    struct Duck: Equatable {
        let start: Double
        let hold: Double
        let minimumGain: Float

        init?(event: PlaybackHapticEvent, start: Double, rate: Double, bed: PlaybackHapticEvent? = nil) {
            if case .engineBed(let duration, let levels, _) = event.shape {
                guard let bed, bed.isBed, bed.kind != event.kind,
                      let peak = levels.max(), peak > 0.10 else { return nil }
                self.start = start
                hold = duration / max(0.5, rate)
                // Reserve a little extra space for the rotor's pulsed texture.
                minimumGain = 1 - min(0.28, peak * (bed.isRotor ? 0.14 : 0.24))
                return
            }
            guard event.priority > 0 else { return nil }
            let weight = event.intensity + (event.kind.priority == 2 ? 0.07 : 0)
            guard weight >= 0.56 else { return nil }
            self.start = start
            hold = event.lastCrackOffset / max(0.5, rate) + (event.kind.priority == 2 ? 0.08 : 0.035)
            minimumGain = max(0.37, 1 - (weight - 0.43) * 1.15)
        }

        var begins: Double { start - attack }
        var ends: Double { start + hold + release }

        func gain(at time: Double) -> Float {
            if time < start {
                let progress = min(1, max(0, (time - begins) / attack))
                return 1 - (1 - minimumGain) * Float(progress)
            }
            let progress = min(1, max(0, (time - start - hold) / release))
            return minimumGain + (1 - minimumGain) * Float(progress)
        }
    }

    struct Point: Equatable {
        let time: Double
        let level: Float
    }

    static func level(in levels: [Float], at progress: Double) -> Float {
        guard !levels.isEmpty else { return 0 }
        let position = min(1, max(0, progress)) * Double(levels.count - 1)
        let lower = Int(position)
        let upper = min(levels.count - 1, lower + 1)
        return levels[lower] + (levels[upper] - levels[lower]) * Float(position - Double(lower))
    }

    static func bedCurve(levels: [Float], duration: Double, offset: Double = 0, ducks: [Duck] = []) -> [Point] {
        guard duration > offset else { return [] }
        let ducks = ducks.filter { $0.ends > offset && $0.begins < duration }
        let intervals = max(1, levels.count - 1)
        var times = [offset, duration]
        times += (1..<intervals).map { duration * Double($0) / Double(intervals) }.filter { $0 > offset }
        for duck in ducks {
            times += [duck.begins, duck.start, duck.start + duck.hold, duck.ends].filter { $0 > offset && $0 < duration }
        }
        return Set(times).sorted().map { time in
            let gain = ducks.reduce(Float(1)) { min($0, $1.gain(at: time)) }
            return Point(time: time - offset, level: level(in: levels, at: time / duration) * gain)
        }
    }
}

nonisolated enum PlaybackHapticPattern {
    static func make(for event: PlaybackHapticEvent, rate: Double,
                     strength: PlaybackHapticStrength = .medium, mixGain: Float = 1,
                     engineDucks: [PlaybackHapticMix.Duck] = []) throws -> CHHapticPattern {
        let speed = max(0.5, rate)
        let intensity = strength.intensity(for: event.intensity) * mixGain

        func pulse(_ level: Float = 1, sharpness: Float, at time: Double = 0) -> CHHapticEvent {
            CHHapticEvent(eventType: .hapticTransient, parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity * level),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness)
            ], relativeTime: time / speed)
        }

        func taps(_ events: CHHapticEvent...) throws -> CHHapticPattern {
            try CHHapticPattern(events: events, parameters: [])
        }

        func rumble(_ seconds: Double, sharpness: Float, levels: [(position: Double, level: Float)],
                    gain: Float = 0.8, attack: [CHHapticEvent] = []) throws -> CHHapticPattern {
            let duration = min(PlaybackHapticEvent.maximumPatternDuration, seconds / speed)
            let continuous = CHHapticEvent(eventType: .hapticContinuous, parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity * gain),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness)
            ], relativeTime: 0, duration: duration)
            let envelope = CHHapticParameterCurve(parameterID: .hapticIntensityControl,
                                                  controlPoints: levels.map {
                .init(relativeTime: $0.position * duration, value: $0.level)
            }, relativeTime: 0)
            return try CHHapticPattern(events: attack + [continuous], parameterCurves: [envelope])
        }

        if let shape = event.shape {
            switch shape {
            case .contour(let wave):
                let duration = min(PlaybackHapticEvent.maximumPatternDuration, wave.duration / speed)
                let continuous = CHHapticEvent(eventType: .hapticContinuous, parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity * 0.79),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.5)
                ], relativeTime: 0, duration: duration)
                let taps = wave.taps.map { tap in
                    let sharpness: Float = switch wave.texture {
                    case .glass, .metal: 0.86
                    case .muted: 0.37
                    case .crush, .scrape: 0.72
                    default: 0.67
                    }
                    return pulse(tap.level, sharpness: sharpness, at: tap.offset)
                }
                let levels = bedIntensityCurve(levels: wave.levels, duration: duration, ducks: [])
                let intervals = Double(max(1, wave.sharpness.count - 1))
                let texture = CHHapticParameterCurve(parameterID: .hapticSharpnessControl,
                    controlPoints: wave.sharpness.enumerated().map {
                        .init(relativeTime: Double($0.offset) / intervals * duration, value: $0.element - 0.5)
                    }, relativeTime: 0)
                return try CHHapticPattern(events: taps + [continuous], parameterCurves: [levels, texture])
            case .engineBed(let sourceDuration, let levels, let sharpness):
                let duration = min(PlaybackHapticEvent.maximumPatternDuration, sourceDuration / speed)
                let continuous = CHHapticEvent(eventType: .hapticContinuous, parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.3)
                ], relativeTime: 0, duration: duration)
                let levels = bedIntensityCurve(levels: levels, duration: duration, ducks: engineDucks)
                let intervals = Double(max(1, sharpness.count - 1))
                let texture = CHHapticParameterCurve(parameterID: .hapticSharpnessControl, controlPoints:
                    sharpness.enumerated().map { .init(relativeTime: Double($0.offset) / intervals * duration,
                                                      value: $0.element - 0.3) }, relativeTime: 0)
                return try CHHapticPattern(events: [continuous], parameterCurves: [levels, texture])
            case .explosion(let duration, let levels, let attackSharpness):
                let last = Double(max(1, levels.count - 1))
                let envelope = levels.enumerated().map { (position: Double($0.offset) / last, level: $0.element) }
                return try rumble(duration, sharpness: event.kind == .impact ? 0.35 : 0.22, levels: envelope,
                                  attack: [pulse(sharpness: attackSharpness)])
            case .strikes(let strikes):
                let strikes = strikes.prefix { $0.offset / speed <= PlaybackHapticEvent.maximumPatternDuration }
                if event.kind == .crack {
                    let sustained = strikes.count >= 3
                    let gain: Float = sustained ? 0.9 : 1
                    let shots = strikes.map {
                        pulse($0.level * gain, sharpness: $0.sharpness ?? (0.82 + 0.16 * $0.level), at: $0.offset)
                    }
                    let colours = strikes.compactMap(\.sharpness)
                    let weight = colours.isEmpty ? 0 : min(1, max(0, (0.93 - colours.reduce(0, +) / Float(colours.count)) / 0.34))
                    if let last = strikes.last, sustained || weight > (strikes.count == 2 ? 0.36 : 0.66) {
                        let duration = last.offset + PlaybackHapticEvent.crackRelease * speed
                        // Keep the recoil quiet between measured onsets so a
                        // continuous player never turns a salvo into a buzz.
                        var recoil = [(position: Double, level: Float)]()
                        for (i, shot) in strikes.enumerated() {
                            if i > 0 {
                                let previous = strikes[i - 1]
                                let valley = previous.offset + (shot.offset - previous.offset) * 0.62
                                recoil.append((valley / duration, 0.36))
                            }
                            recoil.append((shot.offset / duration, 1))
                        }
                        recoil.append((1, 0))
                        return try rumble(duration, sharpness: 0.30,
                                          levels: recoil, gain: colours.isEmpty ? 0.18 : 0.15 + 0.10 * weight, attack: shots)
                    }
                    return try CHHapticPattern(events: shots, parameters: [])
                }
                let sharpness: Float = switch event.kind.onset {
                case .sharpImpact, .trebleImpact: 0.91
                case .cadence: 0.38
                default: 0.72
                }
                let taps = strikes.map {
                    pulse($0.level, sharpness: $0.sharpness ?? sharpness, at: $0.offset)
                }
                return try CHHapticPattern(events: taps, parameters: [])
            }
        }

        switch event.kind {
        case .impact:
            return try taps(pulse(sharpness: 0.78))
        case .crack:
            return try taps(pulse(sharpness: 0.98))
        case .shatter:
            return try taps(pulse(0.86, sharpness: 0.92), pulse(0.58, sharpness: 0.85, at: 0.040),
                            pulse(0.37, sharpness: 0.76, at: 0.087), pulse(0.24, sharpness: 0.68, at: 0.135))
        case .blast:
            return try rumble(0.36, sharpness: 0.22, levels: [(0, 1), (0.31, 0.65), (1, 0)],
                              attack: [pulse(sharpness: 0.42)])
        case .vehicle:
            return try rumble(0.31, sharpness: 0.16, levels: [(0, 0.25), (0.31, 0.85), (1, 0)])
        case .engine:
            return try rumble(0.38, sharpness: 0.30, levels: [(0, 0.20), (0.42, 0.48), (0.81, 1), (1, 0)])
        case .skid:
            return try rumble(0.23, sharpness: 0.66,
                              levels: [(0, 0.60), (0.22, 0.96), (0.51, 0.40), (0.72, 0.68), (1, 0)])
        case .sound(let sound):
            switch sound {
            case .knock:
                return try taps(pulse(0.78, sharpness: 0.53), pulse(0.50, sharpness: 0.44, at: 0.115))
            case .hammer:
                return try taps(pulse(sharpness: 0.91), pulse(0.52, sharpness: 0.74, at: 0.029))
            case .crushing:
                return try rumble(0.25, sharpness: 0.63,
                                  levels: [(0, 0.34), (0.24, 0.86), (0.48, 0.36), (0.67, 0.77), (1, 0)],
                                  attack: [pulse(0.52, sharpness: 0.67), pulse(0.32, sharpness: 0.87, at: 0.11)])
            case .choppingWood:
                return try taps(pulse(0.95, sharpness: 0.68), pulse(0.42, sharpness: 0.91, at: 0.059))
            case .glassClink:
                return try taps(pulse(0.45, sharpness: 0.98), pulse(0.23, sharpness: 0.92, at: 0.049))
            case .keysJangling:
                return try taps(pulse(0.43, sharpness: 0.88), pulse(0.24, sharpness: 0.98, at: 0.031),
                                pulse(0.36, sharpness: 0.83, at: 0.072), pulse(0.14, sharpness: 0.91, at: 0.121))
            case .drawer:
                return try taps(pulse(0.58, sharpness: 0.40), pulse(0.26, sharpness: 0.55, at: 0.036),
                                pulse(0.45, sharpness: 0.31, at: 0.102))
            case .slidingDoor:
                return try rumble(0.32, sharpness: 0.34,
                                  levels: [(0, 0.17), (0.34, 0.66), (0.70, 0.52), (1, 0)],
                                  attack: [pulse(0.48, sharpness: 0.37, at: 0.188)])
            case .walking:
                return try taps(pulse(0.66, sharpness: 0.28), pulse(0.53, sharpness: 0.25, at: 0.20))
            case .running:
                return try taps(pulse(0.90, sharpness: 0.46), pulse(0.70, sharpness: 0.37, at: 0.079),
                                pulse(0.78, sharpness: 0.41, at: 0.169))
            case .hooves:
                return try taps(pulse(0.74, sharpness: 0.67), pulse(0.54, sharpness: 0.52, at: 0.038),
                                pulse(0.67, sharpness: 0.61, at: 0.121), pulse(0.46, sharpness: 0.50, at: 0.161))
            case .dogBark:
                return try rumble(0.13, sharpness: 0.51, levels: [(0, 0.75), (0.45, 0.54), (0.76, 0.66), (1, 0)],
                                  attack: [pulse(0.67, sharpness: 0.63)])
            case .thunder:
                return try rumble(0.41, sharpness: 0.09,
                                  levels: [(0, 0.13), (0.20, 0.59), (0.43, 0.97), (0.64, 0.45), (0.78, 0.55), (1, 0)])
            case .firecracker:
                return try taps(pulse(0.90, sharpness: 1), pulse(0.31, sharpness: 0.88, at: 0.031),
                                pulse(0.17, sharpness: 0.78, at: 0.064))
            case .fireworks:
                return try rumble(0.28, sharpness: 0.29, levels: [(0, 0.76), (0.28, 0.49), (1, 0)],
                                  attack: [pulse(0.81, sharpness: 0.58), pulse(0.48, sharpness: 0.90, at: 0.070),
                                           pulse(0.33, sharpness: 0.86, at: 0.119), pulse(0.20, sharpness: 0.73, at: 0.178)])
            case .whoosh:
                return try rumble(0.19, sharpness: 0.41, levels: [(0, 0.10), (0.49, 0.90), (0.70, 0.57), (1, 0)])
            case .splash:
                return try rumble(0.16, sharpness: 0.48, levels: [(0, 0.76), (0.22, 0.53), (1, 0)],
                                  attack: [pulse(0.73, sharpness: 0.71), pulse(0.29, sharpness: 0.75, at: 0.054),
                                           pulse(0.17, sharpness: 0.67, at: 0.116)])
            case .chainsaw:
                return try rumble(0.37, sharpness: 0.62, levels: [(0, 0.30), (0.19, 0.90), (0.38, 0.62),
                                                               (0.53, 0.91), (0.69, 0.57), (0.82, 0.80), (1, 0)])
            case .drill:
                return try rumble(0.24, sharpness: 0.79,
                                  levels: [(0, 0.19), (0.22, 0.72), (0.77, 0.81), (0.88, 0.66), (1, 0)])
            case .truck:
                return try rumble(0.35, sharpness: 0.11,
                                  levels: [(0, 0.23), (0.28, 0.72), (0.53, 0.96), (0.72, 0.63), (1, 0)])
            case .airplane:
                return try rumble(0.41, sharpness: 0.14,
                                  levels: [(0, 0.16), (0.24, 0.40), (0.58, 0.94), (0.82, 0.62), (1, 0)])
            case .helicopter:
                return try rumble(0.35, sharpness: 0.31,
                                  levels: [(0, 0.28), (0.12, 0.81), (0.26, 0.32), (0.40, 0.92), (0.55, 0.40),
                                           (0.69, 0.79), (0.82, 0.28), (1, 0)])
            case .train:
                return try rumble(0.40, sharpness: 0.19,
                                  levels: [(0, 0.38), (0.37, 0.75), (0.68, 0.63), (1, 0)],
                                  attack: [pulse(0.48, sharpness: 0.60, at: 0.024),
                                           pulse(0.42, sharpness: 0.54, at: 0.104),
                                           pulse(0.36, sharpness: 0.50, at: 0.186)])
            case .engineIdling:
                return try rumble(0.31, sharpness: 0.23, levels: [(0, 0.25), (0.17, 0.67), (0.33, 0.26), (0.48, 0.63),
                                                               (0.64, 0.26), (0.78, 0.52), (1, 0)])
            case .engineKnocking:
                return try taps(pulse(0.72, sharpness: 0.42), pulse(0.49, sharpness: 0.34, at: 0.049),
                                pulse(0.63, sharpness: 0.44, at: 0.132), pulse(0.36, sharpness: 0.33, at: 0.198))
            case .motorboat:
                return try rumble(0.34, sharpness: 0.31, levels: [(0, 0.36), (0.21, 0.74), (0.35, 0.49),
                                                               (0.58, 0.88), (0.76, 0.57), (1, 0)])
            case .subway:
                return try rumble(0.38, sharpness: 0.27,
                                  levels: [(0, 0.31), (0.27, 0.73), (0.55, 0.72), (0.78, 0.48), (1, 0)],
                                  attack: [pulse(0.46, sharpness: 0.60, at: 0.030), pulse(0.40, sharpness: 0.54, at: 0.102),
                                           pulse(0.35, sharpness: 0.51, at: 0.176)])
            case .carHorn:
                return try rumble(0.14, sharpness: 0.58, levels: [(0, 0.72), (0.22, 0.91), (0.81, 0.79), (1, 0)])
            case .trainHorn:
                return try rumble(0.39, sharpness: 0.24,
                                  levels: [(0, 0.34), (0.24, 0.85), (0.48, 0.37), (0.66, 0.77), (1, 0)])
            case .siren:
                return try rumble(0.32, sharpness: 0.42, levels: [(0, 0.21), (0.30, 0.64), (0.61, 0.97), (1, 0)])
            case .policeSiren:
                return try rumble(0.33, sharpness: 0.61, levels: [(0, 0.39), (0.20, 0.84), (0.39, 0.31),
                                                               (0.64, 0.94), (0.83, 0.44), (1, 0)])
            case .doorBell:
                return try taps(pulse(0.49, sharpness: 0.74), pulse(0.31, sharpness: 0.59, at: 0.145))
            case .phoneRing:
                return try rumble(0.21, sharpness: 0.65, levels: [(0, 0.62), (0.25, 0.63), (0.35, 0.10),
                                                               (0.48, 0.72), (0.76, 0.57), (1, 0)])
            case .bicycleBell:
                return try taps(pulse(0.48, sharpness: 0.95), pulse(0.22, sharpness: 0.95, at: 0.075))
            case .trainWhistle:
                return try rumble(0.34, sharpness: 0.55, levels: [(0, 0.22), (0.31, 0.94), (0.77, 0.76), (1, 0)])
            case .foghorn:
                return try rumble(0.41, sharpness: 0.11, levels: [(0, 0.25), (0.32, 0.92), (0.65, 0.84), (1, 0)])
            case .airHorn:
                return try rumble(0.22, sharpness: 0.51, levels: [(0, 0.92), (0.48, 0.82), (1, 0)])
            case .ambulanceSiren:
                return try rumble(0.33, sharpness: 0.58, levels: [(0, 0.28), (0.35, 0.87), (0.64, 0.34), (1, 0)])
            case .fireEngineSiren:
                return try rumble(0.37, sharpness: 0.49, levels: [(0, 0.38), (0.24, 0.96), (0.71, 0.60), (1, 0)])
            case .reverseBeeps:
                return try taps(pulse(0.49, sharpness: 0.71), pulse(0.45, sharpness: 0.71, at: 0.195))
            case .saw:
                return try rumble(0.25, sharpness: 0.68, levels: [(0, 0.34), (0.29, 0.87), (0.72, 0.48), (1, 0)])
            case .lawnMower:
                return try rumble(0.32, sharpness: 0.36, levels: [(0, 0.28), (0.42, 0.72), (0.72, 0.64), (1, 0)])
            case .waterfall:
                return try rumble(0.39, sharpness: 0.26, levels: [(0, 0.26), (0.35, 0.64), (0.70, 0.60), (1, 0)])
            case .fireCrackle:
                return try taps(pulse(0.37, sharpness: 0.93), pulse(0.28, sharpness: 0.86, at: 0.052),
                                pulse(0.16, sharpness: 0.88, at: 0.117))
            }
        }
    }

    static func bedIntensityCurve(levels: [Float], duration: Double, offset: Double = 0,
                                  ducks: [PlaybackHapticMix.Duck]) -> CHHapticParameterCurve {
        let points = PlaybackHapticMix.bedCurve(levels: levels, duration: duration, offset: offset, ducks: ducks)
        return CHHapticParameterCurve(parameterID: .hapticIntensityControl, controlPoints: points.map {
            .init(relativeTime: $0.time, value: $0.level)
        }, relativeTime: 0)
    }
}
