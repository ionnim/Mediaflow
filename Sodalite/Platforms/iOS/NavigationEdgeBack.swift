import SwiftUI
import UIKit

extension View {
    /// Preserve the navigation controller's interactive transition when the SwiftUI page draws
    /// its own back button and hides the system toolbar.
    func restoresEdgeSwipeBack(withHiddenToolbar: Bool = true, takesPriorityOverScrolling: Bool = false) -> some View {
        background {
            NavigationEdgeBack(withHiddenToolbar: withHiddenToolbar, takesPriorityOverScrolling: takesPriorityOverScrolling)
                .frame(width: 0, height: 0)
        }
    }
}

private struct NavigationEdgeBack: UIViewControllerRepresentable {
    let withHiddenToolbar: Bool
    let takesPriorityOverScrolling: Bool

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.withHiddenToolbar = withHiddenToolbar
        controller.takesPriorityOverScrolling = takesPriorityOverScrolling
        return controller
    }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        var withHiddenToolbar = false
        var takesPriorityOverScrolling = false
        private weak var edgeGesture: UIGestureRecognizer?
        private weak var contentGesture: UIGestureRecognizer?
        private weak var systemDelegate: (any UIGestureRecognizerDelegate)?
        private var edgeWasEnabled = true
        private var contentWasEnabled = true

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard let navigationController else { return }
            if withHiddenToolbar, let gesture = navigationController.interactivePopGestureRecognizer,
               gesture.delegate !== self {
                edgeGesture = gesture
                edgeWasEnabled = gesture.isEnabled
                systemDelegate = gesture.delegate
                gesture.delegate = self
                gesture.isEnabled = true
            }
            // iPad may also pop from the middle of a page. That overlaps with poster and episode rows.
            if let wideGesture = navigationController.interactiveContentPopGestureRecognizer {
                if contentGesture !== wideGesture {
                    contentGesture = wideGesture
                    contentWasEnabled = wideGesture.isEnabled
                }
                wideGesture.isEnabled = false
            }
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            if let gesture = edgeGesture, gesture.delegate === self {
                gesture.delegate = systemDelegate
                gesture.isEnabled = edgeWasEnabled
            }
            contentGesture?.isEnabled = contentWasEnabled
            contentGesture = nil
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let navigationController, let page = navigationController.topViewController,
                  navigationController.viewControllers.count > 1,
                  navigationController.transitionCoordinator == nil,
                  navigationController.presentedViewController == nil else { return false }

            var current: UIViewController? = self
            while let controller = current {
                if controller === page { return true }
                current = controller.parent
            }
            return false
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // A poster row should wait for an edge-initiated swipe to decide if it is navigation.
            guard takesPriorityOverScrolling, gestureRecognizer === edgeGesture,
                  let scrollView = otherGestureRecognizer.view as? UIScrollView else { return false }
            return scrollView.panGestureRecognizer === otherGestureRecognizer
        }
    }
}
