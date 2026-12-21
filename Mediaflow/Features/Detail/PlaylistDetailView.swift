import SwiftUI

struct PlaylistDetailView: View {
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.serverSession) private var serverSessionOverride
    /// The item's own server in a combined Home, the active one otherwise (upstream #85).
    private var session: ServerSession { .forDetail(serverSessionOverride, dependencies) }
    private var sessionUserID: String? { session.detailUserID(appState: appState) }
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @State private var viewModel: DetailViewModel?
    @State private var membersHaveLoaded = false
    @State private var selectedItem: JellyfinItem?
    @State private var showPlayer = false
    @State private var playItem: JellyfinItem?
    @State private var playQueue: [JellyfinItem] = []
    /// Play and Shuffle start every entry from the top; a picked row resumes it (upstream #213).
    @State private var playFromBeginning = true
    /// Value-based focus, keyed by item id, same shape as CollectionDetailView.
    @FocusState private var focusedItemID: String?
    /// Target for the up-move correction below the fold (upstream #53 follow-up).
    @FocusState private var playButtonFocused: Bool
    /// Overview box holds focus. The list needs no equivalent flag, focusedItemID already says it.
    @State private var overviewHasFocus = false
    /// Anything below the fold has focus, so the secondary buttons leave the focus engine and an
    /// up-move has only Play left to land on.
    private var belowFoldHasFocus: Bool { overviewHasFocus || focusedItemID != nil }
    /// One shot: no yank back to row one on every return from a film.
    @State private var didFocusFirstRow = false

    let item: JellyfinItem

    private var metrics: LayoutMetrics { LayoutMetrics.current(hSizeClass) }
    var body: some View {
        Group {
            if let vm = viewModel {
                contentView(vm: vm)
            } else {
                Color.clear
            }
        }
        .titleDetailChrome()
        .hidesToolbarBackground()
        .overlay {
            if let userID = sessionUserID {
                PlayerLauncher(
                    isPresented: $showPlayer,
                    item: showPlayer ? playItem : nil,
                    startFromBeginning: playFromBeginning,
                    playbackService: session.playbackService,
                    itemService: session.itemService,
                    userID: userID,
                    preferences: dependencies.playbackPreferences,
                    trackMemory: dependencies.trackSelectionMemory,
                    spoilerPolicy: dependencies.spoilerPolicy(userID: appState.activeUser?.id),
                    cachedPlaybackInfo: nil,
                    preferredMediaSourceID: nil,
                    playQueue: playQueue
                )
                .allowsHitTesting(false)
            }
        }
        .modifier(SeriesRatingAfterPlayback(session: session, isPlaying: showPlayer))
        .onChange(of: appState.requestPlayerDismissal) { _, _ in
            if showPlayer { showPlayer = false }
        }
        // The rows' menu marks watched in place; their checkmarks come from this list.
        .onReceive(NotificationCenter.default.publisher(for: .homePlayedDidChange)) { _ in
            guard let vm = viewModel else { return }
            Task { await vm.loadPlaylistItems() }
        }
        .navigationDestination(item: $selectedItem) { item in
            DetailRouterView(item: item)
                .detailCoverPush()
        }
        // task(id:), not onChange: the list can already be populated at first render. Same reasoning
        // as CollectionDetailView, no spinner gate.
        .task(id: viewModel?.collectionItems.count) {
            #if os(tvOS)
            guard !didFocusFirstRow, let vm = viewModel,
                  let first = videoItems(vm).first else { return }
            didFocusFirstRow = true
            deferOnMain(by: 0.1) { focusedItemID = first.id }
            #endif
        }
        .onAppear {
            if viewModel == nil, let userID = sessionUserID {
                viewModel = DetailViewModel(
                    item: item,
                    itemService: session.itemService,
                    imageService: dependencies.jellyfinImageService,
                    userID: userID,
                    playbackService: session.playbackService
                )
                Task {
                    await viewModel?.loadFullDetail()
                    membersHaveLoaded = true
                }
            }
        }
    }

    /// Playlist members restricted to playable video leaves; the list, count, and both play queues all read this so what's shown is exactly what Play/Shuffle enqueues.
    private func videoItems(_ vm: DetailViewModel) -> [JellyfinItem] {
        vm.collectionItems.filter { CollectionPlaybackQueue.playableTypes.contains($0.type) }
    }

    /// A playlist can hold the same item twice (an imported .m3u, or one built before the server's
    /// own add-dedupe), so ForEach's id can't be the bare item id (entries differ only by
    /// `PlaylistItemId`, which the model doesn't carry). Disambiguates only a REPEATED id, by the
    /// order it appears, so the common case (no duplicates) keeps pure content identity: an edit
    /// elsewhere in the list doesn't reflow every row the way a position-qualified id would (Audit
    /// 2026-09-25 BROWSE-8).
    static func uniqueRowIDs(for items: [JellyfinItem]) -> [String] {
        var seen: [String: Int] = [:]
        return items.map { item in
            let occurrence = seen[item.id, default: 0]
            seen[item.id] = occurrence + 1
            return occurrence == 0 ? item.id : "\(item.id)#\(occurrence)"
        }
    }

    private func contentView(vm: DetailViewModel) -> some View {
        let poster = vm.heroPosterURL(for: vm.item)
        return TitleDetailPage(
            backdrop: vm.backdropURL(for: vm.item),
            portraitBackdrop: poster,
            poster: poster,
            fitsWidePortraitArtwork: true,
            genres: [],
            certification: nil,
            synopsis: nil
        ) {
            DetailHeroLogo(viewModel: vm)
        } actions: {
            DetailActionRow {
                if !videoItems(vm).isEmpty { primaryActionButton(vm: vm) }
                secondaryActionButtons(vm: vm)
                    .focusSuppressed(belowFoldHasFocus)
            }
        } metadata: {
            let count = videoItems(vm).count
            if count > 0 {
                Text("detail.collection.itemCount \(count)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } sections: {
            let overview = vm.item.overview.flatMap { $0.isEmpty ? nil : $0 }
            if let overview {
                ExpandableTextBox(text: overview, onFocusMovedUp: { playButtonFocused = true },
                                  onFocusChanged: { overviewHasFocus = $0 })
                    .padding(.horizontal, metrics.rowInset)
            }
            playlistList(vm: vm, correctsUpMove: overview == nil)
        }
    }

    private func primaryActionButton(vm: DetailViewModel) -> some View {
        GlassActionButton(
            title: "detail.play",
            systemImage: "play.fill",
            isProminent: true,
            artworkGlass: .play,
            action: {
                let queue = videoItems(vm)
                guard let first = queue.first else { return }
                playItem = first
                playQueue = queue
                playFromBeginning = true
                showPlayer = true
            }
        )
        .focused($playButtonFocused)
    }

    @ViewBuilder
    private func secondaryActionButtons(vm: DetailViewModel) -> some View {
        if !videoItems(vm).isEmpty {
            GlassActionButton(
                title: "action.shuffle",
                systemImage: "shuffle",
                artworkGlass: .icon,
                action: {
                    let queue = videoItems(vm).shuffled()
                    guard let first = queue.first else { return }
                    playItem = first
                    playQueue = queue
                    playFromBeginning = true
                    showPlayer = true
                }
            )
        }

        GlassActionButton(
            title: vm.isFavorite ? "detail.unfavorite" : "detail.favorite",
            systemImage: vm.isFavorite ? "heart.fill" : "heart",
            artworkGlass: .icon,
            action: { Task { await vm.toggleFavorite() } }
        )
    }

    /// A picked row plays and the playlist carries on behind it (upstream #213), the way Jellyfin's
    /// web client answers it; the detail page moved into the row's menu. Resolved by row id at call
    /// time: `PlayMediaItemAction` compares equal, so a captured index would outlive a reorder.
    private func play(fromRow rowID: String, vm: DetailViewModel, fromBeginning: Bool) {
        let items = videoItems(vm)
        guard let start = Self.uniqueRowIDs(for: items).firstIndex(of: rowID) else { return }
        playItem = items[start]
        playQueue = Array(items[start...])
        playFromBeginning = fromBeginning
        showPlayer = true
    }

    // MARK: - Playlist Items (vertical list)

    /// `correctsUpMove`: see CollectionDetailView, same rule.
    private func playlistList(vm: DetailViewModel, correctsUpMove: Bool) -> some View {
        let items = videoItems(vm)
        let rowIDs = Self.uniqueRowIDs(for: items)
        return VStack(alignment: .leading, spacing: 16) {
            MediaRowHeading(title: Text("detail.playlist.items"))

            if items.isEmpty {
                if membersHaveLoaded {
                    Text("library.empty.message").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 100)
                }
            }

            LazyVStack(spacing: 12) {
                ForEach(Array(zip(rowIDs, items.enumerated())), id: \.0) { rowID, indexed in
                    let (index, media) = indexed
                    CollectionItemRow(
                        item: media,
                        imageURL: dependencies.jellyfinImageService.posterURL(for: media, maxWidth: ImageWidth.thumbnail),
                        onSelect: { play(fromRow: rowID, vm: vm, fromBeginning: false) }
                    )
                    .mediaContextMenu(for: media, open: { selectedItem = $0 })
                    .environment(\.playMediaItem, PlayMediaItemAction { _, fromBeginning in
                        play(fromRow: rowID, vm: vm, fromBeginning: fromBeginning)
                    })
                    .focused($focusedItemID, equals: rowID)
                    .onFocusMoveUp(active: correctsUpMove && index == 0) {
                        playButtonFocused = true
                    }
                }
            }
            .focusSectionCompat()
        }
        .padding(.horizontal, metrics.rowInset)
    }
}
