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

    /// With the iPad sidebar open, the media page's leading edge sits inside the window.
    @ViewBuilder
    func restoresSplitPaneEdgeSwipeBack() -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            background(alignment: .leading) {
                PageEdgeBack().frame(width: 0, height: 0)
            }
        } else {
            self
        }
    }

    /// Full-screen detail covers have no previous page in their NavigationStack.
    /// Only the root uses this gesture. Deeper pages still own their native back swipe.
    func dismissesCoverFromLeadingEdge(_ close: @escaping () -> Void) -> some View {
        background(alignment: .leading) {
            PageEdgeBack(closeCover: close).frame(width: 0, height: 0)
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

private struct PageEdgeBack: UIViewControllerRepresentable {
    @Environment(\.dismiss) private var dismiss
    var closeCover: (() -> Void)? = nil

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.isCoverRoot = closeCover != nil
        controller.goBack = closeCover ?? { dismiss() }
    }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        var goBack: (() -> Void)?
        var isCoverRoot = false
        private lazy var swipe = UIPanGestureRecognizer(target: self, action: #selector(handleSwipe(_:)))
        private weak var page: UIViewController?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard let page = navigationController?.topViewController else { return }
            self.page = page
            swipe.delegate = self
            swipe.maximumNumberOfTouches = 1
            page.view.addGestureRecognizer(swipe)
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            swipe.view?.removeGestureRecognizer(swipe)
            page = nil
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let navigationController, let page, navigationController.topViewController === page,
                  navigationController.transitionCoordinator == nil,
                  navigationController.presentedViewController == nil, let window = page.view.window else { return false }
            let movement = swipe.translation(in: window)
            let start = swipe.location(in: window).x - movement.x
            let velocity = swipe.velocity(in: window)
            guard velocity.x > abs(velocity.y) else { return false }
            if isCoverRoot {
                let edge = page.view.convert(page.view.bounds, to: window).minX
                return navigationController.viewControllers.count == 1 && (edge...edge + 24).contains(start)
            }
            guard navigationController.viewControllers.count > 1 else { return false }
            let bar = navigationController.navigationBar
            let barLeading = max(bar.safeAreaInsets.left, bar.layoutMargins.left - 10)
            let paneEdge = max(view.convert(.zero, to: window).x,
                               bar.convert(CGPoint(x: barLeading, y: 0), to: window).x)
            // The native screen-edge gesture owns the full-width layout.
            guard paneEdge > window.bounds.minX + 24 else { return false }
            return (paneEdge - 8...paneEdge + 24).contains(start)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            (otherGestureRecognizer.view as? UIScrollView)?.panGestureRecognizer === otherGestureRecognizer
        }

        @objc private func handleSwipe(_ gesture: UIPanGestureRecognizer) {
            guard gesture.state == .ended, let page, navigationController?.topViewController === page,
                  gesture.translation(in: page.view).x >= 64 else { return }
            goBack?()
        }
    }
}
