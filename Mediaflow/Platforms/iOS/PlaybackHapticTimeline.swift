nonisolated extension PlaybackHapticEvent {
    var isRoadTexture: Bool {
        if kind == .vehicle, case .strikes = shape { return true }
        return false
    }

    var isPass: Bool {
        if case .contour(let wave) = shape { return wave.texture == .pass && !wave.isContinuation }
        return false
    }

    var isSkidContour: Bool {
        if case .contour(let wave) = shape { return wave.texture == .skid && !wave.isContinuation }
        return false
    }

    var isBurst: Bool { kind == .crack && lastCrackOffset > 0 }

    var isLowBody: Bool {
        // A tentative low pulse can be the same shot. Only independent
        // bodies get to keep a second layer when the salvo is confirmed.
        guard !isCompactBlast, kind == .blast || kind == .impact, case .contour = shape else { return false }
        return true
    }
}

nonisolated struct PlaybackHapticTimeline {
    enum Next: Equatable {
        case wait(PlaybackHapticEvent, seconds: Double)
        case play(PlaybackHapticEvent)
    }

    private static let maximumLead = 12.0
    // At 1x each 250 ms bed block is already computed when the tap is
    // 10 s ahead. Keep the entire horizon, independent of accent density.
    static let bedCapacity = 48
    static let accentCapacity = 96
    private static let maximumLateness = 0.075
    private static let maximumCrackLateness = 0.032
    private static let crackSchedulingLead = 0.030
    private static let minimumCrackGap = 0.043
    static let minimumSpacing = 0.35
    static let schedulingLead = 0.08
    private var events: [PlaybackHapticEvent] = []
    #if DEBUG
    var recordDrop: (@Sendable (PlaybackHapticEvent, String) -> Void)?
    #endif

    private func dropped(_ event: PlaybackHapticEvent, _ reason: String) {
        #if DEBUG
        recordDrop?(event, reason)
        #endif
    }
    private(set) var generation = 0

    var pendingAccents: [PlaybackHapticEvent] { events.filter { !$0.isBed && !$0.isContinuation } }

    mutating func invalidate() {
        generation += 1
        clear()
    }

    mutating func clear() {
        #if DEBUG
        if let recordDrop { for event in events { recordDrop(event, "clear") } }
        #endif
        events.removeAll(keepingCapacity: true)
    }

    mutating func enqueue(_ newEvents: [PlaybackHapticEvent], generation: Int,
                          sourceTime: Double, rate: Double) {
        guard self.generation == generation, sourceTime.isFinite, rate.isFinite, rate > 0 else { return }
        for incoming in newEvents {
            guard incoming.sourceTime.isFinite, incoming.sourceTime <= sourceTime + Self.maximumLead else {
                dropped(incoming, "tooEarly")
                continue
            }
            guard let event = Self.playable(incoming, sourceTime: sourceTime, rate: rate) else {
                dropped(incoming, "lateAtEnqueue")
                continue
            }
            let overlaps: (PlaybackHapticEvent) -> Bool = { Self.conflicts($0, event, rate: rate) }
            guard !events.contains(where: { overlaps($0) && !Self.prefers(event, over: $0) }) else {
                dropped(event, "conflict")
                continue
            }
            #if DEBUG
            if let recordDrop { for old in events where overlaps(old) { recordDrop(old, "replaced") } }
            #endif
            events.removeAll(where: overlaps)
            // Render-tap attacks often arrive one packet at a time. Rebuild a
            // burst only while the first shot is still pending. Never delay it
            // to collect another shot, and never move the individual onsets.
            if event.kind == .crack, let index = events.lastIndex(where: { $0.kind == .crack }),
               let burst = Self.join(events[index], event, rate: rate) {
                events[index] = burst
                continue
            }
            let limit = event.isBed
                ? Int((Double(Self.bedCapacity) / min(1, max(0.5, rate))).rounded(.up)) : Self.accentCapacity
            if events.lazy.filter({ ($0.isBed == event.isBed && $0.isRotor == event.isRotor) }).count >= limit {
                guard !event.isBed, !event.isContinuation,
                      let tail = events.lastIndex(where: { $0.isContinuation }) else {
                    dropped(event, "capacity")
                    continue
                }
                dropped(events[tail], "evicted")
                events.remove(at: tail)
            }
            let slot = events.firstIndex { $0.sourceTime > event.sourceTime } ?? events.endIndex
            events.insert(event, at: slot)
        }
    }

    static func join(_ first: PlaybackHapticEvent, _ second: PlaybackHapticEvent,
                     rate: Double) -> PlaybackHapticEvent? {
        guard first.kind == .crack, second.kind == .crack,
              case .strikes(let a) = first.shape, case .strikes(let b) = second.shape,
              !a.isEmpty, !b.isEmpty, a.count + b.count <= 9 else { return nil }
        let delta = second.sourceTime - first.sourceTime
        let speed = max(0.5, rate)
        let gap = (delta - first.lastCrackOffset) / speed
        let peak = max(first.intensity, second.intensity)
        guard (0.047...0.105).contains(gap), peak > 0,
              (delta + second.lastCrackOffset) / speed + PlaybackHapticEvent.crackRelease <= PlaybackHapticEvent.maximumPatternDuration,
              abs((first.pan ?? 0) - (second.pan ?? 0)) < 0.8 else { return nil }
        func moved(_ tap: PlaybackHapticEvent.Shape.Strike, by offset: Double, gain: Float)
            -> PlaybackHapticEvent.Shape.Strike {
            .init(offset: tap.offset + offset, level: tap.level * gain / peak, sharpness: tap.sharpness)
        }
        let taps = a.map { moved($0, by: 0, gain: first.intensity) }
            + b.map { moved($0, by: delta, gain: second.intensity) }
        return PlaybackHapticEvent(sourceTime: first.sourceTime, kind: .crack, intensity: peak,
                                   shape: .strikes(taps), pan: first.pan)
    }

    mutating func next(sourceTime: Double, rate: Double) -> Next? {
        guard sourceTime.isFinite, rate.isFinite, rate > 0 else { return nil }
        while let first = events.first {
            guard let event = Self.playable(first, sourceTime: sourceTime, rate: rate) else {
                dropped(first, "lateInQueue")
                events.removeFirst()
                continue
            }
            // Trimming a burst may move its first remaining tap past another
            // onset. Keep the queue in source order before computing a wait.
            if events.count > 1, events[1].sourceTime < event.sourceTime {
                events.removeFirst()
                let slot = events.firstIndex { $0.sourceTime > event.sourceTime } ?? events.endIndex
                events.insert(event, at: slot)
                continue
            }
            events[0] = event
            let delay = (event.sourceTime - sourceTime) / rate
            let lead = Self.lead(for: event)
            return delay > lead ? .wait(event, seconds: delay - lead) : .play(event)
        }
        return nil
    }

    static func repeatSpacing(for kind: PlaybackHapticEvent.Kind) -> Double {
        switch kind {
        case .impact, .shatter, .blast: 0.18
        default: minimumSpacing
        }
    }

    static func conflicts(_ a: PlaybackHapticEvent, _ b: PlaybackHapticEvent, rate: Double) -> Bool {
        let (first, second) = a.sourceTime <= b.sourceTime ? (a, b) : (b, a)
        let gap = (second.sourceTime - first.sourceTime) / rate
        if first.isBed || second.isBed {
            return first.isBed && second.isBed && first.kind == second.kind && gap < 0.015
        }
        // A road pattern is a train of measured taps. A nearby accent masks
        // only the coincident taps, not the whole stretch of road.
        if first.isRoadTexture || second.isRoadTexture {
            guard first.isRoadTexture, second.isRoadTexture,
                  case .strikes(let taps) = first.shape else { return false }
            return gap < (taps.last?.offset ?? 0) / rate + 0.043
        }
        if first.isContinuation || second.isContinuation {
            // A new onset can interrupt a tail. Never let a secondary block
            // suppress the original onset, or restart its ducking envelope.
            if first.kind != second.kind { return false }
            if second.isContinuation { return gap < 0.003 }
            if case .contour(let wave) = first.shape { return gap < wave.duration / rate - 0.001 }
            return false
        }
        // A pass is a continuous movement, not an attack. It can coexist
        // with a discrete collision, but still replaces a generic car cue.
        if (first.isPass && second.priority > 0) || (second.isPass && first.priority > 0) { return false }
        // A measured tyre squeal and the rise/fall of a passing vehicle
        // may overlap. Only merge them at a shared attack.
        if (first.isPass && second.isSkidContour) || (second.isPass && first.isSkidContour) {
            return gap < 0.055
        }
        // A later classification can identify the body of a blast on top
        // of a measured salvo. Preserve both layers. The mixer removes any
        // coincident transient from the body before sending its contour.
        if (first.isBurst && second.isLowBody) || (second.isBurst && first.isLowBody) { return false }
        if first.kind == second.kind {
            if first.kind == .crack { return gap < first.lastCrackOffset / max(0.5, rate) + minimumCrackGap }
            return gap < repeatSpacing(for: first.kind)
        }
        if let left = first.pan, let right = second.pan, min(left, right) < -0.37, max(left, right) > 0.37 {
            return false
        }
        // Distinct, separated attacks can overlap in duration. Near-coincident
        // detections in the same part of the mix usually describe the same sound.
        return gap < (min(first.kind.priority, second.kind.priority) == 0 ? 0.12 : 0.055)
    }

    static func prefers(_ candidate: PlaybackHapticEvent, over old: PlaybackHapticEvent) -> Bool {
        // Apply this before the sound-specific rules, even if a skid or
        // glass tail came from a stronger or more distinctive source.
        if candidate.isContinuation != old.isContinuation { return !candidate.isContinuation }
        // A primary onset in the next window can be only a few milliseconds
        // away from an inferred blast. Preserve it in either arrival order.
        if !candidate.isContinuation, candidate.isCompactBlast != old.isCompactBlast {
            return !candidate.isCompactBlast
        }
        // A measured approach may arrive one analysis step after a generic
        // vehicle swell. Never let the placeholder mask that trajectory.
        if candidate.isPass && (old.kind == .vehicle || old.kind == .engine) && old.shape == nil { return true }
        if old.isPass && (candidate.kind == .vehicle || candidate.kind == .engine) && candidate.shape == nil { return false }
        if candidate.kind == .skid, old.priority == 0, old.kind != .skid { return true }
        if old.kind == .skid, candidate.priority == 0, candidate.kind != .skid { return false }
        // A full glass fracture takes precedence over a simple clink from
        // an overlapping window, regardless of which label arrived first.
        if candidate.kind == .shatter && old.kind == .sound(.glassClink) { return true }
        if old.kind == .shatter && candidate.kind == .sound(.glassClink) { return false }
        if candidate.priority != old.priority { return candidate.priority > old.priority }
        return candidate.kind != old.kind && candidate.intensity > old.intensity
    }

    static func startDelay(for event: PlaybackHapticEvent, sourceTime: Double, rate: Double) -> Double? {
        guard sourceTime.isFinite, rate.isFinite, rate > 0 else { return nil }
        let delay = (event.sourceTime - sourceTime) / rate
        // Take a fresh clock reading after creating the pattern player. Allow a small
        // change in the reading while keeping the hardware queue close to the playhead.
        let slack = event.kind == .crack ? 0.008 : 0.02
        guard delay >= -lateness(for: event), delay <= lead(for: event) + slack else { return nil }
        return max(0, delay)
    }

    private static func lead(for event: PlaybackHapticEvent) -> Double {
        // Keep at most one future player on the motor even during dense sequences.
        event.kind == .crack ? crackSchedulingLead : schedulingLead
    }

    private static func lateness(for event: PlaybackHapticEvent) -> Double {
        event.kind == .crack ? maximumCrackLateness : maximumLateness
    }

    private static func playable(_ event: PlaybackHapticEvent, sourceTime: Double, rate: Double) -> PlaybackHapticEvent? {
        func trim(_ points: [Float], duration: Double) -> [Float] {
            let elapsed = sourceTime - event.sourceTime
            let last = Double(max(1, points.count - 1))
            return points.indices.map { index in
                let time = elapsed + (duration - elapsed) * Double(index) / last
                return PlaybackHapticMix.level(in: points, at: time / duration)
            }
        }
        if case .contour(let wave) = event.shape, event.sourceTime < sourceTime,
           event.isContinuation || event.sourceTime < sourceTime - lateness(for: event) * rate {
            let elapsed = sourceTime - event.sourceTime
            let remaining = wave.duration - elapsed
            guard remaining >= 0.025 * rate else { return nil }
            let taps = wave.taps.compactMap { tap -> PlaybackHapticEvent.Shape.Strike? in
                guard tap.offset >= elapsed else { return nil }
                return .init(offset: tap.offset - elapsed, level: tap.level, sharpness: tap.sharpness)
            }
            let rest = PlaybackHapticEvent.Contour(texture: wave.texture, isContinuation: true, duration: remaining,
                                                   levels: trim(wave.levels, duration: wave.duration),
                                                   sharpness: trim(wave.sharpness, duration: wave.duration), taps: taps)
            return PlaybackHapticEvent(sourceTime: sourceTime, kind: event.kind, intensity: event.intensity,
                                       shape: .contour(rest), pan: event.pan, isCompactBlast: event.isCompactBlast)
        }
        if case .engineBed(let duration, let levels, let sharpness) = event.shape, event.sourceTime < sourceTime {
            let elapsed = sourceTime - event.sourceTime
            let remaining = duration - elapsed
            guard remaining >= 0.025 * rate, levels.count > 1 else { return nil }
            return PlaybackHapticEvent(sourceTime: sourceTime, kind: event.kind, intensity: event.intensity,
                                       shape: .engineBed(duration: remaining, levels: trim(levels, duration: duration),
                                                         sharpness: trim(sharpness, duration: duration)),
                                       pan: event.pan)
        }
        let cutoff = sourceTime - lateness(for: event) * rate
        guard event.sourceTime < cutoff else { return event }
        guard event.kind == .crack || event.isRoadTexture, case .strikes(let strikes) = event.shape,
              let first = strikes.firstIndex(where: { event.sourceTime + $0.offset >= cutoff }) else { return nil }
        // The analyser can be late for the start of a burst. Preserve the dates of the remaining shots.
        let offset = strikes[first].offset
        let remaining = strikes[first...].map {
            PlaybackHapticEvent.Shape.Strike(offset: $0.offset - offset, level: $0.level, sharpness: $0.sharpness)
        }
        return PlaybackHapticEvent(sourceTime: event.sourceTime + offset, kind: event.kind,
                                   intensity: event.intensity, shape: .strikes(remaining), pan: event.pan)
    }

    mutating func removeFirst() { events.removeFirst() }
}

/// All three timestamps are on the device's uptime axis. Media PTS identifies the
/// same sound in a repeat of the clip, while uptime makes the stages comparable.
nonisolated struct PlaybackHapticTimingTrace {
    struct MotionSample: Sendable {
        let time: Double
        let x: Double
        let y: Double
        let z: Double
    }

    struct Motion: Equatable {
        let reason: String
        var noise: Double?
        var threshold: Double?
        var peak: Double?
        var onset: Double?
        #if DEBUG
        var energyBins: [Double] = []
        #endif

        var eligible: Bool { reason == "hit" || reason == "belowThreshold" || reason == "unconfirmed" }

        var levels: [String: String] {
            var result: [String: String] = [:]
            if let noise { result["noiseMg"] = String(noise * 1000) }
            if let threshold { result["thresholdMg"] = String(threshold * 1000) }
            if let peak { result["peakMg"] = String(peak * 1000) }
            #if DEBUG
            if !energyBins.isEmpty {
                result["responseMg"] = energyBins.map { String(($0 * 1_000_000).rounded() / 1000) }.joined(separator: ",")
            }
            #endif
            return result
        }
    }

    struct Row: Equatable {
        let kind: PlaybackHapticEvent.Kind
        let sourceTime: Double
        let analysisLead: Double?
        let schedulingOffset: Double?
        let motorOffset: Double?
        var motion: Motion?
    }

    struct Report: Equatable {
        let rows: [Row]
        let analysisLead: Double?
        let schedulingOffset: Double?
        let motorOffset: Double?
        let sampleInterval: Double?
        let sampleCount: Int
        let motion: Motion

        var recognizedCount: Int { rows.count(where: { $0.analysisLead != nil }) }
        var scheduledCount: Int { rows.count(where: { $0.schedulingOffset != nil }) }
        var measuredCount: Int { rows.count(where: { $0.motorOffset != nil }) }
        var eligibleCount: Int { rows.count(where: { $0.motion?.eligible == true }) }
    }

    private struct Recognition {
        let event: PlaybackHapticEvent
        let lead: Double
    }

    private struct Command {
        let event: PlaybackHapticEvent
        let expectedAt: Double
        let scheduledAt: Double
    }

    private var recognitions: [Recognition] = []
    private var commands: [Command] = []
    private static let maximumEvents = 120

    mutating func recognize(_ event: PlaybackHapticEvent, expectedAt: Double, readyAt: Double) {
        guard !event.isBed, !event.isContinuation, recognitions.count < Self.maximumEvents else { return }
        recognitions.append(Recognition(event: event, lead: expectedAt - readyAt))
    }

    mutating func schedule(_ event: PlaybackHapticEvent, expectedAt: Double, scheduledAt: Double) {
        guard !event.isBed, !event.isContinuation, commands.count < Self.maximumEvents else { return }
        commands.append(Command(event: event, expectedAt: expectedAt, scheduledAt: scheduledAt))
    }

    private struct Change {
        let time: Double
        let elapsed: Double
        let vector: SIMD3<Double>
        var magnitude: Double { (vector * vector).sum().squareRoot() }
    }

    private func movement(_ command: Command, changes: [Change], interval: Double?, issue: String?) -> Motion {
        if let issue { return Motion(reason: issue) }
        guard let interval, interval <= 0.020 else { return Motion(reason: "slowSensor") }
        guard command.event.kind.onset.hasDistinctStrikes else { return Motion(reason: "notImpulse") }
        guard command.event.intensity >= 0.55 else { return Motion(reason: "weak") }
        let start = command.scheduledAt
        guard commands.count(where: { abs($0.scheduledAt - start) <= 0.17 }) == 1 else {
            return Motion(reason: "overlap")
        }
        let local = changes.filter { $0.time >= start - 0.16 && $0.time <= start + 0.12 }
        guard let first = local.first, first.time <= start - 0.135,
              let last = local.last, last.time >= start + 0.095 else { return Motion(reason: "edge") }
        guard local.allSatisfy({ $0.elapsed <= interval * 1.8 && $0.magnitude.isFinite }) else {
            return Motion(reason: "sampleGap")
        }
        // A 100 Hz sensor can attenuate the motor considerably. Estimate its local
        // floor from quiet samples rather than requiring two large deflections.
        let baseline = local.filter { $0.time < start }.map(\.magnitude)
        guard baseline.count >= 6, let noise = median(baseline) else { return Motion(reason: "edge") }
        let mad = median(baseline.map { abs($0 - noise) }) ?? 0
        let threshold = max(0.003, noise * 3.2, noise + 8 * mad)
        let response = local.filter { $0.time >= start }
        let peak = response.map(\.magnitude).max()
        func result(_ reason: String, onset: Double? = nil) -> Motion {
            var motion = Motion(reason: reason, noise: noise, threshold: threshold, peak: peak, onset: onset)
            #if DEBUG
            // Event-relative magnitudes only. Compare a succession of
            // otherwise identical muted trials, never persist motion vectors.
            if motion.eligible {
                var totals = [Double](repeating: 0, count: 18)
                var counts = [Int](repeating: 0, count: totals.count)
                for change in local {
                    let index = 8 + Int(((change.time - start) * 100).rounded(.down))
                    guard totals.indices.contains(index) else { continue }
                    totals[index] += change.magnitude
                    counts[index] += 1
                }
                motion.energyBins = zip(totals, counts).map { $1 > 0 ? $0 / Double($1) : -1 }
            }
            #endif
            return motion
        }
        guard noise < 0.006, (baseline.max() ?? 0) < max(0.005, threshold * 1.25) else {
            return result("noisyBaseline")
        }
        let hits = response.filter { $0.magnitude >= threshold }
        guard let onset = hits.first else { return result("belowThreshold") }
        // A single bad sample makes two large differences. Require a short cluster
        // with a reversal, excluding both that artifact and smooth hand motion.
        let burst = hits.prefix { $0.time - onset.time <= max(0.035, 3.1 * interval) }
        guard onset.time <= start + 0.075, burst.count >= 3,
              zip(burst, burst.dropFirst()).contains(where: { a, b in
                  b.time - a.time <= interval * 2.2 && (a.vector * b.vector).sum() < -0.3 * a.magnitude * b.magnitude
              }) else { return result("unconfirmed") }
        return result("hit", onset: onset.time)
    }

    func report(samples: [MotionSample], sensorIssue: String? = nil) -> Report {
        let pairs = zip(samples, samples.dropFirst()).filter { $0.time < $1.time }
        let interval = median(pairs.map { $1.time - $0.time })
        let changes = pairs.map { before, after in
            let dx = after.x - before.x
            let dy = after.y - before.y
            let dz = after.z - before.z
            return Change(time: after.time, elapsed: after.time - before.time, vector: SIMD3(dx, dy, dz))
        }
        let issue = sensorIssue ?? (interval == nil ? "noSamples" : nil)
        var matchedRecognitions = Set<Int>()
        var rows: [Row] = commands.map { command in
            let match = recognitions.indices.first {
                let event = recognitions[$0].event
                let offset = command.event.sourceTime - event.sourceTime
                return !matchedRecognitions.contains($0) && event.kind == command.event.kind &&
                    offset >= -0.002 && offset <= event.lastCrackOffset + 0.002
            }
            if let match { matchedRecognitions.insert(match) }
            // A decoded event can predate this measurement window by many seconds.
            let motion = movement(command, changes: changes, interval: interval, issue: issue)
            return Row(kind: command.event.kind, sourceTime: command.event.sourceTime,
                       analysisLead: match.map { recognitions[$0].lead },
                       schedulingOffset: command.scheduledAt - command.expectedAt,
                       motorOffset: motion.onset.map { $0 - command.expectedAt }, motion: motion)
        }
        rows += recognitions.indices.filter { !matchedRecognitions.contains($0) }.map {
            let entry = recognitions[$0]
            return Row(kind: entry.event.kind, sourceTime: entry.event.sourceTime,
                       analysisLead: entry.lead, schedulingOffset: nil, motorOffset: nil)
        }
        let usable = rows.compactMap(\.motion).filter(\.eligible)
        let status = issue ?? (commands.isEmpty ? "noCommands" : usable.isEmpty ? "noEligible" :
                               usable.contains(where: { $0.onset != nil }) ? "ok" : "noResponse")
        return Report(rows: rows.sorted { $0.sourceTime < $1.sourceTime },
                      analysisLead: median(rows.compactMap(\.analysisLead)),
                      schedulingOffset: median(rows.compactMap(\.schedulingOffset)),
                      motorOffset: median(rows.compactMap(\.motorOffset)),
                      sampleInterval: interval, sampleCount: samples.count,
                      motion: Motion(reason: status, noise: median(usable.compactMap(\.noise)),
                                     threshold: median(usable.compactMap(\.threshold)), peak: median(usable.compactMap(\.peak))))
    }

    private func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    }
}
