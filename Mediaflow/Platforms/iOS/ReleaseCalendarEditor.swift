import EventKit
import EventKitUI
import SwiftUI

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
