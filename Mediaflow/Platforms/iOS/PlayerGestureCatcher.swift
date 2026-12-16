import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Sits behind the controls so gestures only begin on the picture.
struct PlayerGestureCatcher: UIViewRepresentable {
    let viewModel: PlayerViewModel

    func makeUIView(context: Context) -> GestureView { GestureView(viewModel: viewModel) }
    func updateUIView(_ uiView: GestureView, context: Context) {}

    static func dismantleUIView(_ uiView: GestureView, coordinator: ()) {
        uiView.endSpeedHold()
    }

    final class GestureView: UIView, UIGestureRecognizerDelegate {
        private enum LevelControl { case brightness, volume }

        private let viewModel: PlayerViewModel
        private var levelControl: LevelControl?
        private var initialLevel = 0.0
        private lazy var hold = SingleFingerHold(target: self, action: #selector(held(_:)))
        private lazy var pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))

        init(viewModel: PlayerViewModel) {
            self.viewModel = viewModel
            super.init(frame: .zero)
            backgroundColor = .clear
            isOpaque = false
            accessibilityElementsHidden = true

            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
            doubleTap.numberOfTapsRequired = 2
            tap.require(toFail: doubleTap)
            doubleTap.require(toFail: hold)
            hold.minimumPressDuration = 0.35
            hold.allowableMovement = 12
            pan.maximumNumberOfTouches = 1
            for recognizer in [tap, doubleTap, hold, pinch, pan] {
                recognizer.delegate = self
                addGestureRecognizer(recognizer)
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func endSpeedHold() { viewModel.endDoubleSpeedHold() }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if gestureRecognizer === pan {
                return enabledLevelControl(at: touch.location(in: self).x) != nil
            }
            if gestureRecognizer === pinch {
                return ExternalPlaybackPresentation.localPictureControlsApply(
                    destination: viewModel.externalPlaybackDestination)
            }
            return true
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard !viewModel.isInputLocked else { return false }
            if gestureRecognizer === pan {
                let movement = pan.translation(in: self)
                return abs(movement.y) > abs(movement.x)
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            // A second finger can turn a hold (or an edge swipe) into a pinch.
            (gestureRecognizer === pinch && (other === hold || other === pan))
                || (other === pinch && (gestureRecognizer === hold || gestureRecognizer === pan))
        }

        @objc private func tapped() {
            if viewModel.showControls { viewModel.hideControls() }
            else { viewModel.showControlsTemporarily() }
        }

        @objc private func doubleTapped(_ recognizer: UITapGestureRecognizer) {
            guard let direction = PlayerTouchInput.skipDirection(
                forTapX: recognizer.location(in: self).x, width: bounds.width) else { return }
            viewModel.skipFromDoubleTap(direction: direction)
        }

        @objc private func held(_ recognizer: UILongPressGestureRecognizer) {
            switch recognizer.state {
            case .began: viewModel.beginDoubleSpeedHold()
            case .ended, .cancelled, .failed: endSpeedHold()
            default: break
            }
        }

        @objc private func pinched(_ recognizer: UIPinchGestureRecognizer) {
            switch recognizer.state {
            case .began, .changed, .ended:
                endSpeedHold()
                guard let mode = PlayerTouchInput.pictureMode(forPinchScale: recognizer.scale),
                      mode != viewModel.pictureMode else { return }
                viewModel.selectPictureMode(mode)
            default: break
            }
        }

        @objc private func panned(_ recognizer: UIPanGestureRecognizer) {
            let movement = recognizer.translation(in: self)
            switch recognizer.state {
            case .began:
                levelControl = enabledLevelControl(at: recognizer.location(in: self).x - movement.x)
                initialLevel = levelControl == .brightness
                    ? Double(window?.windowScene?.screen.brightness ?? 0.5) : Double(viewModel.systemVolume)
            case .changed: break
            case .ended, .cancelled, .failed:
                levelControl = nil
                return
            default: return
            }
            guard pinch.state != .began, pinch.state != .changed, let levelControl else { return }
            let level = initialLevel + PlayerTouchInput.levelDelta(translationY: movement.y, height: bounds.height)
            switch levelControl {
            case .brightness: viewModel.setBrightness(CGFloat(level))
            case .volume: viewModel.setVolume(Float(level))
            }
        }

        private func enabledLevelControl(at x: CGFloat) -> LevelControl? {
            guard bounds.width > 0 else { return nil }
            let edge = bounds.width * 0.18
            let layout = viewModel.preferences.playerControls
            if x < edge, layout.isVisible(.brightnessSwipe, in: .gestures),
               ExternalPlaybackPresentation.localPictureControlsApply(destination: viewModel.externalPlaybackDestination) {
                return .brightness
            }
            if x > bounds.width - edge, layout.isVisible(.volumeSwipe, in: .gestures) { return .volume }
            return nil
        }
    }
}

/// A second finger cancels the hold even before a pinch has moved far enough to recognize.
private final class SingleFingerHold: UILongPressGestureRecognizer {
    private var isTrackingTouch = false

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard !isTrackingTouch, touches.count == 1 else {
            state = state == .possible ? .failed : .cancelled
            return
        }
        isTrackingTouch = true
        super.touchesBegan(touches, with: event)
    }

    override func reset() {
        super.reset()
        isTrackingTouch = false
    }
}
