import UIKit
import Combine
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

    func present(_ player: PlayerHostController, in scene: UIWindowScene, fadeIn: Bool = false) {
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
        if fadeIn, !UIAccessibility.isReduceMotionEnabled {
            // Start loading immediately. Only the player's appearance is animated.
            container.view.alpha = 0
            UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                container.view.alpha = 1
            }
        }
        PlayerModalPresence.notifyDidChange()
    }

    func minimize(_ player: PlayerHostController) {
        guard owns(player), presentation.mode != .mini, !player.pipActive, presentation.setMode(.mini) else { return }
        LogTap.shared.note("[MobilePlayer] mini host=\(player.diagnosticID)")
        player.setMobileMiniPlayer(true)
        container?.setMini(true)
        appWindow?.accessibilityElementsHidden = appWindowAccessibilityWasHidden
        appWindow?.makeKey()
        suspendedOrientation = PlayerOrientation.suspendFullscreen()
        PlayerModalPresence.notifyDidChange()
    }

    func expand(_ player: PlayerHostController) {
        guard owns(player), presentation.mode != .fullscreen, !player.pipActive, presentation.setMode(.fullscreen) else { return }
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
        guard owns(player), !presentation.isEnded, presentation.pipPhase == .inactive else { return }
        player.viewModel.endDoubleSpeedHold()
        presentation.willStartPiP()
        container?.finishMiniInteraction()
        LogTap.shared.note("[MobilePlayer] PiP origin=\(presentation.mode) host=\(player.diagnosticID)")
        player.pipActive = true
        player.viewModel.player.pictureInPictureActive = true
        player.viewModel.refreshPlaybackHaptics()
    }

    func pipDidStart(_ player: PlayerHostController) {
        guard owns(player), !presentation.isEnded, presentation.pipPhase == .starting else { return }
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
        guard owns(player), let window, let container, window.windowScene != nil,
              player.parent === container, presentation.restoreRequested() != nil else { completion(false); return }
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
        LogTap.shared.note("[MobilePlayer] inline request mode=\(presentation.mode) host=\(player.diagnosticID)")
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

/// Geometry is independent of the player. A drag never changes the playback surface's size.
struct MobileMiniPlayerGeometry {
    static let fallbackAspect: CGFloat = 16 / 9

    static func aspect(for video: CGSize) -> CGFloat? {
        guard video.width > 0, video.height > 0 else { return nil }
        let ratio = video.width / video.height
        return ratio.isFinite && ratio > 0 ? ratio : nil
    }

    static func cornerRadius(for size: CGSize) -> CGFloat {
        let shortSide = min(size.width, size.height)
        return min(shortSide / 2, max(10, min(24, shortSide * 0.11)))
    }

    // Store the preferred width and the fraction of travel along each axis. A keyboard,
    // rotation or narrower iPad window only constrains the displayed frame temporarily.
    struct Placement {
        private let width: CGFloat
        private let x: CGFloat
        private enum VerticalAnchor {
            case video(CGFloat)
            case handle(CGFloat)
        }
        private var vertical: VerticalAnchor

        init(_ frame: CGRect, in area: CGRect, edge: Edge? = nil) {
            width = frame.width
            // A narrow iPad window can leave no horizontal travel to infer the side from.
            if let edge {
                x = edge == .left ? 0 : 1
            } else {
                x = (frame.minX - area.minX) / max(1, area.width - frame.width)
            }
            vertical = .video((frame.minY - area.minY) / max(1, area.height - frame.height))
        }

        // A tab can travel farther than a tall movie. Preserve its center and the movie's
        // preferred width, and constrain only the visible picture when it reopens.
        mutating func moveHandle(to centerY: CGFloat, in area: CGRect) {
            guard area.height > 0 else { return }
            vertical = .handle((centerY - area.minY) / area.height)
        }

        func centerY(in area: CGRect, videoHeight: CGFloat) -> CGFloat {
            switch vertical {
            case .video(let y): area.minY + y * (area.height - videoHeight) + videoHeight / 2
            case .handle(let y): area.minY + y * area.height
            }
        }

        func frame(in area: CGRect, aspect: CGFloat, isPad: Bool = false) -> CGRect {
            let size = constrainedSize(width, in: area, aspect: aspect, isPad: isPad)
            let origin = CGPoint(x: area.minX + x * (area.width - size.width),
                                 y: centerY(in: area, videoHeight: size.height) - size.height / 2)
            return clamped(CGRect(origin: origin, size: size), in: area)
        }
    }

    private static func constrainedSize(_ proposedWidth: CGFloat, in area: CGRect, aspect: CGFloat,
                                        isPad: Bool) -> CGSize {
        guard area.width > 0, area.height > 0 else { return .zero }
        let maxWidth = min(640, area.width, min(640, area.height) * aspect)
        // Keep both transport buttons usable on wide films and tall clips.
        let minWidth = isPad ? max(aspect < 1 ? 160 : 224, 96 * aspect)
                             : max(aspect < 1 ? 124 : 160, 72 * aspect)
        let width = min(maxWidth, max(minWidth, proposedWidth))
        return CGSize(width: width, height: width / aspect)
    }

    static func frame(_ proposed: CGRect?, in area: CGRect, aspect: CGFloat = fallbackAspect,
                      isPad: Bool = false) -> CGRect {
        let width = proposed?.width ?? min(320, 320 * aspect, area.width * 0.58)
        let size = constrainedSize(width, in: area, aspect: aspect, isPad: isPad)
        guard size != .zero else { return .zero }
        let origin = proposed.map { CGPoint(x: $0.midX - size.width / 2, y: $0.midY - size.height / 2) }
            ?? CGPoint(x: area.maxX - size.width, y: area.maxY - size.height - 64)
        return clamped(CGRect(origin: origin, size: size), in: area)
    }

    static func clamped(_ frame: CGRect, in area: CGRect) -> CGRect {
        CGRect(x: min(max(area.minX, frame.minX), area.maxX - frame.width),
               y: min(max(area.minY, frame.minY), area.maxY - frame.height),
               width: frame.width, height: frame.height)
    }

    static func scaled(_ frame: CGRect, by scale: CGFloat, anchor: CGPoint, in area: CGRect,
                       translation: CGPoint = .zero, isPad: Bool = false) -> CGRect {
        guard scale.isFinite, scale > 0, let aspect = aspect(for: frame.size) else { return frame }
        let size = constrainedSize(frame.width * scale, in: area, aspect: aspect, isPad: isPad)
        let factor = size.width / frame.width
        // Apply the pinch and centroid movement together before clamping to avoid a jump at an edge.
        let origin = CGPoint(x: anchor.x + (frame.minX - anchor.x) * factor + translation.x,
                             y: anchor.y + (frame.minY - anchor.y) * factor + translation.y)
        return clamped(CGRect(origin: origin, size: size), in: area)
    }

    enum Edge { case left, right }

    /// Crossing the edge is deliberate. Neither a diagonal fling nor a projected inertial
    /// destination can hide a video released in the middle of the screen.
    static func hidingEdge(_ proposed: CGRect, in area: CGRect, translation: CGPoint, velocity: CGPoint) -> Edge? {
        guard abs(translation.x) >= 32, abs(translation.x) > abs(translation.y) else { return nil }
        let left = translation.x < 0
        let overrun = left ? area.minX - proposed.minX : proposed.maxX - area.maxX
        let speed = left ? -velocity.x : velocity.x
        let threshold = min(96, max(48, proposed.width * 0.28))
        guard overrun >= threshold || (overrun >= 0 && speed > max(850, abs(velocity.y) * 1.4)) else { return nil }
        return left ? .left : .right
    }

    /// Short cubic ease-out with initial speed equal to the release velocity up to a safety cap.
    struct Glide {
        static let duration: TimeInterval = 0.32
        let start: CGRect
        let distance: CGPoint

        init?(start: CGRect, velocity: CGPoint) {
            let speed = hypot(velocity.x, velocity.y)
            guard speed.isFinite, speed > 120 else { return nil }
            let factor = min(1, 1800 / speed) * Self.duration / 3
            self.start = start
            distance = CGPoint(x: velocity.x * factor, y: velocity.y * factor)
        }

        func frame(after elapsed: TimeInterval, in area: CGRect) -> CGRect {
            let remaining = 1 - min(1, max(0, elapsed / Self.duration))
            let progress = 1 - remaining * remaining * remaining
            return clamped(start.offsetBy(dx: distance.x * progress, dy: distance.y * progress), in: area)
        }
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
        let radius = isMini ? MobileMiniPlayerGeometry.cornerRadius(for: bounds.size) : 0
        // The returning rectangle fits the curved corners even for square and vertical films.
        let inset = isReceivingPiP ? 0.30 * radius / max(1, min(bounds.width, bounds.height)) : 0
        backgroundColor = isReceivingPiP ? .black : .clear
        let target = bounds.insetBy(dx: inset * bounds.width, dy: inset * bounds.height)
        if let videoView, videoView.frame != target { videoView.frame = target }
        updateClipping(radius: radius)
    }

    /// Commit the inline clip before AVKit hands the picture back to the app.
    func finishMiniClipping() {
        guard isMini else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: #keyPath(CALayer.cornerRadius))
        videoMask.removeAllAnimations()
        updateClipping(radius: MobileMiniPlayerGeometry.cornerRadius(for: bounds.size))
        CATransaction.commit()
    }

    private func updateClipping(radius: CGFloat) {
        guard layer.cornerRadius != radius || (layer.mask != nil) != isMini ||
                (isMini && (videoMask.bounds.size != bounds.size || videoMask.contentsScale != traitCollection.displayScale))
        else { return }
        layer.cornerRadius = radius
        layer.cornerCurve = .continuous
        layer.masksToBounds = isMini
        if isMini {
            videoMask.frame = bounds
            videoMask.path = UIBezierPath(roundedRect: bounds, cornerRadius: radius).cgPath
            videoMask.contentsScale = traitCollection.displayScale
            layer.mask = videoMask
        } else {
            layer.mask = nil
        }
    }
}

final class MobilePlayerContainer: UIViewController, UIGestureRecognizerDelegate {
    private typealias Geometry = MobileMiniPlayerGeometry
    private let isPad = UIDevice.current.userInterfaceIdiom == .pad
    private let player: PlayerHostController
    private let onExpand: () -> Void
    private let viewport = MobilePlayerViewport()
    private var isMini = false
    private(set) var isClosing = false
    private var keyboardFrame: CGRect = .null
    private var placement: Geometry.Placement?
    private var aspect = Geometry.fallbackAspect
    private var sizeObservation: AnyCancellable?
    private var hiddenEdge: Geometry.Edge?
    private enum HandleDrag {
        case pending
        case moving(startY: CGFloat)
        case pulling
    }
    private var handleDrag: HandleDrag?
    private var glide: Geometry.Glide?
    private var glideStart: CFTimeInterval = 0
    private var displayLink: CADisplayLink?
    private var panFrame: CGRect?
    private var pinchFrame: CGRect?
    private var pinchAnchor: CGPoint = .zero
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
    private lazy var pinch = UIPinchGestureRecognizer(target: self, action: #selector(resized(_:)))
    private lazy var tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
    private lazy var revealButton: UIButton = {
        var configuration = UIButton.Configuration.glass()
        configuration.cornerStyle = .capsule
        configuration.baseForegroundColor = .label
        configuration.contentInsets = .zero
        if isPad {
            configuration.preferredSymbolConfigurationForImage = .init(pointSize: 20, weight: .semibold)
        }
        let button = UIButton(configuration: configuration)
        button.accessibilityLabel = String(localized: "player.mini.show")
        button.addTarget(self, action: #selector(revealMini), for: .primaryActionTriggered)
        button.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(pulled(_:))))
        button.alpha = 0
        return button
    }()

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
        view.addSubview(revealButton)
        addChild(player)
        viewport.mount(player.view)
        player.didMove(toParent: self)
        let engine = player.viewModel.player
        // The probe publishes width, height, then pixel aspect. Read the completed display size
        // on the next main turn, including late native HLS metadata and episode changes.
        sizeObservation = engine.$sourceVideoWidth.combineLatest(engine.$sourceVideoHeight)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshVideoAspect() }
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
        finishMiniInteraction()
        isMini = mini
        if mini {
            aspect = Geometry.aspect(for: player.viewModel.videoSize) ?? aspect
        } else {
            hiddenEdge = nil
            revealButton.alpha = 0
            viewport.accessibilityElementsHidden = false
            viewport.isUserInteractionEnabled = true
        }
        viewport.isMini = mini
        viewport.autoresizingMask = mini ? [] : [.flexibleWidth, .flexibleHeight]
        viewport.isReceivingPiP = false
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
            if isMini { aspect = Geometry.aspect(for: player.viewModel.videoSize) ?? aspect }
            viewport.isReceivingPiP = isMini && returningFromPiP
            view.setNeedsLayout()
            view.layoutIfNeeded()
            player.view.layoutIfNeeded()
            viewport.finishMiniClipping()
        }
    }

    private var availableArea: CGRect {
        var area = view.safeAreaLayoutGuide.layoutFrame.insetBy(dx: 12, dy: 12)
        guard !keyboardFrame.isNull, let screen = view.window?.windowScene?.screen else { return area }
        let keyboard = view.convert(keyboardFrame, from: screen.coordinateSpace).intersection(view.bounds)
        // A floating iPad keyboard doesn't occupy the whole strip below its top edge.
        if !keyboard.isNull, keyboard.maxY >= area.maxY, keyboard.width >= area.width * 0.9 {
            area.size.height = max(0, min(area.maxY, keyboard.minY - 12) - area.minY)
        }
        return area
    }

    private func refreshVideoAspect() {
        guard isMini, !isClosing, panFrame == nil, pinchFrame == nil, handleDrag == nil, !player.pipActive,
              let next = Geometry.aspect(for: player.viewModel.videoSize),
              abs(aspect - next) > 0.0001 else { return }
        stopGlide()
        aspect = next
        animatePlacement()
    }

    private func animatePlacement(hiding: Bool = false) {
        view.setNeedsLayout()
        let duration = hiding ? 0.36 : 0.23
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : duration,
                       delay: 0, options: [.beginFromCurrentState, .allowUserInteraction,
                                           hiding ? .curveEaseInOut : .curveEaseOut]) {
            self.view.layoutIfNeeded()
        }
    }

    private func visibleFrame(in area: CGRect) -> CGRect {
        placement?.frame(in: area, aspect: aspect, isPad: isPad)
            ?? Geometry.frame(nil, in: area, aspect: aspect, isPad: isPad)
    }

    // An entirely offscreen display layer can stop accepting samples, and AVKit can pause
    // on return to it. Keep the same live surface under the glass handle at its original
    // bounds. Only its position and scale change, even during an interactive pull.
    private func positionHiddenVideo(_ frame: CGRect, progress: CGFloat = 0) {
        let handle = revealButton.frame
        let compact = min(32 / frame.width, min(40, handle.height) / frame.height)
        let scale = compact + progress * (1 - compact)
        viewport.bounds.size = frame.size
        viewport.transform = CGAffineTransform(scaleX: scale, y: scale)
        viewport.center = CGPoint(x: handle.midX + (frame.midX - handle.midX) * progress,
                                  y: handle.midY + (frame.midY - handle.midY) * progress)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard !isClosing else { return }
        var target = view.bounds
        if isMini {
            let area = availableArea
            guard area.width > 0, area.height > 0 else { return }
            target = visibleFrame(in: area)
            if let edge = hiddenEdge {
                let width: CGFloat = isPad ? 52 : 44
                let height = min(area.height, isPad ? 76 : 64)
                let y = placement?.centerY(in: area, videoHeight: target.height) ?? target.midY
                let handle = CGRect(x: edge == .left ? area.minX - 10 : area.maxX + 10 - width,
                                    y: min(max(area.minY, y - height / 2), area.maxY - height),
                                    width: width, height: height)
                UIView.performWithoutAnimation { revealButton.frame = handle }
                positionHiddenVideo(target)
            }
        }
        revealButton.alpha = hiddenEdge == nil ? 0 : 1
        if hiddenEdge == nil {
            if !viewport.transform.isIdentity { viewport.transform = .identity }
            if viewport.frame != target { viewport.frame = target }
        }
        viewport.setNeedsLayout()
        viewport.layoutIfNeeded()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        finishMiniInteraction()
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
        guard isMini, hiddenEdge == nil, !player.pipActive else { return false }
        stopGlide()
        // Leave SwiftUI button presses alone. Pinch may begin anywhere with two fingers.
        return gestureRecognizer === pinch || !MobileMiniPlayerGeometry.isButton(touch.location(in: viewport), in: viewport.bounds)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        (gestureRecognizer === pan && other === pinch) || (gestureRecognizer === pinch && other === pan)
    }

    @objc private func tapped() { if isMini, !player.pipActive { onExpand() } }

    @objc private func dragged(_ recognizer: UIPanGestureRecognizer) {
        guard isMini, !player.pipActive, pinchFrame == nil, hiddenEdge == nil else { return }
        switch recognizer.state {
        case .began:
            stopGlide()
            panFrame = viewport.frame
        case .changed, .ended:
            guard let panFrame else { return }
            let delta = recognizer.translation(in: view)
            let proposed = panFrame.offsetBy(dx: delta.x, dy: delta.y)
            if recognizer.state == .ended {
                self.panFrame = nil
                releaseMini(proposed, translation: delta, velocity: recognizer.velocity(in: view))
                refreshVideoAspect()
            } else {
                let area = availableArea
                let fitted = Geometry.clamped(proposed, in: area)
                place(fitted, in: area)
                // A short pull beyond the edge hints that the window can be tucked away.
                let limit = fitted.width * 0.45
                viewport.center.x += min(limit, max(-limit, (proposed.minX - fitted.minX) * 0.55))
            }
        case .cancelled, .failed:
            panFrame = nil
            animatePlacement()
        default: break
        }
    }

    func releaseMini(_ proposed: CGRect, translation: CGPoint, velocity: CGPoint) {
        guard isMini, !player.pipActive, hiddenEdge == nil else { return }
        stopGlide()
        let area = availableArea
        let fitted = Geometry.clamped(proposed, in: area)
        let edge = Geometry.hidingEdge(proposed, in: area, translation: translation, velocity: velocity)
        placement = Geometry.Placement(fitted, in: area, edge: edge)
        if let edge {
            hiddenEdge = edge
            viewport.isUserInteractionEnabled = false
            viewport.accessibilityElementsHidden = true
            let symbol = edge == .left ? "chevron.right" : "chevron.left"
            revealButton.configuration?.image = UIImage(systemName: symbol)
            animatePlacement(hiding: true)
            return
        }
        guard proposed.minX == fitted.minX, !UIAccessibility.isReduceMotionEnabled,
              let motion = Geometry.Glide(start: fitted, velocity: velocity),
              motion.frame(after: Geometry.Glide.duration, in: area) != fitted else {
            animatePlacement()
            return
        }
        place(fitted, in: area)
        glide = motion
        glideStart = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(advanceGlide(_:)))
        displayLink = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func advanceGlide(_ link: CADisplayLink) {
        guard let glide, isMini, !player.pipActive, view.window != nil else { stopGlide(); return }
        let elapsed = link.targetTimestamp - glideStart
        let area = availableArea
        let frame = glide.frame(after: elapsed, in: area)
        place(frame, in: area)
        if elapsed >= Geometry.Glide.duration || frame == glide.frame(after: Geometry.Glide.duration, in: area) {
            stopGlide()
        }
    }

    private func stopGlide() {
        displayLink?.invalidate()
        displayLink = nil
        glide = nil
    }

    func finishMiniInteraction() {
        stopGlide()
        panFrame = nil
        pinchFrame = nil
        handleDrag = nil
        if isMini {
            viewport.layer.removeAnimation(forKey: #keyPath(CALayer.position))
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }
    }

    @objc private func revealMini() {
        guard isMini, hiddenEdge != nil, !player.pipActive else { return }
        handleDrag = nil
        hiddenEdge = nil
        viewport.isUserInteractionEnabled = true
        viewport.accessibilityElementsHidden = false
        animatePlacement()
    }

    @objc private func pulled(_ recognizer: UIPanGestureRecognizer) {
        dragHandle(recognizer.state, translation: recognizer.translation(in: view),
                   velocity: recognizer.velocity(in: view))
    }

    func dragHandle(_ state: UIGestureRecognizer.State, translation: CGPoint, velocity: CGPoint) {
        guard isMini, let edge = hiddenEdge, !player.pipActive else { return }
        if state == .began { handleDrag = .pending }
        guard handleDrag != nil else { return }
        let finished = state == .ended || state == .cancelled || state == .failed
        defer {
            if finished {
                handleDrag = nil
                refreshVideoAspect()
            }
        }
        if state == .cancelled || state == .failed {
            animatePlacement()
            return
        }
        let sign: CGFloat = edge == .left ? 1 : -1
        let distance = max(0, sign * translation.x)
        // Lock the first clear direction. Sideways drift during a vertical move must
        // not expose the picture, even on a fast release.
        if case .pending = handleDrag, max(abs(translation.x), abs(translation.y)) >= 4 {
            handleDrag = distance > abs(translation.y) ? .pulling : .moving(startY: revealButton.center.y)
        }
        let area = availableArea
        guard !area.isEmpty else { return }
        switch handleDrag {
        case .moving(let startY):
            let half = revealButton.bounds.height / 2
            let y = min(area.maxY - half, max(area.minY + half, startY + translation.y))
            placement?.moveHandle(to: y, in: area)
            revealButton.center.y = y
            viewport.center = revealButton.center
        case .pulling:
            if state != .ended {
                let target = visibleFrame(in: area)
                positionHiddenVideo(target, progress: min(1, distance / (target.width / 2)))
            } else if distance > 36 || (distance > 10 && velocity.x * sign > 450) {
                revealMini()
            } else {
                animatePlacement()
            }
        default: break
        }
    }

    @objc private func resized(_ recognizer: UIPinchGestureRecognizer) {
        guard isMini, !player.pipActive, hiddenEdge == nil else { return }
        switch recognizer.state {
        case .began:
            stopGlide()
            panFrame = nil
            pinchFrame = Geometry.clamped(viewport.frame, in: availableArea)
            pinchAnchor = recognizer.location(in: view)
            recognizer.scale = 1
        case .changed:
            guard let pinchFrame else { return }
            let area = availableArea
            let location = recognizer.location(in: view)
            let delta = CGPoint(x: location.x - pinchAnchor.x, y: location.y - pinchAnchor.y)
            let scaled = Geometry.scaled(pinchFrame, by: recognizer.scale, anchor: pinchAnchor,
                                         in: area, translation: delta, isPad: isPad)
            place(scaled, in: area)
            // Rebase at the limit so reversing the gesture takes effect immediately.
            self.pinchFrame = scaled
            pinchAnchor = location
            recognizer.scale = 1
        case .ended, .cancelled, .failed:
            pinchFrame = nil
            refreshVideoAspect()
        default: break
        }
    }

    private func place(_ frame: CGRect, in area: CGRect) {
        placement = Geometry.Placement(frame, in: area)
        // Moving the window requires no layout of AVKit, the SwiftUI controls or the clip path.
        if viewport.bounds.size == frame.size {
            viewport.center = CGPoint(x: frame.midX, y: frame.midY)
        } else {
            UIView.performWithoutAnimation {
                viewport.frame = frame
                viewport.layoutIfNeeded()
            }
        }
    }

    @objc private func keyboardChanged(_ note: Notification) {
        finishMiniInteraction()
        keyboardFrame = note.name == UIResponder.keyboardWillHideNotification ? .null
            : (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect ?? .null)
        view.setNeedsLayout()
    }

    func removePlayer() {
        stopGlide()
        sizeObservation = nil
        player.willMove(toParent: nil)
        player.view.removeFromSuperview()
        player.removeFromParent()
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        isPad ? .all : PlayerOrientation.playerMask ?? .allButUpsideDown
    }
    override var childForStatusBarHidden: UIViewController? { isMini ? nil : player }
    override var childForHomeIndicatorAutoHidden: UIViewController? { isMini ? nil : player }
}
