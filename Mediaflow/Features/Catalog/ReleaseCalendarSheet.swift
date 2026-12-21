#if os(iOS) || os(macOS)
import EventKit
import SwiftUI

struct ReleaseCalendarSheet: View {
    let title: String
    let source: CatalogCalendarSource
    let draft: SeerrRequestDraft
    let today: ReleaseDay

    @Environment(\.dependencies) private var dependencies
    @Environment(\.dismiss) private var dismiss
    @State private var calendar = ReleaseCalendarStore()
    @State private var destination: EKCalendar?
    @State private var seasonNumber: Int?
    @State private var loadedSeason: Int?
    @State private var wholeSeason = false
    @State private var remindDayBefore = true
    @State private var excluded = Set<String>()
    @State private var busy = false
    @State private var error: LocalizedStringKey?
    @State private var duplicates: [CatalogReleaseEvent]?
    @State private var result: ReleaseCalendarHistory.Result?
    #if os(iOS)
    @State private var choosingCalendar = false
    @State private var edit: Edit?
    @State private var didSaveEdit = false

    private struct Edit: Identifiable {
        let release: CatalogReleaseEvent
        let event: EKEvent
        var id: String { release.id }
    }
    #endif

    private var season: SeerrSeason? {
        source.seasons.first { $0.seasonNumber == seasonNumber } ?? source.seasons.first
    }

    private var loading: Bool {
        guard let n = season?.seasonNumber else { return false }
        return draft.seasonDetails[n] == nil && (loadedSeason != n || draft.isLoadingSeasonDetail(n))
    }

    private var schedule: CatalogSeasonSchedule? {
        guard let season else { return nil }
        return .init(tmdbID: draft.tmdbID, season: season, detail: draft.seasonDetails[season.seasonNumber],
                     next: source.next, firstAirDay: source.firstAirDay, today: today)
    }

    private var movieDates: [CatalogReleaseEvent] {
        source.events(onOrAfter: today)
    }

    private var selected: [CatalogReleaseEvent] {
        if let schedule {
            if wholeSeason, let finale = schedule.fullSeason { return [finale] }
            return schedule.episodes
        }
        return movieDates.filter { !excluded.contains($0.id) }
    }

    private var addTitle: LocalizedStringKey {
        selected.count > 1 && selected.count == movieDates.count ? "catalog.calendar.addAll" : "catalog.calendar.add"
    }

    var body: some View {
        SeerrRequestPanel(
            title: Text(verbatim: title),
            subtitle: loading ? Text("catalog.calendar.title") : Text("catalog.calendar.count \(selected.count)"),
            prefersLargeSheet: true, isSubmitting: busy, onCancel: { dismiss() }
        ) {
            VStack(alignment: .leading, spacing: 14) {
                if let season {
                    seasonPicker(season)
                    if loading {
                        ProgressView("catalog.request.seasonRelease.checking")
                    } else if let schedule {
                        if draft.seasonDetails[season.seasonNumber] == nil {
                            Text("catalog.calendar.loadFailed").foregroundStyle(.secondary)
                            Button("common.retry") { Task { await load(season.seasonNumber) } }
                                .buttonStyle(.glass)
                        }
                        episodeOptions(schedule)
                    }
                } else {
                    movieOptions
                }
                if !loading && !selected.isEmpty {
                    reminderRow
                    calendarRow
                }
            }
            .disabled(busy)
        } confirm: {
            SeerrRequestConfirmButton(title: addTitle, systemImage: "calendar.badge.plus", isLoading: busy) {
                confirm()
            }
            .accessibilityIdentifier("catalog.calendar.add")
            .disabled(loading || selected.isEmpty || busy)
            #if os(macOS)
            .keyboardShortcut(.defaultAction)
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 450, idealWidth: 520, minHeight: 420, idealHeight: 540)
        .onExitCommand { if !busy { dismiss() } }
        #else
        // This picker has no text fields. A previous sign-in can leave a stale keyboard inset on iPad.
        .ignoresSafeArea(.keyboard)
        .sheet(isPresented: $choosingCalendar) {
            ReleaseCalendarChooser(store: calendar.store, selected: destination) { selected in
                if let selected { destination = selected }
                choosingCalendar = false
            }
        }
        .sheet(item: $edit, onDismiss: {
            if didSaveEdit { result = .init(added: 1) }
            didSaveEdit = false
        }) { item in
            ReleaseCalendarEditor(store: calendar.store, event: item.event) { saved in
                if saved {
                    calendar.history.record(item.release)
                    didSaveEdit = true
                }
                edit = nil
            }
            .interactiveDismissDisabled()
        }
        #endif
        .task(id: season?.seasonNumber) {
            if let season { await load(season.seasonNumber) }
        }
        .confirmationDialog("catalog.calendar.duplicate", isPresented: Binding(
            get: { duplicates != nil }, set: { if !$0 { duplicates = nil } }
        ), titleVisibility: .visible, presenting: duplicates) { events in
            let previous = calendar.history.savedIDs
            let pending = events.filter { !previous.contains($0.id) }
            if !pending.isEmpty {
                Button("catalog.calendar.onlyNew \(pending.count)") { submit(pending) }
            }
            Button("catalog.calendar.again") { submit(events, includingPrevious: true) }
            Button("common.cancel", role: .cancel) {}
        } message: { _ in
            Text("catalog.calendar.history")
        }
        .alert("catalog.calendar.title", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("common.ok", role: .cancel) {}
        } message: {
            if let error { Text(error) }
        }
        .alert("catalog.calendar.title", isPresented: Binding(
            get: { result != nil }, set: { if !$0 { result = nil } }
        ), presenting: result) { outcome in
            Button("common.done") {
                if outcome.failed == 0 { dismiss() }
            }
        } message: { outcome in
            if outcome.failed > 0 {
                Text("catalog.calendar.partial \(outcome.added) \(outcome.failed)")
            } else if outcome.skipped > 0 {
                Text("catalog.calendar.skipped \(outcome.added) \(outcome.skipped)")
            } else {
                Text("catalog.calendar.added \(outcome.added)")
            }
        }
    }

    @ViewBuilder private var movieOptions: some View {
        let dates = movieDates
        if dates.isEmpty {
            Text("catalog.calendar.unknown").foregroundStyle(.secondary)
        } else {
            if dates.count > 1 {
                Button(selected.count == dates.count ? "catalog.seasons.deselectAll" : "catalog.seasons.selectAll") {
                    excluded = selected.count == dates.count ? Set(dates.map(\.id)) : []
                }
                .buttonStyle(.glass)
                .foregroundStyle(.primary)
            }
            ForEach(dates) { item in
                choice(item.label, note: item.day.formatted, checked: !excluded.contains(item.id)) {
                    if !excluded.insert(item.id).inserted { excluded.remove(item.id) }
                }
                .accessibilityIdentifier("catalog.calendar.date.\(item.day.isoDate)")
            }
        }
    }

    @ViewBuilder private func seasonPicker(_ season: SeerrSeason) -> some View {
        if source.seasons.count > 1 {
            Picker("catalog.season", selection: Binding(
                get: { season.seasonNumber },
                set: { seasonNumber = $0; wholeSeason = false }
            )) {
                ForEach(source.seasons, id: \.seasonNumber) { option in
                    Text("detail.title.season \(option.seasonNumber)").tag(option.seasonNumber)
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("catalog.calendar.season")
        } else {
            Text("detail.title.season \(season.seasonNumber)").font(.headline)
        }
    }

    @ViewBuilder private func episodeOptions(_ schedule: CatalogSeasonSchedule) -> some View {
        if schedule.episodes.isEmpty {
            Text("catalog.calendar.unknown").foregroundStyle(.secondary)
        } else {
            if schedule.hasDatedEpisodes {
                choice(String(localized: "catalog.calendar.each"), checked: !wholeSeason || schedule.fullSeason == nil) {
                    wholeSeason = false
                }
            }
            if let finale = schedule.fullSeason {
                choice(String(localized: "catalog.calendar.whole"), note: finale.day.formatted, checked: wholeSeason) {
                    wholeSeason = true
                }
            }
            if schedule.isIncomplete {
                Text("catalog.calendar.incomplete").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(selected) { event in
                LabeledContent {
                    Text(verbatim: event.day.formatted)
                } label: {
                    Text(verbatim: event.label)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func choice(_ label: String, note: String? = nil, checked: Bool,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                    .font(.title3).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: label).font(.body.weight(.medium))
                    if let note { Text(verbatim: note).font(.callout).foregroundStyle(.secondary) }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(14)
            .background(Color.Theme.titleDetailCardFill, in: .rect(cornerRadius: 14))
            .contentShape(.rect(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(checked ? .isSelected : [])
    }

    private var reminderRow: some View {
        let events = selected
        return TimelineView(.everyMinute) { context in
            let reminders = events.compactMap { $0.reminderDate() }.filter { $0 > context.date }
            VStack(alignment: .leading, spacing: 6) {
                if let first = reminders.first {
                    let time = first.formatted(date: .omitted, time: .shortened)
                    Toggle("catalog.calendar.reminder \(time)", isOn: $remindDayBefore)
                        .toggleStyle(.switch)
                        .tint(.green)
                        .accessibilityIdentifier("catalog.calendar.remindDayBefore")
                }
                if reminders.count < events.count && (reminders.isEmpty || remindDayBefore) {
                    Text("catalog.calendar.reminderPassed")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    #if os(iOS)
    private var destinationLabel: Text {
        guard let destination else { return Text("catalog.calendar.default") }
        // EventKit hides the real calendar title behind a generic name with write-only access.
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
            return Text("catalog.calendar.chosen")
        }
        return Text(verbatim: destination.title)
    }
    #endif

    @ViewBuilder private var calendarRow: some View {
        #if os(iOS)
        if selected.count == 1 {
            Text("catalog.calendar.editor").font(.callout).foregroundStyle(.secondary)
        } else {
            Button {
                guard !busy else { return }
                busy = true
                Task {
                    defer { busy = false }
                    do {
                        try await calendar.authorize()
                        choosingCalendar = true
                    } catch { self.error = "catalog.calendar.access" }
                }
            } label: {
                LabeledContent("catalog.calendar.destination") {
                    HStack {
                        destinationLabel
                        Image(systemName: "chevron.right").font(.caption)
                    }
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("catalog.calendar.destination"))
            .accessibilityValue(destinationLabel)
            .accessibilityIdentifier("catalog.calendar.destination")
        }
        #else
        LabeledContent("catalog.calendar.destination") { Text("catalog.calendar.default") }
        #endif
    }

    private func load(_ number: Int) async {
        await draft.loadSeasonDetail(number, service: dependencies.seerrMediaService)
        if !Task.isCancelled, number == season?.seasonNumber { loadedSeason = number }
    }

    private func confirm() {
        let previous = calendar.history.savedIDs
        if selected.contains(where: { previous.contains($0.id) }) {
            duplicates = selected
        } else {
            submit(selected)
        }
    }

    private func submit(_ events: [CatalogReleaseEvent], includingPrevious: Bool = false) {
        guard !busy, !events.isEmpty else { return }
        guard events.allSatisfy({ $0.day >= ReleaseDay() }) else {
            error = "catalog.calendar.changed"
            return
        }
        #if os(iOS)
        if events.count == 1, let item = events.first {
            do {
                let event = try calendar.makeEvent(item, title: title, remindDayBefore: remindDayBefore)
                if let destination { event.calendar = destination }
                edit = Edit(release: item, event: event)
            } catch { self.error = "catalog.calendar.changed" }
            return
        }
        #endif
        busy = true
        Task {
            defer { busy = false }
            do {
                try await calendar.authorize()
                result = try calendar.save(events, title: title, calendar: destination,
                                           includingPrevious: includingPrevious, remindDayBefore: remindDayBefore)
            } catch ReleaseCalendarStore.Failure.unavailable {
                error = "catalog.calendar.noCalendar"
            } catch ReleaseCalendarStore.Failure.invalidDay {
                error = "catalog.calendar.changed"
            } catch {
                self.error = "catalog.calendar.access"
            }
        }
    }
}
#endif
