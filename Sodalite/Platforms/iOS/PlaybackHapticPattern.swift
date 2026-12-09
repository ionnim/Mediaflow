import CoreHaptics

nonisolated enum PlaybackHapticPattern {
    static func make(for event: PlaybackHapticEvent, rate: Double,
                     strength: PlaybackHapticStrength = .medium) throws -> CHHapticPattern {
        let speed = max(0.5, rate)
        let intensity = strength.intensity(for: event.intensity)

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
                    attack: [CHHapticEvent] = []) throws -> CHHapticPattern {
            let duration = min(0.42, seconds / speed)
            let continuous = CHHapticEvent(eventType: .hapticContinuous, parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity * 0.8),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness)
            ], relativeTime: 0, duration: duration)
            let envelope = CHHapticParameterCurve(parameterID: .hapticIntensityControl,
                                                  controlPoints: levels.map {
                .init(relativeTime: $0.position * duration, value: $0.level)
            }, relativeTime: 0)
            return try CHHapticPattern(events: attack + [continuous], parameterCurves: [envelope])
        }

        switch event.kind {
        case .impact:
            return try taps(pulse(sharpness: 0.78))
        case .crack:
            return try taps(pulse(sharpness: 0.98), pulse(0.36, sharpness: 0.60, at: 0.045))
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
            }
        }
    }
}
