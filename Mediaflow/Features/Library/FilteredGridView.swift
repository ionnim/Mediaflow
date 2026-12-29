import Combine
import SwiftUI

/// Watch-status narrowing for the library grids (upstream #17). Maps to Jellyfin's `Filters`; `.all` sends nothing (the default).
enum WatchStatusFilter: String, CaseIterable, Hashable {
    case all
    case unwatched
    case watched

    /// Jellyfin `Filters` value, nil for the unfiltered default.
    var jellyfinFilter: String? {
        switch self {
        case .all: nil
        case .unwatched: "IsUnplayed"
        case .watched: "IsPlayed"
        }
    }

    var localizedTitle: LocalizedStringKey {
        switch self {
        case .all: "library.filter.all"
        case .unwatched: "library.filter.unwatched"
        case .watched: "library.filter.watched"
        }
    }
}

struct LibraryWatchStatusPicker: View {
    @Binding var selection: WatchStatusFilter

    var body: some View {
        Picker("library.mobile.watchStatus", selection: $selection) {
            ForEach(WatchStatusFilter.allCases, id: \.self) { filter in
                Text(filter.localizedTitle).tag(filter)
            }
        }
    }
}

#if os(iOS) || os(tvOS)
struct LibraryCompactFilterOptions<WatchActions: View>: View {
    @Binding var watch: WatchStatusFilter
    @Binding var selection: LibraryFilterSelection
    let groups: [LibraryFilterGroup]
    let genres: [String]
    let sort: LibrarySort?
    let onSort: (LibrarySort) -> Void
    let onOpenAll: () -> Void
    let onClear: () -> Void
    @ViewBuilder let watchActions: () -> WatchActions

    var body: some View {
        Menu("library.mobile.watchStatus") {
            LibraryWatchStatusPicker(selection: $watch)
                .pickerStyle(.inline)
            watchActions()
        }
        if groups.contains(.genres) {
            Menu("library.filter.group.genres") {
                LibraryNamedFilterOptions(names: genres, selection: $selection.genres)
            }
        }
        if let sort {
            Menu("library.sort.action") {
                LibrarySortMenuOptions(sort: sort, onSelect: onSort)
            }
        }
        if groups.contains(.videoType) {
            Menu("library.mobile.quality") {
                LibraryVideoTypeOptions(types: [.sd, .hd, .uhd], selection: $selection)
            }
        }
        Divider()
        Button("library.mobile.allFilters", action: onOpenAll)
        if watch != .all || !selection.isEmpty {
            Button("library.filter.clearAll", action: onClear)
        }
    }
}

private struct LibrarySortMenuOptions: View {
    let sort: LibrarySort
    let onSelect: (LibrarySort) -> Void
    var onShuffle: (() -> Void)? = nil

    var body: some View {
        #if os(tvOS)
        ForEach(LibrarySortKey.allCases, id: \.self) { key in
            Button {
                onSelect(key == sort.key ? sort : LibrarySort(key: key, descending: key.startsDescending))
            } label: {
                if key == sort.key {
                    Label(key.localizedLabel, systemImage: "checkmark")
                } else {
                    Text(key.localizedLabel)
                }
            }
        }
        #else
        Picker("library.sort.action", selection: Binding(
            get: { sort.key },
            set: { key in onSelect(LibrarySort(key: key, descending: key.startsDescending)) }
        )) {
            ForEach(LibrarySortKey.allCases, id: \.self) { key in
                Text(key.localizedLabel).tag(key)
            }
        }
        #endif
        Divider()
        Button {
            onSelect(sort.toggled(to: sort.key))
        } label: {
            Label(sort.key.localizedDirection(descending: !sort.descending),
                  systemImage: sort.descending ? "arrow.up" : "arrow.down")
        }
        if let onShuffle {
            Button(action: onShuffle) {
                Label("action.shuffle", systemImage: "shuffle")
            }
        }
    }
}

private struct LibraryNamedFilterOptions: View {
    let names: [String]
    @Binding var selection: Set<String>

    var body: some View {
        if !selection.isEmpty {
            Button("library.filter.clearAll") { selection.removeAll() }
        }
        ForEach(names, id: \.self) { name in
            Button {
                selection.formSymmetricDifference([name])
            } label: {
                if selection.contains(name) {
                    Label(name, systemImage: "checkmark")
                } else {
                    Text(name)
                }
            }
        }
    }
}

private struct LibraryVideoTypeOptions: View {
    let types: [LibraryVideoTypeFilter]
    @Binding var selection: LibraryFilterSelection

    var body: some View {
        ForEach(types, id: \.self) { type in
            Button {
                selection.toggle(type)
            } label: {
                if selection.videoTypes.contains(type) {
                    Label(type.label, systemImage: "checkmark")
                } else {
                    Text(type.label)
                }
            }
        }
    }
}
#endif

struct LibraryGridSelector {
    static let downloadsID = "offline-downloads"

    struct Entry: Identifiable {
        let id: String
        let title: String
        let serverName: String?
    }

    let selectedID: String
    let libraries: [Entry]
    let onSelect: (String) -> Void
    let onEdit: () -> Void

    static func mobileEntries(_ libraries: [JellyfinLibrary], serverLabel: (JellyfinLibrary) -> String?) -> [Entry] {
        var entries = libraries.map { Entry(id: $0.originKey, title: $0.name, serverName: serverLabel($0)) }
        let insertion = libraries.firstIndex(where: MyMediaLibraries.isFavorites).map { $0 + 1 } ?? entries.endIndex
        entries.insert(Entry(id: downloadsID, title: String(localized: "library.mobile.downloads"), serverName: nil),
                       at: insertion)
        return entries
    }

    #if os(iOS) || os(tvOS)
    func titleMenu(_ title: String) -> some View {
        Menu {
            ForEach(libraries) { library in
                Button {
                    onSelect(library.id)
                } label: {
                    let name = library.serverName.map { "\(library.title) · \($0)" } ?? library.title
                    if library.id == selectedID {
                        Label(name, systemImage: "checkmark")
                    } else {
                        Text(name)
                    }
                }
            }
            Divider()
            Button(action: onEdit) {
                Label("settings.mobile.library.customize", systemImage: "slider.horizontal.3")
            }
        } label: {
            #if os(tvOS)
            HStack(spacing: 12) {
                Text(verbatim: title).font(.largeTitle.weight(.bold)).lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(.primary)
            .frame(minHeight: 56, alignment: .leading)
            .padding(.horizontal, 4)
            #else
            MobileLibraryPickerLabel(title: Text(title))
            #endif
        }
        #if os(tvOS)
        .menuStyle(.button)
        .tint(.primary)
        #endif
        .libraryToolbarButtonStyle(showsFocusOutline: false)
        .accessibilityIdentifier("library.picker")
    }
    #endif
}

#if os(iOS)
struct MobileLibraryPickerLabel: View {
    let title: Text

    var body: some View {
        HStack(spacing: 7) {
            title.lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .font(.largeTitle.weight(.bold))
        .minimumScaleFactor(0.65)
        .frame(minHeight: 44, alignment: .leading)
    }
}
#endif

struct FilteredGridView: View {
    /// Browses the same Jellyfin grid while a caller collects playable titles instead of opening details.
    struct TitleSelection {
        let eligibleItems: [JellyfinItem]
        let eligibleIDs: Set<String>
        let selectedIDs: Binding<Set<String>>

        init(eligibleItems: [JellyfinItem], selectedIDs: Binding<Set<String>>) {
            self.eligibleItems = eligibleItems
            eligibleIDs = Set(eligibleItems.map(\.id))
            self.selectedIDs = selectedIDs
        }

        func toggle(_ id: String) {
            guard eligibleIDs.contains(id) else { return }
            var selected = selectedIDs.wrappedValue
            if selected.remove(id) == nil { selected.insert(id) }
            selectedIDs.wrappedValue = selected
        }
    }

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.pageBackground) private var pageBackground
    @Environment(\.serverSession) private var serverSessionOverride
    /// The item's own server in a combined Home, the active one otherwise (upstream #85).
    private var session: ServerSession { serverSessionOverride ?? dependencies.sessionRegistry.active }
    private var sessionUserID: String? { session.isActive ? appState.activeUser?.id : session.userID }
    @State private var items: [JellyfinItem]
    @State private var favoriteRemovals = FavoriteRemovals()
    @State private var isLoading: Bool
    @State private var selectedItem: JellyfinItem?
    /// How `selectedItem` opens: a card's Play opens its detail page straight into the player.
    @State private var selectedPlays = false
    @State private var selectedPlaysFromBeginning = false
    /// A folder tapped in a folder-browsed library; opens its own grid one level down (upstream #180).
    @State private var selectedFolder: JellyfinItem?
    @State private var showPlayer = false
    @State private var playItem: JellyfinItem?
    @State private var playQueue: [JellyfinItem] = []
    @State private var watchFilter: WatchStatusFilter = .all
    /// Hydrated from LibrarySortStore in init, not .task: the cache hydration below depends on it (a
    /// non-default sort must not paint the cached default order), and .task runs a frame too late.
    @State private var sort: LibrarySort
    #if os(tvOS)
    @Environment(\.focusShellTab) private var focusShellTab
    @Environment(\.shellPageFocusRequest) private var pageFocusRequest
    @Environment(\.shellBarScrollToTop) private var shellScrollToTop
    @FocusState private var libraryPickerFocused: Bool
    @FocusState private var libraryPresetFocus: LibrarySortKey?
    @State private var isSortMenuSelected: Bool
    private let televisionLibraryDefaultSort: LibrarySort
    #endif
    @State private var showSortSheet = false
    /// The filter menu (upstream #252). Not remembered, like the watch choice: a library opens
    /// unfiltered. The panel edits `filterDraft` and the grid adopts it when the panel closes, so
    /// ticking five boxes reloads once.
    @State private var filterSelection = LibraryFilterSelection()
    @State private var filterDraft = LibraryFilterSelection()
    @State private var showFilterSheet = false
    /// Loaded when the menu first opens, then kept for the life of the grid.
    @State private var facets: LibraryFacets?
    @State private var facetsLoading = false
    @State private var facetsRefreshedAt: Date?
    @State private var genreFacetRevision = 0
    /// Presents the single-field sheet that fills the server's empty URL slot (iOS only; tvOS has
    /// no URL editor).
    @State private var showAddURLSheet = false
    @FocusState private var focusedItemID: String?
    /// The plain grid's slots (upstream #86); merged and smart-provider grids keep `items`.
    @State private var store: SparseGridStore
    @FocusState private var focusedSlot: Int?
    /// The reload key the store was started under; a reappear with the same key revalidates instead.
    @State private var storeKey: ReloadKey?
    /// Alphabet rail (upstream #86): letter to slot, against the same query the grid pages.
    @State private var resolver: AlphabetJumpResolver?
    @State private var railBaseQuery: ItemQuery?
    @State private var jumpTask: Task<Void, Never>?
    @State private var gridLetter: String?
    @State private var rejectedLetter: (letter: String, attempt: Int)?
    /// A committed jump's slot. Leaving the rail to the left also moves focus geometrically, and
    /// that move lands after ours, so for half a second any other arrival is sent back here.
    @State private var pendingFocusSlot: Int?
    /// The same redirect for the in-memory grids, keyed by item.
    @State private var pendingFocusKey: String?
    /// A letter resolved before the server total, landed once it arrives (upstream #203).
    @State private var heldLanding: (raw: Int, letter: String, commit: Bool)?
    @State private var scrollPosition = ScrollPosition()
    @State private var gridGeometry = GridScrollGeometry(gridTop: 0, gridWidth: 0, cellHeight: 0, columnMinimum: 0, spacing: 0)
    @Environment(\.dismiss) private var dismiss

    /// Distinguishes "fetch failed, nothing to show" (retry state) from "server says empty".
    @State private var loadFailed = false
    /// Stamped per loadItems run, checked after each await so a superseded run (filter flip, retry) can't write over the newer one.
    @State private var loadGeneration = 0
    @State private var isLoadingMore = false
    /// True once loadMore appended a page this cycle; the refresh keeps appended pages instead of truncating to page 1. Explicit flag, not a prefix heuristic: a page-1 server reorder breaks prefix comparison.
    @State private var didPaginate = false
    @State private var hasCompleteTitleList = false
    @State private var visibleTitleItems: [JellyfinItem] = []
    @State private var titleIndex: LibraryTitleIndex?
    @State private var titleResultsCache = LibraryTitleResultsCache()

    let title: String
    let query: ItemQuery
    /// TMDB watch-provider id: after the studio filter resolves, augment with Jellyseerr's "streaming now" list so studio-tag-less titles surface under their service (Modern Family on Disney+).
    let smartProviderID: Int?
    let smartProviderRegion: String?
    /// Where this grid's results are cached: key + the session that fetched them. nil disables caching entirely; the two never travel apart, so a key cannot be written unscoped.
    let cacheScope: FilterCacheScope?
    /// Where this grid's sort choice is stored (upstream #78); nil hides the control. Streaming-provider
    /// tiles pass nil: their list is merged client-side from two phases, so a server sort would only
    /// order half of it.
    let sortScope: LibrarySortScope?
    /// Playlists grid only: Jellyfin answers IncludeItemTypes=Playlist with audio and video playlists
    /// alike, and `MediaType` on a Playlist is a computed property, so no server-side filter holds
    /// across versions (upstream #73). A music playlist has no detail screen to open, so it is dropped
    /// here instead. nil-tolerant: an unknown media type stays visible.
    let hidesAudioPlaylists: Bool
    /// A combined Home's servers, active first; with more than one the grid pages through all of
    /// them (upstream #85). nil or one entry keeps the single-server path.
    let sources: [HomeSource]?
    /// The root of a pinned library's tab (tvOS) rather than a screen opened from Home: the shell
    /// bar stays, and there is nothing to go back to.
    let isTabRoot: Bool
    let librarySelector: LibraryGridSelector?
    private let usesLibraryFilters: Bool
    let usesMobileBrowseStyle: Bool
    let showsMobileMediaList: Bool
    private let usesBackdropFallback: Bool
    private let titleSelection: TitleSelection?
    #if os(iOS) || os(tvOS)
    @State private var libraryIsScrolling = false
    @State private var scrollMarker: String?
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #endif
    private var usesLibraryHeader: Bool {
        #if os(iOS) || os(tvOS)
        isTabRoot || librarySelector != nil || titleSelection != nil || usesLibraryFilters
        #else
        false
        #endif
    }

    private var usesTabletBar: Bool {
        #if os(iOS)
        MobileBrowseHeader.usesToolbar && !isTabRoot && librarySelector == nil && titleSelection == nil
        #else
        false
        #endif
    }

    #if os(iOS)
    private var gridBarAction: MobileBrowseAction? {
        guard usesTabletBar else { return nil }
        if usesLibraryFilters { return .control(AnyView(libraryFilterMenu)) }
        guard !usesMobileBrowseStyle || showsSortControls || browsesFolders else { return nil }
        return .control(AnyView(HStack(spacing: 8) {
            if !usesMobileBrowseStyle {
                MobileBrowseAction(title: "action.shuffle", symbol: "shuffle", perform: shuffle)
            }
            if showsSortControls {
                MobileBrowseAction(title: "library.sort.action", symbol: "arrow.up.arrow.down") { showSortSheet = true }
            }
            MobileBrowseAction(title: "library.filter.title", symbol: "line.3.horizontal.decrease", perform: openFilterMenu)
                .accessibilityValue(Text(verbatim: String(filterSelection.activeCount)))
        }))
    }
    #endif

    private var libraryContentInset: CGFloat {
        #if os(tvOS)
        if usesLibraryHeader { return 28 }
        #endif
        return metrics.gridInset
    }
    private var showsSortControls: Bool { sortScope != nil || titleSelection != nil || usesLibraryFilters }
    private var usesNeutralSelection: Bool {
        #if os(iOS) || os(tvOS)
        titleSelection != nil
        #else
        false
        #endif
    }
    private var filterTint: Color {
        usesNeutralSelection ? .primary : dependencies.appearancePreferences.effectiveTint
    }
    private var usesLocalTitleOrder: Bool { usesLibraryHeader && sort.key == .title }
    private var isCollectionsLibrary: Bool { query.includeItemTypes == [.boxSet] }
    private var isPlaylistsLibrary: Bool { query.includeItemTypes == [.playlist] }
    @State private var mergedGrid = MergedGridState()
    /// A combined provider grid whose secondary dropped out this round: shown, never cached.
    @State private var combinedIncomplete = false
    private var isMerged: Bool { (sources?.count ?? 0) > 1 }
    private var loadsCompleteList: Bool {
        titleSelection != nil || usesLocalTitleOrder
            || (smartProviderID == nil && (query.genreTagFilter != nil || !filterSelection.taggedGenres.isEmpty))
    }
    /// Every grid that pages one server's list: fixed slots, a page fetched where it is looked at.
    private var usesSparseGrid: Bool {
        !loadsCompleteList && Self.usesSparseGrid(sources: sources, smartProviderID: smartProviderID, query: query)
    }
    private static func usesSparseGrid(sources: [HomeSource]?, smartProviderID: Int?, query: ItemQuery) -> Bool {
        (sources?.count ?? 0) <= 1 && smartProviderID == nil && query.limit != nil && query.genreTagFilter == nil
    }
    /// One level of a folder tree (upstream #180): only `MyMediaLibraries.folderQuery` asks non-recursively.
    private var browsesFolders: Bool { !query.recursive }
    /// Home videos are 16:9 stills, so a folder grid lays out wide cards. Anything else takes the
    /// shape the server reports for its covers (`ArtworkShape`), so a folder of landscape box sets
    /// opens as a landscape grid.
    private var cardStyle: MediaCardStyle {
        if browsesFolders { return .landscape }
        if usesLibraryHeader || usesMobileBrowseStyle { return .poster }
        // The head decides: the shape is the folder's, not each cover's, and reading only the
        // head keeps this off the length of a sparse library.
        let head = usesSparseGrid ? (0..<60).compactMap(store.item(at:)) : Array(items.prefix(60))
        return ArtworkShape.style(for: head, default: .poster)
    }
    /// `style` is read once per body by the caller: `cardStyle` walks 60 items, and calling it per
    /// cell made every focus move cost a few thousand style lookups (BRW-209).
    private func gridImageURL(for item: JellyfinItem, style: MediaCardStyle) -> URL? {
        if browsesFolders { return dependencies.jellyfinImageService.folderBrowseArtworkURL(for: item) }
        return dependencies.jellyfinImageService.posterURL(for: item, maxWidth: ArtworkShape.imageWidth(for: style))
    }

    init(
        title: String,
        query: ItemQuery,
        smartProviderID: Int? = nil,
        smartProviderRegion: String? = nil,
        cacheScope: FilterCacheScope? = nil,
        sortScope: LibrarySortScope? = nil,
        hidesAudioPlaylists: Bool = false,
        sources: [HomeSource]? = nil,
        isTabRoot: Bool = false,
        librarySelector: LibraryGridSelector? = nil,
        usesLibraryFilters: Bool = false,
        usesMobileBrowseStyle: Bool = false,
        initialSort: LibrarySort = .default,
        showsMobileMediaList: Bool = false,
        usesBackdropFallback: Bool = false,
        titleSelection: TitleSelection? = nil
    ) {
        self.isTabRoot = isTabRoot
        self.librarySelector = librarySelector
        self.usesLibraryFilters = usesLibraryFilters
        self.usesMobileBrowseStyle = usesMobileBrowseStyle
        self.showsMobileMediaList = showsMobileMediaList
        self.usesBackdropFallback = usesBackdropFallback
        self.titleSelection = titleSelection
        self.title = title
        self.query = query
        self.smartProviderID = smartProviderID
        self.smartProviderRegion = smartProviderRegion
        self.cacheScope = cacheScope
        self.sortScope = sortScope
        self.hidesAudioPlaylists = hidesAudioPlaylists
        self.sources = sources
        #if os(tvOS)
        let fallback = (isTabRoot || librarySelector != nil || usesLibraryFilters) && query.recursive
            && query.includeItemTypes != [.boxSet] && query.includeItemTypes != [.playlist]
            ? LibrarySort.newest
            : initialSort
        televisionLibraryDefaultSort = fallback
        let storedSort = sortScope.map { LibrarySortStore.sort($0, fallback: fallback) } ?? fallback
        _isSortMenuSelected = State(initialValue: storedSort.selectsMenuOnEntry(isCollection: query.includeItemTypes == [.boxSet]))
        #else
        let storedSort = sortScope.map(LibrarySortStore.sort) ?? initialSort
        #endif
        _sort = State(initialValue: storedSort)
        // Hydrate from FilterCache in init so the first render paints the cached grid; doing it in .task means a frame with isLoading=true first (the brief loading flash on every tap).
        // Only the default sort: the cache holds one order per key, so a custom sort would paint the
        // alphabetical list and then reshuffle it once the fetch lands.
        #if os(iOS) || os(tvOS)
        let localTitles = (isTabRoot || librarySelector != nil || usesLibraryFilters) && storedSort.key == .title
        let firstPaintScope = localTitles ? RussianLibraryTitles.cacheScope(cacheScope) : cacheScope
        #else
        let localTitles = false
        let firstPaintScope = cacheScope
        #endif
        let sparse = !localTitles && Self.usesSparseGrid(sources: sources, smartProviderID: smartProviderID, query: query)
        if let titleSelection {
            _items = State(initialValue: titleSelection.eligibleItems)
            _store = State(initialValue: SparseGridStore(pageSize: query.limit ?? 50))
            _isLoading = State(initialValue: false)
        } else if storedSort == .default,
           let scope = firstPaintScope,
           let cached = FilterCache.shared.homeFilterItems(filterKey: scope.key, identity: scope.identity),
           !cached.isEmpty {
            _items = State(initialValue: sparse ? [] : cached)
            _store = State(initialValue: SparseGridStore(pageSize: query.limit ?? 50, seed: sparse ? cached : []))
            _isLoading = State(initialValue: false)
        } else {
            _items = State(initialValue: [])
            _store = State(initialValue: SparseGridStore(pageSize: query.limit ?? 50))
            _isLoading = State(initialValue: true)
        }
    }

    @Environment(\.horizontalSizeClass) private var hSizeClass
    private var metrics: LayoutMetrics { LayoutMetrics.current(hSizeClass) }

    // Reserve the actual picker, count and filter rows before the server has returned
    // its libraries. This instance has no selection and must never start a grid query.
    private var waitingForLibraries = false

    #if os(iOS)
    static var libraryPlaceholder: Self {
        let selector = LibraryGridSelector(selectedID: "", libraries: [], onSelect: { _ in }, onEdit: {})
        var grid = Self(title: String(localized: "tab.mediaLibrary"), query: ItemQuery(fields: ""),
                        isTabRoot: true, librarySelector: selector)
        grid.waitingForLibraries = true
        return grid
    }
    #endif

    var body: some View {
        if waitingForLibraries {
            normalGrid.disabled(true)
        } else {
            interactiveGrid
        }
    }

    private var interactiveGrid: some View {
        Group {
            #if os(iOS)
            if usesMobileBrowseStyle || usesTabletBar {
                GeometryReader { geometry in
                    scrollGrid(viewportWidth: geometry.size.width, topInset: geometry.safeAreaInsets.top)
                        .ignoresSafeArea(.container, edges: .top)
                        .scrollEdgeEffectHidden(true, for: .top)
                }
                .background { pageBackground.ignoresSafeArea() }
                .mobileBrowseNavigation(title: Text(verbatim: title), action: gridBarAction)
            } else {
                normalGrid
            }
            #else
            normalGrid.background { pageBackground.ignoresSafeArea() }
            #endif
        }
        // On the grid only, so a detail page pushed from here does not inherit it.
        .environment(\.playMediaItem, PlayMediaItemAction { item, fromBeginning in
            selectedPlays = true
            selectedPlaysFromBeginning = fromBeginning
            selectedItem = item
        })
        .overlay {
            if let userID = sessionUserID {
                PlayerLauncher(
                    isPresented: $showPlayer,
                    item: showPlayer ? playItem : nil,
                    startFromBeginning: true,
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
        // iOS keeps the bar: the grid is pushed there, and the bar carries its way back.
        .hidesNavigationBarChrome()
        .hidesShellTabBar(!isTabRoot)
        .detailDestination(item: $selectedItem) { item in
            DetailRouterView(item: item, autoPlay: selectedPlays, autoPlayFromBeginning: selectedPlaysFromBeginning)
        }
        // A tab root's folders take the screen the way a pushed settings page does.
        .navigationDestination(item: $selectedFolder) { folder in
            // The library's sort scope carries down, so one choice orders the whole tree.
            FilteredGridView(
                title: folder.name,
                query: MyMediaLibraries.folderQuery(parentID: folder.id),
                cacheScope: cacheScope.map {
                    FilterCacheScope(key: FilterCacheKey.Home.folder(id: folder.id), identity: $0.identity)
                },
                sortScope: sortScope,
                usesMobileBrowseStyle: true
            )
            .detailCoverPush()
            .hidesShellTabBar(isTabRoot)
        }
        .menuPresentation(isPresented: $showSortSheet) {
            LibrarySortSheet(
                selection: sort,
                tintColor: filterTint,
                onSelect: applySort
            )
        }
        .menuPresentation(isPresented: $showFilterSheet, onDismiss: {
            if filterDraft != filterSelection { filterSelection = filterDraft }
        }) {
            LibraryFilterSheet(
                selection: $filterDraft,
                groups: LibraryFilterGroups.visible(for: query, facets: facets),
                facets: facets,
                isLoadingFacets: facetsLoading,
                tintColor: filterTint,
                fixedHeight: usesLibraryHeader
            )
        }
        // The fix for an off-network server, offered where the failure is (upstream #122).
        .addExternalAddressSheet(isPresented: $showAddURLSheet)
        .onChange(of: reloadKey) { _, _ in
            // Only a result for the exact new query can be shown while the keyed task refreshes it.
            let cached = cachedTitleResults
            items = cached?.items ?? []
            isLoading = cached == nil
            loadFailed = false
            didPaginate = false
            hasCompleteTitleList = cached?.isComplete ?? false
            visibleTitleItems = []
            titleIndex = nil
            mergedGrid.reset()
            store.reset()
            storeKey = nil
            jumpTask?.cancel()
            gridLetter = nil
            rejectedLetter = nil
            pendingFocusSlot = nil
            pendingFocusKey = nil
            heldLanding = nil
            #if os(iOS) || os(tvOS)
            if usesLibraryHeader {
                scrollMarker = nil
            }
            #endif
        }
        .onChange(of: store.knowsTotal) { _, knows in
            guard knows, let held = heldLanding else { return }
            heldLanding = nil
            land(on: held.raw, letter: held.letter, commit: held.commit)
        }
        .onChange(of: focusedSlot) { _, slot in
            if let target = pendingFocusSlot, let slot {
                if slot != target {
                    // Set inside the engine's own transition the assignment is dropped; one turn
                    // of the main actor later it sticks.
                    Task { focusedSlot = target }
                    return
                }
            }
            guard showsRail, let slot, let item = store.item(at: slot) else { return }
            gridLetter = AlphabetIndex.letter(for: item.sortName ?? item.name)
        }
        .onChange(of: focusedItemID) { _, key in
            if let target = pendingFocusKey, let key, key != target {
                Task { focusedItemID = target }
                return
            }
            #if os(tvOS)
            if usesLocalTitleOrder {
                if let key, let item = titleIndex?.item(withKey: key) {
                    gridLetter = RussianLibraryTitles.letter(for: item.name)
                }
                return
            }
            #endif
            guard showsRail, let key, let item = items.first(where: { $0.originKey == key }) else { return }
            gridLetter = AlphabetIndex.letter(for: item.sortName ?? item.name)
        }
        .onChange(of: store.firstPage) { _, state in
            guard usesSparseGrid else { return }
            switch state {
            case .loading:
                break
            case .failed:
                loadFailed = store.slots.isEmpty
                isLoading = false
            case .loaded(let page):
                loadFailed = false
                isLoading = false
                // Same rule as before: only the unfiltered default order feeds init hydration.
                if let scope = cacheScope, watchFilter == .all, filterSelection.isEmpty, sort == .default {
                    FilterCache.shared.setHomeFilterItems(
                        browsable(page), filterKey: scope.key, identity: scope.identity
                    )
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .itemMetadataDidChange)) { _ in
            #if os(iOS) || os(tvOS)
            if usesLibraryHeader { titleResultsCache.invalidate() }
            #endif
            contentRevision &+= 1
        }
        .task(id: reloadKey) {
            await loadItems()
            // No forced first-item focus: the Picker (always rendered) plus each state's own focusable anchor means back never closes the app. Nudging to item 0 was harmful: a Picker switch clears items, dropping focusedItemID to nil, and this keyed task would yank focus off the Picker mid-browse.
        }
        .onReceive(NotificationCenter.default.publisher(for: .favoritePreviewDidChange)) { note in
            guard showsFavorites, let change = note.object as? FavoriteChange else { return }
            favoriteRemovals.apply(change, sessions: dependencies.sessionRegistry)
        }
        .onReceive(NotificationCenter.default.publisher(for: .homeFavoritesDidChange)) { note in
            guard showsFavorites else { return }
            if let change = note.object as? FavoriteChange, !change.isFavorite {
                // Pagination offsets shift after a deletion. Refresh them in place
                // without clearing the grid or jumping to the first row.
                if usesSparseGrid { store.revalidate() }
            } else {
                contentRevision &+= 1
            }
        }
        #if os(iOS) || os(tvOS)
        .task {
            if usesLibraryHeader { await loadFacets() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .homePlayedDidChange).merge(
            with: NotificationCenter.default.publisher(for: .homeFavoritesDidChange),
            NotificationCenter.default.publisher(for: .playbackProgressDidChange),
            NotificationCenter.default.publisher(for: .homeItemDidDelete),
            NotificationCenter.default.publisher(for: .libraryItemDidReplace)
        )) { _ in
            if usesLibraryHeader { titleResultsCache.invalidate() }
        }
        #endif
    }

    @ViewBuilder
    private var normalGrid: some View {
        if usesLibraryHeader || usesMobileBrowseStyle {
            GeometryReader { geometry in scrollGrid(viewportWidth: geometry.size.width) }
        } else {
            scrollGrid()
        }
    }

    @ViewBuilder
    private var classicGridHeader: some View {
        if !usesMobileBrowseStyle && !usesTabletBar {
            classicGridTitle
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, metrics.gridInset)
                .padding(.top, 20)
        }

        // Watch-status filter (upstream #17). Native segmented
        // control per the app's section-picker convention
        // (Catalog tabs, Live TV Guide/Recordings).
        Picker("", selection: $watchFilter) {
            ForEach(WatchStatusFilter.allCases, id: \.self) { filter in
                Text(filter.localizedTitle).tag(filter)
            }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, metrics.gridInset)
        // The rail runs the full height, so the header keeps out of it too.
        .padding(.trailing, showsRail ? Self.railClearance : 0)
        .padding(.top, 8)

        if !usesTabletBar {
            classicGridActions
        }
    }

    private var classicGridActions: some View {
        HStack {
            if !usesMobileBrowseStyle && titleSelection == nil {
                GlassActionButton(title: "action.shuffle", systemImage: "shuffle", action: shuffle)
            }
            if showsSortControls {
                GlassActionButton(
                    title: "library.sort.action",
                    systemImage: "arrow.up.arrow.down",
                    action: { showSortSheet = true }
                )
            }
            // On every grid, streaming tiles included: their two phases are both
            // narrowed, unlike a sort, which could only order one of them.
            GlassActionButton(
                title: "library.filter.title",
                systemImage: "line.3.horizontal.decrease",
                subtitle: filterSelection.isEmpty ? nil : String(filterSelection.activeCount),
                action: openFilterMenu
            )
            Spacer()
        }
        .padding(.horizontal, metrics.gridInset)
        .padding(.trailing, showsRail ? Self.railClearance : 0)
        .padding(.top, 8)
    }

    private var classicGridTitle: some View {
        Text(title).font(.title3.weight(.semibold))
    }

    private func scrollGrid(viewportWidth: CGFloat? = nil, topInset: CGFloat = 0) -> some View {
        let style = cardStyle
        let rows = visibleItems
        let indices = visibleSlots
        let layout = viewportWidth.map { libraryLayout(style: style, viewportWidth: $0) }
        let columns = showsMobileMediaList ? [GridItem(.flexible())]
            : layout?.columns ?? [GridItem(.adaptive(minimum: columnMinimum), spacing: gridSpacing)]
        let contentInset = showsMobileMediaList ? metrics.rowInset : libraryContentInset
        let gridTopPadding: CGFloat = usesLibraryHeader ? 4 : usesMobileBrowseStyle ? 12 : 40
        let scroll = ScrollView {
            VStack(spacing: usesLibraryHeader ? 0 : nil) {
                #if os(iOS) || os(tvOS)
                if usesLibraryHeader {
                    libraryHeader(librarySelector)
                        .opacity(waitingForLibraries ? 0 : 1)
                        .accessibilityHidden(waitingForLibraries)
                        .padding(.top, usesMobileBrowseStyle && !usesTabletBar ? topInset : 0)
                } else if usesMobileBrowseStyle && !usesTabletBar {
                    MobileBrowseHeader(title: Text(verbatim: title))
                        .padding(.horizontal, contentInset)
                        .padding(.top, topInset + 8)
                }
                #else
                if usesMobileBrowseStyle {
                    Text(verbatim: title).font(.largeTitle.bold())
                        .accessibilityAddTraits(.isHeader)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, contentInset)
                        .padding(.top, 16)
                }
                #endif
                if !usesLibraryHeader && (!usesMobileBrowseStyle || showsSortControls || browsesFolders) { classicGridHeader }

                Group {
                    if isLoading {
                        #if os(iOS) || os(tvOS)
                        Group {
                            if showsMobileMediaList { MobileLoadingRows() }
                            else { MobileLoadingGrid(style: style, columns: layout?.columns, spacing: gridSpacing) }
                        }
                        .padding(.horizontal, contentInset)
                        .padding(.trailing, libraryRailInset)
                        .padding(.top, gridTopPadding)
                        #else
                        VStack(spacing: 16) {
                            ProgressView()
                            // Focusable element so Menu button works during loading
                            Button("") { dismiss() }
                                .opacity(0)
                        }
                        .frame(maxWidth: .infinity, minHeight: 400)
                        #endif
                    } else if let state = unreachableState {
                        ServerUnreachableView(
                            state: state,
                            serverName: appState.activeServer?.name ?? "",
                            onAddExternalAddress: ServerUnreachableView.addExternalAddressAction(
                                state: state,
                                server: appState.activeServer,
                                present: { showAddURLSheet = true }
                            ),
                            onRetry: { await retry() },
                            onOpenDownloads: dependencies.downloadStore.items.isEmpty ? nil : { appState.requestedTab = .downloads }
                        )
                        .frame(maxWidth: .infinity, minHeight: 400)
                    } else if usesSparseGrid ? indices.isEmpty : rows.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "film")
                                .font(.system(size: 40))
                                .foregroundStyle(.tertiary)
                            // A filter that matches nothing is not an empty library, and the
                            // way out is right here instead of back up at the Filter button.
                            Text(hasActiveFilter ? "library.filter.noMatch" : "library.empty.message")
                                .foregroundStyle(.secondary)
                            if hasActiveFilter {
                                Button(action: clearFilters) {
                                    Text("library.filter.clearAll")
                                        .font(.body)
                                        .padding(.horizontal, 32)
                                        .padding(.vertical, 12)
                                }
                                .buttonStyle(SettingsTileButtonStyle())
                            } else if !isTabRoot {
                                Button { dismiss() } label: {
                                    Text("common.back")
                                        .font(.body)
                                        .padding(.horizontal, 32)
                                        .padding(.vertical, 12)
                                }
                                .buttonStyle(SettingsTileButtonStyle())
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 400)
                    } else {
                        LazyVGrid(columns: columns, spacing: showsMobileMediaList ? 0 : gridSpacing) {
                            if usesSparseGrid {
                                ForEach(indices, id: \.self) { index in
                                    sparseCell(index, style: style, artworkSize: layout?.artworkSize)
                                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                            if viewportWidth == nil, gridGeometry.cellHeight != height {
                                                gridGeometry.cellHeight = height
                                            }
                                        }
                                        .onAppear { store.slotAppeared(index) }
                                        .onDisappear { store.slotDisappeared(index) }
                                }
                            } else {
                                ForEach(rows, id: \.originKey) { item in
                                    itemCell(item, style: style, isFocused: focusedItemID == item.originKey,
                                             artworkSize: layout?.artworkSize)
                                        .focused($focusedItemID, equals: item.originKey)
                                        .mediaContextMenu(for: item, enabled: titleSelection == nil) { open($0) }
                                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                            if viewportWidth == nil || libraryRailInset > 0, gridGeometry.cellHeight != height {
                                                gridGeometry.cellHeight = height
                                            }
                                        }
                                        .onAppear { loadMoreIfNeeded(after: item) }
                                }
                            }
                            #if os(iOS)
                            if isLoadingMore {
                                ForEach(0..<(showsMobileMediaList ? 1 : (layout?.columns.count ?? 3)), id: \.self) { _ in
                                    cellPlaceholder(style: style, isFocused: false, artworkSize: layout?.artworkSize)
                                }
                            }
                            #endif
                        }
                        #if os(tvOS)
                        .anchorPreference(key: TVLibraryGridBounds.self, value: .bounds) { usesLocalTitleOrder ? $0 : nil }
                        #endif
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.gridSpace)) } action: { frame in
                            guard viewportWidth == nil || libraryRailInset > 0 else { return }
                            gridGeometry.gridTop = frame.minY
                            gridGeometry.gridWidth = frame.width
                            gridGeometry.columnMinimum = layout?.artworkSize.width ?? columnMinimum
                            gridGeometry.spacing = gridSpacing
                        }
                        .padding(.horizontal, contentInset)
                        .padding(.trailing, showsRail ? Self.railClearance : libraryRailInset)
                        .padding(.top, gridTopPadding)
                        .padding(.bottom, usesLibraryHeader ? 30 : 40)
                        #if os(tvOS)
                        .scrollTargetLayout(isEnabled: usesLibraryHeader)
                        .focusSection()
                        #elseif os(iOS)
                        .scrollTargetLayout()
                        .onScrollTargetVisibilityChange(idType: Int.self) { ids in
                            guard !usesLibraryHeader, let top = ids.min(), let item = store.item(at: top) else { return }
                            gridLetter = AlphabetIndex.letter(for: item.sortName ?? item.name)
                        }
                        .onScrollTargetVisibilityChange(idType: String.self) { ids in
                            guard !usesLibraryHeader else { return }
                            let visible = Set(ids)
                            guard let item = items.first(where: { visible.contains($0.originKey) }) else { return }
                            gridLetter = AlphabetIndex.letter(for: item.sortName ?? item.name)
                        }
                        #endif
                        .modifier(GridBadgeEnrichment(
                            sparse: usesSparseGrid, revision: store.loadedRevision,
                            sparseItems: { store.loadedItems }, items: usesLocalTitleOrder ? visibleTitleItems : items
                        ))
                        #if os(iOS)
                        .transition(.asymmetric(insertion: .opacity, removal: .identity))
                        #endif

                        #if !os(iOS)
                        if isLoadingMore {
                            ProgressView()
                                .padding(.bottom, 40)
                        }
                        #endif
                    }
                }
                #if os(iOS) || os(tvOS)
                .environment(\.shimmersLoadingArtwork, usesLibraryHeader && !showsMobileMediaList)
                #endif
                #if os(iOS)
                .mobileLoadingTransition(isLoading)
                #endif
            }
            .frame(width: viewportWidth)
            .padding(.top, usesTabletBar ? topInset : 0)
            .coordinateSpace(.named(Self.gridSpace))
            .hidesSystemScrollIndex(showsRail)
        }
        return Group {
            if usesLibraryHeader || usesMobileBrowseStyle {
                // Only the library tab owns the shell's vertical position. A nested title
                // picker, genre page or folder should never move the bar on the page behind it.
                if isTabRoot {
                    #if os(tvOS)
                    // An initial .top edge on the grid targets its first row and
                    // scrolls the title under the bar. Start at the content origin.
                    scroll.drivesShellBar(position: $scrollPosition)
                        .onChange(of: pageFocusRequest) {
                            // Entering from the tab returns to the header, even after an index jump.
                            if usesLocalTitleOrder { gridLetter = nil }
                        }
                        .onChange(of: shellScrollToTop) {
                            jumpTask?.cancel()
                            pendingFocusKey = nil
                            gridLetter = nil
                        }
                    #else
                    scroll.drivesShellBar()
                    #endif
                } else {
                    #if os(tvOS)
                    scroll.scrollPosition($scrollPosition)
                    #else
                    scroll
                    #endif
                }
            } else {
                scroll.scrollPosition($scrollPosition)
            }
        }
        #if os(iOS) || os(tvOS)
        .onScrollPhaseChange { _, phase in
            if usesLibraryHeader { libraryIsScrolling = phase.isScrolling }
        }
        .onScrollTargetVisibilityChange(idType: Int.self, threshold: 0.35) { ids in
            guard usesLibraryHeader, usesSparseGrid else { return }
            updateScrollMarker(ids.sorted().lazy.compactMap(store.item(at:)).first)
        }
        .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.35) { ids in
            guard usesLibraryHeader, !usesSparseGrid else { return }
            let visible = Set(ids)
            if usesLocalTitleOrder {
                // Cached previews have only a first page until the full index is ready.
                visibleTitleItems = titleIndex?.visible(visible) ?? items.filter { visible.contains($0.originKey) }
                updateScrollMarker(visibleTitleItems.first)
                #if os(tvOS)
                if let key = pendingFocusKey, visible.contains(key) {
                    focusLibraryTitle(key)
                }
                #endif
            } else {
                updateScrollMarker(items.first(where: { visible.contains($0.originKey) }))
            }
        }
        .overlay {
            if usesLibraryHeader && libraryRailInset == 0 { libraryScrollBadge }
        }
        #endif
        .overlay(alignment: .trailing) {
            if showsRail { rail }
        }
        #if os(tvOS)
        .overlayPreferenceValue(TVLibraryGridBounds.self) { anchor in
            if usesLocalTitleOrder, let anchor, let titleIndex, !titleIndex.letters.isEmpty {
                GeometryReader { viewport in
                    TVLibraryAlphabetRail(
                        grid: viewport[anchor], viewport: viewport.size,
                        letters: titleIndex.letters, highlighted: gridLetter ?? scrollMarker,
                        onLetter: { jumpToLibraryLetter($0, commit: false) },
                        onCommit: { jumpToLibraryLetter($0, commit: true) }
                    )
                }
                .ignoresSafeArea(.container, edges: [.trailing, .vertical])
            }
        }
        #endif
    }

    private func shuffle() {
        guard let userID = sessionUserID else { return }
        // Draws from what the filter menu leaves, not the whole library.
        guard let base = menuNarrowed(query, serverID: serverKey) else { return }
        // Shows libraries shuffle episodes across the whole
        // library; everything else keeps its own item types.
        var types = query.includeItemTypes ?? [.movie]
        let showsSeries = types.contains(.series)
        if showsSeries { types = [.episode] }
        if browsesFolders { types = [.video] }
        let throughSeries = showsSeries && !filterSelection.isEmpty
        Task {
            let queue = throughSeries
                ? await VideoShuffleQueue.buildFromSeries(
                    seriesQuery: base, service: session.libraryService, userID: userID)
                : await VideoShuffleQueue.build(
                    parentID: query.parentID,
                    baseQuery: base,
                    itemTypes: types,
                    service: session.libraryService,
                    userID: userID
                )
            guard let first = queue.first else { return }
            playItem = first
            playQueue = queue
            showPlayer = true
        }
    }

    private func applySort(_ newSort: LibrarySort) {
        sort = newSort
        guard let sortScope else { return }
        LibrarySortStore.setSort(newSort, scope: sortScope)
        NotificationCenter.default.post(name: .librarySortDidChange, object: nil)
    }

    private func clearFilters() {
        filterSelection = LibraryFilterSelection()
        filterDraft = filterSelection
        if usesLibraryHeader || titleSelection != nil { watchFilter = .all }
    }

    #if os(iOS) || os(tvOS)
    private var usesTabletLibraryFilters: Bool {
        #if os(tvOS)
        true
        #else
        (librarySelector != nil || usesLibraryFilters) && UIDevice.current.userInterfaceIdiom == .pad
        #endif
    }

    private func libraryHeader(_ selector: LibraryGridSelector?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if usesTabletBar {
                libraryCount
            } else if usesLibraryFilters && usesMobileBrowseStyle {
                MobileBrowseHeader(title: Text(verbatim: title),
                                   action: usesTabletLibraryFilters ? nil : .control(AnyView(libraryFilterMenu)))
                libraryCount
            } else {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        if let selector {
                            selector.titleMenu(title)
                                #if os(tvOS)
                                .focused($libraryPickerFocused)
                                .onFocusMoveUp(isTabRoot ? focusShellTab : nil)
                                .onChange(of: pageFocusRequest) {
                                    if isTabRoot { libraryPickerFocused = true }
                                }
                                #endif
                        } else {
                            Text(verbatim: title).font(.largeTitle.weight(.bold))
                        }
                        libraryCount
                    }
                    Spacer(minLength: 0)
                    if !usesTabletLibraryFilters { libraryFilterMenu }
                }
                .focusSectionCompat()
            }

            if usesTabletLibraryFilters && !usesTabletBar {
                tabletLibraryFilterRow
            } else {
                libraryPresets
            }
        }
        .padding(.horizontal, libraryContentInset)
        .padding(.top, 8)
        .padding(.bottom, 10)
        #if os(tvOS)
        .tint(.primary)
        #endif
    }

    private var libraryCount: some View {
        // Keep the header height fixed while a filter is replacing the result.
        ZStack(alignment: .leading) {
            Text(verbatim: " ").hidden().accessibilityHidden(true)
            if usesSparseGrid, store.knowsTotal, !hidesAudioPlaylists {
                Text("library.mobile.itemCount \(visibleSlots.count)")
            } else if !isLoading, !loadFailed {
                let count = usesSparseGrid ? visibleSlots.count(where: { store.item(at: $0) != nil }) : visibleItems.count
                let partial = (usesSparseGrid && (!store.knowsTotal || store.slots.contains(.pending)))
                    || (loadsCompleteList && !hasCompleteTitleList)
                    || (isMerged && mergedGrid.hasMore)
                Text(partial ? "library.mobile.loadedCount \(count)" : "library.mobile.itemCount \(count)")
            }
        }
        .font(.subheadline.monospacedDigit())
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    private var filterSpacing: CGFloat {
        #if os(tvOS)
        14
        #else
        8
        #endif
    }

    private var libraryPresets: some View {
        HStack(spacing: filterSpacing) {
            libraryPreset("library.mobile.bestUnwatched", key: .rating, watch: .unwatched)
            if !isCollectionsLibrary {
                libraryPreset("library.mobile.new", key: .releaseDate)
                    .layoutPriority(1)
            }
            libraryPreset("library.mobile.alphabetical", key: .title)
                .layoutPriority(1)
        }
    }

    private func libraryPreset(_ title: LocalizedStringKey, key: LibrarySortKey, watch: WatchStatusFilter = .all) -> some View {
        let preset = LibrarySort(key: key, descending: key.startsDescending)
        #if os(tvOS)
        let active = !isSortMenuSelected && sort == preset && watchFilter == watch
        #else
        let active = sort == preset && watchFilter == watch
        #endif
        return Button {
            #if os(tvOS)
            isSortMenuSelected = false
            #endif
            watchFilter = watch
            applySort(preset)
        } label: {
            Text(title)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                #if os(tvOS)
                .modifier(TVLibraryFilterPill(isSelected: active))
                #else
                .modifier(LibraryGlassPill(isSelected: active))
                #endif
        }
        #if os(tvOS)
        .tvIconButtonStyle()
        #else
        .libraryToolbarButtonStyle(showsFocusOutline: false)
        #endif
        .accessibilityAddTraits(active ? .isSelected : [])
        #if os(tvOS)
        .focused($libraryPresetFocus, equals: key)
        .accessibilityIdentifier("library.preset.\(key.rawValue)")
        #endif
    }

    private var tabletLibraryFilterRow: some View {
        #if os(tvOS)
        HStack(spacing: filterSpacing) {
            tabletLibraryFilterControls
            resetLibraryFiltersButton(showsTitle: false)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
        .focusSection()
        .onFocusMoveUp(active: isTabRoot) {
            if librarySelector != nil { libraryPickerFocused = true }
            else { focusShellTab?() }
        }
        .onChange(of: pageFocusRequest) {
            // Pinned tabs have the same controls but no library selector.
            guard isTabRoot, librarySelector == nil else { return }
            libraryPresetFocus = sort.key == .releaseDate && !isCollectionsLibrary ? .releaseDate : .rating
        }
        .onChange(of: watchFilter) { isSortMenuSelected = false }
        .onChange(of: filterSelection) { isSortMenuSelected = false }
        #else
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                tabletLibraryFilterControls
                resetLibraryFiltersButton(showsTitle: true)
            }
            .padding(.vertical, 2)
            .fixedSize(horizontal: true, vertical: false)

            HStack(spacing: 8) {
                ScrollView(.horizontal) {
                    tabletLibraryFilterControls.padding(.vertical, 2)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.hidden)

                resetLibraryFiltersButton(showsTitle: false)
            }
        }
        #endif
    }

    private var tabletLibraryFilterControls: some View {
        let groups = LibraryFilterGroups.visible(for: query, facets: facets)
        let favoritesOnly = filterSelection.states.contains(.favorites)
        return HStack(spacing: filterSpacing) {
            libraryPresets

            tabletFilterMenu("library.filter.group.genres", isSelected: !filterSelection.genres.isEmpty) {
                LibraryNamedFilterOptions(names: facets?.genres ?? [], selection: $filterSelection.genres)
            }
            .disabled(!groups.contains(.genres))
            .accessibilityIdentifier("library.filters.genres")

            #if os(tvOS)
            tabletFilterMenu("library.sort.action", isSelected: isSortMenuSelected) {
                sortMenuOptions
            }
            .accessibilityAddTraits(isSortMenuSelected ? .isSelected : [])
            .accessibilityIdentifier("library.filters.sort")

            televisionWatchFilterButton
            #else
            tabletFilterMenu("library.mobile.watchStatus", isSelected: watchFilter != .all) {
                watchStatusPicker
            }

            tabletFilterMenu("library.sort.action", isSelected: sort != .default) {
                sortMenuOptions
            }
            #endif

            tabletFilterMenu("library.filter.group.videoType", isSelected: !filterSelection.videoTypes.isEmpty) {
                if !filterSelection.videoTypes.isEmpty {
                    Button("library.filter.clearAll") { filterSelection.videoTypes.removeAll() }
                }
                LibraryVideoTypeOptions(types: LibraryVideoTypeFilter.allCases, selection: $filterSelection)
            }
            .disabled(!groups.contains(.videoType))
            .accessibilityIdentifier("library.filters.videoType")

            if query.isFavorite != true {
                Button {
                    filterSelection.states.formSymmetricDifference([.favorites])
                } label: {
                    Image(systemName: favoritesOnly ? "star.fill" : "star")
                        #if os(tvOS)
                        .modifier(TVLibraryFilterPill(color: favoritesOnly ? .yellow : .primary))
                        #else
                        .foregroundStyle(favoritesOnly ? Color.yellow : Color.primary)
                        .modifier(LibraryGlassPill(isSelected: favoritesOnly))
                        #endif
                }
                #if os(tvOS)
                .tvIconButtonStyle()
                #else
                .libraryToolbarButtonStyle(showsFocusOutline: false)
                #endif
                .accessibilityLabel(Text("library.filter.favorites"))
                .accessibilityAddTraits(favoritesOnly ? .isSelected : [])
                .accessibilityIdentifier("library.favorites")
            }
        }
    }

    #if os(tvOS)
    private var televisionWatchFilterButton: some View {
        let symbol = switch watchFilter {
        case .all: "eye"
        case .watched: "eye.fill"
        case .unwatched: "eye.slash"
        }
        return Button {
            watchFilter = watchFilter == .watched ? .unwatched : .watched
        } label: {
            Image(systemName: symbol)
                .modifier(TVLibraryFilterPill(isSelected: watchFilter != .all))
        }
        .tvIconButtonStyle()
        .accessibilityLabel(Text("library.mobile.watchStatus"))
        .accessibilityValue(Text(watchFilter.localizedTitle))
        .accessibilityAddTraits(watchFilter == .all ? [] : .isSelected)
        .accessibilityIdentifier("library.filters.watchStatus")
    }
    #endif

    private func resetLibraryFiltersButton(showsTitle: Bool) -> some View {
        Button {
            clearFilters()
            #if os(tvOS)
            isSortMenuSelected = televisionLibraryDefaultSort.selectsMenuOnEntry(isCollection: isCollectionsLibrary)
            if sort != televisionLibraryDefaultSort { applySort(televisionLibraryDefaultSort) }
            #else
            if sort != .default { applySort(.default) }
            #endif
        } label: {
            #if os(tvOS)
            Image(systemName: "arrow.counterclockwise")
                .modifier(TVLibraryFilterPill())
            #else
            Group {
                if showsTitle {
                    Text("library.filter.reset").lineLimit(1)
                } else {
                    Image(systemName: "arrow.counterclockwise")
                }
            }
            .modifier(LibraryGlassPill())
            .fixedSize(horizontal: true, vertical: false)
            #endif
        }
        #if os(tvOS)
        .tvIconButtonStyle()
        #else
        .libraryToolbarButtonStyle(showsFocusOutline: false)
        .disabled(!hasActiveFilter && sort == .default)
        #endif
        .accessibilityLabel(Text("library.filter.clearAll"))
        .accessibilityIdentifier("library.filters.reset")
    }

    private func tabletFilterMenu<Content: View>(
        _ title: LocalizedStringKey, isSelected: Bool, @ViewBuilder content: () -> Content
    ) -> some View {
        Menu(content: content) {
            HStack(spacing: 6) {
                Text(title)
                    .lineLimit(1)
                    #if os(tvOS)
                    .minimumScaleFactor(0.65)
                    #endif
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            #if os(tvOS)
            .modifier(TVLibraryFilterPill(isSelected: isSelected))
            #else
            .modifier(LibraryGlassPill(isSelected: isSelected))
            .fixedSize(horizontal: true, vertical: false)
            #endif
        }
        #if os(tvOS)
        .menuStyle(.button)
        .tvIconButtonStyle()
        #else
        .libraryToolbarButtonStyle(showsFocusOutline: false)
        #endif
        .accessibilityLabel(Text(title))
    }

    private var watchStatusPicker: some View {
        LibraryWatchStatusPicker(selection: $watchFilter)
    }

    private var sortMenuOptions: some View {
        #if os(tvOS)
        let shuffleAction: (() -> Void)? = titleSelection == nil ? { shuffle() } : nil
        return LibrarySortMenuOptions(sort: sort, onSelect: applyMenuSort, onShuffle: shuffleAction)
        #else
        return LibrarySortMenuOptions(sort: sort, onSelect: applyMenuSort)
        #endif
    }

    private func applyMenuSort(_ sort: LibrarySort) {
        #if os(tvOS)
        isSortMenuSelected = true
        #endif
        applySort(sort)
    }

    private var libraryFilterMenu: some View {
        let groups = LibraryFilterGroups.visible(for: query, facets: facets)
        return Menu {
            LibraryCompactFilterOptions(watch: $watchFilter, selection: $filterSelection, groups: groups,
                                        genres: facets?.genres ?? [], sort: showsSortControls ? sort : nil,
                                        onSort: applyMenuSort, onOpenAll: openFilterMenu, onClear: clearFilters) {
                EmptyView()
            }
        } label: {
            Label("library.mobile.filters", systemImage: "line.3.horizontal.decrease")
                .modifier(LibraryGlassPill(isSelected: hasActiveFilter))
                .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("library.filters")
    }

    #endif

    #if os(iOS) || os(tvOS)
    private func updateScrollMarker(_ item: JellyfinItem?) {
        scrollMarker = item.flatMap { item in
            switch sort.key {
            case .title:
                RussianLibraryTitles.letter(for: item.name)
            case .releaseDate:
                item.premiereDate.map { String($0.prefix(4)) } ?? item.productionYear.map(String.init)
            case .dateAdded:
                JellyfinDate.parse(item.dateCreated)?.formatted(.dateTime.month(.abbreviated).year().locale(locale))
            case .rating:
                item.communityRating?.formatted(.number.precision(.fractionLength(1)).locale(locale))
            case .runtime:
                item.runTimeTicks.flatMap { $0 > 0 ? $0.ticksToDurationDisplay : nil }
            }
        }
    }

    private var libraryScrollBadge: some View {
        GeometryReader { geometry in
            if let scrollMarker, libraryIsScrolling {
                Text(verbatim: scrollMarker)
                    .font(.title3.weight(.bold).monospacedDigit())
                    .contentTransition(sort.key == .title ? .interpolate : .numericText())
                    .padding(.horizontal, 13)
                    .frame(minWidth: 46, minHeight: 42)
                    .glassEffect(.regular, in: .capsule)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.trailing, 8)
                    .padding(.top, geometry.size.height * 0.24)
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: scrollMarker)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.20), value: libraryIsScrolling)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
    #endif

    /// What the grid shows instead of a grid, off the same verdict Home reads (upstream #122).
    ///
    /// This screen used to render "Couldn't reach your server. Check the connection and try again.",
    /// the exact sentence #122 removed from Home and did not reach here. Off Wi-Fi it is not merely
    /// vague, it is a wrong lead: the connection is fine, the address is the problem, and it sends
    /// the reader to restart a router they are nowhere near.
    private var unreachableState: ServerReachability? {
        appState.serverReachability.blockingState(
            hasContent: usesSparseGrid ? !store.slots.isEmpty : !items.isEmpty,
            loadFailedEntirely: loadFailed
        )
    }

    /// Decided from the cached seed too, so a revisit draws the rail and its clearance from the
    /// first frame (upstream #203); `land` is what waits for the server total.
    private var showsRail: Bool {
        !usesLibraryHeader && !usesMobileBrowseStyle
            && AlphabetIndex.showsRail(sortKey: sort.key, total: usesSparseGrid ? store.slots.count : items.count)
    }

    // Reserve room while the index loads, so completing a page cannot resize
    // every poster or move the last column underneath the rail.
    private var libraryRailInset: CGFloat {
        #if os(tvOS)
        usesLocalTitleOrder ? 48 : 0
        #else
        0
        #endif
    }

    private var hasActiveFilter: Bool {
        !filterSelection.isEmpty || ((usesLibraryHeader || titleSelection != nil) && watchFilter != .all)
    }

    private var gridSpacing: CGFloat {
        #if os(tvOS)
        if usesLibraryHeader { return 24 }
        #endif
        return usesLibraryHeader || usesMobileBrowseStyle ? (hSizeClass == .compact ? 12 : 16) : metrics.gridSpacing
    }

    private func libraryLayout(style: MediaCardStyle, viewportWidth: CGFloat) -> (columns: [GridItem], artworkSize: CGSize) {
        // The header, loading state and grid share the scroll viewport's width.
        let contentWidth = max(1, viewportWidth - 2 * libraryContentInset - libraryRailInset)
        #if os(tvOS)
        let minimum = metrics.gridColumnMinimum(for: style, cardScale: dependencies.appearancePreferences.cardScale)
        let count = max(1, min(6, GridScrollGeometry.columns(width: contentWidth, minimum: minimum, spacing: gridSpacing)))
        #else
        let scale = style == .poster ? 1 : dependencies.appearancePreferences.cardScale
        let usesThreeColumns = hSizeClass == .compact && style == .poster
            && contentWidth > 2 * gridSpacing
        let minimum = metrics.gridColumnMinimum(for: style, cardScale: scale)
        let count = usesThreeColumns ? 3
            : max(1, GridScrollGeometry.columns(width: contentWidth, minimum: minimum, spacing: gridSpacing))
        #endif
        let width = (contentWidth - CGFloat(count - 1) * gridSpacing) / CGFloat(count)
        let baseSize = metrics.size(for: style)
        let columns = Array(repeating: GridItem(.fixed(width), spacing: gridSpacing), count: count)
        return (columns, CGSize(width: width, height: width * baseSize.height / baseSize.width))
    }

    /// Measured against the grid's own width, which already excludes the rail's clearance, so the
    /// rail never costs a column.
    private var columnMinimum: CGFloat {
        GridScrollGeometry.columnMinimum(
            base: metrics.gridColumnMinimum(for: cardStyle, cardScale: dependencies.appearancePreferences.cardScale),
            width: gridGeometry.gridWidth,
            reserved: showsRail ? Self.railClearance : 0,
            spacing: gridSpacing
        )
    }

    nonisolated private static let gridSpace = "FilteredGridView.content"
    /// Room above the landed row for the focused card's lift.
    private static let jumpTopMargin: CGFloat = 40

    #if os(tvOS)
    private static let railClearance: CGFloat = 48

    private func jumpToLibraryLetter(_ letter: String, commit: Bool) {
        jumpTask?.cancel()
        pendingFocusKey = nil
        jumpTask = Task {
            if !commit { try? await Task.sleep(for: .milliseconds(160)) }
            guard !Task.isCancelled, let index = titleIndex, let position = index.firstPosition(for: letter) else { return }
            let key = index.items[position].originKey
            gridLetter = letter
            if commit { pendingFocusKey = key }
            // Align just the vertical axis. Centering an item by ID would
            // also shift its column sideways into the index on tvOS.
            if let top = gridGeometry.rowTop(forPosition: position) {
                scrollPosition.scrollTo(y: max(0, top - Self.jumpTopMargin))
            }
            guard commit else { return }
            // The first poster can be outside the lazy grid. When it mounts,
            // visibility completes the transfer. An already visible row won't
            // send another visibility change.
            if visibleTitleItems.contains(where: { $0.originKey == key }) {
                focusLibraryTitle(key)
            }
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled, pendingFocusKey == key { pendingFocusKey = nil }
        }
    }

    private func focusLibraryTitle(_ key: String) {
        deferOnMain {
            guard pendingFocusKey == key else { return }
            focusedItemID = key
            pendingFocusKey = nil
        }
    }
    #else
    private static let railClearance: CGFloat = 24
    #endif

    private var rail: some View {
        AlphabetRail(
            letters: AlphabetIndex.railLetters(descending: sort.descending),
            highlighted: gridLetter,
            rejected: rejectedLetter,
            onLetter: { jump(to: $0, commit: false) },
            onCommit: { jump(to: $0, commit: true) }
        )
        .padding(.trailing, metrics.gridInset / 2)
        #if os(iOS)
        // The cover's close button sits in the top trailing corner; the rail starts below it.
        .padding(.top, 56)
        #endif
    }

    /// A settled letter scrolls the grid to its first slot; a commit also moves focus there. The
    /// slot's page is pushed to the front, so only the destination is fetched.
    private func jump(to letter: String, commit: Bool) {
        jumpTask?.cancel()
        heldLanding = nil
        guard usesSparseGrid else {
            jumpInLoadedItems(to: letter, commit: commit)
            return
        }
        // A commit on a letter already resolved lands now, ahead of the focus engine's own move
        // off the rail; anything else waits for the count.
        if commit, let raw = resolver?.cachedSlot(for: letter, descending: sort.descending) {
            land(on: raw, letter: letter, commit: true)
            return
        }
        jumpTask = Task {
            if !commit {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
            }
            guard let resolver, let base = railBaseQuery else { return }
            guard let raw = await resolver.slot(for: letter, base: base, descending: sort.descending) else {
                if !Task.isCancelled {
                    rejectedLetter = (letter, (rejectedLetter?.attempt ?? 0) + 1)
                }
                return
            }
            guard !Task.isCancelled else { return }
            land(on: raw, letter: letter, commit: commit)
        }
    }

    /// The in-memory grids: find the letter among the loaded titles, and a combined grid pages on
    /// until it shows up or the servers run dry. A jump to Z in a big combined library therefore
    /// loads everything before it, once; the way back is instant.
    private func jumpInLoadedItems(to letter: String, commit: Bool) {
        jumpTask = Task {
            if !commit {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
            }
            var position = loadedPosition(of: letter)
            while position == nil, canLoadMore, !Task.isCancelled {
                guard !isLoadingMore else {
                    try? await Task.sleep(for: .milliseconds(50))
                    continue
                }
                let before = items.count
                isLoadingMore = true
                await loadMore()
                guard items.count > before else { break }
                position = loadedPosition(of: letter)
            }
            guard !Task.isCancelled else { return }
            guard let position else {
                rejectedLetter = (letter, (rejectedLetter?.attempt ?? 0) + 1)
                return
            }
            gridLetter = letter
            if let rowTop = gridGeometry.rowTop(forPosition: position) {
                scrollPosition.scrollTo(y: max(0, rowTop - Self.jumpTopMargin))
            }
            guard commit else { return }
            let key = items[position].originKey
            #if os(tvOS)
            pendingFocusKey = key
            Task {
                try? await Task.sleep(for: .milliseconds(500))
                if pendingFocusKey == key { pendingFocusKey = nil }
            }
            #endif
            focusedItemID = key
        }
    }

    private func loadedPosition(of letter: String) -> Int? {
        AlphabetIndex.firstPosition(of: letter, in: items.map { $0.sortName ?? $0.name }, descending: sort.descending)
    }

    private func land(on raw: Int, letter: String, commit: Bool) {
        // A cached seed is only the first page, so a slot past it would clamp to its end.
        guard store.knowsTotal else {
            heldLanding = (raw, letter, commit)
            return
        }
        guard let slot = store.visibleIndex(atOrAfter: raw) else { return }
        store.prioritize(slot: slot)
        gridLetter = letter
        if let position = store.visibleIndices.firstIndex(of: slot),
           let rowTop = gridGeometry.rowTop(forPosition: position) {
            // The vertical axis alone, so the grid never slides sideways (see GridScrollGeometry).
            scrollPosition.scrollTo(y: max(0, rowTop - Self.jumpTopMargin))
        }
        guard commit else { return }
        #if os(tvOS)
        pendingFocusSlot = slot
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            if pendingFocusSlot == slot { pendingFocusSlot = nil }
        }
        #endif
        focusedSlot = slot
    }

    private var showsFavorites: Bool {
        query.isFavorite == true || filterSelection.states.contains(.favorites)
    }

    private var visibleItems: [JellyfinItem] {
        guard showsFavorites, !favoriteRemovals.isEmpty else { return items }
        return items.filter { !favoriteRemovals.contains($0, defaultServer: serverKey) }
    }

    private var visibleSlots: [Int] {
        guard showsFavorites, !favoriteRemovals.isEmpty else { return store.visibleIndices }
        return store.visibleIndices.filter { index in
            guard let item = store.item(at: index) else { return true }
            return !favoriteRemovals.contains(item, defaultServer: serverKey)
        }
    }

    private func open(_ item: JellyfinItem) {
        if item.type == .folder {
            selectedFolder = item
        } else {
            selectedPlays = false
            selectedItem = item
        }
    }

    /// A slot's card, or its placeholder until the page lands. Both focusable under the slot index,
    /// so focus survives the swap and a jump can land before the page has.
    @ViewBuilder
    private func sparseCell(_ index: Int, style: MediaCardStyle, artworkSize: CGSize?) -> some View {
        if let item = store.item(at: index) {
            itemCell(item, style: style, isFocused: focusedSlot == index, artworkSize: artworkSize)
                .focused($focusedSlot, equals: index)
                .mediaContextMenu(for: item) { open($0) }
        } else {
            Button {} label: {
                cellPlaceholder(style: style, isFocused: focusedSlot == index, artworkSize: artworkSize)
            }
            .buttonStyle(GridCardButtonStyle())
            .focused($focusedSlot, equals: index)
        }
    }

    @ViewBuilder
    private func itemCell(_ item: JellyfinItem, style: MediaCardStyle, isFocused: Bool, artworkSize: CGSize?) -> some View {
        if let titleSelection {
            let selected = titleSelection.selectedIDs.wrappedValue.contains(item.id)
            FocusableCard(action: { titleSelection.toggle(item.id) }) { focused in
                gridCard(item, style: style, isFocused: focused, artworkSize: artworkSize)
                    .overlay(alignment: .topTrailing) {
                        if selected { MediaCardSelectionMark(isNeutral: usesNeutralSelection) }
                    }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: item.name))
            .accessibilityAddTraits([.isButton, selected ? .isSelected : []])
            .accessibilityAction { titleSelection.toggle(item.id) }
            .accessibilityIdentifier("library.pick.\(item.id)")
        } else {
            navigationCell(item, style: style, isFocused: isFocused, artworkSize: artworkSize)
        }
    }

    @ViewBuilder
    private func navigationCell(_ item: JellyfinItem, style: MediaCardStyle, isFocused: Bool, artworkSize: CGSize?) -> some View {
        #if os(iOS)
        if showsMobileMediaList {
            let images = dependencies.jellyfinImageService
            MobileBrowseMediaRow(item: item, imageURL: images.backdropURL(for: item, maxWidth: ImageWidth.wideCard),
                                 fallbackURL: images.posterURL(for: item, maxWidth: ImageWidth.wideCard), onOpen: open)
        } else {
            gridButton(item, style: style, isFocused: isFocused, artworkSize: artworkSize)
        }
        #else
        gridButton(item, style: style, isFocused: isFocused, artworkSize: artworkSize)
        #endif
    }

    private func gridButton(_ item: JellyfinItem, style: MediaCardStyle, isFocused: Bool, artworkSize: CGSize?) -> some View {
        Button { open(item) } label: {
            gridCard(item, style: style, isFocused: isFocused, artworkSize: artworkSize)
        }
        .buttonStyle(GridCardButtonStyle())
    }

    @ViewBuilder
    private func cellPlaceholder(style: MediaCardStyle, isFocused: Bool, artworkSize: CGSize?) -> some View {
        #if os(iOS)
        if showsMobileMediaList {
            MobileLoadingRows(rows: 1).padding(.vertical, 10)
        } else {
            PlaceholderCard(style: style, isFocused: isFocused, artworkSize: artworkSize, presentation: cardPresentation)
        }
        #else
        PlaceholderCard(style: style, isFocused: isFocused, artworkSize: artworkSize, presentation: cardPresentation)
        #endif
    }

    private var cardPresentation: MediaCardPresentation {
        if isPlaylistsLibrary || (browsesFolders && usesMobileBrowseStyle) { return .standard }
        if usesLibraryHeader && !usesLibraryFilters { return .artworkWithBadges }
        return usesMobileBrowseStyle ? .artworkOnly : .standard
    }

    private func gridCard(_ item: JellyfinItem, style: MediaCardStyle, isFocused: Bool, artworkSize: CGSize?) -> some View {
        MediaCard(
            item: item,
            imageURL: gridImageURL(for: item, style: style),
            fallbackURL: usesBackdropFallback ? dependencies.jellyfinImageService.backdropURL(
                for: item, maxWidth: ArtworkShape.imageWidth(for: style)) : nil,
            style: style,
            isFocused: isFocused,
            presentation: cardPresentation,
            artworkSize: artworkSize
        )
        .overlay {
            if usesLibraryHeader, item.type == .folder {
                Text(item.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(9)
                    .background {
                        LinearGradient(colors: [.clear, .black.opacity(0.86)], startPoint: .top, endPoint: .bottom)
                    }
                    .frame(maxHeight: .infinity, alignment: .bottomLeading)
                    .clipShape(RoundedRectangle(cornerRadius: MediaCardPresentation.artworkWithBadges.cornerRadius(for: style)))
                    .accessibilityHidden(true)
            }
        }
    }

    /// Re-probe before re-fetching, else the reload runs against the same stale verdict and paints
    /// this screen straight back.
    ///
    /// Only the probe is awaited, and no loading flag is raised. The fetch behind it needs the full
    /// round of request timeouts to give up on a server that is still down, so a Retry that waited
    /// for it would spin for minutes, which is the bug this screen exists to remove.
    private func retry() async {
        await dependencies.retryAfterFailure()
        Task { await loadItems() }
    }

    /// Phase-1 (studio match), kept separate from `items` so the augment refresh rebuilds the merged grid without re-running the studio query.
    @State private var studioItems: [JellyfinItem] = []

    /// The resolved TMDB watch-provider augment (phase 2), reused on a reappear instead of
    /// re-running the 10 000-item scan (upstream #68, the biggest request the app makes) and the
    /// ~10 Seerr calls that built it (Audit 2026-09-25 BROWSE-6). A NavigationStack push/pop through
    /// this grid's own navigationDestination re-fires `.task(id: reloadKey)` with an unchanged key
    /// (the same quirk HomeView.swift:24 documents against), and the augment does not change between
    /// two detail visits, or across a sort change: only the watch filter narrows it.
    @State private var cachedPhase2Items: [JellyfinItem] = []
    /// The narrowing `cachedPhase2Items` was resolved under; nil until the first resolve lands.
    @State private var phase2CacheFilter: Phase2Filter?

    /// Both filters narrow phase 2 on the server, so a cached resolve belongs to both.
    struct Phase2Filter: Equatable {
        let watch: WatchStatusFilter
        let menu: LibraryFilterSelection
    }

    private var phase2Filter: Phase2Filter { Phase2Filter(watch: watchFilter, menu: filterSelection) }

    /// Anything that invalidates the loaded page set: a filter flip, a menu change and a sort change
    /// need the same reset (grid, pagination cursor, end marker) before the keyed task refetches.
    /// The alphabet rail counts against the query built under this key, so it follows too.
    @State private var contentRevision = 0

    private struct ReloadKey: Equatable {
        let filter: WatchStatusFilter
        let menu: LibraryFilterSelection
        let sort: LibrarySort
        let titleScope: FilterCacheScope?
        let genreFacetRevision: Int
        let contentRevision: Int
        let searchTerm: String?
    }

    private var reloadKey: ReloadKey {
        ReloadKey(filter: watchFilter, menu: filterSelection, sort: sort,
                  titleScope: usesLocalTitleOrder ? cacheScope : nil,
                  genreFacetRevision: filterSelection.genres.isEmpty ? 0 : genreFacetRevision,
                  contentRevision: contentRevision,
                  searchTerm: query.searchTerm)
    }

    /// The single-server grid's key into `facets.byServer`.
    private var serverKey: String { session.server?.id ?? "" }

    /// `base` narrowed by the menu for one server; nil when that server cannot match at all.
    private func menuNarrowed(_ base: ItemQuery, serverID: String) -> ItemQuery? {
        guard !filterSelection.isEmpty else { return base }
        let serverFacets = facets?.byServer[serverID]
        let fallback = serverFacets == nil && !filterSelection.genres.isEmpty
            ? facets?.fallbackGenreNames(for: filterSelection.genres) : nil
        return filterSelection.applied(to: base, facets: serverFacets, genreFallback: fallback)
    }

    private var cachedTitleResults: LibraryTitleResultsCache.Result? {
        guard usesLocalTitleOrder, let userID = sessionUserID,
              let key = titleRequest(query: gridQuery, userID: userID).cacheKey else { return nil }
        return titleResultsCache[key]
    }

    private func openFilterMenu() {
        filterDraft = filterSelection
        showFilterSheet = true
        Task { await loadFacets() }
    }

    /// Hydrate genre choices from disk while the facet endpoints refresh the current library.
    private func loadFacets() async {
        guard !facetsLoading else { return }
        if let facetsRefreshedAt, Date.now.timeIntervalSince(facetsRefreshedAt) < HomeViewModel.refreshStaleSeconds { return }
        guard let userID = sessionUserID else { return }
        facetsLoading = true
        defer { facetsLoading = false }
        let profile = appState.profileKey
        let scope = FacetScope(query: query)
        let local = HomeSource(serverID: serverKey, serverName: "", userID: userID,
                               libraryService: session.libraryService, isActive: true)
        let sources = isMerged ? self.sources ?? [local] : [local]
        let cache = FilterCache.shared
        // A non-recursive folder tree can have thousands of distinct scopes.
        let cachesCatalog = scope.recursive || isTabRoot
        if facets == nil && cachesCatalog {
            let cached: [(String, ServerFacets)] = sources.compactMap { source in
                let identity = CacheIdentity(serverID: source.serverID, userID: source.userID)
                return cache.genreCatalog(identity: identity, scope: scope).map {
                    (source.serverID, ServerFacets(genreCatalog: $0))
                }
            }
            if !cached.isEmpty { facets = LibraryFacets.merge(cached) }
        }
        let outcomes = await SourceFanOut.collect(sources, deadline: .seconds(4)) { source in
            try await source.libraryService.getFilterFacets(userID: source.userID, scope: scope)
        }
        guard !Task.isCancelled, appState.profileKey == profile, sessionUserID == userID, serverKey == local.serverID else { return }

        var servers = facets?.byServer ?? [:]
        var answered = false
        let mediaTypes = scope.includeItemTypes ?? [.movie, .series]
        for (source, outcome) in zip(sources, outcomes) {
            guard case .value(var fresh) = outcome else { continue }
            let identity = CacheIdentity(serverID: source.serverID, userID: source.userID)
            let tagged = mediaTypes.contains { $0 == .movie || $0 == .series } ? GenreFilter.taggedGenres(in: fresh.tags) : []
            let input = GenreCatalogSource(originals: fresh.genreSources, taggedGenres: tagged)
            fresh.genreCatalog = cachesCatalog
                ? cache.prepareGenreCatalog(input, identity: identity, scope: scope) : input.catalog()
            servers[source.serverID] = fresh
            answered = true
        }
        guard answered else { return }
        let merged = LibraryFacets.merge(sources.compactMap { source in
            servers[source.serverID].map { (source.serverID, $0) }
        })
        if facets?.byServer.mapValues(\.genreCatalog) != merged.byServer.mapValues(\.genreCatalog) {
            genreFacetRevision &+= 1
        }
        facets = merged
        facetsRefreshedAt = Date.now
    }

    /// Narrowing the server cannot express. On the sparse grid the same rule hides a slot instead
    /// (`SparseGridStore` keeps the server's count).
    private func browsable(_ items: [JellyfinItem]) -> [JellyfinItem] {
        if let titleSelection { return items.filter { titleSelection.eligibleIDs.contains($0.id) } }
        return hidesAudioPlaylists ? items.filter { !$0.isAudioPlaylist } : items
    }

    /// Whether a load can skip the 10 000-item scan and the Seerr watch-provider calls and reuse
    /// what the last full load resolved into `cachedPhase2Items` (Audit 2026-09-25 BROWSE-6): only
    /// for a smart-provider tile (the two-phase augment only exists there), and only when the cached
    /// resolve belongs to the SAME watch filter and filter menu, since both narrow both phases server-side.
    static func canReuseCachedPhase2(
        smartProviderID: Int?, cacheFilter: Phase2Filter?, currentFilter: Phase2Filter
    ) -> Bool {
        smartProviderID != nil && cacheFilter == currentFilter
    }

    /// Both provider phases and the alphabetical grid send the watch filter to Jellyfin.
    private var gridQuery: ItemQuery {
        var effectiveQuery = sort.applied(to: query, libraryDate: usesLibraryHeader ? .now : nil)
        if let filter = watchFilter.jellyfinFilter {
            effectiveQuery.filters = [filter]
        }
        return effectiveQuery
    }

    private func loadItems() async {
        guard let userID = sessionUserID else { return }
        loadGeneration += 1
        let generation = loadGeneration

        if let titleSelection, sort.key == .title, watchFilter == .all, filterSelection.isEmpty {
            let key = reloadKey
            let candidates = titleSelection.eligibleItems
            let term = key.searchTerm
            let descending = key.sort.descending
            let index = await Task.detached(priority: .userInitiated) {
                let eligible = if let term {
                    candidates.filter { $0.name.localizedCaseInsensitiveContains(term)
                        || $0.originalTitle?.localizedCaseInsensitiveContains(term) == true }
                } else {
                    candidates
                }
                return LibraryTitleIndex(eligible, descending: descending)
            }.value
            guard !Task.isCancelled, generation == loadGeneration, key == reloadKey else { return }
            titleIndex = index
            items = index.items
            hasCompleteTitleList = true
            loadFailed = false
            isLoading = false
            return
        }

        // The persistent cache seeds an unfiltered first paint.
        let isWatchFiltered = watchFilter != .all || !filterSelection.isEmpty
        let watchAndSortQuery = gridQuery

        if loadsCompleteList {
            await loadCompleteItems(query: watchAndSortQuery, userID: userID, generation: generation)
            return
        }

        // A reappear with an already-resolved augment for this filter: skip the scan below and the
        // Seerr calls behind refreshWatchProviderAugment entirely (BROWSE-6).
        let reusePhase2 = Self.canReuseCachedPhase2(
            smartProviderID: smartProviderID, cacheFilter: phase2CacheFilter, currentFilter: phase2Filter
        )

        if usesSparseGrid {
            // Same key: a reappear or a retry. Revalidate in place, even after a failure, so the grid
            // and its focus stay; counts may have moved (a title just watched under Unwatched).
            if storeKey == reloadKey {
                store.revalidate()
                resolver?.reset()
                return
            }
            let service = session.libraryService
            let seed = storeKey == nil ? store.loadedItems : []
            storeKey = reloadKey
            guard let effectiveQuery = menuNarrowed(watchAndSortQuery, serverID: serverKey) else {
                // Nothing in this library can match (a picked genre it does not have).
                store.start(fetch: { _, _ in JellyfinItemsResponse(items: [], totalRecordCount: 0) }, isHidden: { _ in false }, seed: [])
                railBaseQuery = nil
                return
            }
            railBaseQuery = effectiveQuery
            resolver = AlphabetJumpResolver(count: { query in
                try await service.getItems(userID: userID, query: query).totalRecordCount
            })
            store.start(
                fetch: { [effectiveQuery] start, limit in
                    var page = effectiveQuery
                    page.startIndex = start
                    page.limit = limit
                    return try await service.getItems(userID: userID, query: page)
                },
                isHidden: { [hidesAudioPlaylists] in hidesAudioPlaylists && $0.isAudioPlaylist },
                seed: seed
            )
            return
        }

        // A combined Home's genre or studio grid: every server, one sort order (upstream #85).
        if isMerged, smartProviderID == nil, let sources {
            let outcome = await mergedGrid.load(
                sources: MergedPager.sources(from: sources) { menuNarrowed(watchAndSortQuery, serverID: $0.serverID) },
                sort: sort, pageSize: query.limit ?? 50, filter: browsable)
            guard !Task.isCancelled, generation == loadGeneration else { return }
            switch outcome {
            case .kept:
                break
            case .failed:
                loadFailed = items.isEmpty
            case .replaced(let cacheable):
                loadFailed = false
                if items.map(\.originKey) != mergedGrid.items.map(\.originKey) { items = mergedGrid.items }
                if cacheable, let scope = cacheScope, !isWatchFiltered, sort == .default {
                    FilterCache.shared.setHomeFilterItems(mergedGrid.items, filterKey: scope.key, identity: scope.identity)
                }
            }
            isLoading = false
            return
        }

        let phase1Response: JellyfinItemsResponse?
        let allItems: [JellyfinItem]?
        var combinedTmdbMap: [String: JellyfinItem]?
        if isMerged, let sources, smartProviderID != nil {
            // A combined Home's provider tile: both phases from every server (upstream #85).
            let libraryQuery = ProviderMatchMerging.libraryScanQuery(watchFilter: watchFilter.jellyfinFilter)
            let combined = await CombinedProviderMatch.fetch(
                sources: sources,
                studioQuery: { menuNarrowed(watchAndSortQuery, serverID: $0.serverID) },
                libraryQuery: reusePhase2 ? nil : { menuNarrowed(libraryQuery, serverID: $0.serverID) },
                studioDeadline: .seconds(4), scanDeadline: .seconds(20))
            phase1Response = combined.phase1
            allItems = combined.allItems
            combinedTmdbMap = combined.tmdbMap
            combinedIncomplete = !combined.complete
        } else {
            // nil = fetch failed/cancelled, distinct from "server empty": a failure must never replace the grid or persist into FilterCache as a valid empty (that poisoned the cache and killed instant-paint until the next pre-warm).
            let narrowedQuery = menuNarrowed(watchAndSortQuery, serverID: serverKey)
            let narrowedScan = menuNarrowed(
                ProviderMatchMerging.libraryScanQuery(watchFilter: watchFilter.jellyfinFilter), serverID: serverKey
            )
            // A menu this library cannot match is an empty answer, not a failure.
            let noMatch = JellyfinItemsResponse(items: [], totalRecordCount: 0)
            async let studioMatchTask: JellyfinItemsResponse? = { [narrowedQuery, noMatch] in
                guard let narrowedQuery else { return noMatch }
                return try? await session.libraryService.getItems(
                    userID: userID, query: narrowedQuery
                )
            }()

            async let allLibraryTask: [JellyfinItem]? = { [narrowedScan] in
                guard smartProviderID != nil, !reusePhase2 else { return [] }
                guard let narrowedScan else { return [] }
                // Fetch the whole library in one shot, not per-id AnyProviderIdEquals lookups: robust against Jellyfin version quirks and amortised across every TMDB id.
                return try? await session.libraryService.getItems(
                    userID: userID, query: narrowedScan
                ).items
            }()
            phase1Response = await studioMatchTask
            allItems = await allLibraryTask
        }

        // Backed out (Menu/detail tap) or superseded: leave all state alone.
        guard !Task.isCancelled, generation == loadGeneration else { return }

        guard let phase1Response else {
            // Real failure: keep the cache-hydrated grid, surface error only when there's nothing to show.
            loadFailed = items.isEmpty
            isLoading = false
            return
        }
        loadFailed = false
        let phase1 = browsable(phase1Response.items)
        studioItems = phase1

        var tmdbMap: [String: JellyfinItem] = combinedTmdbMap ?? [:]
        if combinedTmdbMap == nil {
            tmdbMap = ProviderMatchMerging.tmdbMap(allItems ?? [])
        }

        // No cache yet: surface the studio match while the watch-provider phase runs.
        if items.isEmpty {
            items = phase1
            isLoading = false
        }

        // Always refresh (stale-while-revalidate): the fresh list replaces the cache so titles rotated off the service drop out. Except on a reappear (BROWSE-6): the studio query above still ran fresh (a watched toggle under Unwatched, say), but the augment reuses what the last full load resolved.
        if let providerID = smartProviderID, let region = smartProviderRegion {
            if reusePhase2 {
                let merged = isMerged
                    ? CombinedProviderMatch.mergePhases(phase1: phase1, phase2: cachedPhase2Items)
                    : ProviderMatchMerging.merge(phase1: phase1, phase2: cachedPhase2Items)
                if items.map(\.originKey) != merged.map(\.originKey) { items = merged }
                isLoading = false
                return
            }
            // tmdbMap's 10k scan failed: the augment would resolve against an empty map and shrink to studio-only. Skip the refresh.
            guard allItems != nil else {
                isLoading = false
                return
            }
            await refreshWatchProviderAugment(
                providerID: providerID,
                region: region,
                tmdbMap: tmdbMap,
                generation: generation,
                isWatchFiltered: isWatchFiltered
            )
        } else {
            // No smart filter (broadcast nets, genre/studio tiles): phase 1 is final. Skip the assignment on an unchanged id list (a wholesale replace re-diffs every cell, a reload flash), and keep appended pages when the user paginated (didPaginate; the old prefix heuristic broke on a page-1 server reorder).
            let pagedPastPhase1 = didPaginate && !items.isEmpty
            if !pagedPastPhase1, items.map(\.originKey) != phase1.map(\.originKey) {
                items = phase1
            }
            isLoading = false
            // Cache only the unfiltered default order: it feeds init hydration (always .all, always
            // Title A-Z) + empty-tile-hide counts, both needing the full library in the shipped order.
            if let scope = cacheScope, !isWatchFiltered, sort == .default {
                FilterCache.shared.setHomeFilterItems(
                    phase1, filterKey: scope.key, identity: scope.identity
                )
            }
        }
    }

    private func titleRequest(query: ItemQuery, userID: String)
        -> (sources: [HomeSource], queries: [String: ItemQuery], cacheKey: LibraryTitleResultsCache.Key?) {
        let localSource = HomeSource(serverID: serverKey, serverName: "", userID: userID,
                                     libraryService: session.libraryService, isActive: true)
        let librarySources = isMerged ? sources ?? [localSource] : [localSource]
        let narrowedQueries = Dictionary(uniqueKeysWithValues: librarySources.compactMap { source in
            menuNarrowed(query, serverID: source.serverID).map { (source.serverID, $0) }
        })
        let cacheKey = (usesLocalTitleOrder ? cacheScope : nil).map { scope in
            LibraryTitleResultsCache.Key(
                scope: scope,
                sources: librarySources.map { source in
                    let narrowed = narrowedQueries[source.serverID]
                    return .init(identity: CacheIdentity(serverID: source.serverID, userID: source.userID),
                                 queryItems: narrowed?.toQueryItems(), genreTagFilter: narrowed?.genreTagFilter)
                },
                hidesAudioPlaylists: hidesAudioPlaylists
            )
        }
        return (librarySources, narrowedQueries, cacheKey)
    }

    // Both the Russian alphabet and genre/tag unions need the complete list before ordering.
    private func loadCompleteItems(query: ItemQuery, userID: String, generation: Int) async {
        let key = reloadKey
        let request = titleRequest(query: query, userID: userID)
        let cached = request.cacheKey.flatMap { titleResultsCache[$0] }
        let cacheRevision = titleResultsCache.revision
        let queries = request.queries
        let outcomes = await SourceFanOut.collect(request.sources, deadline: .seconds(15)) { source in
            guard let narrowed = queries[source.serverID] else { return [JellyfinItem]() }
            return try await Self.loadTitlePages(source: source, query: narrowed)
        }
        guard !Task.isCancelled, generation == loadGeneration, key == reloadKey else { return }

        var lists: [[JellyfinItem]] = []
        for (source, outcome) in zip(request.sources, outcomes) {
            if case .value(let list) = outcome {
                lists.append(list)
            } else if source.isActive {
                loadFailed = items.isEmpty
                isLoading = false
                return
            }
        }
        let isComplete = lists.count == request.sources.count
        if !isComplete, !isLoading, (cached != nil || hasCompleteTitleList) { return }

        var seen = Set<String>()
        let available = browsable(lists.flatMap { $0 }).filter { item in
            let key = isMerged ? HomeMerger.dedupeKey(item) ?? item.originKey : item.originKey
            return seen.insert(key).inserted
        }
        let ordered: [JellyfinItem]
        let index: LibraryTitleIndex?
        if usesLocalTitleOrder {
            let descending = key.sort.descending
            let sorted = await Task.detached(priority: .userInitiated) {
                LibraryTitleIndex(available, descending: descending)
            }.value
            index = sorted
            ordered = sorted.items
        } else {
            index = nil
            ordered = available.sorted { lhs, rhs in
                key.sort.orders(lhs, before: rhs) ?? (lhs.originKey < rhs.originKey)
            }
        }
        guard !Task.isCancelled, generation == loadGeneration, key == reloadKey else { return }
        titleIndex = index
        items = ordered
        hasCompleteTitleList = isComplete
        loadFailed = false
        isLoading = false
        guard isComplete, cacheRevision == titleResultsCache.revision else { return }
        if let cacheKey = request.cacheKey {
            titleResultsCache.store(ordered, for: cacheKey, limit: query.limit ?? 50)
        }
        if sort == .default, !hasActiveFilter,
           let scope = usesLocalTitleOrder ? RussianLibraryTitles.cacheScope(cacheScope) : cacheScope {
            FilterCache.shared.setHomeFilterItems(
                Array(items.prefix(query.limit ?? 50)), filterKey: scope.key, identity: scope.identity
            )
        }
    }

    static func loadTitlePages(source: HomeSource, query: ItemQuery) async throws -> [JellyfinItem] {
        var page = query
        if page.genreTagFilter != nil {
            page.limit = nil
            page.startIndex = nil
            page.enableTotalRecordCount = false
            let response = try await source.libraryService.getItems(userID: source.userID, query: page)
            return response.items.map { $0.stamped(serverID: source.serverID) }
        }
        page.limit = 500
        page.startIndex = 0
        page.enableTotalRecordCount = false
        var items: [JellyfinItem] = []
        var seen = Set<String>()
        while true {
            try Task.checkCancellation()
            let response = try await source.libraryService.getItems(userID: source.userID, query: page)
            let unique = response.items.filter { seen.insert($0.id).inserted }
            guard !unique.isEmpty else { return items }
            items += unique.map { $0.stamped(serverID: source.serverID) }
            page.startIndex = (page.startIndex ?? 0) + response.items.count
        }
    }

    // MARK: - Pagination

    /// More pages exist server-side. Only the merged grid paginates here: smart-provider grids are complete by construction, single-server grids fill slots.
    private var canLoadMore: Bool {
        !loadsCompleteList && isMerged && smartProviderID == nil && mergedGrid.hasMore
    }

    private func loadMoreIfNeeded(after item: JellyfinItem) {
        guard canLoadMore, !isLoadingMore, !isLoading else { return }
        // Trigger within the last two rows so the next page lands before focus reaches the edge.
        guard let index = items.firstIndex(where: { $0.originKey == item.originKey }),
              index >= items.count - 12 else { return }
        isLoadingMore = true
        Task { await loadMore() }
    }

    /// Only the merged grid still pages by cursor; the single-server grid fills slots (upstream #86).
    private func loadMore() async {
        defer { isLoadingMore = false }
        guard isMerged, smartProviderID == nil else { return }
        let generation = loadGeneration
        guard await mergedGrid.loadMore(filter: browsable),
              !Task.isCancelled, generation == loadGeneration else { return }
        items = mergedGrid.items
        didPaginate = true
    }

    /// Refresh the TMDB watch-provider id list, re-resolve against the local map, cache the fresh ids. Stale entries drop out because the merged grid is rebuilt from scratch.
    private func refreshWatchProviderAugment(
        providerID: Int,
        region: String,
        tmdbMap: [String: JellyfinItem],
        generation: Int,
        isWatchFiltered: Bool
    ) async {
        let providerTmdbIDs = await dependencies.seerrDiscoverService
            .collectWatchProviderTmdbIDs(providerID: providerID, region: region)

        guard !Task.isCancelled, generation == loadGeneration else { return }

        // collectWatchProviderTmdbIDs swallows failures into an empty set, ambiguous with "service streams nothing". A real service never has zero, so treat empty as a failed round: keep the grid + cache, surface phase 1 only if nothing's showing.
        guard !providerTmdbIDs.isEmpty else {
            if items.isEmpty {
                items = studioItems
            }
            isLoading = false
            return
        }

        let phase2Items = providerTmdbIDs.compactMap { tmdbMap[$0] }
        cachedPhase2Items = phase2Items
        phase2CacheFilter = phase2Filter
        let merged = isMerged
            ? CombinedProviderMatch.mergePhases(phase1: studioItems, phase2: phase2Items)
            : ProviderMatchMerging.merge(phase1: studioItems, phase2: phase2Items)
        // A secondary dropped out this round: what the precompute cached from all servers stays.
        if combinedIncomplete, !items.isEmpty {
            isLoading = false
            return
        }
        if items.map(\.originKey) != merged.map(\.originKey) {
            items = merged
        }
        isLoading = false

        // Persist the resolved list so the next visit hydrates synchronously, no library fetch or watch-provider roundtrip. Unfiltered default only (phase-1 rationale).
        if let scope = cacheScope, !isWatchFiltered, sort == .default {
            FilterCache.shared.setHomeFilterItems(
                merged, filterKey: scope.key, identity: scope.identity
            )
        }
    }
}

struct GridCardButtonStyle: ButtonStyle {
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        // Stroke drawn inside MediaCard (poster only), keeping the title below outside the outline.
        configuration.label
            .focusResponse(.card, isFocused: isFocused)
    }
}

/// Picks the badge-enrichment form: a sparse grid keys on the store's revision and copies its items
/// only when the task runs, a plain grid keeps the item ids (BRW-209).
private struct GridBadgeEnrichment: ViewModifier {
    let sparse: Bool
    let revision: Int
    let sparseItems: () -> [JellyfinItem]
    let items: [JellyfinItem]

    func body(content: Content) -> some View {
        if sparse {
            content.enrichesPosterBadges(revision: revision, items: sparseItems)
        } else {
            content.enrichesPosterBadges(items)
        }
    }
}

#if os(iOS) || os(tvOS)
extension View {
    func libraryToolbarButtonStyle(showsFocusOutline: Bool = true) -> some View {
        #if os(tvOS)
        buttonStyle(TVLibraryToolbarButtonStyle(showsFocusOutline: showsFocusOutline))
            .focusEffectDisabled(!showsFocusOutline)
        #else
        buttonStyle(.plain)
        #endif
    }
}

#if os(tvOS)
struct TVLibraryFilterPill: ViewModifier {
    var isSelected = false
    var color: Color = .primary
    @State private var width: CGFloat = 0
    @Environment(\.isEnabled) private var isEnabled

    // Selection survives moving the remote away, including the first render
    // when the default or a saved preset was applied before focus entered.
    var foreground: Color { isSelected ? .black : color }
    var fill: Color? { isSelected ? .white : nil }

    func body(content: Content) -> some View {
        content
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 16)
            .frame(minWidth: 54, minHeight: 54)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .tvIconButtonFace(color: foreground, fill: fill,
                              response: FocusResponse.chip.capped(toLift: 5, width: width))
            .opacity(isEnabled ? 1 : 0.4)
    }
}

private struct TVLibraryToolbarButtonStyle: ButtonStyle {
    let showsFocusOutline: Bool
    @Environment(\.isFocused) private var isFocused
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .focusStroke(Capsule(), isFocused: isFocused && showsFocusOutline)
            .focusResponse(showsFocusOutline ? .pill : .pill.flat, isFocused: isFocused)
            .opacity(isEnabled ? 1 : 0.4)
    }
}
#endif

struct LibraryGlassPill: ViewModifier {
    var isSelected = false

    func body(content: Content) -> some View {
        let glass = isSelected ? Glass.regular.tint(.primary.opacity(0.22)) : .regular
        let label = content
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
        #if os(tvOS)
        label
            .padding(.horizontal, 18)
            .frame(minWidth: 54, minHeight: 54)
            .glassEffect(glass, in: .capsule)
        #else
        label
            .padding(.horizontal, 13)
            .frame(minWidth: 44, minHeight: 44)
            .glassEffect(glass.interactive(), in: .capsule)
        #endif
    }
}
#endif
