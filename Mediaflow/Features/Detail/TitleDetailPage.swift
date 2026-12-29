import SwiftUI
#if os(iOS)
import UIKit
#elseif os(tvOS)
import AVFoundation
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct TitleDetailPage<Title: View, Actions: View, Metadata: View, Sections: View>: View {
    let backdrop: URL?
    var portraitBackdrop: URL? = nil
    var poster: URL? = nil
    var usesTVSectionBackdrop = false
    var fitsWidePortraitArtwork = false
    var expandsMobileArtwork = false
    let genres: [String]
    let certification: String?
    let synopsis: String?
    var synopsisIsPending = false
    var spoilerItem: JellyfinItem? = nil
    var personalRating: Double? = nil
    var onMore: (() -> Void)? = nil
    @ViewBuilder let title: () -> Title
    @ViewBuilder let actions: () -> Actions
    @ViewBuilder let metadata: () -> Metadata
    @ViewBuilder let sections: () -> Sections

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.pageBackground) private var pageBackground
    @Environment(\.detailReviewsModel) private var reviews
    @Environment(\.titleDetailPersonalScore) private var serverScore
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #if os(iOS)
    @Environment(\.colorScheme) private var colorScheme
    #elseif os(tvOS)
    @Environment(\.appState) private var appState
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var sectionArtwork: (backdrop: URL?, poster: URL?, image: PlatformImage)?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.tvHeroTrailerHandoff) private var heroTrailer
    @Environment(\.tvPosterReveal) private var posterReveal
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var sectionHasFocus: Bool

    private var showsDetailChrome: Bool { detailTrailer?.showsDetailChrome ?? true }

    private var detailTrailer: TVHeroTrailerHandoff? {
        guard let heroTrailer, let spoilerItem, heroTrailer.isHandingOff,
              heroTrailer.matches(spoilerItem, profile: appState.profileKey) else { return nil }
        return heroTrailer
    }
    #endif

    private var portrait: Bool {
        #if os(iOS)
        horizontalSizeClass == .compact && verticalSizeClass != .compact
        #else
        false
        #endif
    }

    private var inset: CGFloat { LayoutMetrics.current(horizontalSizeClass).rowInset }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    hero(width: geometry.size.width, topInset: geometry.safeAreaInsets.top,
                         viewportHeight: geometry.size.height)
                    #if !os(tvOS)
                    Divider()
                    #endif
                    VStack(alignment: .leading, spacing: 28) { sections() }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, portrait ? 14 : 18)
                        .padding(.bottom, 22)
                        .padding(.bottom, 24)
                        #if os(tvOS)
                        .focused($sectionHasFocus)
                        .onChange(of: sectionHasFocus) { _, focused in
                            if focused { detailTrailer?.leaveDetailHero() }
                        }
                        .opacity(showsDetailChrome ? 1 : 0)
                        .animation(TVHeroTrailerHandoff.revealAnimation, value: showsDetailChrome)
                        #endif
                }
            }
            .scrollIndicators(.hidden)
            #if os(iOS)
            .scrollEdgeEffectHidden(true, for: .top)
            #endif
            #if os(tvOS)
            .scrollClipDisabled()
            // A swipe can start scrolling before focus arrives in a lazy row.
            .onScrollGeometryChange(for: Bool.self) { scroll in
                scroll.contentOffset.y + scroll.contentInsets.top > 8
            } action: { _, belowTop in
                if belowTop { detailTrailer?.leaveDetailHero() }
            }
            #else
            .ignoresSafeArea(.container, edges: .top)
            #endif
            #if !os(tvOS)
            .overlayPreferenceValue(TitleDetailMenuPreference.self) { menu in
                if let menu {
                    TitleDetailMenuOverlay(menu: menu, safeViewport: geometry.frame(in: .global))
                }
            }
            #endif
        }
        #if os(tvOS)
        .ignoresSafeArea(.container, edges: .vertical)
        #endif
        .background {
            #if os(tvOS)
            if usesTVSectionBackdrop {
                televisionSectionBackground
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            } else {
                pageBackground.ignoresSafeArea()
            }
            #else
            pageBackground.ignoresSafeArea()
            #endif
        }
        #if os(tvOS)
        .onChange(of: appState.profileKey) { _, _ in heroTrailer?.stop() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { heroTrailer?.stop() }
        }
        #endif
        #if os(iOS)
        .onAppear { InterfaceDiagnostics.shared.mark(.titleAppeared) }
        .onDisappear { InterfaceDiagnostics.shared.mark(.titleDisappeared) }
        #else
        .environment(\.colorScheme, .dark)
        #endif
    }

    // Reuse the exact image selected by the hero, including its poster fallback.
    // An episode or profile change must never show the previous source behind the page.
    private var captureSectionArtwork: ((PlatformImage) -> Void)? {
        #if os(tvOS)
        guard usesTVSectionBackdrop else { return nil }
        return { image in
            sectionArtwork = (backdrop, poster, image)
            posterReveal?.artworkReady = true
        }
        #else
        nil
        #endif
    }

    #if os(tvOS)
    private var televisionSectionBackground: some View {
        // One fixed material behind the scrolling rows. Only the hero moves or plays video.
        GeometryReader { viewport in
            Color(white: 0.065)
            if !reduceTransparency, let sectionArtwork,
               sectionArtwork.backdrop == backdrop, sectionArtwork.poster == poster {
                Image(platformImage: sectionArtwork.image)
                    .resizable().scaledToFill()
                    .frame(width: viewport.size.width, height: viewport.size.height)
                    .clipped()
                    .overlay { Rectangle().fill(.ultraThinMaterial) }
                    .overlay {
                        // Secondary labels need readable contrast even over a bright sky.
                        LinearGradient(colors: [.black.opacity(0.50), .black.opacity(0.54)],
                                       startPoint: .top, endPoint: .bottom)
                    }
            }
        }
    }

    @ViewBuilder private var televisionHeroArtwork: some View {
        if usesTVSectionBackdrop {
            heroArtwork.mask {
                LinearGradient(stops: [
                    .init(color: .white, location: 0.66),
                    .init(color: .white.opacity(0.88), location: 0.78),
                    .init(color: .white.opacity(0.20), location: 0.93),
                    .init(color: .clear, location: 1)
                ], startPoint: .top, endPoint: .bottom)
                .background(Color.white.opacity(showsDetailChrome ? 0 : 1))
                .animation(TVHeroTrailerHandoff.revealAnimation, value: showsDetailChrome)
            }
        } else {
            heroArtwork
        }
    }
    #endif

    private func hero(width: CGFloat, topInset: CGFloat, viewportHeight: CGFloat) -> some View {
        let alignment: HorizontalAlignment = portrait ? .center : .leading
        let columnWidth = portrait ? width - inset * 2 : min(width * 0.53, 760)
        #if os(tvOS)
        // Keep the actions inside the title-safe area and let the next section begin over the fade.
        let minimumHeight = max(0, viewportHeight - 52)
        let bottomInset: CGFloat = 88
        #elseif os(iOS)
        let defaultHeight = width * (portrait ? 1.42 : 0.365)
        let hasArtwork = backdrop != nil || portraitBackdrop != nil || poster != nil
        let artworkHeight = portrait ? width * 1.58 : MobileHeroLayout.wideArtworkHeight(
            in: CGSize(width: width, height: viewportHeight), compactHeight: verticalSizeClass == .compact
        )
        let minimumHeight = expandsMobileArtwork && hasArtwork ? max(defaultHeight, artworkHeight) : defaultHeight
        let bottomInset: CGFloat = portrait ? 21 : 26
        #else
        let minimumHeight = width * (portrait ? 1.42 : 0.365)
        let bottomInset: CGFloat = portrait ? 21 : 26
        #endif

        return VStack(alignment: alignment, spacing: portrait ? 12 : 14) {
            title()
                .environment(\.colorScheme, .dark)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("title-detail.heading")

            if !genres.isEmpty || certification != nil {
                HStack(spacing: 7) {
                    if !genres.isEmpty {
                        Text(verbatim: genres.prefix(portrait ? 3 : 5).joined(separator: " · "))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    if let certification, !certification.isEmpty {
                        #if os(tvOS)
                        if !genres.isEmpty { Text("·") }
                        Text(verbatim: certification).fixedSize()
                        #else
                        Text(verbatim: certification).metadataBox()
                        #endif
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.9))
            }

            if portrait { actions() }

            if let onMore {
                DetailHeroSynopsis(text: synopsis, isPending: synopsisIsPending, spoilerItem: spoilerItem, onTap: onMore)
                    .environment(\.colorScheme, .dark)
            }

            metadata()
                .environment(\.colorScheme, .dark)
                #if os(tvOS)
                .environment(\.tvGenreCertification, certification)
                #endif
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .frame(maxWidth: .infinity, alignment: .leading)

            let status = PersonalReviewStatus(own: reviews?.ownReview, serverScore: serverScore, privateScore: personalRating)
            if let item = spoilerItem, item.type == .movie || item.type == .series, status.hasReviewOrRating {
                TitlePersonalRatingLabel(score: status.score)
                    .environment(\.colorScheme, .dark)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("title-detail.personal-rating")
            }

            if !portrait { actions() }
        }
        .frame(width: max(1, columnWidth), alignment: portrait ? .center : .leading)
        .padding(.horizontal, inset)
        .padding(.top, topInset + 24)
        .padding(.bottom, bottomInset)
        .frame(maxWidth: .infinity, minHeight: minimumHeight,
               alignment: portrait ? .bottom : .bottomLeading)
        #if os(tvOS)
        // Keep the focus targets laid out while the playing layer changes hosts.
        // Only the foreground moves. The picture behind it stays anchored to the viewport.
        .offset(y: showsDetailChrome || reduceMotion ? 0 : 28)
        .opacity(showsDetailChrome ? 1 : 0.01)
        .animation(TVHeroTrailerHandoff.revealAnimation, value: showsDetailChrome)
        #endif
        .background(alignment: .top) {
            #if os(tvOS)
            televisionHeroArtwork.frame(height: viewportHeight)
                .ignoresSafeArea(.container, edges: .horizontal)
            #else
            heroArtwork
            #endif
        }
    }

    private var heroArtwork: some View {
        GeometryReader { geometry in
            let first = (portrait ? portraitBackdrop ?? backdrop : backdrop) ?? poster
            let fallback = first == poster ? backdrop : poster
            #if os(iOS)
            let darkPage = colorScheme == .dark
            #elseif os(tvOS)
            let darkPage = true
            #else
            let darkPage = false
            #endif
            ZStack {
                AsyncCachedImage(url: first, fallbackURL: fallback, onImageLoaded: captureSectionArtwork) { image, size in
                    let fill = image.resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                    if portrait, fitsWidePortraitArtwork, size.width > 2 * size.height {
                        fill.blur(radius: 24, opaque: true)
                            .overlay {
                                image.resizable().scaledToFit()
                                    .frame(width: geometry.size.width, height: geometry.size.height)
                            }
                            .clipped()
                    } else {
                        fill
                    }
                } placeholder: {
                    darkPage ? pageBackground : Color(white: 0.12)
                }
                #if os(tvOS)
                if let detailTrailer {
                    TVHeroTrailerSurface(handoff: detailTrailer, placement: .detail)
                        // Keep artwork out of the handoff even if a window transaction
                        // briefly composites the two surfaces with partial opacity.
                        .background(.black)
                        .opacity(detailTrailer.hasEnded ? 0 : 1)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.38), value: detailTrailer.hasEnded)
                }
                #endif
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            #if os(tvOS)
            .overlay {
                TVHeroArtworkShade()
                    .opacity(showsDetailChrome ? 1 : 0)
                    .animation(TVHeroTrailerHandoff.revealAnimation, value: showsDetailChrome)
            }
            #else
            .overlay {
                if !portrait {
                    LinearGradient(stops: [
                        .init(color: darkPage ? pageBackground : Color(white: 0.05), location: 0),
                        .init(color: .black.opacity(0.86), location: 0.27),
                        .init(color: .clear, location: 0.78)
                    ], startPoint: .leading, endPoint: .trailing)
                }
            }
            .overlay {
                LinearGradient(stops: [
                    .init(color: .black.opacity(0.28), location: 0),
                    .init(color: .clear, location: 0.23),
                    .init(color: .black.opacity(portrait ? 0.08 : 0.16), location: 0.52),
                    .init(color: .black.opacity(portrait ? 0.78 : 0.55), location: 0.85),
                    .init(color: .black, location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
            #endif
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

#if os(tvOS)
/// Keeps the Mediaflow text column readable over the same artwork on Home and in details.
struct TVHeroArtworkShade: View {
    var body: some View {
        ZStack {
            LinearGradient(stops: [
                .init(color: .black.opacity(0.68), location: 0),
                .init(color: .black.opacity(0.48), location: 0.26),
                .init(color: .black.opacity(0.14), location: 0.50),
                .init(color: .clear, location: 0.74)
            ], startPoint: .leading, endPoint: .trailing)
            LinearGradient(stops: [
                .init(color: .black.opacity(0.30), location: 0),
                .init(color: .clear, location: 0.25),
                .init(color: .black.opacity(0.12), location: 0.56),
                .init(color: .black.opacity(0.36), location: 0.83),
                .init(color: .black, location: 1)
            ], startPoint: .top, endPoint: .bottom)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

extension EnvironmentValues {
    @Entry var tvHeroTrailerHandoff: TVHeroTrailerHandoff? = nil
    @Entry var tvGenreCertification: String? = nil
    @Entry var tvPosterReveal: TVPosterReveal? = nil
}

/// Keeps the decoded video in one AVPlayerLayer while its host moves from Home, through the
/// detail cover presentation, into the detail artwork. The cover can load on its normal route.
@MainActor @Observable
final class TVHeroTrailerHandoff {
    private(set) var isReadyForDisplay = false
    private(set) var hasEnded = false
    private(set) var isHandingOff = false
    private(set) var showsDetailChrome = false

    private static let revealDuration = 0.54
    static var revealAnimation: Animation? {
        UIAccessibility.isReduceMotionEnabled ? nil : .easeInOut(duration: revealDuration)
    }

    private enum Location { case carousel, opening, landing, detail, returning }

    @ObservationIgnored private var location: Location = .carousel
    @ObservationIgnored private var bridge: UIWindow?
    @ObservationIgnored private weak var carouselHost: TVHeroTrailerHost?
    @ObservationIgnored private weak var detailHost: TVHeroTrailerHost?
    let audio = HeroTrailerAudio()
    private var player: AVPlayer { audio.player }
    @ObservationIgnored private let video = HomeHeroTrailerVideoView(frame: .zero)
    @ObservationIgnored private var readiness: NSKeyValueObservation?
    @ObservationIgnored private var status: NSKeyValueObservation?
    @ObservationIgnored private var notifications: [any NSObjectProtocol] = []
    @ObservationIgnored private var transitionTask: Task<Void, Never>?
    @ObservationIgnored private var firstFrameTimeout: Task<Void, Never>?
    @ObservationIgnored private var landingTimeout: Task<Void, Never>?
    @ObservationIgnored private var endTask: Task<Void, Never>?
    @ObservationIgnored private var finish: (() -> Void)?
    @ObservationIgnored private var canLandAt: ContinuousClock.Instant = .now
    @ObservationIgnored private var leftDetailHero = false
    @ObservationIgnored private var didRequestPlayback = false
    private let profile: ProfileKey
    private let serverID: String
    private let itemID: String
    private let originalItem: ObjectIdentifier
    private let diagnosticID = UUID().uuidString

    init(item: JellyfinItem, profile: ProfileKey, url: URL, finish: (() -> Void)? = nil) {
        self.profile = profile
        serverID = item.serverID ?? profile.serverID
        itemID = item.id
        self.finish = finish

        let playerItem = HomeHeroTrailerStream.previewItem(url: url)
        originalItem = ObjectIdentifier(playerItem)
        player.appliesMediaSelectionCriteriaAutomatically = false
        player.allowsExternalPlayback = false
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.actionAtItemEnd = .pause
        video.playerLayer.player = player
        video.isUserInteractionEnabled = false
        video.accessibilityElementsHidden = true

        readiness = video.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            Task { @MainActor [weak self] in
                guard let self, !self.hasEnded, !self.isReadyForDisplay else { return }
                self.firstFrameTimeout?.cancel()
                self.isReadyForDisplay = true
                self.log("first frame")
            }
        }
        status = playerItem.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor [weak self] in self?.finishPlayback() }
        }
        for name in [AVPlayerItem.didPlayToEndTimeNotification, AVPlayerItem.failedToPlayToEndTimeNotification] {
            notifications.append(NotificationCenter.default.addObserver(forName: name, object: playerItem, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.finishPlayback() }
            })
        }
        video.replaceItem(with: playerItem)
    }

    isolated deinit {
        transitionTask?.cancel()
        endTask?.cancel()
        stopObserving()
        player.pause()
        finish?()
        video.removeFromSuperview()
        detachBridge()
    }

    func matches(_ item: JellyfinItem, profile: ProfileKey?) -> Bool {
        profile == self.profile && item.id == itemID && (item.serverID ?? self.profile.serverID) == serverID
    }

    func play() {
        guard !hasEnded else { return }
        didRequestPlayback = true
        player.play()
        // A stalled HLS playlist may never fail or deliver a first frame. In that case the
        // normal on-screen preview timer never starts, so release the encoding separately.
        guard !isReadyForDisplay, firstFrameTimeout == nil else { return }
        firstFrameTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled, let self, !self.isReadyForDisplay, !self.hasEnded else { return }
            self.stop()
        }
    }

    func stop() {
        transitionTask?.cancel()
        endTask?.cancel()
        audio.setMuted(true)
        hasEnded = true
        isHandingOff = false
        detachBridge()
        video.removeFromSuperview()
        player.pause()
        stopObserving()
        video.replaceItem(with: nil)
        finishStream()
    }

    func finishPreview() {
        guard !isHandingOff else { return }
        finishPlayback()
    }

    func beginDetailTransition() -> Bool {
        guard location == .carousel, isReadyForDisplay, !hasEnded,
              let host = carouselHost, let window = host.window, let scene = window.windowScene,
              video.superview === host else { return false }
        let source = host.convert(host.bounds, to: window).intersection(window.bounds)
        guard !source.isEmpty, !source.isNull else { return false }
        // The modal's transition can cover subviews of the app window before the detail is ready.
        let bridge = TVHeroTrailerBridgeWindow(windowScene: scene)
        bridge.windowLevel = UIWindow.Level(rawValue: window.windowLevel.rawValue + 1)
        bridge.isUserInteractionEnabled = false
        bridge.accessibilityElementsHidden = true
        bridge.backgroundColor = .clear
        let controller = UIViewController()
        let canvas = UIView(frame: bridge.bounds)
        canvas.backgroundColor = .clear
        controller.view = canvas
        bridge.rootViewController = controller
        canvas.addSubview(video)
        video.frame = canvas.convert(window.convert(source, to: bridge), from: bridge)
        video.autoresizingMask = []
        self.bridge = bridge
        bridge.isHidden = false
        audio.setMuted(true)
        location = .opening
        showsDetailChrome = false
        leftDetailHero = false
        isHandingOff = true
        log("handoff begin")

        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        canLandAt = .now.advanced(by: reduceMotion ? .zero : .milliseconds(360))
        UIView.animate(withDuration: reduceMotion ? 0 : 0.27, delay: 0, options: [.beginFromCurrentState, .curveEaseInOut]) {
            canvas.backgroundColor = .black
            self.video.frame = canvas.bounds
        }
        landingTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self else { return }
            self.log("handoff timed out")
            self.stop()
        }
        return true
    }

    func returnToCarousel() {
        guard isHandingOff else { return }
        transitionTask?.cancel()
        detachBridge()
        detailHost = nil
        guard !hasEnded, !leftDetailHero else { stop(); return }
        location = .returning
        video.playerLayer.removeAnimation(forKey: "revealTrailer")
        video.cropsCaptionArea = true
        if let carouselHost, carouselHost.window != nil {
            updateHost(carouselHost)
        } else {
            transitionTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, self?.location == .returning else { return }
                self?.stop()
            }
        }
    }

    /// Browsing the sections ends this preview. Keep the last frame attached
    /// during the dissolve, even when the swipe arrives during the handoff.
    func leaveDetailHero() {
        guard isHandingOff, location != .returning, !leftDetailHero, !hasEnded else { return }
        leftDetailHero = true
        if location == .detail { finishPlayback() } else { player.pause() }
        log("detail scroll")
    }

    fileprivate func updateHost(_ host: TVHeroTrailerHost) {
        guard host.window != nil, !host.bounds.isEmpty else { return }
        switch host.placement {
        case .carousel:
            guard !hasEnded else { return }
            carouselHost = host
            if location == .returning {
                transitionTask?.cancel()
                location = .carousel
                mount(in: host)
                if didRequestPlayback { player.play() }
                log("handoff return")
                isHandingOff = false
            } else if location == .carousel {
                mount(in: host)
            }
        case .detail:
            guard isHandingOff else { return }
            detailHost = host
            if location == .opening {
                scheduleLanding()
            } else if location == .detail, !hasEnded {
                mount(in: host)
                updateDetailPlayback()
            }
        }
    }

    fileprivate func removeHost(_ host: TVHeroTrailerHost) {
        if carouselHost === host { carouselHost = nil }
        if detailHost === host {
            detailHost = nil
            if location == .detail { player.pause() }
        }
    }

    private func scheduleLanding() {
        guard let bridge, detailTarget(in: bridge) != nil else { return }
        transitionTask?.cancel()
        location = .landing
        transitionTask = Task { [weak self] in
            guard let deadline = self?.canLandAt else { return }
            try? await Task.sleep(until: deadline)
            guard !Task.isCancelled, let self else { return }
            self.landInDetail()
        }
    }

    private func landInDetail() {
        guard let bridge, let canvas = bridge.rootViewController?.view else { return }
        // The cover can replace its first artwork view while detail data arrives. Keep the
        // playing layer in the bridge until the next host lays out within the opening deadline.
        guard let (host, window) = detailTarget(in: bridge) else {
            location = .opening
            return
        }
        let target = window.convert(host.convert(host.bounds, to: window), to: bridge)
        let destination = canvas.convert(target, from: bridge)
        let movesFrame = !video.frame.integral.equalTo(destination.integral)
        UIView.animate(withDuration: movesFrame && !UIAccessibility.isReduceMotionEnabled ? 0.30 : 0, delay: 0,
                       options: [.beginFromCurrentState, .curveEaseInOut]) {
            self.video.frame = destination
            canvas.backgroundColor = .clear
        } completion: { [weak self, bridge] _ in
            guard let self, self.bridge === bridge else { return }
            guard let (host, _) = self.detailTarget(in: bridge) else {
                self.location = .opening
                return
            }
            self.location = .detail
            self.landingTimeout?.cancel()
            // Removing the temporary UIWindow immediately can uncover the poster while
            // the destination window still shows its previous frame. Reparent the layer
            // atomically and retire the window after Core Animation presents the change.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            CATransaction.setCompletionBlock { [weak self, weak bridge] in
                Task { @MainActor in
                    guard let self, let bridge, self.bridge === bridge, self.location == .detail else { return }
                    self.detachBridge()
                    if self.hasEnded { self.releaseFinishedItemAfterFade() }
                }
            }
            self.mount(in: host)
            self.revealDetail()
            CATransaction.commit()
            self.updateDetailPlayback()
            self.log("handoff detail")
        }
    }

    /// Both hosts can already be full screen. Animate the *picture* from the caption-safe
    /// preview crop to its native aspect-fill framing, even when their frames are identical.
    private func revealDetail() {
        let size = player.currentItem?.presentationSize ?? .zero
        let bounds = video.bounds
        let crop = HomeHeroTrailerVideoView.autoplayFrame(in: bounds, videoSize: size,
                                                          topInset: video.topLetterboxInset)
        video.cropsCaptionArea = false
        video.layoutIfNeeded()
        if !UIAccessibility.isReduceMotionEnabled, !hasEnded,
           let transform = Self.previewTransform(in: bounds, picture: size, crop: crop) {
            let reveal = CABasicAnimation(keyPath: "transform")
            reveal.fromValue = CATransform3DMakeAffineTransform(transform)
            reveal.toValue = CATransform3DIdentity
            reveal.duration = Self.revealDuration
            reveal.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            video.playerLayer.add(reveal, forKey: "revealTrailer")
        }
        showsDetailChrome = true
    }

    static func previewTransform(in bounds: CGRect, picture: CGSize, crop: CGRect) -> CGAffineTransform? {
        guard !bounds.isEmpty, !crop.isEmpty, picture.width > 0, picture.height > 0 else { return nil }
        let fill = max(bounds.width / picture.width, bounds.height / picture.height)
        let zoom = crop.width / (picture.width * fill)
        guard zoom.isFinite, zoom > 0 else { return nil }
        return CGAffineTransform(a: zoom, b: 0, c: 0, d: zoom,
                                 tx: crop.midX - bounds.midX, ty: crop.midY - bounds.midY)
    }

    private func detailTarget(in bridge: UIWindow) -> (TVHeroTrailerHost, UIWindow)? {
        guard let host = detailHost, let window = host.window, !host.bounds.isEmpty,
              window.windowScene === bridge.windowScene else { return nil }
        return (host, window)
    }

    private func mount(in host: UIView) {
        if video.superview !== host { host.addSubview(video) }
        video.frame = host.bounds
        video.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    private func detachBridge() {
        landingTimeout?.cancel()
        landingTimeout = nil
        video.layer.removeAllAnimations()
        bridge?.isHidden = true
        bridge?.rootViewController = nil
        bridge = nil
    }

    private func updateDetailPlayback() {
        if leftDetailHero { finishPlayback() }
        else if !hasEnded, didRequestPlayback { player.play() }
        else { player.pause() }
    }

    private func finishPlayback() {
        guard !hasEnded else { return }
        audio.setMuted(true)
        hasEnded = true
        player.pause()
        if bridge == nil { releaseFinishedItemAfterFade() }
    }

    private func releaseFinishedItemAfterFade() {
        endTask?.cancel()
        endTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(550))
            guard !Task.isCancelled, let self, self.bridge == nil else { return }
            self.stopObserving()
            self.video.replaceItem(with: nil)
            self.finishStream()
        }
    }

    private func finishStream() {
        finish?()
        finish = nil
    }

    private func stopObserving() {
        firstFrameTimeout?.cancel()
        readiness = nil
        status = nil
        for notification in notifications { NotificationCenter.default.removeObserver(notification) }
        notifications.removeAll()
    }

    private func log(_ event: String) {
        let position = player.currentTime().seconds
        guard position.isFinite else { return }
        let sameItem = player.currentItem.map(ObjectIdentifier.init) == originalItem
        let timestamp = String(format: "%.2f", position)
        LogTap.shared.note("[HeroTrailer] \(diagnosticID) \(event) position=\(timestamp) sameItem=\(sameItem)")
    }
}

struct TVHeroTrailerSurface: UIViewRepresentable {
    enum Placement { case carousel, detail }
    let handoff: TVHeroTrailerHandoff
    let placement: Placement

    func makeUIView(context: Context) -> TVHeroTrailerHost { TVHeroTrailerHost(placement: placement) }

    func updateUIView(_ host: TVHeroTrailerHost, context: Context) {
        if host.handoff !== handoff { host.handoff?.removeHost(host) }
        host.handoff = handoff
        handoff.updateHost(host)
    }

    static func dismantleUIView(_ host: TVHeroTrailerHost, coordinator: ()) {
        host.handoff?.removeHost(host)
        host.handoff = nil
    }
}

final class TVHeroTrailerHost: UIView {
    let placement: TVHeroTrailerSurface.Placement
    weak var handoff: TVHeroTrailerHandoff?

    init(placement: TVHeroTrailerSurface.Placement) {
        self.placement = placement
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { handoff?.removeHost(self) } else { handoff?.updateHost(self) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        handoff?.updateHost(self)
    }
}

private final class TVHeroTrailerBridgeWindow: UIWindow {
    override var canBecomeKey: Bool { false }
}

#endif

struct TitleDetailName: View {
    let name: String

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        Text(verbatim: name)
            .font(.system(size: titleSize, weight: .bold))
            .tracking(-0.7)
            .multilineTextAlignment(portrait ? .center : .leading)
            .lineLimit(3)
            .minimumScaleFactor(0.6)
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.5), radius: 9, y: 2)
    }

    private var portrait: Bool {
        #if os(iOS)
        sizeClass == .compact && verticalSizeClass != .compact
        #else
        false
        #endif
    }

    private var titleSize: CGFloat {
        #if os(tvOS)
        76
        #else
        sizeClass == .compact ? 44 : 56
        #endif
    }
}

struct TitleDetailActions<Primary: View, Secondary: View, Trailing: View>: View {
    var centered = false
    @ViewBuilder let primary: () -> Primary
    @ViewBuilder let secondary: () -> Secondary
    @ViewBuilder let trailing: () -> Trailing

    @State private var isExpanded = false
    #if !os(tvOS)
    @Namespace private var menuOwner
    #endif

    var body: some View {
        #if os(tvOS)
        VStack(alignment: centered ? .center : .leading, spacing: isExpanded ? 12 : 0) {
            controls
            FlowLayout(alignment: centered ? .center : .leading, spacing: 10) {
                secondary()
            }
            .environment(\.titleDetailActionGlass, .labeled)
            .padding(isExpanded ? 12 : 0)
            .background(.regularMaterial, in: .rect(cornerRadius: 18))
            .frame(height: isExpanded ? nil : 0)
            .clipped()
            .opacity(isExpanded ? 1 : 0)
            .allowsHitTesting(isExpanded)
            .accessibilityHidden(!isExpanded)
            .focusSuppressed(!isExpanded)
        }
        #else
        controls
        #endif
    }

    private var controls: some View {
        #if os(tvOS)
        let spacing: CGFloat = 20
        #else
        let spacing: CGFloat = 10
        #endif
        return HStack(spacing: spacing) {
            primary()
            Button { setExpanded(!isExpanded) } label: {
                TitleDetailCircle(symbol: isExpanded ? "minus" : "plus", diameter: TitleDetailCircle.actionDiameter)
            }
            #if os(tvOS)
            .tvIconButtonStyle()
            #else
            #if os(iOS)
            .detailArtworkGlass()
            #else
            .catalogArtworkGlass(.circle)
            #endif
            .anchorPreference(key: TitleDetailMenuPreference.self, value: .bounds) { bounds in
                TitleDetailMenu(owner: menuOwner, buttonBounds: bounds, isPresented: isExpanded,
                                content: AnyView(secondary()), close: { setExpanded(false) })
            }
            #endif
            .accessibilityLabel(Text("detail.title.actions"))
            .accessibilityAddTraits(isExpanded ? .isSelected : [])
            trailing()
        }
    }

    private func setExpanded(_ expanded: Bool) {
        withAnimation(.snappy(duration: 0.24)) {
            isExpanded = expanded
        }
    }
}

#if !os(tvOS)
private struct TitleDetailMenu {
    let owner: Namespace.ID
    let buttonBounds: Anchor<CGRect>
    let isPresented: Bool
    let content: AnyView
    let close: () -> Void
}

private struct TitleDetailMenuPreference: PreferenceKey {
    static var defaultValue: TitleDetailMenu? { nil }

    static func reduce(value: inout TitleDetailMenu?, nextValue: () -> TitleDetailMenu?) {
        value = nextValue() ?? value
    }
}

private struct TitleDetailMenuOverlay: View {
    let menu: TitleDetailMenu
    let safeViewport: CGRect
    @State private var openingFrame: CGRect?

    var body: some View {
        GeometryReader { geometry in
            let canvas = geometry.frame(in: .global)
            let intersection = safeViewport.intersection(canvas)
            let available = (intersection.isEmpty ? canvas : intersection).insetBy(dx: 12, dy: 8)
            let bounds = available.offsetBy(dx: -canvas.minX, dy: -canvas.minY)
            let buttonFrame = geometry[menu.buttonBounds]
            let anchor = openingFrame?.offsetBy(dx: -canvas.minX, dy: -canvas.minY) ?? buttonFrame
            let usesTwoColumns = bounds.height < 390 && bounds.width >= 460
            let width = max(1, min(usesTwoColumns ? 576 : 288, bounds.width))
            TitleDetailMenuPlacement(viewport: bounds, button: anchor, width: width) {
                panel(usesTwoColumns: usesTwoColumns)
            }
            .onChange(of: menu.isPresented, initial: true) { _, isPresented in
                if isPresented { openingFrame = buttonFrame.offsetBy(dx: canvas.minX, dy: canvas.minY) }
            }
        }
    }

    private func panel(usesTwoColumns: Bool) -> some View {
        Group {
            if usesTwoColumns {
                LazyVGrid(columns: [.init(.flexible(), spacing: 4), .init(.flexible())], spacing: 2) {
                    menu.content
                }
            } else {
                VStack(alignment: .leading, spacing: 2) { menu.content }
            }
        }
        .environment(\.titleDetailActionSelection, ViewAction(owner: menu.owner, perform: menu.close))
        .padding(7)
        .glassEffect(.regular.tint(.black.opacity(0.32)), in: .rect(cornerRadius: 24))
        .contentShape(Rectangle())
        .environment(\.colorScheme, .dark)
        .onTapGesture(perform: menu.close)
        .background {
            if menu.isPresented { TitleDetailMenuOutsideTap(action: menu.close) }
        }
        .opacity(menu.isPresented ? 1 : 0)
        .allowsHitTesting(menu.isPresented)
        .accessibilityHidden(!menu.isPresented)
        .focusSuppressed(!menu.isPresented)
        .accessibilityAction(.escape, menu.close)
    }
}

#if os(iOS)
/// Observe taps in the menu's window while leaving the scroll view's pan gesture available.
private struct TitleDetailMenuOutsideTap: UIViewRepresentable {
    let action: () -> Void

    func makeUIView(context: Context) -> Observer {
        let view = Observer()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Observer, context: Context) { view.action = action }

    static func dismantleUIView(_ view: Observer, coordinator: ()) { view.detach() }

    final class Observer: UIView, UIGestureRecognizerDelegate {
        var action: (() -> Void)?
        private weak var observedWindow: UIWindow?
        private lazy var tap: UITapGestureRecognizer = {
            let gesture = UITapGestureRecognizer(target: self, action: #selector(dismissMenu))
            gesture.delaysTouchesBegan = true
            gesture.delegate = self
            return gesture
        }()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            guard let window else { return }
            window.addGestureRecognizer(tap)
            observedWindow = window
        }

        func detach() {
            observedWindow?.removeGestureRecognizer(tap)
            observedWindow = nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            !bounds.contains(touch.location(in: self))
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            !(otherGestureRecognizer is UIPanGestureRecognizer)
        }

        @objc private func dismissMenu() { action?() }
    }
}
#elseif os(macOS)
private struct TitleDetailMenuOutsideTap: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> Observer { Observer() }

    func updateNSView(_ view: Observer, context: Context) { view.action = action }

    static func dismantleNSView(_ view: Observer, coordinator: ()) { view.detach() }

    final class Observer: NSView {
        var action: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self, event.window === window,
                      !bounds.contains(convert(event.locationInWindow, from: nil)) else { return event }
                action?()
                return nil
            }
        }

        func detach() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
#endif

private struct TitleDetailMenuPlacement: Layout {
    let viewport: CGRect
    let button: CGRect
    let width: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let content = subviews.first else { return }
        let panelSize = ProposedViewSize(width: width, height: nil)
        let height = content.sizeThatFits(panelSize).height
        let left = min(max(button.maxX - width, viewport.minX), viewport.maxX - width)
        let top = max(viewport.minY, min(button.minY - height - 6, viewport.maxY - height))
        content.place(at: CGPoint(x: bounds.minX + left, y: bounds.minY + top),
                      anchor: .topLeading, proposal: panelSize)
    }
}
#endif

struct TitleDetailCircle: View {
    static let actionDiameter: CGFloat = 46
    let symbol: String
    var diameter: CGFloat = 24
    var font: Font = .body.weight(.semibold)
    var symbolColor: Color? = nil
    #if os(tvOS)
    var televisionDiameter: CGFloat = 58
    #endif

    var body: some View {
        Image(systemName: symbol)
            .font(font)
            #if os(tvOS)
            .tvIconButtonFace(diameter: televisionDiameter, color: symbolColor ?? .primary, glass: .titleDetailDark)
            #else
            .foregroundStyle(symbolColor ?? .white)
            #if os(iOS)
            .frame(width: diameter, height: diameter)
            #else
            .frame(width: 24, height: 24)
            #endif
            #endif
    }
}

extension EnvironmentValues {
    @Entry var titleDetailActionSelection: ViewAction<Namespace.ID>?
    @Entry var titleDetailActionGlass: ArtworkGlassStyle? = nil
    @Entry var titleDetailLocalScore: Double? = nil
    @Entry var titleDetailPersonalScore: Double? = nil
}

struct TitleLocalScoreLabel: View {
    let score: Double

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "person.2.fill").font(.caption2.weight(.semibold))
            Text(score, format: .number.precision(.fractionLength(1))).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("detail.title.localRating"))
        .accessibilityValue(Text(score, format: .number.precision(.fractionLength(1))))
    }
}

struct PersonalReviewStatus {
    let score: Double?
    let hasReviewOrRating: Bool

    init(own: JellyfinEnhancedReview?, serverScore: Double?, privateScore: Double?) {
        let publicScore = own == nil ? serverScore : own?.score
        score = publicScore ?? privateScore.flatMap { (1...10).contains($0) ? $0 : nil }
        hasReviewOrRating = score != nil || own != nil
    }

    var label: String? {
        if let score { return RatingPickerSheet.label(score) }
        return hasReviewOrRating ? String(localized: "reviews.mine") : nil
    }
}

struct TitlePersonalRatingLabel: View {
    let score: Double?
    var title: LocalizedStringKey = "rating.title"

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "star.fill").foregroundStyle(.yellow).accessibilityHidden(true)
            if let score {
                Text(title)
                Text(verbatim: RatingPickerSheet.label(score)).fontWeight(.semibold).monospacedDigit()
            } else {
                Text("reviews.mine")
            }
        }
        .font(.subheadline)
        .foregroundStyle(.primary)
        .accessibilityElement(children: .combine)
    }
}

struct TitleDetailLocalRating: ViewModifier {
    let item: JellyfinItem?
    let session: ServerSession

    @Environment(\.appState) private var appState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dependencies) private var dependencies
    @State private var loaded: (Identity, JellyfinEnhancedReviewsService.TitleScores?)?
    @State private var revision = 0

    private struct Identity: Hashable {
        let profile: ProfileKey
        let title: JellyfinEnhancedReviewKey
        let showCommunity: Bool
        let revision: Int
    }

    private var identity: Identity? {
        guard let item, let title = JellyfinEnhancedReviewKey(item),
              let serverID = session.server?.id, let userID = session.detailUserID(appState: appState) else { return nil }
        return Identity(profile: ProfileKey(serverID: serverID, userID: userID), title: title,
                        showCommunity: dependencies.appearancePreferences.showCommunityRating, revision: revision)
    }

    func body(content: Content) -> some View {
        let identity = identity
        let score = if let loaded, let identity, loaded.0.profile == identity.profile, loaded.0.title == identity.title {
            loaded.1
        } else {
            nil as JellyfinEnhancedReviewsService.TitleScores?
        }
        content
            .environment(\.titleDetailLocalScore, identity?.showCommunity == true ? score?.community : nil)
            .environment(\.titleDetailPersonalScore, loaded?.0 == identity ? score?.personal : nil)
            .task(id: identity) {
                guard let identity else { return }
                let service = JellyfinEnhancedReviewsService(client: session.client, viewerID: identity.profile.userID) {
                    session.server?.id == identity.profile.serverID
                        && session.detailUserID(appState: appState) == identity.profile.userID
                }
                let score = try? await service.titleScores(for: identity.title, showCommunity: identity.showCommunity)
                if !Task.isCancelled { loaded = (identity, score) }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active, identity != nil { revision &+= 1 }
            }
            .onReceive(NotificationCenter.default.publisher(for: .jellyfinEnhancedReviewDidChange)) { note in
                guard note.object as? JellyfinClient === session.client, let identity,
                      note.userInfo?["title"] as? JellyfinEnhancedReviewKey == identity.title else { return }
                revision &+= 1
            }
    }
}

/// Artwork is only used to build the local preview. The transferable is always one URL.
struct TitleSharePreview {
    let name: String
    let poster: URL?
    let year: String?
    let genres: [String]
    let duration: String?
    let rating: Double?

    func caption(for link: SharedTitleLink) -> String {
        var facts = [link.episode?.label, link.seconds.map(Self.timestamp), year, genres.first, duration].compactMap { $0 }
        if let rating, rating.isFinite, rating > 0 {
            facts.append("★ " + rating.formatted(.number.precision(.fractionLength(1))))
        }
        let action = String(localized: link.episode != nil ? "share.title.openEpisode" :
                                (link.kind == .movie ? "share.title.openMovie" : "share.title.openSeries"))
        return [name, facts.joined(separator: " · "), "Mediaflow · " + action]
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static func timestamp(_ seconds: Int) -> String {
        if seconds < 3600 { return String(format: "%02d:%02d", seconds / 60, seconds % 60) }
        return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }
}

enum TitleDetailShare {
    case title(SharedTitleLink?, TitleSharePreview, keepEdition: Bool = false)
    case preparing
    case text(String)

    init(item: JellyfinItem, serverID: String?, hasFullDetail: Bool, displayName: String,
         poster: URL? = nil, episode: JellyfinItem? = nil, seconds: Int? = nil, version: String? = nil) {
        guard SharedTitleLink.Kind(itemType: item.type) != nil else {
            self = .text(displayName)
            return
        }
        let hasEditions = VersionSelection.isOffered(for: item)
        let link = SharedTitleLink(item: item, serverID: serverID, episode: episode, seconds: seconds,
                                   version: hasEditions ? version : nil)
        if !hasFullDetail && link == nil {
            self = .preparing
            return
        }
        let target = episode ?? item
        let preview = TitleSharePreview(name: displayName, poster: poster,
            year: item.productionYear.map(String.init), genres: item.displayGenres,
            duration: target.runTimeTicks.flatMap { $0 > 0 ? $0.ticksToDurationDisplay : nil },
            rating: target.communityRating ?? item.communityRating)
        self = .title(link, preview, keepEdition: hasEditions)
    }

    init?(media: SeerrMedia, poster: URL?, name: String? = nil, year: String? = nil, genres: [String] = [],
          duration: String? = nil, rating: Double? = nil, imdb: String? = nil, tvdb: Int? = nil) {
        let kind: SharedTitleLink.Kind
        switch media.mediaType {
        case .movie: kind = .movie
        case .tv: kind = .series
        case .person, .unknown: return nil
        }
        guard let link = SharedTitleLink(kind: kind, providers: .init(tmdb: media.id, imdb: imdb, tvdb: tvdb)) else { return nil }
        self = .title(link, TitleSharePreview(name: name ?? media.displayTitle, poster: poster, year: year ?? media.displayYear,
                                              genres: genres, duration: duration, rating: rating ?? media.voteAverage))
    }

    #if os(tvOS)
    var televisionURL: URL? {
        guard case .title(let title, _, _) = self else { return nil }
        return title?.url(host: nil)
    }
    #endif
}

/// The suggestion lives on this presentation only. The player's ordinary resume point
/// remains untouched until the viewer explicitly accepts the proposed time.
private struct SharedMomentPrompt: ViewModifier {
    let seconds: Int?
    let target: JellyfinItem?
    let play: (Int) -> Void
    @State private var asked = false
    @State private var showing = false

    func body(content: Content) -> some View {
        content
            .onChange(of: target?.id, initial: true) { _, id in
                guard !asked, id != nil, seconds != nil else { return }
                asked = true
                showing = true
            }
            .alert("share.moment.title", isPresented: $showing, presenting: seconds) { seconds in
                if let target, Self.canStart(seconds, in: target) {
                    Button(String(localized: "share.moment.play") + " " + TitleSharePreview.timestamp(seconds)) {
                        play(seconds)
                    }
                }
                Button("share.moment.keep", role: .cancel) {}
            } message: { seconds in
                if let target, Self.canStart(seconds, in: target) {
                    Text("share.moment.prompt")
                } else {
                    Text("share.moment.outOfRange")
                }
            }
    }

    static func canStart(_ seconds: Int, in item: JellyfinItem) -> Bool {
        guard let ticks = item.runTimeTicks, ticks > 0 else { return false }
        return seconds >= 0 && seconds < 604_800 && Int64(seconds) * 10_000_000 < ticks
    }
}

extension View {
    func sharedMoment(_ seconds: Int?, target: JellyfinItem?, play: @escaping (Int) -> Void) -> some View {
        modifier(SharedMomentPrompt(seconds: seconds, target: target, play: play))
    }
}

#if os(tvOS)
extension EnvironmentValues {
    @Entry var televisionTitleURL: URL? = nil
}

/// Open the same title on a phone or tablet. Only the validated Mediaflow link
/// goes into the code. The other device resolves it with its own signed-in profile.
struct TVTitleLinkButton: View {
    var catalogLink: SharedTitleLink? = nil
    var showsCalendar = false
    @Environment(\.televisionTitleURL) private var libraryURL
    @State private var showsCode = false

    private var title: LocalizedStringKey { showsCalendar ? "catalog.calendar.title" : "detail.title.share" }

    var body: some View {
        if let url = catalogLink?.url(host: nil) ?? libraryURL {
            Button { showsCode = true } label: {
                TitleDetailCircle(symbol: showsCalendar ? "calendar.badge.plus" : "square.and.arrow.up")
            }
            .tvIconButtonStyle()
            .accessibilityLabel(Text(title))
            .accessibilityIdentifier(showsCalendar ? "catalog.title.calendar" : "title-detail.share")
            .menuPresentation(isPresented: $showsCode) {
                TVLinkCodePanel(url: url, title: title, message: showsCalendar ? "catalog.calendar.scan" : "share.title.scan") {
                    showsCode = false
                }
            }
        }
    }
}

struct TVLinkCodePanel: View {
    let url: URL
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    let close: () -> Void

    var body: some View {
        VStack(spacing: 28) {
            Text(title).font(.title2.bold())
            if let image = PlatformImage.qrCode(for: url) {
                Image(platformImage: image)
                    .interpolation(.none).resizable().scaledToFit()
                    .frame(width: 350, height: 350)
                    .padding(42)
                    .background(.white, in: .rect(cornerRadius: 22))
                    .accessibilityHidden(true)
                Text(message)
            } else {
                Text("share.title.buttonUnavailable")
            }
            Button("common.done", action: close)
                .buttonStyle(.glass)
                .foregroundStyle(.primary)
                .accessibilityIdentifier("title-detail.link.done")
        }
        .multilineTextAlignment(.center)
        .frame(width: 780)
        .padding(44)
    }
}
#endif

extension View {
    @ViewBuilder
    func titleDetailChrome(share: TitleDetailShare? = nil, takesPriorityOverScrolling: Bool = false) -> some View {
        #if os(iOS)
        modifier(TitleDetailMobileChrome(share: share, takesPriorityOverScrolling: takesPriorityOverScrolling))
        #elseif os(macOS)
        toolbar {
            if let share {
                ToolbarItem(placement: .primaryAction) {
                    TitleDetailShareButton(share: share) {
                        Label("detail.title.share", systemImage: "square.and.arrow.up")
                    }
                    .tint(.black)
                }
            }
        }
        #elseif os(tvOS)
        environment(\.televisionTitleURL, share?.televisionURL)
        #endif
    }
}

#if os(iOS) || os(macOS)
struct TitleDetailShareButton<Label: View>: View {
    let share: TitleDetailShare
    @ViewBuilder let label: () -> Label
    @State private var unavailable = false
    @State private var artwork: (url: URL, image: PlatformImage)?

    var body: some View {
        Group {
            switch share {
            case .title(let title, let info, let keepEdition):
                if let title, let url = title.shareURL(keepEdition: keepEdition) {
                    let logo = Image("MediaflowSymbol")
                    let cached = info.poster.flatMap { poster in
                        artwork?.url == poster ? artwork?.image : ImageCache.shared.image(for: poster)
                    }
                    let image = cached.map { Image(platformImage: $0) } ?? logo
                    ShareLink(item: url, preview: SharePreview(Text(verbatim: info.caption(for: title)),
                                                              image: image, icon: logo), label: label)
                        .task(id: info.poster) {
                            guard let poster = info.poster, cached == nil else { return }
                            let auth = ImageAuth.snapshot(DependencyContainer.shared.sessionRegistry)
                            await ImageCache.prefetch([poster], auth: auth)
                            guard !Task.isCancelled, let image = ImageCache.shared.image(for: poster) else { return }
                            artwork = (poster, image)
                        }
                } else {
                    Button(action: { unavailable = true }, label: label)
                        .alert("share.title.failed", isPresented: $unavailable) {
                            Button("common.ok", role: .cancel) {}
                        } message: { Text("share.title.buttonUnavailable") }
                }
            case .preparing:
                ProgressView().accessibilityLabel(Text("share.title.preparing"))
            case .text(let title):
                ShareLink(item: title, label: label)
            }
        }
        .accessibilityIdentifier("title-detail.share")
    }
}

struct CatalogShareAction: View {
    let media: SeerrMedia
    let poster: URL?

    var body: some View {
        if let share = TitleDetailShare(media: media, poster: poster) {
            TitleDetailShareButton(share: share) {
                Label("detail.title.share", systemImage: "square.and.arrow.up")
            }
        }
    }
}

#endif

/// A slim episode DTO carries the episode's provider IDs, never the parent's.
/// Resolve the parent through this player's own session, even on a combined shelf.
struct PlaybackShareAction: View {
    let model: PlayerViewModel
    @State private var parent: JellyfinItem?
    #if os(tvOS)
    @State private var code: URL?
    @State private var preparing = true
    #endif

    var body: some View {
        let item = model.item
        let server = item.serverID ?? model.streamingProgress?.profile.serverID ?? model.localDownload?.manifest.originServerID
        #if os(tvOS)
        // Freeze both the episode and the playhead before waiting for series metadata.
        Group {
            if let code {
                TVLinkCodePanel(url: code, title: "share.moment.action", message: "share.title.scan") {
                    model.presentsSharedMoment = false
                }
            } else if preparing {
                ProgressView("share.title.preparing")
            } else {
                Text("share.title.buttonUnavailable")
                Button("common.done") { model.presentsSharedMoment = false }
            }
        }
        .task {
            let position = Int(max(0, model.currentPositionTicks) / 10_000_000)
            let version = model.mediaSourceID
            await loadParent(item: item, server: server)
            guard !Task.isCancelled else { return }
            if let title = title(for: item, server: server) {
                code = TitleDetailShare(item: title, serverID: server, hasFullDetail: true,
                    displayName: title.name, episode: item.type == .episode ? item : nil,
                    seconds: position, version: version).televisionURL
            }
            preparing = false
        }
        #else
        Group {
            if !model.isLiveSession, !model.isPlayingPreroll, model.libraryChannel == nil,
               let title = title(for: item, server: server) {
                let position = Int(max(0, model.currentPositionTicks) / 10_000_000)
                let poster = DependencyContainer.shared.jellyfinImageService.posterURL(for: title)
                let share = TitleDetailShare(item: title, serverID: server, hasFullDetail: true,
                    displayName: title.name, poster: poster, episode: item.type == .episode ? item : nil,
                    seconds: position, version: model.mediaSourceID)
                TitleDetailShareButton(share: share) {
                    Label("share.moment.action", systemImage: "square.and.arrow.up")
                        .labelStyle(.iconOnly)
                        #if os(iOS)
                        .font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                        #endif
                }
                #if os(macOS)
                .buttonStyle(.glass).foregroundStyle(.primary).help("share.moment.action")
                #else
                .buttonStyle(.plain)
                #endif
                .accessibilityIdentifier("player.share-moment")
            }
        }
        .task(id: item.originKey) { await loadParent(item: item, server: server) }
        #endif
    }

    private func loadParent(item: JellyfinItem, server: String?) async {
        parent = nil
        guard item.type == .episode, let seriesID = item.seriesId, let service = model.itemService,
              var series = try? await service.getItemDetail(userID: model.userID, itemID: seriesID),
              !Task.isCancelled, series.id == seriesID, series.type == .series else { return }
        series.serverID = server
        parent = series
    }

    private func title(for item: JellyfinItem, server: String?) -> JellyfinItem? {
        if item.type == .movie { return item }
        guard item.type == .episode, let id = item.seriesId,
              SharedTitleLink.Episode(item: item, seriesID: id) != nil else { return nil }
        if let parent, parent.id == id, parent.serverID == server { return parent }
        guard server != nil else { return nil }
        return JellyfinItem(seriesStub: id, name: item.seriesName ?? "")
    }
}

#if os(iOS)
private struct TitleDetailMobileChrome: ViewModifier {
    let share: TitleDetailShare?
    let takesPriorityOverScrolling: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.detailCoverStack) private var coverStack

    func body(content: Content) -> some View {
        content
            .toolbar(.visible, for: .navigationBar)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden()
            .hidesToolbarBackground()
            .restoresEdgeSwipeBack(takesPriorityOverScrolling: takesPriorityOverScrolling)
            .toolbar {
                if coverStack?.isPushed != false {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { dismiss() } label: {
                            TitleDetailCircle(symbol: "chevron.backward", diameter: 44, font: .title3.weight(.medium))
                        }
                        .detailArtworkGlass()
                        .accessibilityLabel(Text("common.back"))
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
                if let share {
                    ToolbarItem(placement: .topBarTrailing) {
                        TitleDetailShareButton(share: share) { shareIcon }
                        .detailArtworkGlass()
                        .accessibilityLabel(Text("detail.title.share"))
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
            }
    }

    private var shareIcon: some View {
        TitleDetailCircle(symbol: "square.and.arrow.up", diameter: 44, font: .title3.weight(.medium))
    }
}
#endif
