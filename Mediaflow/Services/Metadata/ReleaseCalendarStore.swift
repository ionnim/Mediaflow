import Foundation
#if os(iOS) || os(macOS)
import EventKit
#endif

/// Device-local receipts, shared by profiles using the same system Calendar. They are
/// evidence of a past add, not a claim that the event is still in the user's calendar.
struct ReleaseCalendarHistory {
    private let defaults: UserDefaults
    private let key = "catalog.releaseCalendar.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var savedIDs: Set<String> { Set(defaults.stringArray(forKey: key) ?? []) }

    func record(_ event: CatalogReleaseEvent, today: ReleaseDay = ReleaseDay()) {
        let cutoff = today.isoDate
        var ids = savedIDs.filter { $0 >= cutoff }
        ids.insert(event.id)
        defaults.set(Array(ids), forKey: key)
    }

    struct Result: Equatable {
        var added = 0
        var failed = 0
        var skipped = 0
    }

    /// Commit independently so a retry can omit exactly the events that succeeded.
    func save(_ events: [CatalogReleaseEvent], includingPrevious: Bool, today: ReleaseDay = ReleaseDay(),
              write: (CatalogReleaseEvent) throws -> Void) -> Result {
        var result = Result()
        var seen = Set<String>()
        let previous = savedIDs
        for event in events where seen.insert(event.id).inserted {
            guard includingPrevious || !previous.contains(event.id) else {
                result.skipped += 1
                continue
            }
            guard event.day >= today else {
                result.failed += 1
                continue
            }
            do {
                try write(event)
                record(event, today: today)
                result.added += 1
            } catch {
                result.failed += 1
            }
        }
        return result
    }
}

#if os(iOS) || os(macOS)
@MainActor
final class ReleaseCalendarStore {
    let store = EKEventStore()
    let history = ReleaseCalendarHistory()

    nonisolated enum Failure: LocalizedError {
        case access, unavailable, invalidDay

        var errorDescription: String? {
            switch self {
            case .access: String(localized: "catalog.calendar.access")
            case .unavailable: String(localized: "catalog.calendar.noCalendar")
            case .invalidDay: String(localized: "catalog.calendar.changed")
            }
        }
    }

    func authorize() async throws {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .writeOnly, .fullAccess: return
        case .notDetermined:
            guard try await store.requestWriteOnlyAccessToEvents() else { throw Failure.access }
        default: throw Failure.access
        }
    }

    func makeEvent(_ release: CatalogReleaseEvent, title: String, remindDayBefore: Bool = true,
                   now: Date = .now, timeZone: TimeZone = .current) throws -> EKEvent {
        guard let interval = release.day.interval(in: timeZone) else { throw Failure.invalidDay }
        let event = EKEvent(eventStore: store)
        event.title = "\(title) · \(release.label)"
        event.isAllDay = true
        event.timeZone = nil
        event.startDate = interval.start
        // EventKit shows an inclusive last day. Passing tomorrow's midnight
        // makes the editor display a second day, including across DST changes.
        event.endDate = interval.end.addingTimeInterval(-1)
        event.url = release.titleLink?.url(host: nil)
        if remindDayBefore, let reminder = release.reminderDate(in: timeZone), reminder > now {
            // A relative alarm follows any changes made in Apple's event editor.
            event.addAlarm(EKAlarm(relativeOffset: reminder.timeIntervalSince(interval.start)))
        }
        return event
    }

    func save(_ releases: [CatalogReleaseEvent], title: String, calendar: EKCalendar?,
              includingPrevious: Bool, remindDayBefore: Bool) throws -> ReleaseCalendarHistory.Result {
        // With write-only access the default is a virtual calendar. Only EventKitUI
        // can supply another destination. Never enumerate the user's calendars or events.
        guard let destination = calendar ?? store.defaultCalendarForNewEvents,
              destination.allowsContentModifications else { throw Failure.unavailable }
        return history.save(releases, includingPrevious: includingPrevious) { release in
            let event = try makeEvent(release, title: title, remindDayBefore: remindDayBefore)
            event.calendar = destination
            try store.save(event, span: .thisEvent, commit: true)
        }
    }
}
#endif
