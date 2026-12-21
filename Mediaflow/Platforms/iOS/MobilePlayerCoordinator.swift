import UIKit
import AetherEngine

/// Owns the existing player for the lifetime of one mobile session, independently of its launch page.
/// A scene-local overlay window keeps the same AVKit/sample-buffer source mounted across sheets,
/// navigation and size changes. It is key only in fullscreen; mini-player hits pass through outside
/// the card. No placement or PiP transition loads, seeks, plays or pauses the engine.
@MainActor
final class MobilePlayerCoordinator {
    static let shared = MobilePlayerCoordinator()

    private(set) var activePlayer: PlayerHostController?
    private(set) var presentation = MobilePlayerPresentationState()
    private var window: MobilePlayerWindow?
    private weak var appWindow: UIWindow?
    private var appWindowAccessibilityWasHidden = false
    private var container: MobilePlayerContainer?
    private var suspendedOrientation: PlayerOrientation.FullscreenState?
    private var activationObserver: NSObjectProtocol?
    private var earliestRatingPresentation: ContinuousClock.Instant?

    var hasActiveSession: Bool { activePlayer != nil }
    var coversApp: Bool { hasActiveSession && presentation.mode == .fullscreen }
    var isClosing: Bool { container?.isClosing == true }

    func owns(_ player: PlayerHostController) -> Bool { activePlayer === player }

    func present(_ player: PlayerHostController, in scene: UIWindowScene) {
        close()
        earliestRatingPresentation = nil
        presentation.begin()
        activePlayer = player
        LogTap.shared.note("[MobilePlayer] begin host=\(player.diagnosticID)")
        appWindow = scene.windows.first(where: { $0.isKeyWindow })
        appWindowAccessibilityWasHidden = appWindow?.accessibilityElementsHidden ?? false
        appWindow?.accessibilityElementsHidden = true
        let container = MobilePlayerContainer(player: player) { [weak self, weak player] in
            guard let player else { return }
            self?.expand(player)
        }
        let window = MobilePlayerWindow(windowScene: scene)
        window.windowLevel = .normal + 1
        window.backgroundColor = .clear
        window.rootViewController = container
        self.container = container
        self.window = window
        activationObserver = NotificationCenter.default.addObserver(
            forName: UIScene.didActivateNotification, object: scene, queue: .main
        ) { [weak self, weak player] _ in
            Task { @MainActor in
                guard let self, let player, self.owns(player) else { return }
                self.sceneDidBecomeActive()
            }
        }
        window.makeKeyAndVisible()
        container.view.layoutIfNeeded()
        PlayerModalPresence.notifyDidChange()
    }

    func minimize(_ player: PlayerHostController) {
        guard owns(player), presentation.setMode(.mini) else { return }
        LogTap.shared.note("[MobilePlayer] mini host=\(player.diagnosticID)")
        player.setMobileMiniPlayer(true)
        container?.setMini(true)
        appWindow?.accessibilityElementsHidden = appWindowAccessibilityWasHidden
        appWindow?.makeKey()
        suspendedOrientation = PlayerOrientation.suspendFullscreen()
        PlayerModalPresence.notifyDidChange()
    }

    func expand(_ player: PlayerHostController) {
        guard owns(player), presentation.setMode(.fullscreen) else { return }
        LogTap.shared.note("[MobilePlayer] fullscreen host=\(player.diagnosticID)")
        appWindow?.accessibilityElementsHidden = true
        window?.makeKey()
        player.setMobileMiniPlayer(false)
        container?.setMini(false)
        if let suspendedOrientation {
            PlayerOrientation.resumeFullscreen(suspendedOrientation, session: player.orientationSession)
            self.suspendedOrientation = nil
        }
        PlayerModalPresence.notifyDidChange()
    }

    // Replacement, sign-out and deep links must release the old session synchronously,
    // including when the viewer has just tapped Close.
    func close() { activePlayer?.closeMobilePlayer(animated: false) }

    /// Keep the real video surface mounted and the player presence claim held until
    /// the app underneath is fully visible. A second tap joins the same dismissal.
    func animateDismissal(of player: PlayerHostController) -> Bool {
        guard owns(player) else { return false }
        if presentation.isEnded { return true }
        guard player.mode.stopsOnDismiss, presentation.mode == .fullscreen, presentation.pipPhase == .inactive,
              !player.pipActive, player.viewModel.hasStartedPlaying,
              window?.windowScene?.activationState == .foregroundActive,
              let container, UIView.areAnimationsEnabled else { return false }

        willClose(player)
        player.viewModel.nextEpisodeTimer?.cancel()
        if player.viewModel.player.state == .playing { player.viewModel.player.pause() }
        container.animateDismissal { [weak self, weak player] in
            // While the page is still fading in, finish the playback report and
            // queue any rating prompt. Keep the window until the fade completes.
            guard let self, let player, self.owns(player) else { return }
            player.stopForDismissal()
        } completion: { [weak self, weak player] in
            guard let self, let player, self.owns(player) else { return }
            self.earliestRatingPresentation = .now.advanced(by: .milliseconds(60))
            player.closeMobilePlayer(animated: false)
        }
        return true
    }

    /// Only automatic prompts observe the short pause. Time spent checking the
    /// server for an existing rating or a later episode counts towards it.
    func waitForRatingPresentation() async {
        if isClosing {
            let changes = NotificationCenter.default.notifications(named: .playerModalPresenceDidChange)
                .map { _ in () }
            for await _ in changes {
                if !isClosing { break }
            }
        }
        guard let deadline = earliestRatingPresentation, deadline > .now else { return }
        try? await Task.sleep(until: deadline, clock: .continuous)
    }

    /// Called before AVKit or the engine is stopped: late callbacks cannot restore this session.
    func willClose(_ player: PlayerHostController) {
        guard owns(player), !presentation.isEnded else { return }
        presentation.end()
        player.pipController.stop()
    }

    func didClose(_ player: PlayerHostController) {
        guard owns(player) else { return }
        activePlayer = nil
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        activationObserver = nil
        let wasKey = window?.isKeyWindow == true
        container?.removePlayer()
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        container = nil
        suspendedOrientation = nil
        appWindow?.accessibilityElementsHidden = appWindowAccessibilityWasHidden
        if wasKey { appWindow?.makeKey() }
        appWindow = nil
        PlayerModalPresence.notifyDidChange()
    }

    func pipWillStart(_ player: PlayerHostController) {
        guard owns(player), !presentation.isEnded else { return }
        player.viewModel.endDoubleSpeedHold()
        presentation.willStartPiP()
        LogTap.shared.note("[MobilePlayer] PiP origin=\(presentation.mode) host=\(player.diagnosticID)")
        player.pipActive = true
        player.viewModel.player.pictureInPictureActive = true
        player.viewModel.refreshPlaybackHaptics()
    }

    func pipDidStart(_ player: PlayerHostController) {
        guard owns(player), !presentation.isEnded else { return }
        presentation.didStartPiP()
        player.syncNativeSubtitleRendering()
        if window?.windowScene?.activationState == .foregroundActive,
           presentation.pendingInlineReturnOnStart() {
            returnPictureInline(player)
        }
    }

    func restore(_ player: PlayerHostController, completion: @escaping (Bool) -> Void) {
        // AVKit also requests layout on some close/EOF paths. Keep the already-mounted placement;
        // never activate the scene, create a controller or change transport from this callback.
        guard owns(player), presentation.restoreRequested() != nil,
              let window, let container, window.windowScene != nil,
              player.parent === container else { completion(false); return }
        container.prepareForInlinePlayback(returningFromPiP: true)
        LogTap.shared.note("[MobilePlayer] restore ready mode=\(presentation.mode) host=\(player.diagnosticID)")
        completion(true)
    }

    func pipDidStop(_ player: PlayerHostController, failed: Bool = false) {
        guard owns(player) else { return }
        if failed { presentation.failedToStartPiP() } else { presentation.didStopPiP() }
        player.pipActive = false
        player.viewModel.player.pictureInPictureActive = false
        player.viewModel.refreshPlaybackHaptics()
        player.syncNativeSubtitleRendering()
        if !presentation.isEnded {
            player.rearmMobilePictureInPicture()
            prepareInlineMiniPlayer()
        }
    }

    /// Ordinary app activation (icon/app switcher) must return the existing picture inline too.
    func sceneDidBecomeActive() {
        guard let player = activePlayer,
              window?.windowScene?.activationState == .foregroundActive else { return }
        if presentation.inlineReturnOnActivation() {
            returnPictureInline(player)
        } else if presentation.pipPhase == .inactive {
            prepareInlineMiniPlayer()
        }
    }

    private func returnPictureInline(_ player: PlayerHostController) {
        if presentation.mode == .mini {
            container?.prepareForInlinePlayback(returningFromPiP: true)
        }
        player.returnMobilePictureInPictureInline()
    }

    private func prepareInlineMiniPlayer() {
        guard !presentation.isEnded, presentation.mode == .mini else { return }
        container?.prepareForInlinePlayback()
    }

    func refreshOrientations() { container?.setNeedsUpdateOfSupportedInterfaceOrientations() }
}

private final class MobilePlayerWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if let container = rootViewController as? MobilePlayerContainer, container.isClosing {
            return container.view
        }
        let hit = super.hitTest(point, with: event)
        // An empty area in the mini layout belongs to the app's original window.
        return hit === rootViewController?.view ? nil : hit
    }
}

/// Geometry is independent of the player, so moving/resizing never touches playback or source layers.
struct MobileMiniPlayerGeometry {
    static let aspect: CGFloat = 16 / 9
    static let cornerRadius: CGFloat = 16

    static func frame(_ proposed: CGRect?, in area: CGRect) -> CGRect {
        guard area.width > 0, area.height > 0 else { return .zero }
        let maxWidth = min(640, area.width, area.height * aspect)
        let minWidth = min(160, maxWidth)
        let width = min(maxWidth, max(minWidth, proposed?.width ?? min(320, area.width * 0.58)))
        let height = width / aspect
        let center = proposed.map { CGPoint(x: $0.midX, y: $0.midY) }
            ?? CGPoint(x: area.maxX - width / 2, y: area.maxY - height / 2 - 64)
        return CGRect(x: min(max(area.minX, center.x - width / 2), area.maxX - width),
                      y: min(max(area.minY, center.y - height / 2), area.maxY - height),
                      width: width, height: height)
    }

    static func scaled(_ frame: CGRect, by scale: CGFloat, anchor: CGPoint, in area: CGRect) -> CGRect {
        guard scale.isFinite, scale > 0, frame.width > 0 else { return self.frame(frame, in: area) }
        let size = self.frame(CGRect(origin: .zero, size: CGSize(width: frame.width * scale, height: 0)), in: area).size
        let actualScale = size.width / frame.width
        let center = CGPoint(x: anchor.x + (frame.midX - anchor.x) * actualScale,
                             y: anchor.y + (frame.midY - anchor.y) * actualScale)
        return self.frame(CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                                width: size.width, height: size.height), in: area)
    }

    static func isButton(_ point: CGPoint, in bounds: CGRect) -> Bool {
        let side = MobileMiniPlayerControls.buttonSize
        let inset = MobileMiniPlayerControls.edgeInset
        let y = bounds.maxY - inset - side
        return [CGRect(x: bounds.minX + inset, y: y, width: side, height: side),
                CGRect(x: bounds.maxX - inset - side, y: y, width: side, height: side)]
            .contains { $0.insetBy(dx: -4, dy: -4).contains(point) }
    }
}

/// AVKit may replace/layout its own view; the app-owned viewport is the clipping boundary.
private final class MobilePlayerViewport: UIView {
    var isMini = false
    var isReceivingPiP = false
    private let videoMask = CAShapeLayer()
    private weak var videoView: UIView?

    func mount(_ video: UIView) {
        videoView = video
        video.frame = bounds
        video.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(video)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // AVKit's returning video is briefly a rectangle above the inline view. Give it a
        // destination inside the rounded clip until the system releases that transition layer.
        let maxInset = min(bounds.width / MobileMiniPlayerGeometry.aspect, bounds.height) / 4
        let inset = isReceivingPiP ? min(MobileMiniPlayerGeometry.cornerRadius / 4, maxInset) : 0
        backgroundColor = isReceivingPiP ? .black : .clear
        let target = bounds.insetBy(dx: inset * MobileMiniPlayerGeometry.aspect, dy: inset)
        if let videoView, videoView.frame != target { videoView.frame = target }
        updateClipping()
    }

    /// Commit the inline clip before AVKit hands the picture back to the app.
    func finishMiniClipping() {
        guard isMini else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: #keyPath(CALayer.cornerRadius))
        videoMask.removeAllAnimations()
        updateClipping()
        CATransaction.commit()
    }

    private func updateClipping() {
        layer.cornerRadius = isMini ? MobileMiniPlayerGeometry.cornerRadius : 0
        layer.cornerCurve = .continuous
        layer.masksToBounds = isMini
        if isMini {
            videoMask.frame = bounds
            videoMask.path = UIBezierPath(roundedRect: bounds,
                cornerRadius: MobileMiniPlayerGeometry.cornerRadius).cgPath
            videoMask.contentsScale = traitCollection.displayScale
            layer.mask = videoMask
        } else {
            layer.mask = nil
        }
    }
}

private final class MobilePlayerContainer: UIViewController, UIGestureRecognizerDelegate {
    private let player: PlayerHostController
    private let onExpand: () -> Void
    private let viewport = MobilePlayerViewport()
    private var isMini = false
    private(set) var isClosing = false
    private var keyboardFrame: CGRect = .null
    private var miniFrame: CGRect?
    private var panFrame: CGRect?
    private var pinchFrame: CGRect?
    private var pinchAnchor: CGPoint = .zero
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
    private lazy var pinch = UIPinchGestureRecognizer(target: self, action: #selector(resized(_:)))
    private lazy var tap = UITapGestureRecognizer(target: self, action: #selector(tapped))

    init(player: PlayerHostController, onExpand: @escaping () -> Void) {
        self.player = player
        self.onExpand = onExpand
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        viewport.frame = view.bounds
        viewport.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(viewport)
        addChild(player)
        viewport.mount(player.view)
        player.didMove(toParent: self)
        pan.maximumNumberOfTouches = 1
        // Expansion requires a completed tap, after movement/pinch have failed.
        tap.require(toFail: pan)
        tap.require(toFail: pinch)
        for recognizer in [pan, pinch, tap] {
            recognizer.delegate = self
            viewport.addGestureRecognizer(recognizer)
            recognizer.isEnabled = false
        }
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardChanged(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardChanged(_:)),
            name: UIResponder.keyboardWillHideNotification, object: nil)
    }

    func setMini(_ mini: Bool) {
        view.layoutIfNeeded()
        isMini = mini
        viewport.isMini = mini
        viewport.autoresizingMask = mini ? [] : [.flexibleWidth, .flexibleHeight]
        viewport.isReceivingPiP = false
        panFrame = nil
        pinchFrame = nil
        for recognizer in [pan, pinch, tap] { recognizer.isEnabled = mini }
        setNeedsStatusBarAppearanceUpdate()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        view.setNeedsLayout()
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.25,
                       delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseInOut]) {
            self.view.layoutIfNeeded()
        }
    }

    func animateDismissal(pictureDidLeave: @escaping () -> Void, completion: @escaping () -> Void) {
        isClosing = true
        player.overlayHostingView?.alpha = 0
        view.backgroundColor = .black
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        if !reduceMotion {
            UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
                self.viewport.transform = CGAffineTransform(translationX: 0, y: self.view.bounds.height)
            } completion: { finished in
                if finished { pictureDidLeave() }
            }
        }
        // Fade the picture and its black surround together, so no letterbox edge
        // sweeps across the page as the video leaves the screen.
        UIView.animate(withDuration: reduceMotion ? 0.15 : 0.34, delay: 0, options: .curveEaseOut) {
            self.view.alpha = 0
        } completion: { _ in
            completion()
        }
    }

    func prepareForInlinePlayback(returningFromPiP: Bool = false) {
        UIView.performWithoutAnimation {
            viewport.isReceivingPiP = isMini && returningFromPiP
            view.setNeedsLayout()
            view.layoutIfNeeded()
            player.view.layoutIfNeeded()
            viewport.finishMiniClipping()
        }
    }

    private var availableArea: CGRect {
        var area = view.safeAreaLayoutGuide.layoutFrame.insetBy(dx: 12, dy: 12)
        let keyboard = view.convert(keyboardFrame, from: nil).intersection(view.bounds)
        if !keyboard.isNull, keyboard.height > 0 {
            area.size.height = max(0, min(area.maxY, keyboard.minY - 12) - area.minY)
        }
        return area
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard !isClosing else { return }
        viewport.frame = isMini ? MobileMiniPlayerGeometry.frame(miniFrame, in: availableArea) : view.bounds
        viewport.setNeedsLayout()
        viewport.layoutIfNeeded()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        // AVKit can finish its own layout after the container's last pass, including
        // on an interrupted rotation. Reconcile from the final bounds, never a saved
        // target size, and keep the same AVPlayer and PiP source attached.
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self, self.viewIfLoaded?.window != nil, self.player.parent === self else { return }
            UIView.performWithoutAnimation {
                self.view.setNeedsLayout()
                self.player.view.setNeedsLayout()
                self.view.layoutIfNeeded()
            }
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard isMini, !player.pipActive else { return false }
        // Leave SwiftUI button presses alone. Pinch may begin anywhere with two fingers.
        return gestureRecognizer === pinch || !MobileMiniPlayerGeometry.isButton(touch.location(in: viewport), in: viewport.bounds)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        (gestureRecognizer === pan && other === pinch) || (gestureRecognizer === pinch && other === pan)
    }

    @objc private func tapped() { if isMini, !player.pipActive { onExpand() } }

    @objc private func dragged(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began: panFrame = viewport.frame
        case .changed:
            guard pinch.state != .began, pinch.state != .changed, let panFrame else { return }
            let delta = recognizer.translation(in: view)
            place(panFrame.offsetBy(dx: delta.x, dy: delta.y))
        case .ended, .cancelled, .failed: panFrame = nil
        default: break
        }
    }

    @objc private func resized(_ recognizer: UIPinchGestureRecognizer) {
        switch recognizer.state {
        case .began:
            panFrame = nil
            pinchFrame = viewport.frame
            pinchAnchor = recognizer.location(in: view)
        case .changed:
            guard let pinchFrame else { return }
            let location = recognizer.location(in: view)
            let scaled = MobileMiniPlayerGeometry.scaled(pinchFrame, by: recognizer.scale,
                anchor: pinchAnchor, in: availableArea)
            place(scaled.offsetBy(dx: location.x - pinchAnchor.x, dy: location.y - pinchAnchor.y))
        case .ended, .cancelled, .failed: pinchFrame = nil
        default: break
        }
    }

    private func place(_ frame: CGRect) {
        miniFrame = MobileMiniPlayerGeometry.frame(frame, in: availableArea)
        // Finger tracking must not inherit a preceding full-screen transition animation.
        viewport.layer.removeAllAnimations()
        UIView.performWithoutAnimation {
            self.view.setNeedsLayout()
            self.view.layoutIfNeeded()
        }
    }

    @objc private func keyboardChanged(_ note: Notification) {
        keyboardFrame = note.name == UIResponder.keyboardWillHideNotification ? .null
            : (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect ?? .null)
        view.setNeedsLayout()
    }

    func removePlayer() {
        player.willMove(toParent: nil)
        player.view.removeFromSuperview()
        player.removeFromParent()
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .pad ? .all : PlayerOrientation.playerMask ?? .allButUpsideDown
    }
    override var childForStatusBarHidden: UIViewController? { isMini ? nil : player }
    override var childForHomeIndicatorAutoHidden: UIViewController? { isMini ? nil : player }
}
