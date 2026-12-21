import EventKit
import EventKitUI
import SwiftUI

/// A date that's already been chosen, such as a season premiere. The system editor
/// owns the calendar and reminder choices, just like a single date in the Catalog.
struct ReleaseCalendarButton: View {
    let release: CatalogReleaseEvent
    let title: String

    private struct Draft: Identifiable {
        let calendar: ReleaseCalendarStore
        let event: EKEvent
        let release: CatalogReleaseEvent
        var id: String { release.id }
    }

    @State private var draft: Draft?
    @State private var recorded = false
    @State private var confirmDuplicate = false
    @State private var showError = false

    var body: some View {
        Button {
            if ReleaseCalendarHistory().savedIDs.contains(release.id) {
                confirmDuplicate = true
            } else {
                openEditor()
            }
        } label: {
            Image(systemName: recorded ? "calendar.badge.checkmark" : "calendar.badge.plus")
                .font(.headline)
                .frame(minWidth: 30, minHeight: 30)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .foregroundStyle(.primary)
        .accessibilityLabel(Text("catalog.calendar.title"))
        .accessibilityValue(recorded ? Text("catalog.calendar.added \(1)") : Text(""))
        .onAppear { recorded = ReleaseCalendarHistory().savedIDs.contains(release.id) }
        .confirmationDialog("catalog.calendar.duplicate", isPresented: $confirmDuplicate, titleVisibility: .visible) {
            Button("catalog.calendar.again") { openEditor() }
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text("catalog.calendar.history")
        }
        .sheet(item: $draft) { item in
            ReleaseCalendarEditor(store: item.calendar.store, event: item.event) { saved in
                if saved {
                    item.calendar.history.record(item.release)
                    recorded = true
                }
                draft = nil
            }
            .interactiveDismissDisabled()
        }
        .alert("catalog.calendar.title", isPresented: $showError) {
            Button("common.ok", role: .cancel) {}
        } message: {
            Text("catalog.calendar.changed")
        }
    }

    private func openEditor() {
        guard release.day >= ReleaseDay() else { showError = true; return }
        do {
            let calendar = ReleaseCalendarStore()
            let event = try calendar.makeEvent(release, title: title)
            draft = Draft(calendar: calendar, event: event, release: release)
        } catch {
            showError = true
        }
    }
}

struct ReleaseCalendarEditor: UIViewControllerRepresentable {
    let store: EKEventStore
    let event: EKEvent
    let finish: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    func makeUIViewController(context: Context) -> EKEventEditViewController {
        let editor = EKEventEditViewController()
        editor.eventStore = store
        editor.event = event
        editor.editViewDelegate = context.coordinator
        return editor
    }

    func updateUIViewController(_ controller: EKEventEditViewController, context: Context) {}

    final class Coordinator: NSObject, EKEventEditViewDelegate {
        let finish: (Bool) -> Void
        init(finish: @escaping (Bool) -> Void) { self.finish = finish }

        func eventEditViewController(_ controller: EKEventEditViewController, didCompleteWith action: EKEventEditViewAction) {
            finish(action == .saved)
        }
    }
}

struct ReleaseCalendarChooser: UIViewControllerRepresentable {
    let store: EKEventStore
    let selected: EKCalendar?
    let finish: (EKCalendar?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    func makeUIViewController(context: Context) -> UINavigationController {
        let chooser = EKCalendarChooser(selectionStyle: .single, displayStyle: .writableCalendarsOnly,
                                        entityType: .event, eventStore: store)
        if let selected { chooser.selectedCalendars = [selected] }
        chooser.showsCancelButton = true
        chooser.showsDoneButton = true
        chooser.delegate = context.coordinator
        return UINavigationController(rootViewController: chooser)
    }

    func updateUIViewController(_ controller: UINavigationController, context: Context) {}

    final class Coordinator: NSObject, EKCalendarChooserDelegate {
        let finish: (EKCalendar?) -> Void
        init(finish: @escaping (EKCalendar?) -> Void) { self.finish = finish }

        func calendarChooserDidFinish(_ calendarChooser: EKCalendarChooser) {
            finish(calendarChooser.selectedCalendars.first)
        }

        func calendarChooserDidCancel(_ calendarChooser: EKCalendarChooser) {
            finish(nil)
        }
    }
}
