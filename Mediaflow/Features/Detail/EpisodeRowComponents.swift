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

/// Keep the reader on the page that opened it. The season query already includes
/// each episode's Overview, so reading it need not change the show's play target.
struct EpisodeDetailsPresentation: ViewModifier {
    @Binding var selected: JellyfinItem?
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies

    func body(content: Content) -> some View {
        content.menuPresentation(item: $selected, panel: .plain) { episode in
            let policy = dependencies.spoilerPolicy(userID: appState.activeUser?.id)
            let hidden = policy.isHidden(episode, surface: .text)
            let reveal: (() -> Void)? = hidden ? {
                SpoilerReveal.reveal(episode, dependencies: dependencies, appState: appState)
            } : nil
            let overview = episode.overview?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let number = EpisodeMetadataFormatter.seasonEpisode(season: episode.parentIndexNumber,
                                                               episode: episode.indexNumber)
            DetailMoreOverlay(
                title: policy.displayName(of: episode),
                synopsis: hidden ? nil : (overview.isEmpty ? String(localized: "detail.noDescription") : overview),
                summary: [number, episode.runTimeTicks?.ticksToDurationDisplay].compactMap { $0 }.filter { !$0.isEmpty },
                onReveal: reveal,
                isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } })
            )
        }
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
        .modifier(EpisodeDetailsPresentation(selected: $details))
        .overlay { launcher.allowsHitTesting(false) }
        .modifier(SeriesRatingAfterPlayback(session: .forDetail(serverSession, dependencies), isPlaying: playback != nil))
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
                FocusEdge(shape: RoundedRectangle(cornerRadius: 12), isFocused: isFocused)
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

#if os(tvOS)
/// The picture and its caption are independent remote targets. Reserve their
/// maximum lift in the row itself so a move never displaces a neighbour.
enum TVEpisodeLayout {
    static let spacing: CGFloat = 40
    static let rowPadding: CGFloat = 20
    static let textGap: CGFloat = 24
    static let captionHeight: CGFloat = 256
    static let radius: CGFloat = 17
    static let captionScale: CGFloat = 1.05
    static let still = FocusResponse(
        scale: 1.11, shadow: .init(opacity: 0.38, radius: 16, y: 8),
        animation: FocusResponse.card.animation
    )

    static func size(scale: CGFloat) -> CGSize {
        CGSize(width: 400 * scale, height: 225 * scale)
    }

    static func number(_ number: Int) -> String {
        String(localized: "detail.tv.episode \(number)")
    }
}

/// Native focus scrolls just far enough to show the play target. Reveal the
/// whole season once on entry, leaving horizontal movement to the inner row.
struct TVEpisodeViewport: ViewModifier {
    // Resolve focus here so a horizontal move does not rebuild the detail
    // page, including its credits and technical metadata.
    let enteredRow: () -> Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        ScrollViewReader { page in
            content.onChange(of: enteredRow()) { _, entered in
                guard entered else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.30)) {
                    // Keep the season picker in view and the previous action
                    // row fully above the screen, including with larger stills.
                    page.scrollTo("episodeRow", anchor: UnitPoint(x: 0.5, y: 0.2))
                }
            }
        }
    }
}

struct TVEpisodeStill: View {
    let size: CGSize
    let imageURL: URL?
    let fallbackURL: URL?
    let duration: String?
    var progress: Double? = nil
    var isVeiled = false
    var isFavorite = false
    var isPlayed = false
    let isFocused: Bool

    var body: some View {
        AsyncCachedImage(url: imageURL, fallbackURL: fallbackURL) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            Color.Theme.surface.overlay(Image(systemName: "play.rectangle").foregroundStyle(.secondary))
        }
        .frame(width: size.width, height: size.height)
        .spoilerVeil(isHidden: isVeiled, style: .image)
        .overlay(alignment: .bottom) {
            LinearGradient(colors: [.clear, .black.opacity(0.56)], startPoint: .top, endPoint: .bottom)
                .frame(height: size.height * 0.40)
        }
        .overlay(alignment: .bottomLeading) {
            HStack(spacing: 8) {
                Image(systemName: "play.fill").font(.system(size: 14))
                if let progress {
                    Capsule().fill(.white.opacity(0.36))
                        .frame(width: 40, height: 5)
                        .overlay(alignment: .leading) {
                            Capsule().fill(.white).frame(width: max(5, 40 * progress))
                        }
                        .accessibilityLabel(Text(progress, format: .percent))
                }
                if let duration { Text(verbatim: duration).font(.system(size: 20, weight: .medium)) }
            }
            .foregroundStyle(.white.opacity(isFocused ? 1 : 0.8))
            .shadow(color: .black.opacity(0.65), radius: 4, y: 1)
            .padding(.horizontal, 16).padding(.bottom, 12)
        }
        .overlay(alignment: .topTrailing) {
            ArtworkStateBadges(isFavorite: isFavorite, isPlayed: isPlayed,
                               posterWidth: LayoutMetrics.tv.posterSize.width)
        }
        .clipShape(.rect(cornerRadius: TVEpisodeLayout.radius))
        .overlay(MediaFocusRing(cornerRadius: TVEpisodeLayout.radius, isFocused: isFocused))
        .focusResponse(TVEpisodeLayout.still, isFocused: isFocused)
    }
}

struct TVEpisodeCaption: View {
    let width: CGFloat
    let number: Int?
    let title: String?
    let synopsis: String
    let premiere: String?
    let rating: String?
    var isVeiled = false
    let stillFocused: Bool
    var textFocused = false

    private var active: Bool { stillFocused || textFocused }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let number {
                Text(verbatim: TVEpisodeLayout.number(number))
                    .textCase(.uppercase).font(.system(size: 19, weight: .medium))
                    .foregroundStyle(.white.opacity(0.67))
            }
            if let title, !title.isEmpty {
                Text(verbatim: title).font(.system(size: 24, weight: .semibold)).lineLimit(1)
            }
            Group {
                if synopsis.isEmpty { Text("detail.noDescription").italic() }
                else { Text(verbatim: synopsis) }
            }
            .font(.system(size: 22))
            .foregroundStyle(.white.opacity(textFocused ? 1 : 0.77))
            .lineLimit(4)
            .spoilerVeil(isHidden: isVeiled, style: .text)
            Spacer(minLength: 4)
            HStack(spacing: 10) {
                if let premiere { Text(verbatim: premiere).font(.system(size: 20)) }
                if let rating, !rating.isEmpty {
                    Text(verbatim: rating).font(.system(size: 16, weight: .semibold))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.foreground, lineWidth: 1))
                }
            }
            .lineLimit(1)
            .foregroundStyle(.white.opacity(0.72))
        }
        .multilineTextAlignment(.leading)
        .foregroundStyle(.white)
        .padding(.horizontal, 17).padding(.vertical, 15)
        .frame(width: width, height: TVEpisodeLayout.captionHeight, alignment: .topLeading)
        .background(.white.opacity(textFocused ? 0.23 : (stillFocused ? 0.12 : 0)),
                    in: .rect(cornerRadius: TVEpisodeLayout.radius))
        .scaleEffect(active ? TVEpisodeLayout.captionScale : 1, anchor: .top)
        .animation(FocusResponse.card.animation, value: active)
        .animation(FocusResponse.card.animation, value: textFocused)
        .contentShape(.rect(cornerRadius: TVEpisodeLayout.radius))
    }
}
#endif

/// Match the loaded episode row during the initial fetch.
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
        #elseif os(tvOS)
        return TVEpisodeLayout.size(scale: scale)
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
        #elseif os(tvOS)
        VStack(alignment: .leading, spacing: TVEpisodeLayout.textGap) {
            RoundedRectangle(cornerRadius: TVEpisodeLayout.radius)
                .fill(Color.Theme.surface)
                .frame(width: cardSize.width, height: cardSize.height)
                .overlay(shimmerOverlay.clipShape(.rect(cornerRadius: TVEpisodeLayout.radius)))
            Color.clear.frame(width: cardSize.width, height: TVEpisodeLayout.captionHeight)
        }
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
        #if os(tvOS)
        TVEpisodeLayout.size(scale: dependencies.appearancePreferences.cardScale)
        #else
        LayoutMetrics.current(hSizeClass)
            .tileSize(cardScale: dependencies.appearancePreferences.cardScale)
        #endif
    }

    /// What is left for the artwork once the ring has its margin. The CARD keeps `cardSize`, so the
    /// row's spacing, the scroll aim and every tile measurement stay exactly where they were.
    private var artworkSize: CGSize {
        CGSize(width: cardSize.width - 2 * EpisodeCardStroke.ringMargin,
               height: cardSize.height - 2 * EpisodeCardStroke.ringMargin)
    }

    var body: some View {
        #if os(tvOS)
        let duration = remainingLabel ?? episode.runTimeTicks.flatMap { $0 > 0 ? $0.ticksToDurationDisplay : nil }
        let number = episode.indexNumber.map(TVEpisodeLayout.number)
        let title = spoilerPolicy.visibleTitle(of: episode)
        TVEpisodeStill(size: cardSize, imageURL: imageURL,
                       fallbackURL: dependencies.jellyfinImageService.parentBackdropURL(for: episode),
                       duration: duration, progress: resumeFraction,
                       isVeiled: spoilerPolicy.isHidden(episode, surface: .artwork),
                       isFavorite: isFavorite, isPlayed: isPlayed, isFocused: isFocused)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: [number, title, duration].compactMap { $0 }.joined(separator: ", ")))
        #else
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
        #endif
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
        isFocused ? appearanceTheme.palette.focus.color : .clear
    }

    private var strokeWidth: CGFloat { stroke.lineWidth }
}

// MARK: - Episode Synopsis Box

/// The synopsis has its own focus target only when there is text to expand.
/// Its reserved space keeps columns aligned even when the overview is missing.
struct EpisodeSynopsisBox: View {
    let episode: JellyfinItem
    let text: String
    var stillFocused = false
    var seriesRating: String? = nil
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

    #if os(tvOS)
    /// Only the reader writes this binding, on Menu. Let the next directional
    /// press reach the row immediately, even when the opening dissolve just ended.
    private var readerPresentation: Binding<Bool> {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        return $showFullText.transaction(transaction)
    }
    #endif

    @ViewBuilder
    private var caption: some View {
        #if os(tvOS)
        let policy = dependencies.spoilerPolicy(userID: appState.activeUser?.id)
        TVEpisodeCaption(width: TVEpisodeLayout.size(scale: dependencies.appearancePreferences.cardScale).width,
                         number: episode.indexNumber, title: policy.visibleTitle(of: episode),
                         synopsis: text, premiere: TechFacts.premiereText(episode.premiereDate),
                         rating: episode.officialRating ?? seriesRating, isVeiled: isSpoilerHidden,
                         stillFocused: stillFocused, textFocused: isFocused)
            .accessibilityElement(children: .combine)
        #else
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
        #endif
    }

    var body: some View {
        caption
            .focusableSurface(hasText)
            #if os(tvOS)
            .focusEffectDisabled()
            .accessibilityIdentifier("series.synopsis.\(episode.indexNumber ?? 0)")
            #endif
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
            #if os(tvOS)
            .fullScreenCoverCompat(isPresented: $showFullText, onDismiss: {
                // The system can pick the first visible synopsis when the viewer
                // moves during dismissal. Restore this cell before the next move.
                if hasText && !isFocused { isFocused = true }
            }) {
                TextOverlay(text: text, isPresented: readerPresentation)
            }
            #else
            .fullScreenCoverCompat(isPresented: $showFullText) {
                TextOverlay(text: text, isPresented: $showFullText)
            }
            #endif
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
