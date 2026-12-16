import SwiftUI

func episodeLabel(_ number: Int) -> String {
    let padded = String(format: "%02lld", Int64(number))
    return String(localized: "detail.title.episode \(padded)")
}

struct SeasonMenuLabel: View {
    let name: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: name).font(.title3.weight(.semibold))
            Image(systemName: "chevron.down")
                .font(.title3.weight(.semibold))
                .imageScale(.small)
                .accessibilityHidden(true)
        }
        .foregroundStyle(.primary)
    }
}

extension View {
    /// Measure the actual horizontal scroll area, including the row's own padding and card scale.
    func reportsEpisodeOverflow(_ overflows: Binding<Bool>) -> some View {
        onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.containerSize.width > 0 && geometry.contentSize.width > geometry.containerSize.width + 0.5
        } action: { _, value in
            overflows.wrappedValue = value
        }
    }
}

struct AllEpisodesLink<Destination: View>: View {
    @ViewBuilder let destination: () -> Destination

    var body: some View {
        NavigationLink {
            destination().detailCoverPush(hidesTabBar: false)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("detail.title.episodes.all")
                Image(systemName: "chevron.forward").imageScale(.small).accessibilityHidden(true)
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
            .fixedSize(horizontal: true, vertical: false)
            .frame(minHeight: 36)
            .contentShape(Rectangle())
        }
        #if os(tvOS)
        .buttonStyle(.glass)
        #else
        .buttonStyle(.plain)
        #endif
        .accessibilityIdentifier("title-detail.all-episodes")
    }
}

struct EpisodeListPage<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        #if os(macOS)
        ScrollView { rows.padding(.vertical) }
            .navigationTitle(title)
            .themedRootBackground()
        #else
        MobileBrowsePage(title: Text(verbatim: title)) { rows }
        #endif
    }

    private var rows: some View {
        LazyVStack(spacing: 0) { content() }
            .padding(.horizontal, LayoutMetrics.current(sizeClass).rowInset)
    }
}

/// Present from the visible list. Its parent series page is off-screen while the list is pushed.
struct SeasonEpisodeList: View {
    let vm: DetailViewModel
    let versionSelection: VersionSelection

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.serverSession) private var serverSession
    @State private var details: JellyfinItem?
    @State private var playback: Playback?
    #if os(iOS)
    @State private var downloadTarget: DownloadTarget?
    #else
    @State private var ratedEpisode: JellyfinItem?
    #endif

    private struct Playback {
        let item: JellyfinItem
        let fromBeginning: Bool
        let streamFromServer: Bool
        let measurement = PlayMeasurement()
    }

    private var policy: SpoilerPolicy { dependencies.spoilerPolicy(userID: appState.activeUser?.id) }

    var body: some View {
        EpisodeListPage(title: vm.selectedSeason?.name ?? vm.item.name) {
            ForEach(vm.episodes) { episode in
                row(episode)
            }
        }
        .detailCover(item: $details) { DetailRouterView(item: $0) }
        .overlay { launcher.allowsHitTesting(false) }
        .onChange(of: appState.requestPlayerDismissal) { _, _ in playback = nil }
        .onReceive(NotificationCenter.default.publisher(for: .playbackProgressDidChange)) { note in
            guard let id = note.userInfo?[PlaybackProgressKey.itemID] as? String,
                  let ticks = note.userInfo?[PlaybackProgressKey.positionTicks] as? Int64,
                  vm.episodes.contains(where: { $0.id == id }) else { return }
            vm.applyPlaybackPosition(itemID: id, ticks: ticks)
        }
        #if os(iOS)
        .downloadRungDialog(target: $downloadTarget)
        #else
        .menuPresentation(item: $ratedEpisode) { episode in
            RatingPickerSheet(rating: vm.rating(of: episode), tintColor: dependencies.appearancePreferences.effectiveTint) { value in
                ratedEpisode = nil
                Task { await vm.setEpisodeRating(episode, rating: value) }
            }
        }
        #endif
    }

    private func row(_ episode: JellyfinItem) -> some View {
        let item = vm.resolvedForPlayback(episode)
        let number = EpisodeMetadataFormatter.seasonEpisode(season: item.parentIndexNumber, episode: item.indexNumber)
        let duration = (item.resumeRemainingTicks ?? item.runTimeTicks)?.ticksToDurationDisplay
        let metadata = [number, duration].compactMap { $0 }.filter { !$0.isEmpty }
            .joined(separator: EpisodeMetadataFormatter.separator)
        return BrowseMediaListRow(title: policy.displayName(of: item), metadata: metadata, open: { play(item) }) { size, focused in
            MediaCard(item: item, imageURL: dependencies.jellyfinImageService.episodeThumbnailURL(for: item),
                      fallbackURL: dependencies.jellyfinImageService.parentBackdropURL(for: item),
                      style: .landscape, isFocused: focused, presentation: .imageOnly, artworkSize: size,
                      showsContentLogo: true)
        } options: {
            menu(item)
        }
        #if os(tvOS)
        .onPlayPauseCommand { play(item) }
        #else
        .contextMenu { menu(item) }
        #endif
    }

    private func menu(_ item: JellyfinItem) -> some View {
        EpisodeMenu(episode: item, vm: vm) { action in
            switch action {
            case .details:
                details = item
            case .playFromBeginning:
                play(item, fromBeginning: true)
            #if os(iOS)
            case .streamFromServer:
                play(item, streamFromServer: true)
            case .download(let detailed):
                downloadTarget = .item(detailed, sourceID: versionSelection.preferredSourceID(for: detailed))
            #else
            case .rate:
                ratedEpisode = item
            #endif
            }
        }
    }

    private func play(_ item: JellyfinItem, fromBeginning: Bool = false, streamFromServer: Bool = false) {
        playback = Playback(item: item, fromBeginning: fromBeginning || vm.wasMarkedPlayedInSession(item),
                            streamFromServer: streamFromServer)
    }

    @ViewBuilder private var launcher: some View {
        let session = ServerSession.forDetail(serverSession, dependencies)
        if let userID = session.detailUserID(appState: appState) {
            PlayerLauncher(
                isPresented: Binding(get: { playback != nil }, set: { if !$0 { playback = nil } }),
                measurement: playback?.measurement,
                item: playback?.item,
                startFromBeginning: playback?.fromBeginning ?? false,
                playbackService: session.playbackService,
                itemService: session.itemService,
                userID: userID,
                preferences: dependencies.playbackPreferences,
                trackMemory: dependencies.trackSelectionMemory,
                spoilerPolicy: policy,
                cachedPlaybackInfo: vm.cachedPlaybackInfo,
                preferredMediaSourceID: versionSelection.preferredSourceID(for: playback?.item),
                localDownload: playback.flatMap { $0.streamFromServer ? nil : dependencies.downloadStore.completedItem($0.item.id) },
                downloadStore: dependencies.downloadStore
            )
        }
    }
}

struct EpisodeMenu: View {
    enum Action {
        case details
        case playFromBeginning
        #if os(iOS)
        case streamFromServer
        case download(JellyfinItem)
        #else
        case rate
        #endif
    }

    let episode: JellyfinItem
    let vm: DetailViewModel
    let perform: (Action) -> Void
    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState

    var body: some View {
        Button {
            perform(.details)
        } label: {
            Label("detail.episode.showDetails", systemImage: "info.circle")
        }

        // No Resume: a tap on the card already resumes it (Blexbi).
        Button {
            perform(.playFromBeginning)
        } label: {
            Label("detail.play", systemImage: "play.fill")
        }

        #if os(iOS)
        if dependencies.downloadManager != nil {
            if dependencies.downloadStore.completedItem(episode.id) != nil {
                Button {
                    perform(.streamFromServer)
                } label: {
                    Label("downloads.action.streamFromServer", systemImage: "network")
                }
            }
            if dependencies.downloadStore.item(episode.id) == nil {
                Button {
                    // The row's episode is the slim list copy without MediaSources, so the dialog
                    // could not name the version it downloads. Pull the detail first, as the
                    // episode panel does.
                    Task {
                        let detailed = await vm.enrichedEpisode(for: episode)
                        perform(.download(detailed))
                    }
                } label: {
                    Label("downloads.action.download", systemImage: "arrow.down.circle")
                }
            } else if let manager = dependencies.downloadManager {
                Button(role: .destructive) {
                    manager.request(.cancel, itemIDs: [episode.id])
                } label: {
                    Label(dependencies.downloadStore.completedItem(episode.id) != nil
                          ? "downloads.action.remove" : "downloads.action.cancel", systemImage: "trash")
                }
            }
        }
        #endif

        Button {
            let target = !vm.isPlayed(episode)
            Task { await vm.setEpisodePlayed(episode, isPlayed: target) }
        } label: {
            Label(
                vm.isPlayed(episode) ? "detail.markUnwatched" : "detail.markWatched",
                systemImage: vm.isPlayed(episode) ? "checkmark.circle.fill" : "checkmark.circle"
            )
        }

        Button {
            let target = !vm.isFavorite(episode)
            Task { await vm.setEpisodeFavorite(episode, isFavorite: target) }
        } label: {
            Label(
                vm.isFavorite(episode) ? "detail.unfavorite" : "detail.favorite",
                systemImage: vm.isFavorite(episode) ? "heart.fill" : "heart"
            )
        }

        #if !os(iOS)
        Button {
            perform(.rate)
        } label: {
            Label("detail.rate", systemImage: vm.rating(of: episode) == nil ? "star" : "star.fill")
        }
        #endif

        // upstream #50. For an episode without a synopsis the box is
        // not focusable, so this is the only way to uncover its still.
        if SpoilerReveal.isHidden(episode, dependencies: dependencies, appState: appState) {
            Button {
                SpoilerReveal.reveal(episode, dependencies: dependencies, appState: appState)
            } label: {
                Label("spoiler.reveal", systemImage: "eye")
            }
        } else if SpoilerReveal.canHide(episode, dependencies: dependencies, appState: appState) {
            // upstream #222. Only for a reveal by hand: a watched or started episode stays visible.
            Button {
                SpoilerReveal.hide(episode, dependencies: dependencies, appState: appState)
            } label: {
                Label("spoiler.hideAgain", systemImage: "eye.slash")
            }
        }
    }
}

// MARK: - Season Tab

struct SeasonTab: View {
    let id: String
    let name: String
    let isSelected: Bool
    var focusedID: FocusState<String?>.Binding
    let action: () -> Void

    private var isFocused: Bool { focusedID.wrappedValue == id }

    var body: some View {
        Button { action() } label: {
            Text(name)
                .font(.subheadline)
                .fontWeight(isSelected ? .bold : .regular)
                .foregroundStyle(isSelected ? .primary : .secondary)
                .padding(.horizontal, 24)
                .padding(.vertical, 14)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(tabBackground)
                )
                // A resting edge on the selected tab, so the bar says which season is showing even
                // where its fill is too quiet to draw its own shape (upstream #146 round 4). The
                // QUIET edge, not the pills' `hairline`: those float over whatever the scraper
                // found, this sits below the fold on a ground the app draws itself. The fill stays
                // `restFill` for the same reason it always was, the focus lift here goes to white
                // rather than to the tint.
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(Color.Theme.panelEdge, lineWidth: 1)
                    }
                }
        }
        .buttonStyle(SeasonTabButtonStyle())
        .focused(focusedID, equals: id)
    }

    private var tabBackground: Color {
        if isFocused { return Color.Theme.focusFill }
        if isSelected { return Color.Theme.restFill }
        return .clear
    }
}

// MARK: - Button Styles

struct EpisodeCardButtonStyle: ButtonStyle {
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        // Stroke drawn inside EpisodeLandscapeCard so it hugs the thumbnail only, not the caption below.
        configuration.label
            .focusResponse(.card, isFocused: isFocused)
    }
}

#if os(iOS)
struct MobileEpisodeTile<More: View>: View {
    let number: Int?
    let title: String
    let synopsis: String?
    let imageURL: URL?
    var fallbackURL: URL? = nil
    var item: JellyfinItem? = nil
    var airDate: String? = nil
    var runtime: String? = nil
    var isPlayed = false
    var isFavorite = false
    var progress: Double? = nil
    let onSelect: () -> Void
    @ViewBuilder let more: () -> More

    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass

    private let shape = RoundedRectangle(cornerRadius: 13)

    static func width(metrics: LayoutMetrics, scale: CGFloat) -> CGFloat { metrics.landscapeSize.width * scale * 1.22 }

    var body: some View {
        let metrics = LayoutMetrics.current(sizeClass)
        let width = Self.width(metrics: metrics, scale: dependencies.appearancePreferences.cardScale)
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 0) {
                artwork(width: width)
                VStack(alignment: .leading, spacing: 4) {
                    if let number {
                        Text(verbatim: episodeLabel(number)).textCase(.uppercase)
                            .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    Text(verbatim: title).font(.subheadline.weight(.semibold)).lineLimit(2)
                    if let airDate {
                        Text(verbatim: airDate).font(.caption).foregroundStyle(.secondary)
                    }
                    if let synopsis, !synopsis.isEmpty {
                        Text(verbatim: synopsis).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(4, reservesSpace: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    HStack(spacing: 7) {
                        if isPlayed {
                            Label("detail.title.episode.watched", systemImage: "checkmark")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .foregroundStyle(.primary)
                                .background(.primary.opacity(0.09), in: .capsule)
                        }
                        if let runtime { Text(verbatim: runtime).foregroundStyle(.secondary) }
                    }
                    .font(.caption2).lineLimit(1)
                    .frame(minHeight: 28, alignment: .leading)
                    .padding(.trailing, 34)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
            .frame(width: width, alignment: .leading)
            .background(Color.Theme.titleDetailCardFill, in: shape)
            .clipShape(shape)
            .overlay(shape.strokeBorder(.white.opacity(0.09)))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(Text(verbatim: airDate ?? ""), isEnabled: airDate != nil)
        .overlay(alignment: .bottomTrailing) { more().padding(.trailing, 3).padding(.bottom, 3) }
    }

    private func artwork(width: CGFloat) -> some View {
        let image = AsyncCachedImage(url: imageURL, fallbackURL: fallbackURL) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            Color.Theme.surface.overlay(Image(systemName: "tv").foregroundStyle(.secondary))
        }
        return Group {
            if let item { image.spoilerVeil(for: item, style: .image) }
            else { image }
        }
        .frame(width: width, height: width * 0.52)
        .clipped()
        .mask {
            VStack(spacing: 0) {
                Rectangle()
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 37)
            }
        }
        .overlay {
            if let progress { ResumeProgressBar(fraction: progress, remaining: nil, posterWidth: width * 0.5) }
        }
        .overlay(alignment: .topTrailing) {
            if isFavorite {
                Image(systemName: "heart.fill").font(.caption).padding(7)
                    .foregroundStyle(.white)
                    .background(.black.opacity(0.62), in: .circle).padding(8)
            }
        }
        .accessibilityHidden(true)
    }
}

struct MobileEpisodeMoreIcon: View {
    var body: some View {
        Image(systemName: "ellipsis").font(.subheadline.weight(.medium))
            .frame(width: 44, height: 38)
            .contentShape(Rectangle())
    }
}
#endif

struct SeasonTabButtonStyle: ButtonStyle {
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        // Asymmetric stroke: 50ms fade-in delay, 0 fade-out. A residual wrong-tab transition slipping past the onMoveCommand prime never shows the stroke, the 50ms window lets the DispatchQueue fallback land focus on the right tab first. 50ms is sub-perceptual.
        configuration.label
            // Not `.focusStroke`: this stroke carries its own asymmetric timing, which the shared
            // modifier has no place for. It still uses the shared stroke style.
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(FocusStroke.style, lineWidth: FocusStroke.width)
                    .opacity(isFocused ? 1 : 0)
                    .animation(
                        isFocused
                            ? .easeIn(duration: 0.15).delay(0.05)
                            : .easeOut(duration: 0.1),
                        value: isFocused
                    )
            )
            .focusResponse(.chip, isFocused: isFocused)
    }
}

// MARK: - Episode Landscape Card

/// Loading placeholder mirroring EpisodeLandscapeCard's 360x202 thumbnail + caption lines, with one sweeping highlight.
struct EpisodeSkeletonCard: View {
    @State private var shimmer = false

    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var hSizeClass
    private var cardSize: CGSize {
        let metrics = LayoutMetrics.current(hSizeClass)
        let scale = dependencies.appearancePreferences.cardScale
        #if os(iOS)
        let width = MobileEpisodeTile<EmptyView>.width(metrics: metrics, scale: scale)
        return CGSize(width: width, height: width * 0.52)
        #else
        return metrics.tileSize(cardScale: scale)
        #endif
    }

    private var synopsisWidth: CGFloat { cardSize.width - 28 }

    var body: some View {
        #if os(iOS)
        RoundedRectangle(cornerRadius: 13)
            .fill(Color(white: 0.17))
            .frame(width: cardSize.width, height: cardSize.height + 114)
            .overlay(shimmerOverlay.clipShape(RoundedRectangle(cornerRadius: 13)))
            .onAppear(perform: startShimmer)
        #else
        VStack(alignment: .leading, spacing: 10) {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.Theme.surface)
                .frame(width: cardSize.width, height: cardSize.height)
                .overlay(shimmerOverlay.clipShape(RoundedRectangle(cornerRadius: 12)))

            VStack(alignment: .leading, spacing: 6) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.Theme.surface)
                    .frame(width: min(220, cardSize.width), height: 14)
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.Theme.surface)
                    .frame(width: min(90, cardSize.width), height: 11)
            }
            .frame(width: cardSize.width, alignment: .leading)

            // Synopsis placeholder at EpisodeSynopsisBox's three-line height so the row keeps its height on swap.
            Text(" ")
                .font(.caption)
                .lineLimit(3, reservesSpace: true)
                .frame(width: synopsisWidth, alignment: .topLeading)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.Theme.surface))
                .overlay(shimmerOverlay.clipShape(RoundedRectangle(cornerRadius: 12)))
        }
        .onAppear(perform: startShimmer)
        #endif
    }

    private func startShimmer() {
        withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: false)) {
            shimmer = true
        }
    }

    private var shimmerOverlay: some View {
        LinearGradient(
            colors: [.clear, Color.white.opacity(0.08), .clear],
            startPoint: .leading,
            endPoint: .trailing
        )
        .frame(width: 180)
        .offset(x: shimmer ? cardSize.width : -180)
    }
}

struct EpisodeLandscapeCard: View {
    let episode: JellyfinItem
    let imageURL: URL?

    /// Passed explicitly (focusedEpisodeID == episode.id): @Environment(\.isFocused) in a Button label is unreliable on tvOS.
    var isFocused: Bool = false

    /// Passed explicitly so the badge live-updates from the VM override map (the immutable episode.userData wouldn't change in-session).
    var isPlayed: Bool = false

    /// Same reason as isPlayed; also the only feedback the context-menu favorite toggle has.
    var isFavorite: Bool = false

    /// The viewer's own watched or unwatched mark from this session, which is a different fact from
    /// `isPlayed` and the only one that may hide the resume indicator (`DetailViewModel.wasMarkedPlayedInSession`).
    var justMarkedPlayed: Bool = false

    @Environment(\.appearanceTheme) private var appearanceTheme
    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState
    @Environment(\.horizontalSizeClass) private var hSizeClass
    private var spoilerPolicy: SpoilerPolicy {
        dependencies.spoilerPolicy(userID: appState.activeUser?.id)
    }
    private var cardSize: CGSize {
        LayoutMetrics.current(hSizeClass)
            .tileSize(cardScale: dependencies.appearancePreferences.cardScale)
    }

    /// What is left for the artwork once the ring has its margin. The CARD keeps `cardSize`, so the
    /// row's spacing, the scroll aim and every tile measurement stay exactly where they were.
    private var artworkSize: CGSize {
        CGSize(width: cardSize.width - 2 * EpisodeCardStroke.ringMargin,
               height: cardSize.height - 2 * EpisodeCardStroke.ringMargin)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottomLeading) {
                AsyncCachedImage(url: imageURL) { image in
                    image
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } placeholder: {
                    Rectangle()
                        .fill(Color.Theme.surface)
                        .overlay(
                            Image(systemName: "play.rectangle")
                                .font(.system(size: 30))
                                .foregroundStyle(.tertiary)
                        )
                }
                .frame(width: artworkSize.width, height: artworkSize.height)
                // upstream #50: veiled before the clip, else the blur bleeds past the tile edge and
                // eats the focus stroke. Progress bar and badges stay sharp, they are the user's
                // own state rather than content.
                .spoilerVeil(for: episode, style: .image)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(alignment: .bottom) {
                    LinearGradient(colors: [.clear, .black.opacity(0.44)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 30)
                        .allowsHitTesting(false)
                }
                .overlay(
                    // Outer stroke (MediaCard pattern): no inner bite, leaves the progress bar fully visible.
                    RoundedRectangle(cornerRadius: 12 + strokeWidth)
                        .strokeBorder(strokeStyle, lineWidth: strokeWidth)
                        .padding(-strokeWidth)
                        .animation(.easeInOut(duration: 0.2), value: isFocused)
                )

                if let fraction = resumeFraction {
                    ResumeProgressBar(fraction: fraction,
                                      remaining: remainingLabel,
                                      posterWidth: LayoutMetrics.current(hSizeClass).posterSize.width)
                        .frame(width: artworkSize.width, height: artworkSize.height)
                }

                ArtworkStateBadges(
                    isFavorite: isFavorite,
                    isPlayed: isPlayed,
                    posterWidth: LayoutMetrics.current(hSizeClass).posterSize.width
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
            .frame(width: artworkSize.width, height: artworkSize.height)
            // The ring's room, inside the card rather than outside it.
            .padding(EpisodeCardStroke.ringMargin)

            VStack(alignment: .leading, spacing: 4) {
                if let number = episode.indexNumber {
                    Text(verbatim: episodeLabel(number))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                }
                if let title = spoilerPolicy.visibleTitle(of: episode) {
                    Text(verbatim: title).font(.subheadline.weight(.semibold)).lineLimit(1)
                } else if episode.indexNumber == nil {
                    Text(spoilerPolicy.displayName(of: episode)).font(.subheadline.weight(.semibold)).lineLimit(1)
                }
                HStack(spacing: 6) {
                    if isPlayed { Image(systemName: "checkmark.circle.fill") }
                    if let runtime = episode.runTimeTicks, runtime > 0 {
                        Text(runtime.ticksToDurationDisplay)
                    }
                }
                .font(.caption2).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .frame(width: cardSize.width, alignment: .leading)
        }
    }

    /// Capsule and label go together, and both read the session's own mark-watched rather than
    /// `isPlayed`: marking an episode watched in the context menu has to clear the indicator without
    /// a refetch, while a server `played` that came WITH a position is a re-watch and keeps it.
    private var resumeFraction: Double? {
        guard !justMarkedPlayed else { return nil }
        return ResumeIndicator.fraction(playedPercentage: episode.userData?.playedPercentage,
                                        playbackPositionTicks: episode.userData?.playbackPositionTicks)
    }

    private var remainingLabel: String? {
        guard !justMarkedPlayed else { return nil }
        return episode.resumeRemainingTicks?.ticksToDurationDisplay
    }

    private var stroke: EpisodeCardStroke {
        .role(isFocused: isFocused)
    }

    private var strokeStyle: Color {
        #if os(tvOS)
        isFocused ? FocusStroke.artworkColor : .clear
        #else
        isFocused ? appearanceTheme.palette.focus.color : .clear
        #endif
    }

    private var strokeWidth: CGFloat { stroke.lineWidth }
}

// MARK: - Episode Synopsis Box

/// Navigable per-card synopsis box (mirrors ExpandableTextBox). Always reserves three lines so columns stay equal height; an overview-less episode renders non-focusable reserved space, no focusable-but-empty dead end.
struct EpisodeSynopsisBox: View {
    let episode: JellyfinItem
    let text: String
    @State private var showFullText = false
    @FocusState private var isFocused: Bool

    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState

    private var isSpoilerHidden: Bool {
        SpoilerReveal.isHidden(episode, dependencies: dependencies, appState: appState)
    }
    /// Matches the episode card width (card width minus the 14pt horizontal padding each side) so
    /// the synopsis column lines up under its card, Large Cards included: the padding stays put and
    /// the text column takes the growth, so the box still measures exactly one card.
    private var synopsisWidth: CGFloat {
        LayoutMetrics.current(hSizeClass)
            .tileSize(cardScale: dependencies.appearancePreferences.cardScale).width - 28
    }

    private var hasText: Bool { !text.isEmpty }

    var body: some View {
        Group {
            if hasText {
                Text(text)
            } else {
                // Visible placeholder, not an invisible spacer: an overview-less column looks broken next to filled ones (upstream #15). Non-focusable, nothing to expand.
                Text("detail.noDescription")
                    .italic()
            }
        }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(3, reservesSpace: true)
            .multilineTextAlignment(.leading)
            .frame(width: synopsisWidth, alignment: .topLeading)
            // upstream #50: only the text is veiled, so the material and the focus stroke stay sharp.
            .spoilerVeil(for: episode, style: .text)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                // Material base for the full-bleed backdrop redesign (ExpandableTextBox rationale).
                ZStack {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(.clear)
                    RoundedRectangle(cornerRadius: 12)
                        .fill(isFocused ? Color.Theme.focusFill : .clear)
                }
            )
            .focusStroke(cornerRadius: 12, isFocused: isFocused)
            .focusResponse(.inline, isFocused: isFocused)
            .focusableSurface(hasText)
            .focused($isFocused)
            .accessibilityAddTraits(hasText ? .isButton : [])
            .stableTap(isFocused: isFocused) {
                guard hasText else { return }
                // upstream #50: the first Select uncovers, the second expands as before. One reveal
                // covers this episode's still too, both resolve through the same key.
                if isSpoilerHidden {
                    SpoilerReveal.reveal(episode, dependencies: dependencies, appState: appState)
                    return
                }
                showFullText = true
            }
            .fullScreenCoverCompat(isPresented: $showFullText) {
                TextOverlay(text: text, isPresented: $showFullText)
            }
    }
}

// MARK: - Episode Row Aim

/// Which card the episode row aims at when focus enters it. Three entries read it (a move down from
/// the season bar, the one-shot redirect that catches a focus arriving from anywhere else, and the
/// return from the player), so it is one memory and one resolver rather than a rule per entry.
///
/// The memory is written on the way OUT of the row, never on the way in, else it would answer the
/// entry redirect with the card that redirect is still resolving. The player writes it too: an
/// in-session item switch happens behind the modal, and without that write the row still names the
/// episode the session was STARTED from, which is what dropped a viewer who binged 10 through 20
/// back on 10.
struct EpisodeRowAim: Equatable {
    private(set) var rememberedID: String?

    /// Focus left the row on `id`.
    mutating func focusLeft(_ id: String) {
        rememberedID = id
    }

    /// The player moved the session onto `id` (auto-advance, queue, season picker) while the row sat behind it.
    mutating func sessionMoved(to id: String) {
        rememberedID = id
    }

    /// The card an entry lands on: the remembered one while the loaded season still holds it (the
    /// filter is what makes a memory from another season fall through), else the series' current
    /// episode, else the start of the row.
    func target(in episodeIDs: [String], currentEpisodeID: String?) -> String? {
        if let rememberedID, episodeIDs.contains(rememberedID) {
            return rememberedID
        }
        if let currentEpisodeID, episodeIDs.contains(currentEpisodeID) {
            return currentEpisodeID
        }
        return episodeIDs.first
    }
}

// MARK: - Episode Card Stroke

/// Keeps the focus ring's size and reserved artwork margin together.
enum EpisodeCardStroke: CaseIterable {
    case none
    case focused

    static func role(isFocused: Bool) -> EpisodeCardStroke {
        isFocused ? .focused : .none
    }

    var lineWidth: CGFloat {
        switch self {
        case .none: return 0
        case .focused: return MediaFocusRing<RoundedRectangle>.outset
        }
    }

    /// The margin a card reserves around its artwork for its own ring.
    ///
    /// The stroke is drawn OUTSIDE the artwork so it does not bite into it or cover the resume bar
    /// (upstream #134), and it used to be drawn outside the CARD as well, which is a different thing
    /// and the reason a lifted card lost its ring: iOS builds a long-press preview by snapshotting
    /// the view's bounds, and three of the ring's four sides were beyond them (reported on the
    /// iPhone, 2026-09-14). Reserving the widest stroke keeps the ring off the artwork and inside
    /// the card, and reserving it CONSTANTLY, rather than per state, is what stops the artwork
    /// resizing when a card takes focus.
    static var ringMargin: CGFloat { allCases.map(\.lineWidth).max() ?? 0 }
}
