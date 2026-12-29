#if os(iOS) || os(tvOS)
import CoreText
import SwiftUI
import MediaflowAI

extension MobileHomeSection {
    var title: LocalizedStringKey {
        switch self {
        case .row(.upcoming): "search.mobile.soon"
        case .row(.genres): "search.mobile.genres"
        case .row(let type): type.localizedTitle
        case .libraryLatest: "home.latestShows"
        case .requests: "home.mobile.requests"
        case .assistant: "home.mobile.assistant"
        case .recommendedMovies: "home.mobile.recommended"
        case .recentlyWatched: "home.mobile.watched"
        }
    }

    var subtitle: LocalizedStringKey {
        switch self {
        case .row(.upcoming): "search.mobile.soon.subtitle"
        case .row(let type): type.subtitle
        case .libraryLatest: HomeRowType.libraryLatest.subtitle
        case .requests: "home.mobile.requests.hint"
        case .assistant: "home.mobile.assistant.subtitle"
        case .recommendedMovies: "home.mobile.recommended.subtitle"
        case .recentlyWatched: "home.mobile.watched.subtitle"
        }
    }
}

extension MobileHomeLayout.Option {
    var title: Text {
        if let libraryTitle { Text(verbatim: libraryTitle) } else { Text(section.title) }
    }

    var libraryTitle: String? {
        library.map { String(format: String(localized: "home.libraryLatest.format"), $0.name) }
    }

    var systemImage: String {
        switch section {
        case .row(let type): type.systemImage
        case .libraryLatest: library?.collectionType == "tvshows" ? "tv" : "film"
        case .requests: "tray"
        case .assistant: "sparkles"
        case .recommendedMovies: "star"
        case .recentlyWatched: "clock.arrow.circlepath"
        }
    }
}

struct MobileHomeRecommendations: View {
    let items: [JellyfinItem]
    let isShown: Bool
    let imageURL: (JellyfinItem) -> URL?
    let onSelect: (JellyfinItem) -> Void
    let onOpenSection: () -> Void

    var body: some View {
        let section = MobileHomeSection.recommendedMovies
        MobileRankedPosterShelf(title: Text(section.title), subtitle: section.subtitle, isShown: isShown,
                                onOpenSection: onOpenSection) { width, animated in
            ForEach(Array(items.prefix(MobileBrowse.rankedPreviewLimit).enumerated()), id: \.element.originKey) { index, item in
                MobileRankedPosterCard(rank: index + 1, title: item.name, width: width, animated: animated,
                                       opensMenuOnHold: true,
                                       onSelect: { onSelect(item) }) {
                    MediaCard(item: item, imageURL: imageURL(item), presentation: .artworkOnly,
                              artworkSize: CGSize(width: width, height: width * 1.5))
                }
                .mediaContextMenu(for: item, open: onSelect)
            }
        }
    }
}

#if os(tvOS)
enum TVBrowseHighlights {
    static func firstPage<Item>(_ items: [Item]) -> [Item] { Array(items.prefix(8)) }
}

/// Keep the neighbouring slots mounted through the wrap so the page being brought
/// to the centre is the same view that was peeking in from the edge.
struct TVPosterPages<Item> {
    let key: KeyPath<Item, String>
    let openedOnPoster: Bool
    private(set) var items: [Item]
    private(set) var position = 0
    private var pendingPositions: [HomeViewModel.PositionKey: Int64] = [:]

    init(items: [Item], selected: Item?, key: KeyPath<Item, String>) {
        self.items = items
        self.key = key
        self.openedOnPoster = selected != nil
        if let selected {
            if let index = items.firstIndex(where: { $0[keyPath: key] == selected[keyPath: key] }) {
                position = index
            } else {
                self.items.insert(selected, at: 0)
            }
        }
    }

    var slots: ClosedRange<Int> {
        items.count > 1 ? (position - 1)...(position + 1) : position...position
    }

    var current: Item? { movie(at: position) }
    var pageNumber: Int { index(for: position).map { $0 + 1 } ?? 0 }

    func movie(at slot: Int) -> Item? {
        index(for: slot).map { items[$0] }
    }

    private func index(for slot: Int) -> Int? {
        guard !items.isEmpty else { return nil }
        let index = slot % items.count
        return index < 0 ? items.count + index : index
    }

    mutating func move(by step: Int) {
        guard items.count > 1 else { return }
        position += step
    }
}

typealias TVRecommendationPages = TVPosterPages<JellyfinItem>

extension TVPosterPages where Item == JellyfinItem {
    init(items: [JellyfinItem], selected: JellyfinItem? = nil) {
        self.init(items: items, selected: selected, key: \.originKey)
    }

    mutating func applyPlaybackPosition(_ note: Notification, profile: ProfileKey, loading: Bool,
                                        sessionUserID: (String) -> String?) {
        guard let itemID = note.userInfo?[PlaybackProgressKey.itemID] as? String,
              let ticks = note.userInfo?[PlaybackProgressKey.positionTicks] as? Int64 else { return }
        let serverID = note.userInfo?[PlaybackProgressKey.serverID] as? String ?? profile.serverID
        let userID = note.userInfo?[PlaybackProgressKey.userID] as? String
        guard let viewer = sessionUserID(serverID), !viewer.isEmpty,
              serverID != profile.serverID || viewer == profile.userID,
              userID == nil || userID == viewer else { return }

        // A stop can precede the expanded response, even for an item absent from the shelf.
        if loading { pendingPositions[.init(serverID: serverID, itemID: itemID)] = ticks }
        for index in items.indices where items[index].id == itemID
            && (items[index].serverID ?? profile.serverID) == serverID {
            items[index].setResumePosition(ticks)
        }
    }

    mutating func refresh(_ expanded: [JellyfinItem], primaryServerID: String? = nil) {
        // The shelf cache lacks credits and synopsis. Even when the IDs match,
        // use the expanded response and retain the selection across reordering.
        let selected = current
        let selectionIndex = pageNumber - 1
        items = expanded
        // A poster opened by the viewer can drop off a rotating shelf before the
        // expanded response. An unselected list should just reflect the server.
        if openedOnPoster, let selected, !items.contains(where: { $0.originKey == selected.originKey }) {
            items.insert(selected, at: min(max(0, selectionIndex), items.count))
        }
        for index in items.indices {
            guard let serverID = items[index].serverID ?? primaryServerID,
                  let ticks = pendingPositions[.init(serverID: serverID, itemID: items[index].id)] else { continue }
            items[index].setResumePosition(ticks)
        }
        pendingPositions.removeAll()
        position = items.firstIndex { $0.originKey == selected?.originKey } ?? 0
    }
}

struct TVRecommendedMoviesPage: View {
    static var fields: String {
        HomeViewModel.heroQuery(.discover, mobile: true).fields + ",Tags,People"
    }

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @State private var pages: TVRecommendationPages
    @State private var loaded = false
    private let bannerItems: [JellyfinItem]?
    private let covered: Bool
    private let canOpen: (JellyfinItem) -> Bool
    private let loadItems: (() async -> [JellyfinItem]?)?

    init(items: [JellyfinItem], selected: JellyfinItem?, canOpen: @escaping (JellyfinItem) -> Bool,
         covered: Bool = false,
         loadItems: (() async -> [JellyfinItem]?)? = nil) {
        _pages = State(initialValue: TVRecommendationPages(items: items, selected: selected))
        bannerItems = selected == nil ? items : nil
        self.covered = covered
        self.canOpen = canOpen
        self.loadItems = loadItems
    }

    var body: some View {
        TVPosterCarousel(pages: $pages, title: \.name, artwork: artwork,
                         trailerSource: pages.current, canOpen: canOpen, playTitle: playTitle,
                         isBanner: bannerItems != nil, covered: covered) { movie in
            description(movie)
        } credits: { movie in
            let people = movie.people ?? []
            TVPosterCredits(actors: people.filter { $0.type == "Actor" }.prefix(3).map(\.name),
                            directors: people.filter { $0.type == "Director" }.prefix(2).map(\.name))
        } watchlist: { movie in
            if canOpen(movie), let session = dependencies.sessionRegistry.resolve(serverID: movie.serverID) {
                TitleWatchlistButton(item: movie, session: session, tmdbID: movie.tmdbID, isReady: true)
                    .focusEffectDisabled()
            }
        } detail: { movie, play in
            DetailRouterView(item: movie, autoPlay: play)
        }
        .onChange(of: bannerItems) { _, updated in
            // The first page may already be visible when Jellyfin returns the
            // expanded fields. Keep its focus and the playing title across that update.
            if let updated { pages.refresh(updated, primaryServerID: appState.profileKey?.serverID) }
        }
        .task {
            guard !loaded, let loadItems else { return }
            let result = await loadItems()
            guard !Task.isCancelled else { return }
            if let result { pages.refresh(result, primaryServerID: appState.profileKey?.serverID) }
            loaded = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .playbackProgressDidChange)) { note in
            guard let profile = appState.profileKey else { return }
            pages.applyPlaybackPosition(note, profile: profile, loading: !loaded && loadItems != nil) { serverID in
                dependencies.sessionRegistry.resolve(serverID: serverID)?.userID
            }
        }
    }

    private func artwork(_ item: JellyfinItem) -> TVPosterArtwork {
        let service = dependencies.jellyfinImageService
        return TVPosterArtwork(backdrop: service.backdropURL(for: item),
                               poster: service.posterURL(for: item, maxWidth: ImageWidth.fullBleed))
    }

    private func description(_ movie: JellyfinItem) -> some View {
        TVPosterSummary(isMovie: true, genres: movie.displayGenres, certification: movie.officialRating) {
            ContentLogoTitle(itemID: movie.id, logo: .from(imageTags: movie.imageTags, hasFullDetail: true),
                             maximumLogoHeight: 170) {
                Text(verbatim: movie.name)
            }
            .environment(\.serverSession, dependencies.sessionRegistry.session(for: movie))
        } synopsis: {
            if let text = movie.overview?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                Text(verbatim: text).spoilerVeil(for: movie, style: .text)
            }
        } metadata: {
            ItemMetadataRow(item: movie)
                .environment(\.tvGenreCertification, movie.officialRating)
        }
    }

    private func playTitle(_ movie: JellyfinItem) -> LocalizedStringKey {
        switch PlayActionState.resolve(positionTicks: movie.userData?.playbackPositionTicks,
                                       isPlayed: movie.userData?.played == true) {
        case .fresh: "detail.play"
        case .resume: "detail.resume"
        case .again: "detail.playAgain"
        }
    }
}

struct TVPosterArtwork {
    let backdrop: URL?
    let poster: URL?

    var cached: UIImage? {
        backdrop.flatMap { ImageCache.shared.image(for: $0) } ?? poster.flatMap { ImageCache.shared.image(for: $0) }
    }
}

struct TVPosterSummary<Title: View, Synopsis: View, Metadata: View>: View {
    let isMovie: Bool
    let genres: [String]
    let certification: String?
    @ViewBuilder let title: () -> Title
    @ViewBuilder let synopsis: () -> Synopsis
    @ViewBuilder let metadata: () -> Metadata

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            title().font(.system(size: 54, weight: .bold)).lineLimit(2)
            HStack(spacing: 10) {
                Image(systemName: isMovie ? "film" : "tv")
                Text(isMovie ? "catalog.mobile.movie" : "catalog.mobile.series")
                ForEach(genres.prefix(2), id: \.self) { genre in Text(verbatim: "· \(genre)") }
                if let rating = certification?.trimmingCharacters(in: .whitespacesAndNewlines), !rating.isEmpty {
                    Text(verbatim: "· \(rating)").fixedSize()
                }
            }
            .font(.subheadline.weight(.medium))
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            synopsis()
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(4)
                .multilineTextAlignment(.leading)
            metadata().lineLimit(1).minimumScaleFactor(0.75)
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.7), radius: 4, y: 2)
    }
}

struct TVPosterCredits: View {
    let actors: [String]
    var directors: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !actors.isEmpty {
                Text("\(Text("home.recommendations.cast").foregroundStyle(.secondary)) \(actors.joined(separator: ", "))")
                    .lineLimit(3)
            }
            if !directors.isEmpty {
                Text("\(Text("home.recommendations.director").foregroundStyle(.secondary)) \(directors.joined(separator: ", "))")
                    .lineLimit(2)
            }
        }
        .font(.caption)
        .foregroundStyle(.white.opacity(0.9))
        .shadow(radius: 3)
    }
}

/// A poster can fill the gap while the detail route resolves a library match.
/// Keep the image on screen until the actual detail artwork has loaded, with
/// a bounded fallback for offline titles or a failed request.
@MainActor @Observable
final class TVPosterReveal {
    var artworkReady = false
}

private enum TVPosterLayout {
    static let radius: CGFloat = 34
    static func size(in screen: CGSize) -> CGSize {
        CGSize(width: screen.width * 0.885, height: screen.height * 0.93)
    }
}

private struct TVPosterIntro: ViewModifier {
    let image: UIImage?
    @State private var reveal = TVPosterReveal()
    @State private var expanded = false
    @State private var visible = true
    @State private var expansionComplete = false

    func body(content: Content) -> some View {
        content
            .environment(\.tvPosterReveal, image != nil && visible ? reveal : nil)
            .overlay {
                if visible, let image {
                    GeometryReader { proxy in
                        let size = expanded ? proxy.size : TVPosterLayout.size(in: proxy.size)
                        ZStack {
                            Color(white: 0.18)
                            Image(uiImage: image).resizable().scaledToFill()
                                .frame(width: size.width, height: size.height)
                                .clipShape(.rect(cornerRadius: expanded ? 0 : TVPosterLayout.radius))
                        }
                        .frame(width: proxy.size.width, height: proxy.size.height)
                    }
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.opacity)
                    .task {
                        withAnimation(.easeInOut(duration: 0.32)) { expanded = true }
                        try? await Task.sleep(for: .milliseconds(350))
                        guard !Task.isCancelled else { return }
                        expansionComplete = true
                        if !reveal.artworkReady {
                            try? await Task.sleep(for: .seconds(2))
                        }
                        guard !Task.isCancelled else { return }
                        finish()
                    }
                    .onChange(of: reveal.artworkReady) { _, ready in
                        if ready && expansionComplete { finish() }
                    }
                }
            }
    }

    private func finish() {
        withAnimation(TVHeroTrailerHandoff.revealAnimation) { visible = false }
    }
}

/// Keep the actual video surface mounted while the poster is visible. The
/// soft edge shade peaks just before the first frame dissolves over the poster.
struct TVPosterTrailerReveal: View {
    let handoff: TVHeroTrailerHandoff
    let ready: Bool
    @State private var opacity: Double = 0
    @State private var shade: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            TVHeroTrailerSurface(handoff: handoff, placement: .carousel)
                .opacity(opacity)
            GeometryReader { proxy in
                let radius = max(proxy.size.width, proxy.size.height)
                RadialGradient(colors: [.clear, .black.opacity(0.35), .black],
                               center: .center, startRadius: radius * 0.13, endRadius: radius * 0.56)
            }
            .opacity(shade)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: ready) {
            guard !reduceMotion else { opacity = ready ? 1 : 0; shade = 0; return }
            guard ready else {
                withAnimation(.easeOut(duration: 0.4)) { opacity = 0; shade = 0 }
                return
            }
            withAnimation(.easeInOut(duration: 0.36)) { shade = 0.82 }
            try? await Task.sleep(for: .milliseconds(130))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.72)) { opacity = 1 }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.72)) { shade = 0 }
        }
    }
}

struct TVPosterCarousel<Item, Summary: View, Credits: View, Watchlist: View, Detail: View>: View {
    @Binding var pages: TVPosterPages<Item>
    let title: KeyPath<Item, String>
    let artwork: (Item) -> TVPosterArtwork
    let trailerSource: JellyfinItem?
    let canOpen: (Item) -> Bool
    let playTitle: ((Item) -> LocalizedStringKey)?
    var isBanner = false
    var covered = false
    @ViewBuilder let description: (Item) -> Summary
    @ViewBuilder let credits: (Item) -> Credits
    @ViewBuilder let watchlist: (Item) -> Watchlist
    @ViewBuilder let detail: (Item, Bool) -> Detail

    private enum Focus: Hashable { case movie, play, info, watchlist, next, sound }
    private struct Destination: Identifiable {
        let id: String
        let item: Item
        let play: Bool
        let trailer: TVHeroTrailerHandoff?
        let image: UIImage?
    }
    private struct Preview: Equatable {
        let profile: ProfileKey
        let key: String
        let revision: Int
    }

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @FocusState private var focus: Focus?
    @State private var returnFocus = Focus.movie
    @State private var destination: Destination?
    @State private var visible = false
    @State private var playerActive = PlayerModalPresence.isPlayerActive
    @State private var trailer: TVHeroTrailerHandoff?
    @State private var previewRevision = 0
    @State private var bannerVisible = false
    @State private var dwellStart: Date?
    @State private var playingID: String?
    @State private var failedIDs = Set<String>()

    private var active: Bool {
        visible && !covered && (!isBanner || bannerVisible) && destination == nil &&
            !playerActive && scenePhase == .active && !reduceMotion
    }

    private struct Dwell: Equatable {
        let key: String
        let revision: Int
        let seconds: TimeInterval
    }

    private var dwell: Dwell? {
        guard isBanner, active, pages.items.count > 1, let movie = pages.current else { return nil }
        let mode = HomeHeroCarousel.Autoplay(isHeld: false, showTrailers: preview != nil)
        let poster = mode.posterDwell(hasLocalTrailer: (trailerSource?.localTrailerCount ?? 0) > 0)
        let ended = trailer?.isReadyForDisplay == true ? trailer?.hasEnded : nil
        let duration = mode.advanceDelay(itemCount: pages.items.count, posterRemaining: poster,
                                         trailerFinished: ended) ?? HomeHeroTrailerStream.previewDuration
        return Dwell(key: movie[keyPath: pages.key], revision: previewRevision, seconds: duration)
    }

    private var primary: Focus { playTitle == nil ? .info : .play }
    private var prefix: String {
        if isBanner { return playTitle == nil ? "catalog.banner" : "home.recommendations.banner" }
        return playTitle == nil ? "catalog.preview" : "home.recommendations"
    }

    var body: some View {
        Group {
            if let movie = pages.current {
                if isBanner {
                    banner(movie)
                        .environment(\.colorScheme, .dark)
                        .onScrollVisibilityChange(threshold: 0.60) { bannerVisible = $0 }
                        .task(id: dwell) {
                            guard let timing = dwell else { dwellStart = nil; return }
                            dwellStart = Date()
                            try? await Task.sleep(for: .seconds(timing.seconds))
                            guard !Task.isCancelled, dwell == timing else { return }
                            if showsTrailer { trailer?.finishPreview() }
                            else { advance() }
                        }
                } else {
                    carousel(movie)
                        .environment(\.colorScheme, .dark)
                        .ignoresSafeArea()
                        .defaultFocus($focus, .movie)
                        .onPlayPauseCommand { open(movie, play: playTitle != nil) }
                }
            }
        }
        .hidesNavigationBarChrome()
        .onAppear {
            playerActive = PlayerModalPresence.isPlayerActive
            visible = true
        }
        .onDisappear {
            visible = false
            stopTrailer()
        }
        .onReceive(NotificationCenter.default.publisher(for: .playerModalPresenceDidChange)) { _ in
            playerActive = PlayerModalPresence.isPlayerActive
        }
        .onChange(of: appState.profileKey) { _, _ in
            visible = false
            stopTrailer(includingDetail: true)
            dismiss()
        }
        .task(id: preview) { await prepareTrailer() }
        .onChange(of: trailer?.hasEnded) { _, ended in
            // AVPlayer can reject a stream after Jellyfin returned valid playback info.
            // Never retry a completed clip or one belonging to a page we just left.
            guard ended == true, let trailer, !trailer.isReadyForDisplay, !trailer.isHandingOff,
                  let id = playingID, let source = trailerSource, preview != nil,
                  trailer.matches(source, profile: appState.profileKey), failedIDs.count < 2 else { return }
            failedIDs.insert(id)
            previewRevision &+= 1
        }
        .task(id: showsTrailer) {
            guard (!isBanner || pages.items.count == 1), showsTrailer, let trailer else { return }
            try? await Task.sleep(for: .seconds(HomeHeroTrailerStream.previewDuration))
            guard !Task.isCancelled, self.trailer === trailer else { return }
            trailer.finishPreview()
        }
        .onChange(of: showsTrailer) { _, showing in
            if !showing, focus == .sound { focus = primary }
        }
        .onExitCommandIfEnabled(!isBanner && destination == nil) {
            visible = false
            stopTrailer(includingDetail: true)
            dismiss()
        }
        .detailCoverModal(item: $destination, onDismiss: {
            trailer?.returnToCarousel()
            playerActive = PlayerModalPresence.isPlayerActive
            focus = returnFocus
        }) { route in
            detail(route.item, route.play)
                .environment(\.tvHeroTrailerHandoff, route.trailer)
                .modifier(TVPosterIntro(image: route.image))
        }
    }

    private var preview: Preview? {
        guard active,
              dependencies.devicePreferences.showCarouselTrailers,
              let profile = appState.profileKey, let movie = pages.current, canOpen(movie),
              let source = trailerSource,
              !SpoilerReveal.isHidden(source, dependencies: dependencies, appState: appState) else { return nil }
        return Preview(profile: profile, key: source.originKey, revision: previewRevision)
    }

    private var showsTrailer: Bool {
        guard let source = trailerSource, let trailer, preview != nil else { return false }
        return trailer.matches(source, profile: appState.profileKey) && trailer.isReadyForDisplay && !trailer.hasEnded
    }

    private func prepareTrailer() async {
        guard !Task.isCancelled, trailer?.isHandingOff != true else { return }
        if showsTrailer { return }
        stopTrailer()
        guard let request = preview, let source = trailerSource else { return }
        // Start negotiation as the incoming poster settles. Network time counts
        // towards the poster dwell, just as on Home. A fast swipe cancels both.
        let start = ContinuousClock.now.advanced(by: failedIDs.isEmpty ? HomeHeroTrailerStream.posterDelay : .zero)
        try? await Task.sleep(for: .milliseconds(210))
        guard !Task.isCancelled, preview == request,
              let stream = await HomeHeroTrailerStream.resolve(for: source, dependencies: dependencies,
                                                               excluding: failedIDs) else { return }
        try? await Task.sleep(until: start, clock: .continuous)
        guard !Task.isCancelled, preview == request, stream.isCurrent(), !PlayerModalPresence.isPlayerActive else {
            stream.finish?()
            return
        }
        let playback = TVHeroTrailerHandoff(item: source, profile: request.profile, url: stream.url, finish: stream.finish)
        playingID = stream.trailerID
        trailer = playback
        playback.play()
    }

    private func stopTrailer(includingDetail: Bool = false) {
        guard includingDetail || trailer?.isHandingOff != true else { return }
        playingID = nil
        trailer?.stop()
        trailer = nil
    }

    private func open(_ item: Item, play: Bool) {
        let key = item[keyPath: pages.key]
        guard destination == nil, key == pages.current?[keyPath: pages.key], canOpen(item) else { return }
        returnFocus = focus == .sound ? primary : focus ?? .movie
        let handoff = !play && showsTrailer && trailer?.beginDetailTransition() == true ? trailer : nil
        let poster = play || reduceMotion || handoff != nil ? nil : artwork(item).cached
        stopTrailer()
        var transaction = Transaction()
        transaction.disablesAnimations = poster != nil || handoff != nil
        withTransaction(transaction) {
            destination = Destination(id: key, item: item, play: play, trailer: handoff, image: poster)
        }
    }

    private func carousel(_ movie: Item) -> some View {
        GeometryReader { geometry in
            let size = TVPosterLayout.size(in: geometry.size)
            let stride = size.width + 22
            ZStack {
                Color(white: 0.18)
                ForEach(pages.slots, id: \.self) { slot in
                    if let item = pages.movie(at: slot) {
                        backdrop(item, selected: slot == pages.position, size: size)
                            .offset(x: CGFloat(slot - pages.position) * stride * direction)
                    }
                }
                VStack(alignment: .leading, spacing: 26) {
                    // Keep the focus and accessibility element mounted even if the viewer
                    // reverses direction before the outgoing summary has finished fading.
                    Button { open(movie, play: false) } label: {
                        VStack(spacing: 0) {
                            Image(systemName: "chevron.compact.up").font(.title3)
                            Text("home.recommendations.controls").font(.caption2)
                        }
                        .foregroundStyle(.white.opacity(0.82))
                        .shadow(radius: 3)
                        .opacity(focus == .movie ? 1 : 0)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(BareButtonStyle())
                    .focusEffectDisabled()
                    .focused($focus, equals: .movie)
                    .accessibilityLabel(Text(verbatim: movie[keyPath: title]))
                    .accessibilityValue(Text("home.mobile.assistant.diagnostics.position \(pages.pageNumber) \(pages.items.count)"))
                    .accessibilityHint(Text("home.recommendations.controls"))
                    .accessibilityAdjustableAction { adjustment in
                        let forward = adjustment == .increment
                        move(forward == (layoutDirection == .leftToRight) ? .right : .left)
                    }
                    .accessibilityIdentifier("\(prefix).movie")
                    .onMoveCommand(perform: move)
                    .overlay(alignment: .bottomLeading) {
                        description(movie)
                            .frame(width: size.width * 0.47, alignment: .leading)
                            .id(previewRevision)
                            .transition(.opacity)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    actions(movie)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .focusSection()
                        .onMoveCommand { if $0 == .down { focus = .movie } }
                }
                .padding(.horizontal, 44)
                .padding(.top, 18)
                .padding(.bottom, 88)
                .frame(width: size.width, height: size.height)
                .overlay(alignment: .bottomTrailing) {
                    credits(movie)
                        .frame(width: size.width * 0.25, alignment: .leading)
                        .padding(.bottom, 88)
                        .padding(.trailing, 44)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
    }

    private var direction: CGFloat { layoutDirection == .rightToLeft ? -1 : 1 }

    private func move(_ command: MoveCommandDirection) {
        switch command {
        case .up, .down:
            focus = primary
        case .left, .right:
            guard pages.items.count > 1 else { return }
            advance(by: (command == .right ? 1 : -1) * Int(direction))
        default: break
        }
    }

    private func advance(by step: Int = 1) {
        guard pages.items.count > 1 else { return }
        stopTrailer()
        failedIDs.removeAll()
        dwellStart = nil
        // Two fast steps can land back on the same movie in a single render.
        previewRevision &+= 1
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.36)) {
            pages.move(by: step)
        }
    }

    private func banner(_ movie: Item) -> some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack(alignment: .bottomLeading) {
                backdrop(movie, selected: true, size: size)
                    .id(movie[keyPath: pages.key])
                    .transition(.opacity)
                VStack(alignment: .leading, spacing: 18) {
                    description(movie)
                        .frame(maxWidth: size.width * 0.55, alignment: .leading)
                        .id(movie[keyPath: pages.key])
                        .transition(.opacity)
                    actions(movie)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, 44)
                .padding(.bottom, 54)
                .focusSection()
                TVHeroPager(count: pages.items.count, index: pages.pageNumber - 1, isTiming: dwellStart != nil) { now in
                    guard let dwellStart, let dwell else { return 0 }
                    return min(1, max(0, now.timeIntervalSince(dwellStart) / dwell.seconds))
                }
                .frame(maxWidth: .infinity)
                .padding(.bottom, 16)
            }
        }
        .containerRelativeFrame(.vertical) { height, _ in max(510, height * 0.61) }
        .focusSection()
    }

    private func backdrop(_ item: Item, selected: Bool, size: CGSize) -> some View {
        let urls = artwork(item)
        return ZStack {
            AsyncCachedImage(url: urls.backdrop ?? urls.poster, fallbackURL: urls.backdrop == nil ? nil : urls.poster) { image in
                image.resizable().scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .clipped()
            } placeholder: {
                Color(white: 0.11)
            }
            if selected, let source = trailerSource, let trailer, trailer.matches(source, profile: appState.profileKey) {
                TVPosterTrailerReveal(handoff: trailer, ready: showsTrailer)
                    .id(ObjectIdentifier(trailer))
            }
            LinearGradient(colors: [.black.opacity(0.36), .clear, .clear, .black.opacity(0.44), .black.opacity(0.86)],
                           startPoint: .top, endPoint: .bottom)
            LinearGradient(colors: [.black.opacity(0.56), .clear], startPoint: .bottomLeading, endPoint: .center)
            Color.black.opacity(selected ? 0 : 0.60)
        }
        .frame(width: size.width, height: size.height)
        .clipShape(.rect(cornerRadius: TVPosterLayout.radius))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func actions(_ movie: Item) -> some View {
        HStack(spacing: 20) {
            if let playTitle {
                GlassActionButton(title: playTitle(movie), systemImage: "play.fill", isProminent: true,
                                  usesNeutralFill: true, artworkGlass: .play) {
                    open(movie, play: true)
                }
                .focused($focus, equals: .play)
                .accessibilityIdentifier("\(prefix).play")
                TVHeroActionButton(symbol: "info", title: "detail.episode.showDetails") { open(movie, play: false) }
                    .focused($focus, equals: .info)
                    .accessibilityIdentifier("\(prefix).info")
            } else {
                GlassActionButton(title: "detail.moreDetails", systemImage: "info.circle", isProminent: true,
                                  usesNeutralFill: true, artworkGlass: .play) {
                    open(movie, play: false)
                }
                .focused($focus, equals: .info)
                .accessibilityIdentifier("\(prefix).info")
            }
            watchlist(movie).focused($focus, equals: .watchlist)
            if isBanner && pages.items.count > 1 {
                TVHeroActionButton(symbol: "chevron.forward", title: "home.hero.next") { advance() }
                    .focused($focus, equals: .next)
                    .accessibilityIdentifier("\(prefix).next")
            }
            if showsTrailer, let audio = trailer?.audio {
                TVHeroActionButton(symbol: audio.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                                   title: audio.isMuted ? "home.hero.unmute" : "home.hero.mute") {
                    audio.setMuted(!audio.isMuted)
                }
                .focused($focus, equals: .sound)
                .accessibilityIdentifier("\(prefix).sound")
            }
        }
    }
}
#endif

struct MobileRankedPosterShelf<Cards: View>: View {
    let title: Text
    let subtitle: LocalizedStringKey?
    let isShown: Bool
    let onOpenSection: () -> Void
    @ViewBuilder let cards: (CGFloat, Bool) -> Cards

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading

    var body: some View {
        let metrics = LayoutMetrics.current(sizeClass)
        VStack(alignment: .leading, spacing: 12) {
            MediaRowHeading(title: title, subtitle: subtitle, action: onOpenSection)
                .padding(.leading, metrics.rowLeading(shellPaysLeading: shellPaysLeading))
                .padding(.trailing, metrics.rowInset)
            MobileRankedPosterRow(isShown: isShown, cards: cards)
        }
    }
}

struct MobileRankedPosterRow<Cards: View>: View {
    let isShown: Bool
    @ViewBuilder let cards: (CGFloat, Bool) -> Cards

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var isInViewport = false

    var body: some View {
        let metrics = LayoutMetrics.current(sizeClass)
        let width = metrics.posterSize.width * 1.44
        let animated = isShown && isInViewport && scenePhase == .active && !reduceMotion

        #if os(tvOS)
        RowScrollView(leading: metrics.rowLeading(shellPaysLeading: shellPaysLeading), trailing: metrics.rowInset,
                      vertical: metrics.rowVerticalPadding) {
            LazyHStack(spacing: metrics.itemSpacing) {
                cards(width, animated)
            }
        }
        .focusSection()
        .onScrollVisibilityChange(threshold: 0.1) { isInViewport = $0 }
        #else
        ScrollView(.horizontal) {
            LazyHStack(spacing: 12) {
                cards(width, animated)
            }
            .padding(.horizontal, metrics.rowInset)
        }
        .scrollIndicators(.hidden)
        .scrollClipDisabled()
        .onScrollVisibilityChange(threshold: 0.1) { isInViewport = $0 }
        #endif
    }
}

struct MobileRankedPosterCard<Artwork: View>: View {
    let rank: Int
    let title: String
    let width: CGFloat
    let animated: Bool
    var opensMenuOnHold = false
    let onSelect: () -> Void
    @ViewBuilder let artwork: () -> Artwork

    var body: some View {
        #if os(tvOS)
        FocusableCard(opensMenuOnHold: opensMenuOnHold, action: onSelect, exposesButtonSemantics: true) { isFocused in
            MobileRankedPosterArtwork(rank: rank, width: width, animated: animated) {
                artwork()
                    .focusStroke(cornerRadius: MediaCardPresentation.artworkOnly.cornerRadius(for: .poster),
                                 isFocused: isFocused)
            }
        }
        .accessibilityLabel(Text(verbatim: "\(rank). \(title)"))
        #else
        Button(action: onSelect) {
            MobileRankedPosterArtwork(rank: rank, width: width, animated: animated, artwork: artwork)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: "\(rank). \(title)"))
        #endif
    }
}

struct MobileRankedPosterPlaceholder: View {
    let rank: Int
    let width: CGFloat

    var body: some View {
        MobileRankedPosterArtwork(rank: rank, width: width, animated: false) {
            MobileLoadingArtwork()
                .frame(width: width, height: width * 1.5)
                .clipShape(RoundedRectangle(cornerRadius: MediaCardPresentation.artworkOnly.cornerRadius(for: .poster)))
        }
        .accessibilityHidden(true)
    }
}

private struct MobileRankedPosterArtwork<Artwork: View>: View {
    let rank: Int
    let width: CGFloat
    let animated: Bool
    @ViewBuilder let artwork: () -> Artwork

    var body: some View {
        let numberWidth = width * (rank < 10 ? 0.5 : 0.71)
        ZStack(alignment: .leading) {
            RecommendationNumber(rank: rank, animated: animated)
                .frame(width: numberWidth, height: width * 1.05)
                .accessibilityHidden(true)
            artwork().padding(.leading, numberWidth - width * 0.15)
        }
    }
}

private struct RecommendationNumber: View {
    let rank: Int
    let animated: Bool

    private static let paths = (1...MobileBrowse.rankedPreviewLimit).map { rank in
        Path(MobileRankedNumberStyle.outline(for: String(rank)).path)
    }

    var body: some View {
        let outline = Self.paths[rank - 1]
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !animated)) { context in
            let endpoints = MobileRankedNumberStyle.gradientEndpoints(at: animated ? context.date : nil)
            Canvas { graphics, size in
                let bounds = outline.boundingRect
                let margin: CGFloat = 4
                let scaleX = (size.width - 2 * margin) / bounds.width
                let scaleY = (size.height - 2 * margin) / bounds.height
                guard scaleX.isFinite, scaleY.isFinite, scaleX > 0, scaleY > 0 else { return }
                let transform = CGAffineTransform(
                    a: scaleX, b: 0, c: 0, d: -scaleY,
                    tx: margin - bounds.minX * scaleX, ty: margin + bounds.maxY * scaleY
                )
                graphics.stroke(outline.applying(transform), with: .linearGradient(
                    MobileRankedNumberStyle.gradient,
                    startPoint: CGPoint(x: size.width * endpoints.start.x, y: size.height * endpoints.start.y),
                    endPoint: CGPoint(x: size.width * endpoints.end.x, y: size.height * endpoints.end.y)
                ), style: StrokeStyle(lineWidth: MobileRankedNumberStyle.lineWidth, lineCap: .round, lineJoin: .round))
            }
        }
    }
}

enum MobileRankedNumberStyle {
    typealias GradientEndpoints = (start: CGPoint, end: CGPoint)

    static let colors = [HomeAssistantPalette.pink, HomeAssistantPalette.violet,
                         HomeAssistantPalette.blue, HomeAssistantPalette.pink]
    static let gradient = Gradient(colors: colors)
    static let lineWidth: CGFloat = 3

    private static let fontSize: CGFloat = 100
    private static let font = CTFontCreateWithName(
        UIFont.systemFont(ofSize: fontSize, weight: .black).fontName as CFString, fontSize, nil
    )

    static func outline(for text: String, using baseFont: CTFont? = nil) -> (path: CGPath, capHeight: CGFloat) {
        let characters = Array(text.utf16)
        let font = CTFontCreateForString(baseFont ?? Self.font, text as CFString, CFRange(location: 0, length: characters.count))
        var glyphs = Array(repeating: CGGlyph(), count: characters.count)
        CTFontGetGlyphsForCharacters(font, characters, &glyphs, glyphs.count)

        let outline = CGMutablePath()
        var x: CGFloat = 0
        for var glyph in glyphs {
            if let path = CTFontCreatePathForGlyph(font, glyph, nil) {
                outline.addPath(path, transform: CGAffineTransform(translationX: x, y: 0))
            }
            var advance = CGSize.zero
            CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, &advance, 1)
            x += advance.width
        }
        return (outline, CTFontGetCapHeight(font))
    }

    static func gradientEndpoints(at date: Date?) -> GradientEndpoints {
        let phase = (date?.timeIntervalSinceReferenceDate ?? 0) * 0.55
        let x = 0.6 * cos(phase)
        let y = 0.6 * sin(phase)
        return (CGPoint(x: 0.5 + x, y: 0.5 + y), CGPoint(x: 0.5 - x, y: 0.5 - y))
    }
}

struct MobileHomeEmptyRow: View {
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey? = nil
    let message: LocalizedStringKey?
    var onOpenSection: (() -> Void)? = nil
    var verbatimTitle: String? = nil
    var noticeAction: MobileHomeNotice.Action? = nil

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading

    var body: some View {
        let metrics = LayoutMetrics.current(sizeClass)
        VStack(alignment: .leading, spacing: 10) {
            MediaRowHeading(title: verbatimTitle.map { Text(verbatim: $0) } ?? Text(title),
                            subtitle: subtitle, action: onOpenSection)
            if let message {
                MobileHomeNotice(message: message, action: noticeAction)
            }
        }
        .padding(.leading, metrics.rowLeading(shellPaysLeading: shellPaysLeading))
        .padding(.trailing, metrics.rowInset)
        .focusSectionCompat()
    }
}

struct MobileHomeNotice: View {
    struct Action {
        let title: LocalizedStringKey
        let perform: () -> Void
    }

    let message: LocalizedStringKey
    let action: Action?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let action {
                #if os(tvOS)
                Button(action.title, action: action.perform)
                    .buttonStyle(.glass)
                    .tint(.primary)
                    .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: false)
                #else
                Button(action: action.perform) {
                    Text(action.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .frame(minHeight: 34)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(.white)
                .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: false)
                #endif
            }
        }
        .padding(14)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
    }
}

/// Keep the request subscription alive even when there is no shelf to mount.
@MainActor @Observable
final class MobileHomeRequests {
    var revision = 0
    private var batch: Batch?

    struct Refresh: Equatable {
        let account: WatchlistRequestAccount?
        let revision: Int
        let active: Bool
    }

    private struct Batch {
        let account: WatchlistRequestAccount
        let revision: Int
        let state: LoadState
    }

    private enum LoadState {
        case loading([SeerrMedia?])
        case loaded([SeerrMedia], at: Date)
        case failed
    }

    enum Content {
        case posters([SeerrMedia?])
        case connect
        case unavailable
    }

    func waitingForResults(for account: WatchlistRequestAccount?) -> Bool {
        guard let account else { return false }
        return batch?.account != account
    }

    func content(for account: WatchlistRequestAccount?, restoring: Bool, connected: Bool) -> Content? {
        guard let account else {
            if restoring { return nil }
            return connected ? .unavailable : .connect
        }
        guard let batch, batch.account == account else { return nil }
        switch batch.state {
        case .loading(let slots): return .posters(slots)
        case .loaded(let items, _): return items.isEmpty ? nil : .posters(items.map(Optional.some))
        case .failed: return .unavailable
        }
    }

    func load(_ refresh: Refresh, using dependencies: DependencyContainer) async {
        guard refresh.active, let account = refresh.account else { return }
        let isCurrent = {
            !Task.isCancelled && dependencies.watchlistRequestAccount == account && self.revision == refresh.revision
        }
        guard isCurrent() else { return }
        let keepsPosters: Bool
        if let batch, batch.account == account, case .loaded(let items, let loadedAt) = batch.state {
            if batch.revision == refresh.revision,
               Date.now.timeIntervalSince(loadedAt) < HomeViewModel.refreshStaleSeconds { return }
            keepsPosters = !items.isEmpty
        } else {
            keepsPosters = false
        }
        if !keepsPosters { batch = nil }

        let result = try? await dependencies.seerrRequestService.myRequests(
            userID: account.userID, take: 50, skip: 0, sort: .added
        )
        guard isCurrent() else { return }
        guard let result else {
            if !keepsPosters { batch = Batch(account: account, revision: refresh.revision, state: .failed) }
            return
        }

        let requests = WatchlistRequest.titles(in: result.results, userID: account.userID)
        let preview = requests.prefix(MobileBrowse.posterPreviewLimit)
        var slots = Array<SeerrMedia?>(repeating: nil, count: preview.count)
        let service = dependencies.seerrMediaService
        await withTaskGroup(of: (Int, SeerrMedia?).self) { group in
            for (index, request) in preview.enumerated() {
                group.addTask {
                    (index, try? await service.details(forRequest: request.media))
                }
            }
            for await (index, item) in group {
                guard isCurrent() else {
                    group.cancelAll()
                    break
                }
                guard let item else { continue }
                slots[index] = item
                if !keepsPosters {
                    batch = Batch(account: account, revision: refresh.revision, state: .loading(slots))
                }
            }
        }
        guard isCurrent() else { return }
        let items = slots.compactMap { $0 }
        if !requests.isEmpty && items.isEmpty {
            if !keepsPosters { batch = Batch(account: account, revision: refresh.revision, state: .failed) }
            return
        }
        dependencies.recordWatchlistRequests(Array(preview), details: items, for: account)
        batch = Batch(account: account, revision: refresh.revision, state: .loaded(items, at: .now))
    }
}

struct MobileHomeRequestsRow: View {
    let content: MobileHomeRequests.Content
    let onOpenSection: () -> Void
    let onSelect: (SeerrMedia) -> Void
    let onConnectSeerr: (() -> Void)?

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading

    var body: some View {
        let section = MobileHomeSection.requests
        switch content {
        case .posters(let slots):
            posterShelf(section, slots: slots)
        case .connect:
            MobileHomeEmptyRow(title: section.title, subtitle: section.subtitle,
                               message: "home.mobile.requests.connect", onOpenSection: onOpenSection,
                               noticeAction: onConnectSeerr.map { .init(title: "settings.seerr.connect", perform: $0) })
        case .unavailable:
            MobileHomeEmptyRow(title: section.title, subtitle: section.subtitle,
                               message: "catalog.mobile.requests.unavailable", onOpenSection: onOpenSection)
        }
    }

    private func posterShelf(_ section: MobileHomeSection, slots: [SeerrMedia?]) -> some View {
        let metrics = LayoutMetrics.current(sizeClass)
        let leading = metrics.rowLeading(shellPaysLeading: shellPaysLeading)
        let width = metrics.posterSize.width
        return VStack(alignment: .leading, spacing: 9) {
            MediaRowHeading(title: Text(section.title), subtitle: section.subtitle, action: onOpenSection)
                .padding(.leading, leading)
                .padding(.trailing, metrics.rowInset)

            RowScrollView(leading: leading, trailing: metrics.rowInset, vertical: shelfVerticalPadding) {
                LazyHStack(spacing: metrics.itemSpacing) {
                    ForEach(slots.indices, id: \.self) { index in
                        let media = slots[index]
                        Group {
                            if let media {
                                FocusableCard(action: { onSelect(media) }, exposesButtonSemantics: true) { isFocused in
                                    SeerrMediaCard(media: media, isFocused: isFocused,
                                                   presentation: .artworkOnly, artworkWidth: width)
                                }
                                .transition(.opacity)
                            } else {
                                MobileLoadingArtwork()
                                    .frame(width: width, height: width * 1.5)
                                    .clipShape(.rect(cornerRadius: MediaCardPresentation.artworkOnly.cornerRadius(for: .poster)))
                                    .transition(.opacity)
                            }
                        }
                        .mobileLoadingTransition(media == nil)
                    }
                }
            }
            .focusSectionCompat()
        }
    }

    private var shelfVerticalPadding: CGFloat {
        #if os(tvOS)
        LayoutMetrics.current(sizeClass).rowVerticalPadding
        #else
        2
        #endif
    }
}

struct MobileHomeMediaMenu: View {
    let item: JellyfinItem
    let onOpen: (JellyfinItem) -> Void

    var body: some View {
        Menu {
            MediaContextMenu(item: item, open: onOpen)
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
                #if os(tvOS)
                .tvIconButtonFace(diameter: 56)
                #else
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                #endif
        }
        #if os(tvOS)
        .menuStyle(.button)
        .tvIconButtonStyle()
        #else
        .buttonStyle(.plain)
        #endif
        .accessibilityLabel(Text("player.moreOptions"))
    }
}

#if os(iOS)
struct MobileHomeAssistant: View {
    let isShown: Bool
    let profile: ProfileKey
    let search: MobileAssistantSearch
    let loadSuggestions: MobileAssistantSearch.Loader
    let imageURL: (JellyfinItem) -> URL?
    let onSelect: (JellyfinItem) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @ScaledMetric(relativeTo: .title2) private var minimumBannerHeight: CGFloat = 216
    @ScaledMetric(relativeTo: .subheadline) private var reactionControlHeight: CGFloat = 58
    @State private var isVisible = false
    @State private var showsDiagnostics = false
    @State private var showsHelp = false
    @State private var showsViewingRequest = false

    private var usesTabletBanner: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    private var isCurrentProfile: Bool { search.profile == profile }
    private var isSearching: Bool { isCurrentProfile && search.searching }
    private var suggestion: JellyfinItem? { isCurrentProfile ? search.suggestion : nil }
    private var viewingRequest: AssistantViewingRequest { isCurrentProfile ? search.viewingRequest : .init() }
    private var reactionIconSize: CGSize { CGSize(width: 46, height: reactionControlHeight) }
    private var animatesInvitation: Bool { isShown && isVisible && !reduceMotion && scenePhase == .active }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MediaRowHeading(title: Text(MobileHomeSection.assistant.title), subtitle: MobileHomeSection.assistant.subtitle)
            viewingRequestButton
            recommendationCard
            if let suggestion {
                reactionButtons(for: suggestion)
            }
            if AssistantModelStore.shared.showsSearchDiagnostics {
                diagnostics
            }
        }
        .sheet(isPresented: $showsViewingRequest) {
            MobileAssistantViewingRequestSheet(current: viewingRequest) { request in
                search.submit(request, for: profile, load: loadSuggestions)
            }
        }
    }

    private var viewingRequestButton: some View {
        Button {
            showsViewingRequest = true
        } label: {
            HStack(spacing: 8) {
                Label("home.mobile.assistant.viewing.mood", systemImage: "slider.horizontal.3")
                    .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: false)
                if !viewingRequest.isEmpty {
                    if viewingRequest.moods.isEmpty {
                        Text(verbatim: viewingRequest.text)
                            .lineLimit(1)
                    } else {
                        Text(verbatim: viewingRequest.moods.map(\.localizedViewingLabel).joined(separator: " · "))
                            .lineLimit(1)
                    }
                }
            }
        }
        .buttonStyle(.glass)
        .font(.subheadline)
        .foregroundStyle(.primary)
        .accessibilityIdentifier("home.assistant.viewingRequest")
    }

    private var recommendationCard: some View {
        cardSurface
            .overlay {
                if let suggestion {
                    suggestionArtwork(suggestion)
                } else {
                    invitation
                }
            }
            .background {
                HomeAssistantArtwork(animates: suggestion == nil && animatesInvitation)
            }
            .foregroundStyle(.white)
            .clipShape(.rect(cornerRadius: 22))
            .frame(maxWidth: .infinity)
            .onScrollVisibilityChange(threshold: 0.2) { isVisible = $0 }
    }

    private var diagnostics: some View {
        let reset: (() -> Void)? = isCurrentProfile && search.canReset && !search.searching
            ? { search.reset(for: profile, load: loadSuggestions) } : nil
        return MobileAssistantDiagnostics(
            batch: isCurrentProfile ? search.result : nil, isExpanded: $showsDiagnostics, resetFeedback: reset,
            metrics: isCurrentProfile ? search.metrics : nil, searching: isCurrentProfile && search.searching,
            selectedModel: AssistantModelStore.shared.effectiveModel
        )
    }

    @ViewBuilder
    private var cardSurface: some View {
        if usesTabletBanner {
            Color.clear
                .containerRelativeFrame(.vertical) { height, _ in max(height * 0.25, minimumBannerHeight) }
                .frame(maxWidth: .infinity)
        } else {
            Color.clear
                .aspectRatio(2.0 / 3.0, contentMode: .fit)
                .frame(maxWidth: 420)
        }
    }

    private var invitation: some View {
        HomeAssistantInvitation(isSearching: isSearching, animates: animatesInvitation && !search.paused,
                                spacing: usesTabletBanner ? 10 : 15) {
            if isCurrentProfile, let message = search.invitationMessageKey {
                Text(LocalizedStringKey(message))
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.82))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 260)
            }
            if !isSearching {
                let canReset = isCurrentProfile && search.messageKey == "home.mobile.assistant.feedback.empty"
                Button {
                    if canReset {
                        search.reset(for: profile, load: loadSuggestions)
                    } else {
                        search.start(for: profile, load: loadSuggestions)
                    }
                } label: {
                    HomeAssistantFindLabel(title: canReset ? "home.mobile.assistant.feedback.reset" : "home.mobile.assistant.action")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("home.assistant.find")
            }
        }
    }

    private func suggestionArtwork(_ item: JellyfinItem) -> some View {
        GeometryReader { geometry in
            let size = geometry.size
            Button { onSelect(item) } label: {
                if usesTabletBanner {
                    HomeAssistantWideSuggestion(item: item, imageURL: imageURL(item), profile: profile, size: size)
                } else {
                    MediaCard(item: item, imageURL: imageURL(item), presentation: .imageOnly, artworkSize: size)
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("home.assistant.suggestion")
        }
    }

    private func reactionButtons(for item: JellyfinItem) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    reactionButton(.like, for: item)
                    reactionButton(.dislike, for: item)
                    HStack(spacing: 6) { assistantActions(for: item) }
                }
            } else {
                HStack(alignment: .center, spacing: 4) {
                    reactionButton(.like, for: item)
                    reactionButton(.dislike, for: item)
                    assistantActions(for: item)
                }
            }
        }
        .buttonStyle(CapsuleGlassButtonStyle())
        .font(.subheadline)
        .foregroundStyle(.primary)
    }

    private func reactionButton(_ reaction: AssistantReaction, for item: JellyfinItem) -> some View {
        let isLike = reaction == .like
        return Button {
            search.react(reaction, to: item, for: profile, load: loadSuggestions)
        } label: {
            HomeAssistantReactionLabel(isLike: isLike, height: reactionControlHeight)
        }
        .accessibilityIdentifier(isLike ? "home.assistant.like" : "home.assistant.dislike")
    }

    @ViewBuilder
    private func assistantActions(for item: JellyfinItem) -> some View {
        Button { showsHelp = true } label: {
            assistantActionIcon("info")
        }
        .accessibilityLabel(Text("home.mobile.assistant.help.title"))
        .accessibilityIdentifier("home.assistant.help")
        .popover(isPresented: $showsHelp) {
            MobileAssistantHelp()
                .frame(idealWidth: 360, idealHeight: 380)
                .presentationCompactAdaptation(.sheet)
                .presentationDetents([.medium, .large])
        }

        TitleWatchlistButton(item: item, profile: profile, compactIconSize: reactionIconSize)

        Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) { search.closeCard() }
        } label: {
            assistantActionIcon("xmark")
        }
        .accessibilityLabel(Text("common.close"))
        .accessibilityIdentifier("home.assistant.close")
    }

    private func assistantActionIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.footnote.weight(.semibold))
            .frame(width: reactionIconSize.width, height: reactionIconSize.height)
    }
}

#endif

extension AssistantMovieMood {
    var localizedViewingLabel: String {
        switch self {
        case .funny: String(localized: "home.mobile.assistant.viewing.funny")
        case .cozy: String(localized: "home.mobile.assistant.viewing.cozy")
        case .uplifting: String(localized: "home.mobile.assistant.viewing.uplifting")
        case .romantic: String(localized: "home.mobile.assistant.viewing.romantic")
        case .exciting: String(localized: "home.mobile.assistant.viewing.exciting")
        case .tense: String(localized: "home.mobile.assistant.viewing.tense")
        case .sad: String(localized: "home.mobile.assistant.viewing.sad")
        case .dark: String(localized: "home.mobile.assistant.viewing.dark")
        default: rawValue
        }
    }
}

#if os(iOS)
struct MobileAssistantViewingRequestSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var moods: Set<AssistantMovieMood>
    @State private var details: String
    let submit: (AssistantViewingRequest) -> Void

    init(current: AssistantViewingRequest, submit: @escaping (AssistantViewingRequest) -> Void) {
        _moods = State(initialValue: Set(current.moods))
        _details = State(initialValue: current.text)
        self.submit = submit
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("home.mobile.assistant.viewing.limit")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                            ForEach(AssistantMovieMood.choices, id: \.self) { mood in
                                moodButton(mood)
                            }
                        }
                    }
                    TextField("home.mobile.assistant.viewing.details", text: $details,
                              prompt: Text("home.mobile.assistant.viewing.example"), axis: .vertical)
                        .lineLimit(3...5)
                        .padding(14)
                        .background(.secondary.opacity(0.12), in: .rect(cornerRadius: 16))
                        .accessibilityIdentifier("home.assistant.viewingDetails")
                        .onChange(of: details) { _, value in
                            if value.count > AssistantViewingRequest.textLimit {
                                details = String(value.prefix(AssistantViewingRequest.textLimit))
                            }
                        }
                    Text("home.mobile.assistant.viewing.serverNotice")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !moods.isEmpty || !details.isEmpty {
                        Button("home.mobile.assistant.viewing.clear") {
                            moods.removeAll()
                            details = ""
                        }
                    }
                }
                .padding(20)
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom) {
                Button {
                    submit(AssistantViewingRequest(moods: moods, text: details))
                    dismiss()
                } label: {
                    Text("home.mobile.assistant.viewing.submit")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.glass)
                .foregroundStyle(.primary)
                .padding(.horizontal, 20)
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
                .padding(.bottom, 12)
                .accessibilityIdentifier("home.assistant.viewingSubmit")
            }
            .navigationTitle("home.mobile.assistant.viewing.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.cancel") { dismiss() }
                        .foregroundStyle(.primary)
                }
            }
        }
        .tint(.primary)
        .presentationDetents([.large])
    }

    private var columns: [GridItem] {
        if dynamicTypeSize.isAccessibilitySize { return [GridItem(.flexible())] }
        return [GridItem(.adaptive(minimum: 160), spacing: 8)]
    }

    private func moodButton(_ mood: AssistantMovieMood) -> some View {
        let selected = moods.contains(mood)
        return Button {
            if selected {
                moods.remove(mood)
            } else if moods.count < AssistantViewingRequest.moodLimit {
                moods.insert(mood)
            }
        } label: {
            HStack(spacing: 5) {
                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
                Text(verbatim: mood.localizedViewingLabel)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.glass)
        .font(.subheadline)
        .foregroundStyle(.primary)
        .disabled(!selected && moods.count >= AssistantViewingRequest.moodLimit)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("home.assistant.mood.\(mood.rawValue)")
    }
}

struct MobileAssistantHelp: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("home.mobile.assistant.help.title")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 8)
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.footnote.weight(.semibold))
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel(Text("common.close"))
                }
                AssistantHelpContent()
            }
            .font(.subheadline)
            .foregroundStyle(.primary)
            .padding(20)
        }
        .accessibilityIdentifier("home.assistant.help.details")
    }
}
#endif

struct AssistantHelpContent: View {
    var body: some View {
        Text("home.mobile.assistant.help.overview")
            .foregroundStyle(.secondary)
        explanation("home.mobile.assistant.viewing.mood", icon: "slider.horizontal.3", text: "home.mobile.assistant.viewing.help")
        explanation("home.mobile.assistant.similar", icon: "hand.thumbsup", text: "home.mobile.assistant.help.similar")
        explanation("home.mobile.assistant.dislike", icon: "hand.thumbsdown", text: "home.mobile.assistant.help.dislike")
        explanation("watchlist.title", icon: "bookmark", text: "home.mobile.assistant.help.watchlist")
        explanation("common.close", icon: "xmark", text: "home.mobile.assistant.help.close")
    }

    private func explanation(_ title: LocalizedStringKey, icon: String, text: LocalizedStringKey) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.semibold)
                Text(text).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: icon)
        }
        .accessibilityElement(children: .combine)
    }
}

struct MobileAssistantDiagnostics: View {
    let batch: MobileMovieRecommendations.Batch?
    @Binding var isExpanded: Bool
    var resetFeedback: (() -> Void)?
    var metrics: AssistantRunMetrics?
    var searching = false
    var selectedModel: AssistantModel?

    var body: some View {
        #if os(iOS)
        DisclosureGroup(isExpanded: $isExpanded) {
            liveDetails
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text("home.mobile.assistant.diagnostics.title")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                source.font(.footnote).foregroundStyle(.secondary)
            }
        }
        .tint(.primary)
        .padding(12)
        .background(.secondary.opacity(0.10), in: .rect(cornerRadius: 16))
        .accessibilityIdentifier("home.assistant.diagnostics")
        #else
        VStack(alignment: .leading, spacing: 16) {
            source.font(.headline)
            liveDetails
        }
        #endif
    }

    @ViewBuilder private var liveDetails: some View {
        if searching {
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                details(metrics?.snapshot)
            }
        } else {
            details(metrics?.snapshot)
        }
    }

    private var source: Text {
        if searching { return Text("home.mobile.assistant.loading") }
        guard let batch else { return Text("home.mobile.assistant.diagnostics.idle") }
        if let model = batch.modelUsed(forCardAt: 0) {
            return Text("home.mobile.assistant.diagnostics.ai \(model.name)")
        }
        return batch.items.isEmpty ? Text("home.mobile.assistant.diagnostics.none")
            : Text("home.mobile.assistant.diagnostics.metadata")
    }

    private func details(_ data: AssistantRunMetrics.Snapshot?) -> some View {
        let usesHarrier = batch?.usedHarrier ?? ((data?.vectors ?? 0) > 0)
        #if os(tvOS)
        return TVSettingsGroup {
            Group(subviews: diagnosticValues(data, usesHarrier: usesHarrier)) { rows in
                ForEach(rows) { row in
                    TVAssistantDiagnosticRow { row }
                }
            }
            if let resetFeedback {
                Button(action: resetFeedback) {
                    Text("home.mobile.assistant.feedback.reset")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SettingsTileButtonStyle())
            }
        }
        #else
        return VStack(alignment: .leading, spacing: 8) {
            diagnosticValues(data, usesHarrier: usesHarrier)
            if let resetFeedback {
                Button("home.mobile.assistant.feedback.reset", action: resetFeedback)
                    .foregroundStyle(.primary)
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .padding(.top, 6)
        #endif
    }

    @ViewBuilder private func diagnosticValues(_ data: AssistantRunMetrics.Snapshot?, usesHarrier: Bool) -> some View {
        LabeledContent("home.mobile.assistant.diagnostics.model") {
            Text(verbatim: batch?.model.provider.name ?? selectedModel?.asset.name ?? MobileMovieRecommendations.AppleReadiness.current.fallbackProvider.name)
                .multilineTextAlignment(.trailing)
        }
        if let search = batch?.textSearch {
            LabeledContent("home.mobile.assistant.diagnostics.textSearch") {
                Text(search == .semantic ? "home.mobile.assistant.diagnostics.semantic" : "home.mobile.assistant.diagnostics.local")
                    .multilineTextAlignment(.trailing)
            }
        }
        if let data, let backend = data.rankingBackend {
            LabeledContent("home.mobile.assistant.diagnostics.engine", value: backend)
        }
        if usesHarrier {
            LabeledContent("home.mobile.assistant.diagnostics.candidateSource") {
                Text("settings.assistant.index.server")
            }
        } else if batch != nil {
            LabeledContent("home.mobile.assistant.diagnostics.candidateSource") {
                Text("settings.assistant.index.jellyfin")
            }
        }
        if let data {
            if let fromCache = data.catalogueFromCache {
                LabeledContent("home.mobile.assistant.diagnostics.catalogueSource") {
                    Text(fromCache ? "home.mobile.assistant.diagnostics.catalogueCache" : "home.mobile.assistant.diagnostics.catalogueServer")
                }
            }
            count("home.mobile.assistant.diagnostics.libraryMovies", data.movies)
            if data.movies > 0 {
                count("home.mobile.assistant.diagnostics.vectors", data.vectors)
            }
        }
        if let batch {
            if batch.importedMoodCount > 0 {
                count("home.mobile.assistant.diagnostics.knownMoods", batch.importedMoodCount)
            }
            count("home.mobile.assistant.diagnostics.candidates", batch.candidateCount)
            count("home.mobile.assistant.diagnostics.jellyfin", batch.jellyfinCandidateCount)
            count("home.mobile.assistant.diagnostics.picks", batch.model.selection == nil ? 0 : 1)
        }
        if batch != nil || data != nil {
            count("home.mobile.assistant.diagnostics.modelCandidates",
                  data?.candidates ?? batch?.model.input?.candidates ?? 0)
        }
        if let input = batch?.model.input {
            count("home.mobile.assistant.diagnostics.history", input.history)
            Text("home.mobile.assistant.diagnostics.signals \(input.watched) \(input.favorites) \(input.rated) \(input.reactions)")
        }
        if let batch, case .fallback(let reason) = batch.model.outcome, reason != .metadataOnly {
            Text(explanation(for: reason))
        }
        if let data {
            measurements(data)
        } else if let batch {
            LabeledContent("home.mobile.assistant.diagnostics.elapsed", value: batch.elapsedMilliseconds.formatted())
        }
    }

    @ViewBuilder
    private func measurements(_ data: AssistantRunMetrics.Snapshot) -> some View {
        if searching, let stage = data.stage {
            LabeledContent("home.mobile.assistant.diagnostics.currentStage") { Text(stageKey(stage)) }
        }
        if data.passes > 0 {
            count("home.mobile.assistant.diagnostics.passes", data.passes)
            count("home.mobile.assistant.diagnostics.passCandidates", data.passCandidates)
            count("home.mobile.assistant.diagnostics.candidateEntries", data.candidateEntries)
        }
        if data.inputTokens > 0 { count("home.mobile.assistant.diagnostics.promptTokens", data.inputTokens) }
        if data.reusedProfileTokens > 0 {
            count("home.mobile.assistant.diagnostics.cachedProfileTokens", data.reusedProfileTokens)
            count("home.mobile.assistant.diagnostics.newInputTokens", data.inputTokens - data.reusedProfileTokens)
        }
        if data.profileCacheBytes > 0 {
            LabeledContent("home.mobile.assistant.diagnostics.profileCacheSize",
                           value: data.profileCacheBytes.formatted(.byteCount(style: .file)))
        }
        if data.outputTokens > 0 { count("home.mobile.assistant.diagnostics.outputTokens", data.outputTokens) }
        if data.contextTokens > 0 { count("home.mobile.assistant.diagnostics.contextTokens", data.contextTokens) }
        if data.modelBytes > 0 {
            LabeledContent("home.mobile.assistant.diagnostics.weights", value: data.modelBytes.formatted(.byteCount(style: .file)))
        }
        if let memory = data.peakBytes {
            LabeledContent("home.mobile.assistant.diagnostics.memory", value: memory.formatted(.byteCount(style: .memory)))
            if let baseline = data.baselineBytes {
                LabeledContent("home.mobile.assistant.diagnostics.memoryDelta",
                               value: (memory - min(memory, baseline)).formatted(.byteCount(style: .memory)))
            }
        }
        if let cpu = data.cpuPercent {
            LabeledContent("home.mobile.assistant.diagnostics.cpu", value: (cpu / 100).formatted(.percent.precision(.fractionLength(0))))
        }
        if data.peakBytes != nil {
            LabeledContent("home.mobile.assistant.diagnostics.thermal") {
                Text(LocalizedStringKey("home.mobile.assistant.diagnostics.thermal." + String(data.thermalState)))
            }
        }
        LabeledContent("home.mobile.assistant.diagnostics.total",
                       value: data.elapsed.formatted(.number.precision(.fractionLength(1))))
        ForEach(AssistantRunMetrics.Stage.allCases, id: \.rawValue) { stage in
            if let ms = data.milliseconds[stage] {
                LabeledContent(stageKey(stage), value: (ms / 1_000).formatted(.number.precision(.fractionLength(2))))
            }
        }
    }

    private func stageKey(_ stage: AssistantRunMetrics.Stage) -> LocalizedStringKey {
        LocalizedStringKey("home.mobile.assistant.diagnostics.stage." + stage.rawValue)
    }

    private func count(_ title: LocalizedStringKey, _ count: Int) -> some View {
        LabeledContent(title) { Text(count.formatted()) }
    }

    private func explanation(for reason: MobileMovieRecommendations.Fallback) -> LocalizedStringKey {
        switch reason {
        case .fewCandidates: "home.mobile.assistant.diagnostics.fewCandidates"
        case .noSignals: "home.mobile.assistant.diagnostics.noSignals"
        case .appleUnavailable: "home.mobile.assistant.diagnostics.appleUnavailable"
        case .metadataOnly: "home.mobile.assistant.diagnostics.metadata"
        case .missingWeights: "home.mobile.assistant.diagnostics.missingWeights"
        case .lowMemory: "home.mobile.assistant.diagnostics.lowMemory"
        case .noChoice: "home.mobile.assistant.diagnostics.noChoice"
        case .engineError: "home.mobile.assistant.diagnostics.engineError"
        case .timedOut: "home.mobile.assistant.diagnostics.timedOut"
        }
    }
}

struct MobileHomeMediaPage: View {
    let section: MobileHomeSection
    let emptyMessage: LocalizedStringKey
    let items: [JellyfinItem]
    let cardStyle: MediaCardStyle
    let imageURL: (JellyfinItem) -> URL?
    var fallbackURL: ((JellyfinItem) -> URL?)? = nil
    var showsSeriesArtwork = false
    var loadItems: (() async -> [JellyfinItem]?)? = nil
    var verbatimTitle: String? = nil
    #if os(tvOS)
    var recommendationAccess: ((JellyfinItem) -> Bool)? = nil
    #endif

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var expandedItems: [JellyfinItem]?
    @State private var favoriteRemovals = FavoriteRemovals()
    @State private var finishedLoading = false
    @State private var selectedItem: JellyfinItem?
    @State private var playItem: JellyfinItem?
    #if os(iOS)
    @State private var resumeLaunch: HomeResumeLaunch?
    #endif
    @State private var playFromBeginning = false
    @State private var query = ""

    #if os(tvOS)
    @Environment(\.dismiss) private var dismiss

    private struct TelevisionDestination: Identifiable {
        let item: JellyfinItem
        var autoPlay = false
        var fromBeginning = false

        var id: String { item.originKey }
    }

    private var televisionDestination: Binding<TelevisionDestination?> {
        Binding {
            if let playItem {
                return TelevisionDestination(item: playItem, autoPlay: true, fromBeginning: playFromBeginning)
            }
            return selectedItem.map { TelevisionDestination(item: $0) }
        } set: { destination in
            guard destination == nil else { return }
            selectedItem = nil
            playItem = nil
        }
    }
    #endif

    private var displayTitle: Text { verbatimTitle.map { Text(verbatim: $0) } ?? Text(section.title) }

    private var showsFavorites: Bool {
        section == .row(.favorites) || section == .row(.favoriteEpisodes)
    }

    var body: some View {
        let allItems = expandedItems ?? items
        let shownItems = showsFavorites && !favoriteRemovals.isEmpty
            ? allItems.filter { !favoriteRemovals.contains($0, defaultServer: appState.activeServer?.id) }
            : allItems
        let isLoading = allItems.isEmpty && loadItems != nil && !finishedLoading
        let showsMediaList = section == .row(.continueWatching) || section == .recentlyWatched
        #if os(iOS)
        let playSource: PlayMediaItemAction.Source = section == .row(.continueWatching) ? .resumeList : .page
        #else
        let playSource: PlayMediaItemAction.Source = .page
        #endif
        Group {
            if isLoading {
                if showsMediaList {
                    MobileBrowsePage(title: displayTitle) {
                        MobileLoadingRows().padding(.horizontal, LayoutMetrics.current(sizeClass).rowInset)
                    }
                } else {
                    MobileHomeArtworkGrid(title: displayTitle, style: cardStyle, isLoading: true) { _ in
                        EmptyView()
                    }
                }
            } else if shownItems.isEmpty {
                MobileBrowsePage(title: displayTitle) {
                    ContentUnavailableView {
                        Label { displayTitle } icon: { Image(systemName: "film.stack") }
                    } description: {
                        Text(emptyMessage)
                    }
                }
            } else if showsMediaList {
                mediaList(shownItems)
            } else {
                artworkGrid(shownItems)
            }
        }
        .mobileLoadingTransition(isLoading)
        .onReceive(NotificationCenter.default.publisher(for: .favoritePreviewDidChange)) { note in
            guard showsFavorites, let change = note.object as? FavoriteChange else { return }
            favoriteRemovals.apply(change, sessions: dependencies.sessionRegistry)
        }
        .environment(\.playMediaItem, PlayMediaItemAction(source: playSource) { item, fromBeginning in
            #if os(iOS)
            if playSource == .resumeList, HomeResumeLaunch.canStart(item) {
                guard let target = (expandedItems ?? items).first(where: { $0.originKey == item.originKey }) else { return }
                resumeLaunch = HomeResumeLaunch(target, fromBeginning: fromBeginning,
                                               appState: appState, dependencies: dependencies)
                return
            }
            #endif
            playFromBeginning = fromBeginning
            playItem = item
        })
        #if os(tvOS)
        .onExitCommandIfEnabled(televisionDestination.wrappedValue == nil) { dismiss() }
        .detailCover(item: televisionDestination) { destination in
            if !destination.autoPlay, let recommendationAccess {
                TVRecommendedMoviesPage(items: shownItems, selected: destination.item,
                                        canOpen: recommendationAccess)
            } else {
                DetailRouterView(item: destination.item, autoPlay: destination.autoPlay,
                                 autoPlayFromBeginning: destination.fromBeginning)
            }
        }
        #else
        .homeResumePlayer(resumeLaunch)
        .detailCover(item: $selectedItem) { DetailRouterView(item: $0) }
        .detailCover(item: $playItem) { item in
            HomePlaybackDestination {
                DetailRouterView(item: item, autoPlay: true, autoPlayFromBeginning: playFromBeginning)
            }
        }
        #endif
        .task {
            guard let loadItems else { return }
            let updated = await loadItems()
            guard !Task.isCancelled else { return }
            if let updated { expandedItems = updated }
            finishedLoading = true
        }
    }

    private func mediaList(_ items: [JellyfinItem]) -> some View {
        let showsSearch = section == .recentlyWatched
        let search = showsSearch ? query.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let filtered = matchingItems(items, search: search)
        return MobileBrowsePage(title: displayTitle, search: showsSearch ? $query : nil) {
            if filtered.isEmpty {
                ContentUnavailableView.search(text: search)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(filtered, id: \.originKey) { item in
                        MobileBrowseMediaRow(item: item, imageURL: imageURL(item), fallbackURL: fallbackURL?(item),
                                             showsSeriesArtwork: showsSeriesArtwork, showsResumeDetails: !showsSearch,
                                             showsContentLogo: true,
                                             onOpen: { selectedItem = $0 })
                            #if os(iOS)
                            .contextMenu {
                                if showsSearch {
                                    MediaContextMenu(item: item, open: { selectedItem = $0 })
                                }
                            }
                            #endif
                    }
                }
                .padding(.horizontal, LayoutMetrics.current(sizeClass).rowInset)
            }
        }
    }

    private func artworkGrid(_ items: [JellyfinItem]) -> some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = matchingItems(items, search: search)
        #if os(tvOS)
        let searchField = recommendationAccess == nil ? $query : nil
        let banner = recommendationAccess.flatMap { access -> AnyView? in
            let highlights = TVBrowseHighlights.firstPage(filtered)
            guard !highlights.isEmpty else { return nil }
            return AnyView(TVRecommendedMoviesPage(items: highlights, selected: nil, canOpen: access,
                                                    covered: televisionDestination.wrappedValue != nil))
        }
        #else
        let banner: AnyView? = nil
        let searchField = $query
        #endif
        return MobileHomeArtworkGrid(title: displayTitle, style: cardStyle, search: searchField,
                                     emptyQuery: filtered.isEmpty ? search : nil, banner: banner) { size in
            ForEach(filtered, id: \.originKey) { item in
                FocusableCard(opensMenuOnHold: true, action: { selectedItem = item },
                              exposesButtonSemantics: true) { focused in
                    MediaCard(item: item, imageURL: imageURL(item), fallbackURL: fallbackURL?(item),
                              style: cardStyle, isFocused: focused, showsSeriesArtwork: showsSeriesArtwork,
                              presentation: .imageOnly, artworkSize: size)
                }
                .mediaContextMenu(for: item) { selectedItem = $0 }
            }
        }
    }

    private func matchingItems(_ items: [JellyfinItem], search: String) -> [JellyfinItem] {
        guard !search.isEmpty else { return items }
        let spoilerPolicy = dependencies.spoilerPolicy(userID: appState.activeUser?.id)
        return items.filter { spoilerPolicy.displayName(of: $0).localizedStandardContains(search) }
    }
}

struct MobileBrowseMediaRow: View {
    enum Layout { case compact, expanded }

    let item: JellyfinItem
    let imageURL: URL?
    var fallbackURL: URL? = nil
    var showsSeriesArtwork = false
    var showsResumeDetails = false
    var showsContentLogo = false
    var layout: Layout = .compact
    let onOpen: (JellyfinItem) -> Void

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        switch layout {
        case .compact: compactRow
        case .expanded: expandedRow
        }
    }

    private var compactRow: some View {
        BrowseMediaListRow(title: title, metadata: metadata, open: { onOpen(item) }) { size, focused in
            artwork(size: size, isFocused: focused)
        } options: {
            MediaContextMenu(item: item, open: onOpen)
        }
        #if os(tvOS)
        .modifier(PlayButtonStartsPlayback(item: item))
        #endif
    }

    private var expandedRow: some View {
        Button { onOpen(item) } label: {
            HStack(alignment: .top, spacing: 14) {
                artwork(size: LayoutMetrics.current(sizeClass).posterSize, style: .poster)

                VStack(alignment: .leading, spacing: 8) {
                    caption(font: .title3.weight(.semibold))
                    if let overview = item.overview?.trimmingCharacters(in: .whitespacesAndNewlines), !overview.isEmpty {
                        Text(verbatim: overview)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(5)
                            .spoilerVeil(for: item, style: .text)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func artwork(size: CGSize, style: MediaCardStyle = .landscape, isFocused: Bool = false) -> some View {
        MediaCard(item: item, imageURL: imageURL, fallbackURL: fallbackURL,
                  style: style, isFocused: isFocused, showsSeriesArtwork: showsSeriesArtwork, presentation: .imageOnly,
                  artworkSize: size, showsContentLogo: showsContentLogo)
            .accessibilityHidden(true)
    }

    private func caption(font: Font) -> some View {
        let details = metadata
        return VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: title).font(font).lineLimit(2)
            if !details.isEmpty {
                Text(verbatim: details).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var title: String {
        if item.type == .episode, let seriesName = item.seriesName, !seriesName.isEmpty { return seriesName }
        return dependencies.spoilerPolicy(userID: appState.activeUser?.id).displayName(of: item)
    }

    private var metadata: String {
        if showsResumeDetails {
            let info = HomeResumeInfo(item: item)
            return [String(localized: info.actionTitle), info.details].filter { !$0.isEmpty }
                .joined(separator: EpisodeMetadataFormatter.separator)
        }
        return [item.productionYear.map(String.init), item.runTimeTicks.map(\.ticksToDurationDisplay)]
            .compactMap { $0 }.joined(separator: EpisodeMetadataFormatter.separator)
    }
}

struct MobileHomeArtworkGrid<Content: View>: View {
    let title: Text
    let style: MediaCardStyle
    var columnCount: Int? = nil
    var search: Binding<String>? = nil
    var emptyQuery: String? = nil
    var action: MobileBrowseAction? = nil
    var searchFocus: FocusState<Bool>.Binding? = nil
    var emptyContent: AnyView? = nil
    var footer: AnyView? = nil
    var banner: AnyView? = nil
    var isLoading = false
    @ViewBuilder let content: (CGSize) -> Content

    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        GeometryReader { geometry in
            let metrics = LayoutMetrics.current(sizeClass)
            let compact = sizeClass == .compact
            #if os(tvOS)
            let spacing = metrics.gridSpacing
            #else
            let spacing: CGFloat = compact ? 14 : 18
            #endif
            let available = max(1, geometry.size.width - 2 * metrics.rowInset)
            let scale = style == .poster ? 1 : dependencies.appearancePreferences.cardScale
            let minimum = metrics.size(for: style).width * (compact ? 0.85 : 1) * scale
            let count = max(1, columnCount ?? Int((available + spacing) / (minimum + spacing)))
            let width = max(1, (available - CGFloat(count - 1) * spacing) / CGFloat(count))
            let base = metrics.size(for: style)
            let height = width * base.height / base.width
            let columns = Array(repeating: GridItem(.fixed(width), spacing: spacing), count: count)

            MobileBrowsePage(title: title, search: search, action: action, searchFocus: searchFocus) {
                #if os(tvOS)
                // The loading transition overlays its children. The rotating artwork
                // owns a separate row above the posters, even during a refresh.
                if !isLoading, let banner {
                    banner.padding(.horizontal, metrics.rowInset)
                }
                #endif
                Group {
                    if isLoading {
                        MobileLoadingGrid(style: style, columns: columns, spacing: spacing)
                            .padding(.horizontal, metrics.rowInset)
                    } else if let emptyQuery {
                        ContentUnavailableView.search(text: emptyQuery)
                    } else if let emptyContent {
                        emptyContent
                    } else {
                        LazyVGrid(columns: columns, spacing: spacing) {
                            content(CGSize(width: width, height: height))
                        }
                        .padding(.horizontal, metrics.rowInset)
                    }
                }
                .mobileLoadingTransition(isLoading)
                footer
            }
        }
    }
}

struct MobileHomeRequestsGrid: View {
    let viewModel: CatalogViewModel
    let title: Text
    var action: MobileBrowseAction? = nil
    var browsing: Binding<CatalogBrowseState>? = nil
    var searchFocus: FocusState<Bool>.Binding? = nil
    let onSelect: (SeerrRequest) -> Void
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var query = ""

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let state = browsing?.wrappedValue
        let results = state.map { CatalogRequestSearch(viewModel: viewModel, browsing: $0) }
        let requests = results?.matches ??
            viewModel.myRequests.filter { search.isEmpty || viewModel.title(for: $0)?.localizedStandardContains(search) == true }
        let field: Binding<String>? = if let browsing {
            browsing.wrappedValue.showsSearch ? browsing.searchText : nil
        } else {
            $query
        }
        let metrics = LayoutMetrics.current(sizeClass)
        let queue = dependencies.seerrQueue
        let loading = viewModel.myRequests.isEmpty && viewModel.isLoadingRequests
        let minimum = metrics.listPosterSize.width * (dynamicTypeSize.isAccessibilitySize ? 6 : 4.25)
        let columns = [GridItem(.adaptive(minimum: minimum), spacing: metrics.itemSpacing)]
        MobileBrowsePage(title: title, search: field, action: action, searchFocus: searchFocus) {
            if queue.hasContent {
                SeerrQueueBlock(viewModel: viewModel).padding(.horizontal, metrics.rowInset)
            }
            if loading {
                MobileLoadingRows().padding(.horizontal, metrics.rowInset)
            } else if requests.isEmpty {
                if let results {
                    results.emptyState
                } else if !search.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            } else {
                if queue.hasContent {
                    Text("queue.history").font(.title3.bold())
                        .accessibilityAddTraits(.isHeader)
                        .padding(.horizontal, metrics.rowInset)
                }
                LazyVGrid(columns: columns, spacing: metrics.rowVerticalPadding) {
                    ForEach(Array(requests.enumerated()), id: \.element.id) { index, request in
                        SeerrRequestRow(
                            request: request, title: viewModel.title(for: request), year: viewModel.year(for: request),
                            posterURL: viewModel.posterURL(for: request, using: dependencies.seerrImageURLs),
                            delivery: viewModel.delivery(for: request)
                        ) { onSelect(request) }
                        .onAppear {
                            if !(state?.narrowsResults ?? !search.isEmpty), index >= requests.count - 5 {
                                Task { await viewModel.loadMoreMyRequests() }
                            }
                        }
                    }
                }
                .padding(.horizontal, metrics.rowInset)
            }
            if state?.narrowsResults == true, let results { results.paginationControl }
        }
    }
}

struct MobileHomeRequestsPage: View {
    let onConnectSeerr: (() -> Void)?

    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState
    @State private var viewModel: CatalogViewModel?
    @State private var revision = 0
    #if os(tvOS)
    @State private var showsSeerrSettings = false
    #endif

    private var connectAction: (() -> Void)? {
        #if os(tvOS)
        { showsSeerrSettings = true }
        #else
        onConnectSeerr
        #endif
    }

    private var userID: Int? {
        guard SeerrSurfacePolicy.browsingEnabled(appState: appState, appearance: dependencies.appearancePreferences)
        else { return nil }
        return dependencies.myRequestsSeerrUserID
    }

    var body: some View {
        Group {
            if userID == nil && !dependencies.isRestoringSeerrForActiveProfile {
                MobileBrowsePage(title: Text("home.mobile.requests")) {
                    ContentUnavailableView {
                        Label("home.mobile.requests", systemImage: "tray")
                    } description: {
                        if appState.isSeerrConnected {
                            Text("catalog.mobile.requests.unavailable")
                        } else if connectAction == nil {
                            Text("home.mobile.requests.connect")
                        }
                    } actions: {
                        if !appState.isSeerrConnected, let connectAction {
                            MobileHomeNotice(message: "home.mobile.requests.connect",
                                             action: .init(title: "settings.seerr.connect", perform: connectAction))
                                .frame(maxWidth: 520)
                        }
                    }
                }
            } else if let viewModel, userID != nil {
                CatalogMyRequestsView(viewModel: viewModel, showsArtworkGrid: true, artworkTitle: "home.mobile.requests",
                                      opensLibraryDetail: true, usesCatalogControls: false)
            } else {
                MobileHomeArtworkGrid(title: Text("home.mobile.requests"), style: .poster,
                                      search: .constant(""), isLoading: true) { _ in
                    EmptyView()
                }
            }
        }
        #if os(tvOS)
        .navigationDestination(isPresented: $showsSeerrSettings) {
            SeerrSettingsView().themedNavigationDestination()
        }
        #endif
        .task(id: "\(appState.activeSeerrServer?.id ?? "")|\(userID ?? 0)|\(revision)") {
            guard let userID else {
                viewModel = nil
                return
            }
            let model = CatalogViewModel(
                discoverService: dependencies.seerrDiscoverService,
                requestService: dependencies.seerrRequestService,
                mediaService: dependencies.seerrMediaService
            )
            viewModel = model
            await model.loadMyRequests(userID: userID)
        }
        .onReceive(NotificationCenter.default.publisher(for: .seerrRequestsDidChange)) { _ in
            revision &+= 1
        }
    }
}

#endif
