import SwiftUI
#if os(iOS) || os(tvOS)
import AVFoundation
import UIKit
#endif

/// The top of Home: the profile's HomeHeroMode titles as a full-width banner that pages by itself,
/// the way the TV app opens. The art runs to the window's top edge under the toolbar; the title, a
/// line of facts, the overview and Play sit at the bottom leading corner. An upright
/// iPhone gets its own shape: a tall crop of the backdrop, the text centred over its foot.
struct HomeHeroCarousel: View {
    #if os(tvOS)
    typealias OpenAction = (JellyfinItem, TVHeroTrailerHandoff?) -> Void
    #else
    typealias OpenAction = (JellyfinItem) -> Void
    #endif

    let items: [JellyfinItem]
    let backdropURL: (JellyfinItem) -> URL?
    let tallBackdropURL: (JellyfinItem) -> URL?
    let posterURL: (JellyfinItem) -> URL?
    let onOpen: OpenAction
    let onPlay: (JellyfinItem) -> Void
    /// Home has a detail page or a player cover up. On tvOS the banner under a SwiftUI cover gets no
    /// `onDisappear`, so without this it kept paging every 8 s behind an open detail page, and closing
    /// the page came back to another title with focus thrown into the tab bar (measured on the Apple
    /// TV, 2026-11-14).
    let isCovered: Bool
    let awaitsInitialTitles: Bool
    let canTakeOpeningFocus: Bool
    private let mobileViewport: CGSize
    private let televisionViewportHeight: CGFloat?

    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var hSizeClass
    #if os(iOS) || os(tvOS)
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #endif
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var vSizeClass
    @State private var playerIsActive = PlayerModalPresence.isPlayerActive
    private var mobileLayout = MobileHeroLayout()
    #elseif os(tvOS)
    @Environment(\.appState) private var appState
    #endif

    @State private var index: Int

    init(
        items: [JellyfinItem],
        backdropURL: @escaping (JellyfinItem) -> URL?,
        tallBackdropURL: @escaping (JellyfinItem) -> URL?,
        posterURL: @escaping (JellyfinItem) -> URL?,
        onOpen: @escaping OpenAction,
        onPlay: @escaping (JellyfinItem) -> Void,
        isCovered: Bool = false,
        awaitsInitialTitles: Bool = false,
        canTakeOpeningFocus: Bool = false,
        mobileViewport: CGSize = .zero,
        televisionViewportHeight: CGFloat? = nil
    ) {
        self.isCovered = isCovered
        self.awaitsInitialTitles = awaitsInitialTitles
        self.canTakeOpeningFocus = canTakeOpeningFocus
        self.mobileViewport = mobileViewport
        self.televisionViewportHeight = televisionViewportHeight
        self.items = items
        self.backdropURL = backdropURL
        self.tallBackdropURL = tallBackdropURL
        self.posterURL = posterURL
        self.onOpen = onOpen
        self.onPlay = onPlay
        // A rebuilt banner (a return to the Home tab) picks up on the page it was showing.
        let remembered = Self.rememberedPage[Self.pageMemoryKey(items)] ?? 0
        _index = State(initialValue: items.indices.contains(remembered) ? remembered : 0)
    }

    /// The page each set of titles was last on, and each artwork's colour, for this run of the app,
    /// so a rebuilt banner shows the same page in the same colour on its first frame.
    private static var rememberedPage: [String: Int] = [:]
    private static var rememberedPalettes: [URL: ArtworkPalette] = [:]

    private static func pageMemoryKey(_ items: [JellyfinItem]) -> String {
        items.map(\.originKey).joined(separator: ",")
    }

    /// Where the title that was on page `index` of `old` sits in `new`, or the first page when it left.
    static func pageKeepingTitle(onScreen index: Int, of old: [String], in new: [String]) -> Int {
        guard old.indices.contains(index), let page = new.firstIndex(of: old[index]) else { return 0 }
        return page
    }

    #if !os(tvOS)
    /// The pointer is over the page indicator.
    @State private var isHovering = false
    #endif
    #if os(tvOS)
    private enum HeroFocus: Hashable { case play, info, next, sound }
    @Environment(\.focusShellTab) private var focusShellTab
    @Environment(\.shellPageFocusRequest) private var shellPageFocusRequest
    @FocusState private var focus: HeroFocus?
    @State private var claimedOpeningFocus = false
    /// The info button opened the cover on screen. It stays reachable until focus is back in the
    /// banner: closing the detail page restores focus to it, and a suppressed button sent that
    /// restore into the tab bar instead (measured on the Apple TV, 2026-11-14).
    @State private var infoOpenedCover = false

    private struct TelevisionTrailerRequest: Equatable {
        let profile: ProfileKey
        let originKey: String
    }

    private struct TelevisionTrailer {
        let request: TelevisionTrailerRequest
        let handoff: TVHeroTrailerHandoff
        var started: Date?
    }

    @State private var televisionTrailer: TelevisionTrailer?

    private var televisionTrailerRequest: TelevisionTrailerRequest? {
        guard autoplay == .trailers, let item = current,
              let profile = appState.profileKey else { return nil }
        return TelevisionTrailerRequest(profile: profile, originKey: item.originKey)
    }

    private var currentTelevisionTrailer: TelevisionTrailer? {
        guard let televisionTrailer, televisionTrailer.request.originKey == current?.originKey,
              televisionTrailer.request.profile == appState.profileKey else { return nil }
        return televisionTrailer
    }

    private var showsTelevisionTrailer: Bool {
        guard let trailer = currentTelevisionTrailer else { return false }
        return trailer.handoff.isReadyForDisplay && !trailer.handoff.hasEnded
    }
    #endif
    /// The sidebar shell's rail slot, which the art reaches back under so it fills the screen.
    #if os(macOS)
    @Environment(\.shellLeadingSlot) private var leadingSlot
    #endif
    @Environment(\.shellPageIsShown) private var pageIsShown
    /// Off while the banner is out of the hierarchy (scrolled away, under the UIKit player).
    @State private var isOnScreen = false

    /// Paging and the dwell line stop while nobody can see them or someone is reading. Home stays
    /// mounted under the other tabs and under the player, and a running dwell line redraws every frame.
    private var isHeld: Bool {
        #if os(iOS)
        if scenePhase != .active || reduceMotion || playerIsActive { return true }
        #elseif os(tvOS)
        if scenePhase != .active || reduceMotion { return true }
        #endif
        #if !os(tvOS)
        if isHovering { return true }
        #endif
        return isCovered || !pageIsShown || !isOnScreen
    }
    #if os(macOS)
    /// The toolbar and scroll inset that the artwork covers above the banner.
    @State private var topExtension: CGFloat = 0
    #endif

    /// Only Mediaflow's setting controls previews. System Low Power Mode leaves them alone.
    enum Autoplay {
        case paused, posters, trailers

        init(isHeld: Bool, showTrailers: Bool) {
            if isHeld { self = .paused }
            else { self = showTrailers ? .trailers : .posters }
        }

        func posterDwell(hasLocalTrailer: Bool) -> TimeInterval {
            self == .trailers && hasLocalTrailer ? 12 : 8
        }

        func advanceDelay(itemCount: Int, posterRemaining: TimeInterval, trailerFinished: Bool?) -> TimeInterval? {
            guard self != .paused, itemCount > 1 else { return nil }
            if self == .trailers, let trailerFinished { return trailerFinished ? 0.55 : nil }
            return max(0, posterRemaining)
        }
    }

    private var autoplay: Autoplay {
        #if os(iOS) || os(tvOS)
        return Autoplay(isHeld: isHeld, showTrailers: dependencies.devicePreferences.showCarouselTrailers)
        #else
        return isHeld ? .paused : .posters
        #endif
    }

    /// The dwell already spent on this page before a pause, so a pause holds the timing line where it
    /// is instead of starting it over.
    @State private var dwellSpent: TimeInterval = 0
    /// When the running stretch of the dwell began; nil while paused or with a single page.
    @State private var dwellRunningSince: Date?

    #if os(iOS)
    private struct TrailerProgress {
        let page: UUID
        let started: Date
        let audio: HeroTrailerAudio
        var finished = false
    }

    @State private var trailerProgress: TrailerProgress?

    private var frontLayerID: UUID { layers.last?.id ?? baseLayerID }

    private var currentTrailer: TrailerProgress? {
        trailerProgress?.page == frontLayerID ? trailerProgress : nil
    }
    #endif

    private var posterDwell: TimeInterval {
        autoplay.posterDwell(hasLocalTrailer: (current?.localTrailerCount ?? 0) > 0)
    }

    private var trailerFinished: Bool? {
        #if os(iOS)
        return currentTrailer?.finished
        #elseif os(tvOS)
        guard let trailer = currentTelevisionTrailer, trailer.started != nil else { return nil }
        return trailer.handoff.hasEnded
        #else
        return nil
        #endif
    }

    private var pageAdvanceID: String {
        let trailer = trailerFinished.map { $0 ? "ended" : "playing" } ?? "poster"
        return "\(index)|\(isHeld)|\(items.count)|\(current?.originKey ?? "")|\(trailer)|\(posterDwell)"
    }

    /// Pages whose artwork is decoded in `ImageCache` and whose colour has been read. A page is drawn
    /// from here, never through `AsyncCachedImage`: that view starts every new URL empty and fades the
    /// image in, so a page change showed the placeholder, then the art, then the colour, each on its
    /// own clock, and the seams of the top and bottom transitions flickered black in between.
    /// Decoded art held for the pages around the one on screen (see `trimHeld`). Held here, not only
    /// in `ImageCache`: that cache may drop an image under memory pressure, and a page read from it on
    /// every redraw then fell back to its placeholder until the banner was rebuilt by scrolling away.
    @Environment(\.homeLaunchPreparation) private var homeLaunch
    @State private var held: [String: PlatformImage] = [:]
    @State private var palettes: [String: ArtworkPalette] = [:]
    /// One drawn page. Every change adds a new one with an identity of its own, even when it shows a
    /// title that is already underneath: keyed by the title, paging back and forth quickly brought a
    /// half faded-in layer forward instead of fading a fresh one in, and two see-through layers with
    /// nothing opaque under them made the dissolves look cut off.
    private struct HeroLayer: Identifiable {
        var id = UUID()
        let item: JellyfinItem
    }
    /// Oldest first, the newest fading in on top. The oldest is always a finished, opaque page, since
    /// layers are only cleared once the latest change has completed. Empty at rest: then the page on
    /// screen is drawn as the one `baseLayerID` layer.
    @State private var layers: [HeroLayer] = []
    @State private var baseLayerID = UUID()
    /// Which change is the latest, so only its completion clears the layers beneath it.
    @State private var changeGeneration = 0

    private var isCompact: Bool { hSizeClass == .compact }

    private var showsTextPanel: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom != .pad
        #elseif os(tvOS)
        false
        #else
        true
        #endif
    }

    /// An iPhone held upright, which crops the backdrop to a tall box. Landscape iPhones and compact
    /// iPad windows keep the wide banner.
    private var isPortrait: Bool {
        #if os(iOS)
        mobileLayout.isPortrait
        #else
        false
        #endif
    }

    private var titleSize: CGFloat {
        #if os(tvOS)
        TVHeroBannerBox.titleSize
        #elseif os(iOS)
        mobileLayout.titleSize
        #else
        isCompact ? 28 : 40
        #endif
    }

    private var current: JellyfinItem? {
        items.indices.contains(index) ? items[index] : items.first
    }

    private var logoHeightLimit: CGFloat? {
        #if os(iOS)
        if isPortrait { return 86 }
        return vSizeClass == .compact ? 66 : 112
        #else
        return nil
        #endif
    }

    var body: some View {
        // A ZStack rather than a bare `if`, so the modifier below exists while there is no banner yet.
        ZStack {
            banner
            #if os(tvOS)
            if awaitsInitialTitles {
                bannerBox
                    .background {
                        LinearGradient(colors: [.primary.opacity(0.06), .clear], startPoint: .top, endPoint: .bottom)
                    }
                    .accessibilityHidden(true)
            }
            #endif
        }
        #if os(tvOS)
        .onChange(of: shellPageFocusRequest) { _, _ in
            guard !items.isEmpty, !isCovered, pageIsShown else { return }
            claimedOpeningFocus = true
            focus = .play
        }
        // A cached shelf can receive focus while the banner is still loading. Once real controls
        // are available, place the opening focus on Play if the viewer is still on the opening shelf.
        .onChange(of: items.isEmpty, initial: true) { _, isEmpty in
            guard !isEmpty, !claimedOpeningFocus else { return }
            claimedOpeningFocus = true
            guard canTakeOpeningFocus, !isCovered, pageIsShown else { return }
            Task { @MainActor in
                await Task.yield()
                guard !Task.isCancelled else { return }
                focus = .play
            }
        }
        #endif
    }

    @ViewBuilder
    private var banner: some View {
        if let current {
            bannerFrame(for: current)
                #if os(iOS)
                .overlay(alignment: .bottom) {
                    if isPortrait { pager.padding(.bottom, mobileLayout.pagerBottomInset) }
                }
                .environment(\.colorScheme, .dark)
                .onScrollVisibilityChange(threshold: 0.5) { isOnScreen = $0 }
                .onReceive(NotificationCenter.default.publisher(for: .playerModalPresenceDidChange)) { _ in
                    playerIsActive = PlayerModalPresence.isPlayerActive
                }
                #endif
                #if os(iOS) || os(tvOS)
                .onChange(of: autoplay) { _, mode in
                    guard mode == .posters else { return }
                    // A removed preview never reports its end. Resume the poster timer here.
                    if trailerFinished != nil { dwellSpent = 0 }
                    #if os(iOS)
                    trailerProgress = nil
                    #else
                    stopTelevisionTrailer()
                    #endif
                }
                #endif
                #if os(tvOS)
                .onChange(of: focus) { _, new in
                    if new != nil { infoOpenedCover = false }
                }
                .onScrollVisibilityChange(threshold: 0.5) { isOnScreen = $0 }
                .task(id: televisionTrailerRequest) {
                    if let request = televisionTrailerRequest {
                        await prepareTelevisionTrailer(current, request: request)
                    }
                }
                .onChange(of: showsTelevisionTrailer) { _, showing in
                    if !showing, focus == .sound { focus = .play }
                    guard showing, televisionTrailer?.started == nil else { return }
                    dwellRunningSince = nil
                    televisionTrailer?.started = .now
                }
                .task(id: showsTelevisionTrailer && !isHeld ? currentTelevisionTrailer?.started : nil) {
                    guard showsTelevisionTrailer, !isHeld,
                          let trailer = currentTelevisionTrailer, let started = trailer.started else { return }
                    let remaining = max(0, HomeHeroTrailerStream.previewDuration - Date.now.timeIntervalSince(started))
                    try? await Task.sleep(for: .seconds(remaining))
                    guard !Task.isCancelled, televisionTrailer?.handoff === trailer.handoff else { return }
                    trailer.handoff.finishPreview()
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase != .active { stopTelevisionTrailer(includingDetail: true) }
                }
                .onChange(of: appState.profileKey) { _, _ in
                    stopTelevisionTrailer(includingDetail: true)
                }
                // The whole banner width is one section, so Up from any card in the first row lands on
                // the buttons; with only the buttons' own frame to aim at, the focus engine found
                // nothing above a card to their right and Up did nothing until the row was scrolled
                // back to its start.
                .focusSection()
                // Play starts the featured title while the viewer is on its actions.
                .onPlayPauseCommandCompat { onPlay(current) }
                #elseif os(macOS)
                .contentShape(Rectangle())
                .onTapGesture { onOpen(current) }
                .mediaContextMenu(for: current) { onOpen($0) }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { onOpen(current) }
                .accessibilityAction(named: Text("detail.play")) { onPlay(current) }
                .accessibilityAdjustableAction { step($0 == .increment ? 1 : -1) }
                #endif
                #if os(iOS)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 24).onEnded { drag in
                        guard abs(drag.translation.width) > abs(drag.translation.height),
                              abs(drag.translation.width) > 40 else { return }
                        step(drag.translation.width < 0 ? 1 : -1)
                    }
                )
                #endif
                .animation(.easeInOut(duration: 0.6), value: index)
                // Manual paging starts a fresh dwell. Home pauses its timer while out of sight
                // and resumes with the time that was left.
                .task(id: pageAdvanceID) {
                    guard let delay = autoplay.advanceDelay(itemCount: items.count, posterRemaining: posterDwell - dwellSpent,
                                                            trailerFinished: trailerFinished) else {
                        dwellRunningSince = nil
                        return
                    }
                    let generation = changeGeneration
                    dwellRunningSince = .now
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled else { return }
                    // A page whose art is still on its way would fade in as a dark slab first.
                    await prepare(items[(index + 1) % items.count])
                    guard !Task.isCancelled, generation == changeGeneration else { return }
                    step(1)
                }
                .onChange(of: isHeld) { _, paused in
                    guard paused else { return }
                    if let since = dwellRunningSince {
                        dwellSpent += Date.now.timeIntervalSince(since)
                    }
                    #if os(iOS)
                    if currentTrailer != nil {
                        trailerProgress = nil
                        dwellSpent = 0
                    }
                    #elseif os(tvOS)
                    if currentTelevisionTrailer?.started != nil { dwellSpent = 0 }
                    stopTelevisionTrailer()
                    #endif
                    dwellRunningSince = nil
                }
                // A refreshed list keeps the title on screen where it is, so coming back from a
                // detail page does not land on another title with focus moved to its Play button.
                .onChange(of: items.map(\.originKey)) { old, new in
                    let page = Self.pageKeepingTitle(onScreen: index, of: old, in: new)
                    #if os(iOS)
                    if old.indices.contains(index), new.indices.contains(page), old[index] == new[page] {
                        baseLayerID = frontLayerID
                    } else {
                        baseLayerID = UUID()
                        trailerProgress = nil
                    }
                    #elseif os(tvOS)
                    if !new.indices.contains(page) || televisionTrailer?.request.originKey != new[page] {
                        stopTelevisionTrailer()
                    }
                    #endif
                    layers = []
                    index = page
                    show(page)
                }
                // Every page is made ready as soon as the banner knows its titles, the one on screen
                // first, so paging never waits on the network or on a colour still being read.
                #if os(macOS)
                .onAppear { isOnScreen = true }
                #endif
                .onDisappear {
                    isOnScreen = false
                    #if os(tvOS)
                    stopTelevisionTrailer()
                    #endif
                }
                // A joined string, not the array interpolated: `"\(array)"` goes through
                // `description` and the runtime's conformance lookups on every body pass.
                .task(id: "\(Self.pageMemoryKey(items))|\(isPortrait)|\(uprightArtwork)") {
                    held = [:]
                    palettes = [:]
                    let launch = homeLaunch
                    launch?.preparedHeroIDs = []
                    await prepare(current)
                    guard !Task.isCancelled else { return }
                    launch?.preparedHeroIDs = items.map(\.originKey)
                    let rest = Array(items.dropFirst(index + 1) + items.prefix(index))
                    if let next = rest.first { await prepare(next) }
                    // The others only into the cache and for their colour; they are held once they
                    // come next to the page on screen.
                    for item in rest.dropFirst() {
                        guard !Task.isCancelled else { return }
                        _ = await loadArt(for: item)
                    }
                }
        }
    }

    private func bannerFrame(for current: JellyfinItem) -> some View {
        #if os(tvOS)
        TVHeroBanner(viewportHeight: televisionViewportHeight) {
            desktopHeroLayers(current: current).overlay { televisionTrailerArtwork }
        } details: {
            details(for: current)
        } pager: {
            pager
        }
        #else
        bannerBox
            .background(alignment: .bottom) {
                #if os(iOS)
                heroLayers(current: current).clipped()
                #else
                desktopHeroLayers(current: current)
                    .padding(.top, -(topExtension + artShift))
                    .overlay(alignment: .bottom) { tail(near: palette(for: current).near) }
                    .offset(y: artShift)
                    .padding(.leading, -leadingSlot)
                    .ignoresSafeArea(edges: .horizontal)
                #endif
            }
            #if os(iOS)
            // The facts and their sound button sit above this tap target. Activating
            // sound must neither open the film nor merge its VoiceOver action into it.
            .contentShape(Rectangle())
            .onTapGesture { onOpen(current) }
            .mediaContextMenu(for: current) { onOpen($0) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: [current.name, facts(for: current), current.overview]
                .compactMap { $0 }.joined(separator: ", ")))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onOpen(current) }
            .accessibilityAction(named: Text("detail.play")) { onPlay(current) }
            .accessibilityAdjustableAction { step($0 == .increment ? 1 : -1) }
            #elseif os(macOS)
            .onGeometryChange(for: CGFloat.self) { max(0, $0.frame(in: .global).minY) } action: {
                topExtension = $0
            }
            #endif
            .overlay(alignment: isPortrait ? .bottom : .bottomLeading) {
                let inset = LayoutMetrics.current(hSizeClass).rowInset
                #if os(iOS)
                let bottomInset = MobileHeroLayout.detailsBottomInset
                #else
                let bottomInset: CGFloat = 52
                #endif
                Group {
                    if isPortrait {
                        portraitDetails(for: current)
                            .padding(.horizontal, inset)
                            .padding(.bottom, bottomInset)
                    } else {
                        details(for: current)
                            .padding(.leading, inset)
                            .padding(.trailing, isCompact ? inset : 160)
                            .padding(.bottom, bottomInset - artShift * 0.375)
                    }
                }
                .id(current.originKey)
                .transition(.opacity)
            }
        #endif
    }

    // MARK: - Layers

    #if !os(iOS)
    private func desktopHeroLayers(current: JellyfinItem) -> some View {
        ZStack {
            ForEach(layers.isEmpty ? [HeroLayer(id: baseLayerID, item: current)] : layers) { layer in
                // The front layer keeps the same title as the text after a refresh. Older layers
                // keep their artwork until the new one has faded in as a single composition.
                artworkLayer(for: layer.id == layers.last?.id ? current : layer.item)
                    .compositingGroup()
                    .transition(.asymmetric(insertion: .opacity, removal: .identity))
            }
        }
    }
    #endif

    #if os(tvOS)
    @ViewBuilder
    private var televisionTrailerArtwork: some View {
        if let trailer = currentTelevisionTrailer {
            TVPosterTrailerReveal(handoff: trailer.handoff, ready: showsTelevisionTrailer)
                .id(ObjectIdentifier(trailer.handoff))
        }
    }

    private func prepareTelevisionTrailer(_ item: JellyfinItem, request: TelevisionTrailerRequest) async {
        // A stopped detail player cannot be reattached. A lone title has no following page
        // that would ordinarily replace the finished preview when Home becomes visible again.
        if items.count == 1, televisionTrailer?.handoff.hasEnded == true {
            stopTelevisionTrailer()
        }
        guard televisionTrailer?.request != request, televisionTrailer?.handoff.isHandingOff != true else { return }
        let start = ContinuousClock.now.advanced(by: HomeHeroTrailerStream.posterDelay)
        guard let stream = await HomeHeroTrailerStream.resolve(for: item, dependencies: dependencies) else { return }
        try? await Task.sleep(until: start, clock: .continuous)
        guard !Task.isCancelled, stream.isCurrent(), televisionTrailerRequest == request,
              televisionTrailer?.request != request,
              televisionTrailer?.handoff.isHandingOff != true else {
            stream.finish?()
            return
        }
        stopTelevisionTrailer()
        let handoff = TVHeroTrailerHandoff(item: item, profile: request.profile, url: stream.url, finish: stream.finish)
        televisionTrailer = TelevisionTrailer(request: request, handoff: handoff)
        handoff.play()
    }

    private func stopTelevisionTrailer(includingDetail: Bool = false) {
        guard let trailer = televisionTrailer, includingDetail || !trailer.handoff.isHandingOff else { return }
        trailer.handoff.stop()
        televisionTrailer = nil
    }
    #endif

    #if os(iOS)
    private func heroLayers(current: JellyfinItem) -> some View {
        ZStack {
            ForEach(layers.isEmpty ? [HeroLayer(id: baseLayerID, item: current)] : layers) { layer in
                let isFront = layer.id == frontLayerID
                let item = isFront ? current : layer.item
                mobileArtwork(for: item, layerID: layer.id)
                    .transition(.asymmetric(insertion: .opacity, removal: .identity))
            }
        }
    }

    private func mobileArtwork(for item: JellyfinItem, layerID: UUID) -> some View {
        let poster = held[item.originKey] ?? artworkURL(for: item).flatMap { ImageCache.shared.image(for: $0) }
        return backdrop(for: item)
            .overlay {
                if layerID == frontLayerID, autoplay == .trailers, let poster {
                    MobileHeroTrailer(
                        item: item,
                        poster: poster,
                        color: palette(for: item).near,
                        fillsPortraitBanner: isPortrait && UIDevice.current.userInterfaceIdiom == .phone,
                        onStart: { startTrailer(for: layerID, audio: $0) },
                        onFinish: { finishTrailer(for: layerID) }
                    )
                    .id(item.originKey)
                }
            }
            .overlay { Self.tabletArtworkShade }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func startTrailer(for layerID: UUID, audio: HeroTrailerAudio) {
        guard layerID == frontLayerID, autoplay == .trailers else { return }
        dwellRunningSince = nil
        trailerProgress = TrailerProgress(page: layerID, started: .now, audio: audio)
    }

    private func finishTrailer(for layerID: UUID) {
        guard currentTrailer?.page == layerID else { return }
        trailerProgress?.finished = true
    }
    #endif

    #if os(iOS)
    private static var tabletArtworkShade: some View {
        LinearGradient(
            stops: [
                .init(color: .black.opacity(0.42), location: 0),
                .init(color: .clear, location: 0.30),
                .init(color: .black.opacity(0.18), location: 0.56),
                .init(color: .black.opacity(0.65), location: 1)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
    #endif

    /// A placeholder sized off the window, or upright off the width on an iPhone held that way.
    @ViewBuilder
    private var bannerBox: some View {
        #if os(iOS)
        mobileLayout.bannerBox(in: mobileViewport)
        #elseif os(tvOS)
        TVHeroBannerBox()
        #else
        Color.clear
            .containerRelativeFrame(.vertical) { height, _ in
                isCompact ? max(320, height * 0.5) : max(440, height * 0.66)
            }
            .frame(maxWidth: .infinity)
        #endif
    }

    private func artworkURL(for item: JellyfinItem) -> URL? {
        guard isPortrait else { return backdropURL(item) }
        // The poster only on request or without a backdrop: most carry the title printed at the
        // foot, right where the logo and the facts go, and the two titles stacked (Blexbi).
        return uprightArtwork == .poster
            ? (posterURL(item) ?? tallBackdropURL(item))
            : (tallBackdropURL(item) ?? posterURL(item))
    }

    private var uprightArtwork: AppearancePreferences.UprightArtwork {
        dependencies.appearancePreferences.uprightArtwork
    }

    private var imageAuth: ImageAuth { ImageAuth.snapshot(dependencies.sessionRegistry) }

    /// Holds a page's art and its colour, so both appear in one step.
    private func prepare(_ item: JellyfinItem) async {
        let key = item.originKey
        guard held[key] == nil, let image = await loadArt(for: item), !Task.isCancelled else { return }
        withAnimation(homeLaunch == nil ? .easeIn(duration: 0.3) : nil) {
            held[key] = image
        }
    }

    /// The page's art from `ImageCache`, fetched (three tries, the way `AsyncCachedImage` retries)
    /// when the cache does not have it, with its colour read once. Nil only when every try failed;
    /// the next page change or auto-advance asks again.
    private func loadArt(for item: JellyfinItem) async -> PlatformImage? {
        guard let url = artworkURL(for: item) else { return nil }
        var image = ImageCache.shared.image(for: url)
        for delay in [0, 1, 3] where image == nil {
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return nil }
            await ImageCache.prefetch([url], auth: imageAuth)
            image = ImageCache.shared.image(for: url)
        }
        guard let image else { return nil }
        let key = item.originKey
        if palettes[key] == nil {
            let palette = await Task.detached(priority: .userInitiated) {
                ArtworkTint.bottomEdgePalette(of: image)
            }.value
            if let palette {
                Self.rememberedPalettes[url] = palette
                withAnimation(.easeIn(duration: 0.3)) { palettes[key] = palette }
            }
        }
        return image
    }

    /// Keeps the page on screen, its neighbours and the page fading out, and lets the rest go back
    /// to living in `ImageCache` alone: eight held 1920 px backdrops are some 66 MB on an Apple TV.
    private func trimHeld() {
        guard !items.isEmpty else { return }
        var keep: Set<String> = [items[index].originKey]
        keep.insert(items[(index + 1) % items.count].originKey)
        keep.insert(items[(index - 1 + items.count) % items.count].originKey)
        keep.formUnion(layers.map(\.item.originKey))
        held = held.filter { keep.contains($0.key) }
    }

    @ViewBuilder
    private func artworkLayer(for item: JellyfinItem) -> some View {
        if isPortrait {
            portraitArtwork(for: item)
        } else {
            wideArtwork(for: item)
        }
    }

    private func backdrop(for item: JellyfinItem, alignment: Alignment = .center) -> some View {
        // Held first; on a rebuilt banner's first frames, before `prepare` has held anything, the
        // cache's copy, so the page is there at once instead of fading in over its placeholder.
        let image = held[item.originKey] ?? artworkURL(for: item).flatMap { ImageCache.shared.image(for: $0) }
        // The art lies over a surface that takes exactly the space it is offered. Framed directly, a
        // filled image grows its frame to the overflow, the page outgrew the banner, and centring it
        // pushed the strip and the art up under the island by however far that poster's shape ran over.
        return Color.clear
            .overlay(alignment: alignment) {
                if let image {
                    Image(platformImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .transition(.opacity)
                } else {
                    isPortrait ? palette(for: item).near : Color.black
                }
            }
            .clipped()
    }

    private func wideArtwork(for item: JellyfinItem) -> some View {
        #if os(tvOS)
        backdrop(for: item)
            .allowsHitTesting(false)
        #else
        let near = palette(for: item).near
        return backdrop(for: item)
            .overlay(alignment: .bottom) {
                LinearGradient(
                    stops: [
                        .init(color: near.opacity(0), location: 0),
                        .init(color: near.opacity(0.12), location: 0.30),
                        .init(color: near.opacity(0.45), location: 0.58),
                        .init(color: near.opacity(0.85), location: 0.82),
                        .init(color: near, location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: Self.wideBottomDissolve)
            }
            .animation(.easeInOut(duration: 0.4), value: near)
            .allowsHitTesting(false)
        #endif
    }

    private static var wideBottomDissolve: CGFloat {
        #if os(tvOS)
        360
        #else
        240
        #endif
    }

    private var artShift: CGFloat {
        guard !isPortrait else { return 0 }
        #if os(iOS) || os(tvOS)
        return 0
        #else
        return 80
        #endif
    }

    /// Use the same type size and contrast as the facts in each banner layout.
    private func factsLine(for item: JellyfinItem) -> some View {
        HStack(spacing: 8) {
            #if os(iOS)
            if autoplay == .trailers, let trailer = currentTrailer, !trailer.finished {
                soundButton(trailer.audio)
            }
            #endif
            if let facts = facts(for: item) {
                Text(verbatim: facts)
                    #if os(iOS)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    #endif
            }
        }
    }

    #if os(iOS)
    private func soundButton(_ audio: HeroTrailerAudio) -> some View {
        Button {
            audio.setMuted(!audio.isMuted)
        } label: {
            Image(systemName: audio.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 24)
                .padding(.vertical, 12).padding(.horizontal, 10)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, -12).padding(.horizontal, -10)
        .accessibilityLabel(audio.isMuted ? Text("home.hero.unmute") : Text("home.hero.mute"))
        .accessibilityIdentifier("home.hero.sound")
    }
    #endif

    private func portraitDetails(for item: JellyfinItem) -> some View {
        VStack(spacing: 12) {
            ContentLogoTitle(
                itemID: item.id,
                logo: .from(imageTags: item.imageTags, hasFullDetail: true),
                maximumLogoHeight: logoHeightLimit
            ) {
                Text(item.name)
                    .font(.system(size: titleSize, weight: .bold))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            .frame(maxWidth: 260, maxHeight: 90, alignment: .bottom)
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            if facts(for: item) != nil || trailerFinished == false {
                factsLine(for: item)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
                    .padding(.horizontal, showsTextPanel ? 14 : 0)
                    .padding(.vertical, showsTextPanel ? 8 : 0)
                    .background {
                        if showsTextPanel {
                            RoundedRectangle(cornerRadius: 14).fill(.ultraThinMaterial).allowsHitTesting(false)
                        }
                    }
            }

            if let overview = item.overview, !overview.isEmpty {
                Text(verbatim: overview)
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity)
        .foregroundStyle(.white)
        .shadow(color: showsTextPanel ? .clear : .black.opacity(0.7), radius: 4, y: 2)
        .environment(\.serverSession, item.serverID.map { dependencies.sessionRegistry.session(forServerID: $0) })
    }

    private func details(for item: JellyfinItem) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            detailsText(for: item)
                #if os(tvOS)
                // Only the text changes with the page: the buttons stay the same views, so focus
                // stays on the Next button while the viewer advances through the banner.
                .id(item.originKey)
                .transition(.opacity)
                #endif
            #if os(tvOS)
            tvButtons(for: item)
                .frame(maxWidth: .infinity, alignment: .leading)
                .focusSection()
            #else
            pager
                #if os(iOS)
                .padding(.leading, MobileHeroLayout.widePagerInset)
                #else
                .padding(.leading, 8)
                #endif
                .padding(.top, 4)
            #endif
        }
        .foregroundStyle(.white)
        // The serverSession a combined Home's secondary title needs for its logo request.
        .environment(\.serverSession, item.serverID.map { dependencies.sessionRegistry.session(forServerID: $0) })
    }

    private func detailsText(for item: JellyfinItem) -> some View {
        #if os(tvOS)
        TVHeroText(overview: item.overview) {
            ContentLogoTitle(itemID: item.id,
                             logo: .from(imageTags: item.imageTags, hasFullDetail: true)) {
                Text(item.name).lineLimit(2)
            }
        } facts: {
            factsLine(for: item)
        }
        #else
        VStack(alignment: .leading, spacing: 14) {
            ContentLogoTitle(
                itemID: item.id,
                logo: .from(imageTags: item.imageTags, hasFullDetail: true),
                maximumLogoHeight: logoHeightLimit
            ) {
                Text(item.name)
                    .font(.system(size: titleSize, weight: .bold))
                    .lineLimit(2)
            }
            .frame(maxWidth: Self.logoColumn.width, maxHeight: Self.logoColumn.height, alignment: .bottomLeading)
            #if os(iOS)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            #endif

            VStack(alignment: .leading, spacing: 10) {
                if facts(for: item) != nil || trailerFinished == false {
                    factsLine(for: item)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white.opacity(0.85))
                }
                if let overview = item.overview, !overview.isEmpty {
                    Text(verbatim: overview)
                        .font(.body)
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(2)
                        .frame(maxWidth: 520, alignment: .leading)
                        #if os(iOS)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        #endif
                }
            }
            .padding(showsTextPanel ? (isCompact ? 16 : 30) : 0)
            .background {
                if showsTextPanel {
                    RoundedRectangle(cornerRadius: 20).fill(.ultraThinMaterial).allowsHitTesting(false)
                }
            }
            .shadow(color: showsTextPanel ? .clear : .black.opacity(0.7), radius: 4, y: 2)
        }
        #endif
    }

    #if os(tvOS)
    private func tvButtons(for item: JellyfinItem) -> some View {
        HStack(spacing: TVHeroActionButton.spacing) {
            GlassActionButton(title: "detail.play", systemImage: "play.fill",
                              isProminent: true, usesNeutralFill: true, artworkGlass: .play) {
                onPlay(item)
            }
            .accessibilityIdentifier("home.hero.play")
            .focused($focus, equals: .play)
            TVHeroActionButton(symbol: "info", title: "detail.episode.showDetails") {
                infoOpenedCover = true
                if let trailer = currentTelevisionTrailer, showsTelevisionTrailer,
                   trailer.handoff.beginDetailTransition() {
                    onOpen(item, trailer.handoff)
                } else {
                    onOpen(item, nil)
                }
            }
            .accessibilityIdentifier("home.hero.info")
            .focused($focus, equals: .info)
            .focusSuppressed(focus == nil && !infoOpenedCover)

            if items.count > 1 {
                TVHeroActionButton(symbol: "chevron.forward", title: "home.hero.next") { step(1) }
                    .accessibilityIdentifier("home.hero.next")
                    .focused($focus, equals: .next)
                    .focusSuppressed(focus == nil)
            }
            // Keep the action row stable when a trailer starts. Sound is last, so it
            // can never take the upward move from Play or Info to the Home tab.
            if showsTelevisionTrailer, let trailer = currentTelevisionTrailer {
                let audio = trailer.handoff.audio
                TVHeroActionButton(symbol: audio.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                                   title: audio.isMuted ? "home.hero.unmute" : "home.hero.mute") {
                    audio.setMuted(!audio.isMuted)
                }
                .accessibilityIdentifier("home.hero.sound")
                .focused($focus, equals: .sound)
                .focusSuppressed(focus == nil)
            }
        }
        .onFocusMoveUp(focusShellTab)
    }
    #endif

    @ViewBuilder
    private var pager: some View {
        #if os(iOS)
        MobileHeroPager(count: items.count, index: index, isTiming: timingIsRunning, progress: dwellProgress(at:),
                        pageTitle: { items[$0].name }, onSelect: { show($0) }, onHover: { isHovering = $0 })
            .accessibilityIdentifier("home.hero.pages")
        #elseif os(tvOS)
        TVHeroPager(count: items.count, index: index, isTiming: timingIsRunning, progress: dwellProgress(at:))
        #else
        if items.count > 1 {
            HStack(spacing: Self.dot * 8 / 7) {
                ForEach(items.indices, id: \.self) { page in
                    pagerMark(isCurrent: page == index)
                        .contentShape(Rectangle().inset(by: -4))
                        .onTapGesture { show(page) }
                }
            }
            .padding(.horizontal, Self.dot * 1.4)
            .padding(.vertical, Self.dot)
            .background(.ultraThinMaterial, in: .capsule)
            .onHover { isHovering = $0 }
        }
        #endif
    }

    #if os(macOS)
    /// A dot's size; the line and the gaps scale with it.
    private static let dot: CGFloat = 7

    /// A dot, or for the page on screen a short track that fills until the banner moves on.
    private func pagerMark(isCurrent: Bool) -> some View {
        Capsule()
            .fill(.white.opacity(0.4))
            .frame(width: isCurrent ? Self.dot * 26 / 7 : Self.dot, height: Self.dot)
            .overlay(alignment: .leading) {
                if isCurrent {
                    TimelineView(.animation(paused: !timingIsRunning)) { context in
                        Capsule()
                            .fill(.white)
                            .frame(width: max(Self.dot, Self.dot * 26 / 7 * dwellProgress(at: context.date)))
                    }
                }
            }
            .animation(.easeInOut(duration: 0.3), value: isCurrent)
    }
    #endif

    private var timingIsRunning: Bool {
        #if os(iOS)
        if currentTrailer?.finished == false { return true }
        #elseif os(tvOS)
        if !isHeld, showsTelevisionTrailer { return true }
        #endif
        return dwellRunningSince != nil
    }

    private func dwellProgress(at date: Date) -> CGFloat {
        #if os(iOS)
        if let trailer = currentTrailer {
            let elapsed = date.timeIntervalSince(trailer.started)
            return trailer.finished ? 1 : CGFloat(min(1, elapsed / HomeHeroTrailerStream.previewDuration))
        }
        #elseif os(tvOS)
        if let trailer = currentTelevisionTrailer, let started = trailer.started {
            let elapsed = date.timeIntervalSince(started)
            return trailer.handoff.hasEnded ? 1 : CGFloat(min(1, elapsed / HomeHeroTrailerStream.previewDuration))
        }
        #endif
        let running = dwellRunningSince.map { date.timeIntervalSince($0) } ?? 0
        return CGFloat(min(1, (dwellSpent + running) / posterDwell))
    }

    /// The upright iPhone's artwork. The backdrop, cropped to the box's middle, hangs from just under
    /// the Dynamic Island, so nothing of it is behind the island or the corner buttons; a poster (the
    /// fallback) runs over at the bottom, cropped under the dissolve. Behind the island sits a heavily
    /// blurred copy of the same art, and the art emerges out of it. The bottom follows the detail page's recipe (DetailBackdrop's heroBand, tuned on
    /// the device): it dissolves into the artwork's colour, which then lets go into the page below.
    /// Every stop is that colour at some opacity, never `.clear`, which is transparent black and drags
    /// the art through a grey band on the way.
    private func portraitArtwork(for item: JellyfinItem) -> some View {
        let near = palette(for: item).near
        return VStack(spacing: 0) {
            ZStack(alignment: .top) {
                backdrop(for: item)
                    .blur(radius: 30, opaque: true)
                    // Keeps the clock legible on a bright poster.
                    .overlay(alignment: .top) {
                        LinearGradient(colors: [.black.opacity(0.25), .black.opacity(0)], startPoint: .top, endPoint: .bottom)
                            .frame(height: safeTop)
                    }
                backdrop(for: item, alignment: .top)
                    .mask {
                        VStack(spacing: 0) {
                            LinearGradient(colors: [.black.opacity(0), .black], startPoint: .top, endPoint: .bottom)
                                .frame(height: 28)
                            Color.black
                        }
                    }
                    .padding(.top, safeTop)
            }
            .overlay(alignment: .bottom) {
                LinearGradient(
                    stops: [
                        .init(color: near.opacity(0), location: 0),
                        .init(color: near.opacity(0.12), location: 0.30),
                        .init(color: near.opacity(0.45), location: 0.58),
                        .init(color: near.opacity(0.85), location: 0.82),
                        .init(color: near, location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 220)
            }
        }
        .animation(.easeInOut(duration: 0.4), value: near)
        .allowsHitTesting(false)
    }

    private static let logoColumn = CGSize(width: 420, height: 130)

    private static var tailHeight: CGFloat {
        #if os(tvOS)
        240
        #else
        160
        #endif
    }

    /// The colour handing over to the page's own background below the banner, behind the first row.
    /// One for the banner rather than one per page: it is the only part of a page that is see-through,
    /// so two pages' tails stacked during a change read darker, and the old one vanishing when its
    /// page was removed made the hand-over jump. A single one changes its colour instead.
    private func tail(near: Color) -> some View {
        LinearGradient(
            stops: [
                .init(color: near, location: 0),
                .init(color: near.opacity(0.6), location: 0.30),
                .init(color: near.opacity(0.2), location: 0.65),
                .init(color: near.opacity(0), location: 1)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: Self.tailHeight)
        .offset(y: Self.tailHeight)
        .animation(.easeInOut(duration: 0.6), value: near)
        .allowsHitTesting(false)
    }

    /// The status bar and Dynamic Island. Read from the key window: inside the scroll view the
    /// environment's top inset is already spent.
    private var safeTop: CGFloat {
        #if os(iOS)
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?.safeAreaInsets.top ?? 0
        #else
        0
        #endif
    }

    /// The artwork's colour once it has been read, black until then, so a page that has not been read
    /// yet is a dark banner rather than a seam.
    private func palette(for item: JellyfinItem) -> ArtworkPalette {
        palettes[item.originKey]
            ?? artworkURL(for: item).flatMap { Self.rememberedPalettes[$0] }
            ?? .base
    }

    // MARK: - Helpers

    private func step(_ delta: Int) {
        guard !items.isEmpty else { return }
        show((index + delta + items.count) % items.count)
    }

    /// Every page change goes through here, so each page starts its dwell from zero. The pages being
    /// left stay underneath until the latest change has faded in over them.
    private func show(_ page: Int) {
        dwellSpent = 0
        dwellRunningSince = nil
        #if !os(tvOS)
        // The details block is rebuilt for the new page, and a view removed under the pointer never
        // reports the pointer leaving it, which would hold the banner for good.
        isHovering = false
        #endif
        Self.rememberedPage[Self.pageMemoryKey(items)] = page
        guard page != index, items.indices.contains(page), let leaving = current else {
            index = page
            return
        }
        #if os(iOS)
        trailerProgress = nil
        #elseif os(tvOS)
        stopTelevisionTrailer()
        #endif
        // The page at rest becomes the bottom layer under its own identity, so it does not redraw.
        if layers.isEmpty { layers = [HeroLayer(id: baseLayerID, item: leaving)] }
        changeGeneration += 1
        let generation = changeGeneration
        withAnimation(.easeInOut(duration: 0.6)) {
            index = page
            layers.append(HeroLayer(item: items[page]))
        } completion: {
            guard generation == changeGeneration, let top = layers.last else { return }
            layers = [top]
            trimHeld()
        }
        // The page shown (if it was not held yet, it fades in over its colour) and its neighbours.
        let around = [page, (page + 1) % items.count, (page - 1 + items.count) % items.count].map { items[$0] }
        Task {
            for item in around { await prepare(item) }
        }
    }

    /// "Movie · 2025 · Drama · Thriller · PG-13", with whatever the server knows.
    private func facts(for item: JellyfinItem) -> String? {
        var parts: [String] = []
        if let year = item.productionYear { parts.append(String(year)) }
        parts += item.displayGenres.prefix(2)
        if let rating = item.officialRating, !rating.isEmpty { parts.append(rating) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

#if os(tvOS)
struct TVHeroBannerBox: View {
    static let titleSize: CGFloat = 64

    var body: some View {
        // The text box ends before the full-height artwork, leaving room for the first shelf.
        Color.clear
            .containerRelativeFrame(.vertical) { height, _ in max(430, height * 0.74) }
            .frame(maxWidth: .infinity)
    }
}

struct TVHeroBanner<Artwork: View, Details: View, Pager: View>: View {
    let viewportHeight: CGFloat?
    @ViewBuilder let artwork: () -> Artwork
    @ViewBuilder let details: () -> Details
    @ViewBuilder let pager: () -> Pager

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.shellLeadingSlot) private var leadingSlot
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    @State private var topExtension: CGFloat = 0

    var body: some View {
        let metrics = LayoutMetrics.current(sizeClass)
        TVHeroBannerBox()
            .background(alignment: .top) {
                artwork()
                    .frame(height: viewportHeight)
                    .overlay { TVHeroArtworkShade() }
                    .offset(y: -topExtension)
                    .padding(.leading, -leadingSlot)
                    .ignoresSafeArea(edges: .horizontal)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            // Read the window frame so the artwork covers the safe area and the shell's top bar.
            .onGeometryChange(for: CGFloat.self) { max(0, $0.frame(in: .global).minY) } action: {
                topExtension = $0
            }
            .overlay(alignment: .bottomLeading) {
                details()
                    .padding(.leading, metrics.rowLeading(shellPaysLeading: shellPaysLeading))
                    .padding(.trailing, sizeClass == .compact ? metrics.rowInset : 160)
                    .padding(.bottom, 38)
            }
            .overlay(alignment: .bottom) { pager().offset(y: 38) }
            .environment(\.colorScheme, .dark)
    }
}

struct TVHeroText<Title: View, Facts: View>: View {
    let overview: String?
    @ViewBuilder let title: () -> Title
    @ViewBuilder let facts: () -> Facts

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            title()
                .font(.system(size: TVHeroBannerBox.titleSize, weight: .bold))
                .lineLimit(2)
                .frame(maxWidth: 680, maxHeight: 170, alignment: .bottomLeading)
            VStack(alignment: .leading, spacing: 10) {
                facts()
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
                if let overview, !overview.isEmpty {
                    Text(verbatim: overview)
                        .font(.body)
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(2)
                        .frame(maxWidth: 840, alignment: .leading)
                }
            }
            .shadow(color: .black.opacity(0.7), radius: 4, y: 2)
        }
        .foregroundStyle(.white)
    }
}

struct TVHeroActionButton: View {
    static let spacing: CGFloat = 14

    let symbol: String
    let title: LocalizedStringKey
    var symbolColor: Color? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            TitleDetailCircle(symbol: symbol, symbolColor: symbolColor, televisionDiameter: 62)
        }
        .tvIconButtonStyle()
        .accessibilityLabel(Text(title))
    }
}

struct TVHeroPager: View {
    let count: Int
    let index: Int
    let isTiming: Bool
    let progress: (Date) -> CGFloat

    private static let dot: CGFloat = 12
    private static let trackWidth = dot * 26 / 7

    var body: some View {
        if count > 1 {
            HStack(spacing: Self.dot * 8 / 7) {
                ForEach(0..<count, id: \.self) { page in
                    mark(isCurrent: page == index)
                }
            }
            .padding(.horizontal, Self.dot * 1.4)
            .padding(.vertical, Self.dot)
            .background(.black.opacity(0.38), in: .capsule)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func mark(isCurrent: Bool) -> some View {
        Capsule()
            .fill(.white.opacity(0.4))
            .frame(width: isCurrent ? Self.trackWidth : Self.dot, height: Self.dot)
            .overlay(alignment: .leading) {
                if isCurrent {
                    TimelineView(.animation(paused: !isTiming)) { context in
                        Capsule()
                            .fill(.white)
                            .frame(width: max(Self.dot, Self.trackWidth * progress(context.date)))
                    }
                }
            }
            .animation(.easeInOut(duration: 0.3), value: isCurrent)
    }
}
#endif

#if os(iOS) || os(tvOS)
/// Lives only as long as a single preview. A late connection callback must never
/// unmute a preview after the user has muted it or left the page.
@MainActor @Observable
final class HeroTrailerAudio {
    let player = AVPlayer()
    private(set) var isMuted = true
    #if os(iOS)
    @ObservationIgnored private var changingConnection = false
    #endif

    init() { player.isMuted = true }

    func setMuted(_ muted: Bool) {
        guard muted != isMuted else { return }
        isMuted = muted
        #if os(iOS)
        if muted { player.isMuted = true }
        updateConnection()
        #else
        player.isMuted = muted
        #endif
    }

    #if os(iOS)
    private func updateConnection() {
        guard !changingConnection else { return }
        changingConnection = true
        Task {
            if !isMuted {
                do {
                    try await Self.prepareTrailerSound()
                } catch {
                    isMuted = true
                    LogTap.shared.note("[HomeHero] Audio session setup failed: \((error as NSError).code)")
                }
            }
            // The user can mute again or leave the page during either await.
            let disconnect = isMuted
            await SilentAutoplayAudio.setDisconnected(disconnect, for: player)
            changingConnection = false
            if isMuted == disconnect {
                player.isMuted = disconnect
            } else {
                updateConnection()
            }
        }
    }

    /// Only an explicit tap should opt into playback through the Ring/Silent switch.
    /// Leave an existing music or movie session and its routing options intact.
    @concurrent private static func prepareTrailerSound() async throws {
        let session = AVAudioSession.sharedInstance()
        let category = session.category
        guard category == .soloAmbient || category == .ambient else { return }
        try session.setCategory(.playback, mode: .moviePlayback)
    }
    #endif
}

/// Negotiates a library trailer for the native preview player on iPad and Apple TV.
@MainActor
struct HomeHeroTrailerStream {
    static let previewDuration: TimeInterval = 35
    static let posterDelay: Duration = .milliseconds(1500)
    // Dialogue captions baked into the usual lower portion of the picture are visible even
    // during Direct Play. The autoplay framing keeps that portion below the preview bounds.
    static let autoplayBottomInset: CGFloat = 0.26

    let trailerID: String
    let url: URL
    let isCurrent: () -> Bool
    var finish: (() -> Void)?

    static func previewItem(url: URL) -> AVPlayerItem {
        let item = AVPlayerItem(url: url)
        let captions = AVPlayerItemLegibleOutput()
        // The system can select forced captions even when the preview asks Jellyfin for no subtitles.
        captions.suppressesPlayerRendering = true
        item.add(captions)
        return item
    }

    static func resolve(for item: JellyfinItem, dependencies: DependencyContainer,
                        excluding: Set<String> = []) async -> Self? {
        let registry = dependencies.sessionRegistry
        guard let activeProfile = dependencies.activeProfileRef(),
              let session = registry.resolve(serverID: item.serverID), !session.userID.isEmpty,
              let token = session.client.accessToken else { return nil }
        let userID = session.userID
        let isCurrent = {
            dependencies.isActiveProfile(activeProfile) && session.userID == userID
                && session.client.accessToken == token && registry.resolve(serverID: item.serverID) === session
        }
        guard let trailers = try? await session.itemService.getLocalTrailers(userID: userID, itemID: item.id),
              !Task.isCancelled, isCurrent() else { return nil }
        // A trailer entry may exist without a compatible source. Ask for the next
        // one only after the previous negotiation failed, never in parallel.
        for trailer in candidates(trailers, excluding: excluding) {
            guard !Task.isCancelled, isCurrent() else { return nil }
            if let stream = await negotiate(trailer, session: session, dependencies: dependencies,
                                            userID: userID, isCurrent: isCurrent) {
                return stream
            }
        }
        return nil
    }

    static func candidates(_ trailers: [JellyfinItem], excluding: Set<String>) -> [JellyfinItem] {
        var seen = excluding
        let available = trailers.filter { !$0.isVirtual && seen.insert($0.id).inserted }
        #if os(tvOS)
        return Array(available.prefix(3))
        #else
        return Array(available.prefix(1))
        #endif
    }

    private static func negotiate(_ trailer: JellyfinItem, session: ServerSession, dependencies: DependencyContainer,
                                  userID: String, isCurrent: @escaping () -> Bool) async -> Self? {
        let service = session.playbackService
        let reporter = dependencies.sessionBoundReportService(for: service)
        // Jellyfin honors SubtitleStreamIndex = -1 for a named media source. Local trailer
        // metadata usually gives us that source, so no additional PlaybackInfo request is needed.
        let mediaSourceID = trailer.mediaSources?.count == 1 ? trailer.mediaSources?.first?.id : nil
        guard let response = try? await service.getPlaybackInfo(
            itemID: trailer.id, userID: userID, profile: playbackProfile,
            mediaSourceID: mediaSourceID, audioStreamIndex: nil
        ) else { return nil }
        let finish: (() -> Void)? = response.playSessionId.map { id in
            { _ = Task { try? await reporter.stopActiveEncodings(playSessionID: id) } }
        }
        guard !Task.isCancelled, isCurrent(), session.client.verifiedBaseURL != nil,
              let source = PlaybackStreamSelection.defaultSource(in: response) else {
            finish?()
            return nil
        }
        if source.supportsDirectPlay == true,
           let url = service.buildStreamURL(itemID: trailer.id, mediaSourceID: source.id,
                                          container: source.container, isStatic: true) {
            return Self(trailerID: trailer.id, url: url, isCurrent: isCurrent)
        }
        guard let path = source.transcodingUrl, let url = service.buildTranscodeURL(relativePath: path),
              allowsPreviewPlaylist(url) else {
            finish?()
            return nil
        }
        return Self(trailerID: trailer.id, url: url, isCurrent: isCurrent, finish: finish)
    }

    static func allowsPreviewPlaylist(_ url: URL) -> Bool {
        // Jellyfin 12.4 also writes SubtitleMethod=Encode on HLS playlists for
        // trailers with zero text tracks. Only an index selects a subtitle.
        guard url.pathExtension.lowercased() == "m3u8",
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return (parts.queryItems ?? []).allSatisfy { field in
            field.name.caseInsensitiveCompare("SubtitleStreamIndex") != .orderedSame ||
                field.value.flatMap(Int.init) == -1
        }
    }

    /// Native preview capabilities. The full player negotiates independently with the engine profile.
    private static var playbackProfile: [String: Any] {
        [
            "MaxStreamingBitrate": 6_000_000,
            "MaxStaticBitrate": 6_000_000,
            "DirectPlayProfiles": [
                ["Type": "Video", "Container": "mp4,m4v,mov", "VideoCodec": "h264,hevc",
                 "AudioCodec": "aac,alac,ac3,eac3,mp3"]
            ],
            "TranscodingProfiles": [
                ["Type": "Video", "Container": "ts", "Protocol": "hls", "Context": "Streaming",
                 "VideoCodec": "h264", "AudioCodec": "aac", "MaxAudioChannels": "2"]
            ]
        ]
    }
}

/// Shares the autoplay crop between the mobile hero and the Apple TV handoff. The player layer
/// draws the original video, including HLS, with the caption area outside the clipped view.
@MainActor
class HomeHeroTrailerVideoView: UIView {
    let playerLayer = AVPlayerLayer()
    var cropsCaptionArea = true { didSet { setNeedsLayout() } }
    var topLetterboxInset: CGFloat = 0 { didSet { setNeedsLayout() } }
    private var presentationObservation: NSKeyValueObservation?

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        playerLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func replaceItem(with item: AVPlayerItem?) {
        playerLayer.player?.replaceCurrentItem(with: item)
        presentationObservation = item?.observe(\.presentationSize, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in self?.setNeedsLayout() }
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let frame = cropsCaptionArea
            ? Self.autoplayFrame(in: bounds, videoSize: playerLayer.player?.currentItem?.presentationSize ?? .zero,
                                 topInset: topLetterboxInset)
            : bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = frame
        CATransaction.commit()
    }

    static func autoplayFrame(in bounds: CGRect, videoSize: CGSize, topInset: CGFloat) -> CGRect {
        let pictureTop = videoSize.height * topInset
        let pictureHeight = videoSize.height * (1 - HomeHeroTrailerStream.autoplayBottomInset - topInset)
        guard videoSize.width > 0, pictureHeight > 0 else { return .zero }
        let scale = max(bounds.width / videoSize.width, bounds.height / pictureHeight)
        return CGRect(x: bounds.midX - videoSize.width * scale / 2,
                      y: bounds.midY - (pictureTop + pictureHeight / 2) * scale,
                      width: videoSize.width * scale, height: videoSize.height * scale)
    }
}
#endif
