nonisolated struct PlaybackHapticTimeline {
    enum Next: Equatable {
        case wait(PlaybackHapticEvent, seconds: Double)
        case play(PlaybackHapticEvent)
    }

    private static let maximumLead = 12.0
    private static let maximumLateness = 0.075
    private var events: [PlaybackHapticEvent] = []
    private(set) var generation = 0

    mutating func invalidate() {
        generation += 1
        clear()
    }

    mutating func clear() {
        events.removeAll(keepingCapacity: true)
    }

    mutating func enqueue(_ newEvents: [PlaybackHapticEvent], generation: Int,
                          sourceTime: Double, rate: Double) {
        guard self.generation == generation, sourceTime.isFinite, rate.isFinite, rate > 0 else { return }
        let minimumSpacing = 0.35 * rate
        for event in newEvents where event.sourceTime.isFinite
            && event.sourceTime >= sourceTime - Self.maximumLateness * rate
            && event.sourceTime <= sourceTime + Self.maximumLead {
            if let index = events.firstIndex(where: { abs($0.sourceTime - event.sourceTime) < minimumSpacing }) {
                let old = events[index]
                if event.kind == .blast && old.kind != .blast {
                    events[index] = event
                    events.sort { $0.sourceTime < $1.sourceTime }
                }
            } else if events.count < 36 {
                events.append(event)
                events.sort { $0.sourceTime < $1.sourceTime }
            }
        }
    }

    mutating func next(sourceTime: Double, rate: Double) -> Next? {
        guard sourceTime.isFinite, rate.isFinite, rate > 0 else { return nil }
        events.removeAll { (sourceTime - $0.sourceTime) / rate > Self.maximumLateness }
        guard let event = events.first else { return nil }
        let delay = (event.sourceTime - sourceTime) / rate
        return delay > 0.008 ? .wait(event, seconds: delay) : .play(event)
    }

    mutating func removeFirst() { events.removeFirst() }
}
