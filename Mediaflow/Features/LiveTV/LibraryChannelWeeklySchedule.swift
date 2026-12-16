import Foundation

nonisolated struct LibraryChannelWeek: Codable, Equatable, Sendable {
    enum Day: Int, CaseIterable, Codable, Hashable, Identifiable, Sendable {
        case monday, tuesday, wednesday, thursday, friday, saturday, sunday

        var id: Int { rawValue }
        var title: String {
            ["Понедельник", "Вторник", "Среда", "Четверг", "Пятница", "Суббота", "Воскресенье"][rawValue]
        }
    }

    struct Slot: Codable, Hashable, Identifiable, Sendable {
        var id = UUID()
        let day: Day
        var start: Int
        var end: Int
        var titleIDs: [String] = []

        static func time(_ minute: Int) -> String {
            String(format: "%02d:%02d", minute / 60, minute % 60)
        }
        var timeRange: String { Self.time(start) + "–" + Self.time(end) }
    }

    var slots: [Slot] = []
    var timeZoneID = TimeZone.current.identifier
    var createdAt = Date.now

    func slots(on day: Day) -> [Slot] { slots.filter { $0.day == day }.sorted { $0.start < $1.start } }

    mutating func copySchedule(from source: Day, to destination: Day) {
        guard source != destination else { return }
        let originals = slots(on: source)
        guard !originals.isEmpty else { return }
        slots.removeAll { $0.day == destination }
        slots += originals.map { .init(day: destination, start: $0.start, end: $0.end, titleIDs: $0.titleIDs) }
    }

    func accepts(_ slot: Slot) -> Bool {
        guard slot.start >= 0, slot.end <= 24 * 60, slot.start < slot.end, !slot.titleIDs.isEmpty else { return false }
        return !slots.contains { other in
            other.id != slot.id && other.day == slot.day && slot.start < other.end && other.start < slot.end
        }
    }
}

/// A week is generated from local wall times and actual runtimes. Adjacent blocks share one
/// cursor, so a programme that runs long pushes the following start instead of being cut.
nonisolated final class LibraryChannelWeeklySchedule: @unchecked Sendable {
    private let week: LibraryChannelWeek
    private let calendar: Calendar
    private let titles: [String: [LibraryChannelVideo]]
    private let allTitleIDs: [String]
    private let cacheLock = NSLock()
    private var cachedWeeks: [Date: [LibraryChannelProgram]] = [:]

    private struct Block {
        let start: Date
        let end: Date
        let titles: [String]
        let isAssigned: Bool
    }

    init(week: LibraryChannelWeek, videos: [LibraryChannelVideo]) {
        self.week = week
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: week.timeZoneID) ?? .current
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4
        self.calendar = calendar
        let grouped = Dictionary(grouping: videos) { $0.item.seriesId ?? $0.item.id }
        titles = grouped.mapValues { episodes in
            episodes.sorted { a, b in
                (a.item.parentIndexNumber ?? 0, a.item.indexNumber ?? 0, a.item.id) <
                    (b.item.parentIndexNumber ?? 0, b.item.indexNumber ?? 0, b.item.id)
            }
        }
        allTitleIDs = grouped.keys.sorted()
    }

    func programs(at date: Date, count: Int, before endDate: Date) -> [LibraryChannelProgram] {
        guard count > 0, !titles.isEmpty, date < endDate,
              var interval = calendar.dateInterval(of: .weekOfYear, for: date) else { return [] }
        var result: [LibraryChannelProgram] = []
        for _ in 0..<3 {
            let upcoming = plan(for: interval).lazy.filter { $0.end > date && $0.start < endDate }
            result.append(contentsOf: upcoming.prefix(count - result.count))
            guard result.count < count, interval.end < endDate,
                  let next = calendar.dateInterval(of: .weekOfYear, for: interval.end) else { break }
            interval = next
        }
        return result
    }

    private func plan(for interval: DateInterval) -> [LibraryChannelProgram] {
        if let cached = cacheLock.withLock({ cachedWeeks[interval.start] }) { return cached }
        let plan = build(interval)
        cacheLock.withLock {
            if cachedWeeks.count >= 3 { cachedWeeks.removeAll(keepingCapacity: true) }
            cachedWeeks[interval.start] = plan
        }
        return plan
    }

    private func blocks(in interval: DateInterval) -> [Block] {
        var cursor = interval.start
        var result: [Block] = []
        for day in LibraryChannelWeek.Day.allCases {
            guard let startOfDay = calendar.date(byAdding: .day, value: day.rawValue, to: interval.start) else { continue }
            for slot in week.slots(on: day) {
                guard (0..<1440).contains(slot.start), (1...1440).contains(slot.end), slot.start < slot.end,
                      let start = time(slot.start, on: startOfDay), let end = time(slot.end, on: startOfDay),
                      cursor <= start, start < end, end <= interval.end else { continue }
                let selected = slot.titleIDs.filter { titles[$0] != nil }
                guard !selected.isEmpty else { continue }
                if cursor < start { result.append(.init(start: cursor, end: start, titles: allTitleIDs, isAssigned: false)) }
                result.append(.init(start: start, end: end, titles: selected, isAssigned: true))
                cursor = end
            }
        }
        if cursor < interval.end { result.append(.init(start: cursor, end: interval.end, titles: allTitleIDs, isAssigned: false)) }
        return result
    }

    private func time(_ minute: Int, on day: Date) -> Date? {
        if minute == 1440 { return calendar.date(byAdding: .day, value: 1, to: day) }
        return calendar.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: day)
    }

    private func build(_ interval: DateInterval) -> [LibraryChannelProgram] {
        let origin = calendar.dateInterval(of: .weekOfYear, for: week.createdAt)?.start ?? interval.start
        let weekIndex = calendar.dateComponents([.weekOfYear], from: origin, to: interval.start).weekOfYear ?? 0
        var position = interval.start
        var nextEpisode: [String: Int] = [:]
        var lastDay: [String: Int] = [:]
        var programmes: [LibraryChannelProgram] = []
        for block in blocks(in: interval) {
            position = max(position, block.start)
            var startedBlock = false
            while position < block.end, programmes.count < 8192 {
                let dayStart = calendar.startOfDay(for: position)
                let weekday = calendar.dateComponents([.day], from: interval.start, to: dayStart).day ?? 0
                let rotation = offset(weekIndex * 3 + weekday, count: block.titles.count)
                let room = block.end.timeIntervalSince(position)
                let maximum = interval.end.timeIntervalSince(position)
                // Allow even a long first programme in an assigned slot. After it starts,
                // use a smaller tolerance so a late film cannot take over the next slot.
                let limit = min(maximum, block.isAssigned && !startedBlock ? maximum : room + 15 * 60)
                var candidates: [(title: String, video: LibraryChannelVideo, time: TimeInterval, recent: Int)] = []
                for step in block.titles.indices {
                    let id = block.titles[(step + rotation) % block.titles.count]
                    guard let members = titles[id], !members.isEmpty else { continue }
                    let index = nextEpisode[id] ?? offset(weekIndex * 7, count: members.count)
                    let video = members[index % members.count]
                    let seconds = video.milliseconds / 1000
                    guard seconds <= limit else { continue }
                    let last = lastDay[video.item.id] ?? -2
                    candidates.append((id, video, seconds, last == weekday ? 2 : (last == weekday - 1 ? 1 : 0)))
                }
                let fitting = candidates.lazy.filter { $0.time <= room }
                let bestFit = fitting.min {
                    if $0.recent != $1.recent { return $0.recent < $1.recent }
                    return $0.time > $1.time
                }
                guard let next = bestFit ?? candidates.min(by: { $0.time < $1.time }) else { break }
                let end = position.addingTimeInterval(next.time)
                programmes.append(.init(item: next.video.item, start: position, end: end))
                startedBlock = true
                lastDay[next.video.item.id] = weekday
                if let members = titles[next.title] {
                    nextEpisode[next.title] = (nextEpisode[next.title] ?? offset(weekIndex * 7, count: members.count)) + 1
                }
                position = end
            }
        }
        return programmes
    }

    private func offset(_ index: Int, count: Int) -> Int { (index % count + count) % count }
}
