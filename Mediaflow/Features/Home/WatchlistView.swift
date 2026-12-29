import Combine
import SwiftUI

struct TitleWatchlistButton: View {
    let title: WatchlistTitle?
    var isReady = true
    private var compactIconSize: CGSize?

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @State private var showsError = false
    @State private var presentedProfile: ProfileKey?

    init(title: WatchlistTitle?) {
        self.title = title
    }

    init(item: JellyfinItem, profile: ProfileKey, compactIconSize: CGSize) {
        title = WatchlistTitle(item: item, profile: profile)
        self.compactIconSize = compactIconSize
        _presentedProfile = State(initialValue: profile)
    }

    init(item: JellyfinItem, session: ServerSession, tmdbID: Int?, isReady: Bool) {
        self.isReady = isReady
        title = session.server.flatMap { server in
            guard !session.userID.isEmpty else { return nil }
            return WatchlistTitle(item: item, profile: .init(serverID: server.id, userID: session.userID), tmdbID: tmdbID)
        }
    }

    var body: some View {
        if let title, let profile = appState.profileKey, presentedProfile == nil || presentedProfile == profile {
            let saved = (try? dependencies.watchlistStore.state(for: profile).isSaved(title)) ?? false
            let action: LocalizedStringKey = saved ? "watchlist.remove" : "watchlist.add"
            let symbol = saved ? "bookmark.fill" : "bookmark"
            let button = Button {
                do {
                    try dependencies.setWatchlisted(!saved, title: title, for: profile)
                } catch {
                    showsError = true
                }
            } label: {
                if let compactIconSize {
                    Image(systemName: symbol)
                        .environment(\.symbolVariants, .none)
                        .font(.footnote.weight(.semibold))
                        .frame(width: compactIconSize.width, height: compactIconSize.height)
                        #if os(tvOS)
                        .tvIconButtonFace()
                        #else
                        .foregroundStyle(.primary)
                        #endif
                } else {
                    TitleDetailCircle(symbol: symbol, diameter: TitleDetailCircle.actionDiameter)
                }
            }
            Group {
                #if os(tvOS)
                button.tvIconButtonStyle()
                #elseif os(iOS)
                if compactIconSize != nil {
                    button.buttonStyle(CapsuleGlassButtonStyle())
                } else {
                    button.detailArtworkGlass()
                }
                #else
                button.catalogArtworkGlass(.circle)
                    .keyboardShortcut("b", modifiers: [.command, .shift])
                    .help(Text(action))
                #endif
            }
            .disabled(!isReady)
            .accessibilityIdentifier(compactIconSize != nil ? "home.assistant.watchlist" : "watchlist.toggle")
            .accessibilityLabel(Text(action))
            .accessibilityValue(saved ? Text("watchlist.saved") : Text(""))
            .accessibilityAddTraits(saved ? .isSelected : [])
            .onAppear { presentedProfile = profile }
            .task(id: title.aliases) {
                dependencies.reconcileWatchlistTitle(title, for: profile)
            }
            .alert("watchlist.title", isPresented: $showsError) {
                Button("common.done", role: .cancel) {}
            } message: {
                Text("watchlist.saveError")
            }
        }
    }
}

/// The shelf and the full page read the same live list and open the same detail routes.
struct WatchlistView: View {
    let profile: ProfileKey
    var customTitle: String? = nil
    var onOpenSection: (() -> Void)? = nil
    var onSelect: ((WatchlistDestination) -> Void)? = nil
    var shelfDismissalCount = 0

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    @State private var opening: WatchlistState.Change?
    @State private var destination: WatchlistDestination?
    @State private var notice: LocalizedStringKey?
    #if os(iOS) || os(tvOS)
    struct LookupRequest: Equatable {
        let entries: [WatchlistState.Change]
        let revision: Int

        // Deleting a card leaves the metadata and playback flags of the other
        // cards valid. A newly saved or reconciled entry still needs a lookup.
        func covers(_ current: Self) -> Bool {
            guard revision == current.revision, entries.count >= current.entries.count else { return false }
            if entries.count == current.entries.count { return entries == current.entries }
            var remaining = entries.makeIterator()
            return current.entries.allSatisfy { entry in
                while let previous = remaining.next() {
                    if previous == entry { return true }
                }
                return false
            }
        }
    }

    private struct FilterRequest: Equatable {
        let lookup: LookupRequest
        let selection: LibraryFilterSelection
        let facets: LibraryFacets?
    }

    @State private var watchFilter: WatchStatusFilter = .all
    @State private var filterSelection = LibraryFilterSelection()
    @State private var filterDraft = LibraryFilterSelection()
    @State private var sort = LibrarySort(key: .dateAdded, descending: true)
    @State private var showAllFilters = false
    @State private var isLoadingFacets = false
    @State private var facets: LibraryFacets?
    @State private var facetRevision = 0
    @State private var playback: (request: LookupRequest, ids: Set<UUID>)?
    @State private var metadata: (request: LookupRequest, matches: [UUID: WatchlistLibraryMatch])?
    @State private var narrowed: (request: FilterRequest, ids: Set<UUID>)?
    @State private var lookupRevision = 0
    @State private var confirmsWatchedRemoval = false
    @State private var isRemovingWatched = false
    #endif
    #if os(tvOS)
    private enum FocusTarget: Hashable {
        case heading, filters, empty, entry(UUID)
    }

    @FocusState private var focusedTarget: FocusTarget?
    @State private var returnTarget: FocusTarget?
    #endif

    private var metrics: LayoutMetrics { LayoutMetrics.current(sizeClass) }
    private var displayTitle: Text { customTitle.map { Text(verbatim: $0) } ?? Text("watchlist.title") }

    private var shelfPosterSize: CGSize {
        #if os(iOS) || os(tvOS)
        metrics.posterSize
        #else
        let scale = MediaCardPresentation.artworkOnly.scale(for: .poster, cardScale: dependencies.appearancePreferences.cardScale)
        return CGSize(width: metrics.posterSize.width * scale, height: metrics.posterSize.height * scale)
        #endif
    }

    private var shelfVerticalPadding: CGFloat {
        #if os(iOS)
        2
        #else
        metrics.rowVerticalPadding
        #endif
    }

    var body: some View {
        if onSelect == nil, onOpenSection == nil {
            #if os(tvOS)
            listContent.detailCoverModal(item: $destination, onDismiss: restoreFocus, content: detail)
            #else
            listContent.detailCover(item: $destination, content: detail)
            #endif
        } else {
            listContent
                #if os(tvOS)
                .onChange(of: shelfDismissalCount) { _, _ in restoreFocus() }
                #endif
        }
    }

    @ViewBuilder
    private func detail(_ selection: WatchlistDestination) -> some View {
        Group {
            switch selection {
            case .library(let item): DetailRouterView(item: item)
            case .catalog(let media): CatalogDetailView(media: media, opensLibraryDetail: true)
            }
        }
        #if os(iOS)
        .restoresSplitPaneEdgeSwipeBack()
        #endif
    }

    private var listContent: some View {
        let state = try? dependencies.watchlistStore.state(for: profile)
        let entries = state?.changes.filter { $0.title != nil } ?? []
        let message: LocalizedStringKey = state == nil ? "watchlist.loadError" : "watchlist.empty"
        #if os(iOS) || os(tvOS)
        let lookup = onOpenSection == nil && !entries.isEmpty ? lookupRequest(for: entries) : nil
        let playbackRequest = watchFilter != .all && !isRemovingWatched ? lookup : nil
        let metadataRequest = needsMetadata ? lookup : nil
        let filterRequest = metadataRequest.flatMap(narrowingRequest)
        let sources = lookup.map { Set($0.entries.compactMap { $0.title?.library?.profile }) }
        #endif
        return Group {
            if let onOpenSection {
                shelf(entries, message: message, onOpenSection: onOpenSection)
            } else {
                fullPage(entries, message: message)
            }
        }
        .task(id: opening?.id) {
            guard let change = opening, let title = change.title else { return }
            let resolved = await dependencies.watchlistDestination(for: title, profile: profile)
            guard !Task.isCancelled, appState.profileKey == profile, opening?.id == change.id else { return }
            opening = nil
            if let resolved {
                #if os(tvOS)
                returnTarget = .entry(change.id)
                #endif
                if let onSelect { onSelect(resolved) } else { destination = resolved }
            } else {
                notice = title.library == nil ? "watchlist.catalogUnavailable" : "watchlist.libraryUnavailable"
            }
        }
        #if os(iOS) || os(tvOS)
        .task(id: playbackRequest) {
            guard let playbackRequest, playback?.request.covers(playbackRequest) != true else { return }
            let ids = await dependencies.watchedWatchlistIDs(playbackRequest.entries, for: profile)
            guard !Task.isCancelled, appState.profileKey == profile else { return }
            playback = (playbackRequest, ids)
        }
        .task(id: metadataRequest) {
            guard let metadataRequest, metadata?.request.covers(metadataRequest) != true else { return }
            let matches = await dependencies.watchlistLibraryMatches(metadataRequest.entries, for: profile, onlyPlayedAliases: false)
            guard !Task.isCancelled, appState.profileKey == profile else { return }
            metadata = (metadataRequest, matches)
        }
        .task(id: filterRequest) {
            guard let filterRequest, narrowed?.request != filterRequest, let matches = metadata?.matches else { return }
            let ids = await dependencies.filteredWatchlistIDs(matches, selection: filterRequest.selection,
                                                              facets: filterRequest.facets, for: profile)
            guard !Task.isCancelled, appState.profileKey == profile else { return }
            narrowed = (filterRequest, ids)
        }
        .task(id: FacetRequest(sources: sources, revision: facetRevision)) {
            guard let sources else { return }
            isLoadingFacets = true
            let loaded = await dependencies.watchlistFilterFacets(sources, for: profile)
            guard !Task.isCancelled, appState.profileKey == profile else { return }
            facets = loaded
            isLoadingFacets = false
        }
        .onReceive(NotificationCenter.default.publisher(for: .homePlayedDidChange).merge(
            with: NotificationCenter.default.publisher(for: .playbackProgressDidChange),
            NotificationCenter.default.publisher(for: .homeItemDidDelete)
        )) { _ in
            if onOpenSection == nil { lookupRevision += 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: .serverRouteDidChange)) { _ in
            if onOpenSection == nil {
                lookupRevision += 1
                facetRevision += 1
            }
        }
        .menuPresentation(isPresented: $showAllFilters, onDismiss: {
            filterSelection = filterDraft
            #if os(tvOS)
            focusFilters()
            #endif
        }) {
            let options = availableFacets(entries)
            LibraryFilterSheet(selection: $filterDraft,
                               groups: LibraryFilterGroups.visible(for: WatchlistLibraryMatch.query, facets: options),
                               facets: options, isLoadingFacets: isLoadingFacets,
                               tintColor: .primary, fixedHeight: true)
        }
        .alert("watchlist.removeWatched.confirmTitle", isPresented: $confirmsWatchedRemoval) {
            Button("common.cancel", role: .cancel) {}
            Button("watchlist.removeWatched", action: removeWatched)
        } message: {
            Text("watchlist.removeWatched.confirmMessage")
        }
        #endif
        .alert("watchlist.title", isPresented: Binding(
            get: { notice != nil },
            set: { if !$0 { notice = nil } }
        )) {
            Button("common.done", role: .cancel) { notice = nil }
        } message: {
            if let notice { Text(notice) }
        }
    }

    private func shelf(_ entries: [WatchlistState.Change], message: LocalizedStringKey,
                       onOpenSection: @escaping () -> Void) -> some View {
        let leading = metrics.rowLeading(shellPaysLeading: shellPaysLeading)
        return VStack(alignment: .leading, spacing: 9) {
            MediaRowHeading(title: displayTitle, subtitle: HomeRowType.watchlist.subtitle) {
                #if os(tvOS)
                returnTarget = .heading
                #endif
                onOpenSection()
            }
                #if os(tvOS)
                .focused($focusedTarget, equals: .heading)
                #endif
                .accessibilityIdentifier("watchlist.open")
                .padding(.leading, leading)
                .padding(.trailing, metrics.rowInset)
            if entries.isEmpty {
                #if os(iOS) || os(tvOS)
                MobileHomeNotice(message: message, action: nil)
                    .padding(.leading, leading)
                    .padding(.trailing, metrics.rowInset)
                #else
                Text(message)
                    .foregroundStyle(.secondary)
                    .padding(.leading, leading)
                    .padding(.trailing, metrics.rowInset)
                #endif
            } else {
                RowScrollView(leading: leading, trailing: metrics.rowInset, vertical: shelfVerticalPadding) {
                    LazyHStack(alignment: .top, spacing: metrics.itemSpacing) {
                        cards(Array(entries.prefix(MobileBrowse.posterPreviewLimit)), size: shelfPosterSize)
                    }
                }
                #if os(iOS)
                .scrollClipDisabled()
                #endif
            }
        }
        .focusSectionCompat()
    }

    @ViewBuilder
    private func fullPage(_ entries: [WatchlistState.Change], message: LocalizedStringKey) -> some View {
        #if os(iOS) || os(tvOS)
        let visible = visibleEntries(entries)
        let emptyContent = visible?.isEmpty == true
            ? AnyView(emptyState(entries.isEmpty ? message : "library.filter.noMatch")) : nil
        let action = MobileBrowseAction.control(AnyView(filtersMenu(entries)))
        MobileHomeArtworkGrid(title: displayTitle, style: .poster, action: action,
                              emptyContent: emptyContent, isLoading: visible == nil) { size in
            cards(visible ?? [], size: size)
        }
        #else
        if entries.isEmpty {
            emptyState(message).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: metrics.posterSize.width),
                                            spacing: metrics.gridSpacing, alignment: .top)], spacing: metrics.gridSpacing) {
                    cards(entries, size: metrics.posterSize)
                }
                .padding(metrics.gridInset)
            }
            .navigationTitle(displayTitle)
        }
        #endif
    }

    #if os(iOS) || os(tvOS)
    private struct FacetRequest: Equatable {
        let sources: Set<ProfileKey>?
        let revision: Int
    }

    private var needsMetadata: Bool {
        !filterSelection.isEmpty || sort.key == .rating || sort.key == .runtime || sort.key == .releaseDate
    }

    private func lookupRequest(for entries: [WatchlistState.Change]) -> LookupRequest {
        LookupRequest(entries: entries, revision: lookupRevision)
    }

    private func narrowingRequest(for lookup: LookupRequest) -> FilterRequest? {
        guard !filterSelection.isEmpty, let metadata, metadata.request.covers(lookup) else { return nil }
        return FilterRequest(lookup: metadata.request, selection: filterSelection, facets: facets)
    }

    private func availableFacets(_ entries: [WatchlistState.Change]) -> LibraryFacets {
        var options = facets ?? LibraryFacets()
        options.years = Set(options.years + entries.compactMap { $0.title?.year }).sorted(by: >)
        return options
    }

    private func visibleEntries(_ entries: [WatchlistState.Change]) -> [WatchlistState.Change]? {
        guard !entries.isEmpty else { return [] }
        let lookup = lookupRequest(for: entries)
        let watched = playback?.request.covers(lookup) == true ? playback?.ids : nil
        let metadata = metadata?.request.covers(lookup) == true ? metadata?.matches : nil
        let filtered = narrowed?.request == narrowingRequest(for: lookup) ? narrowed?.ids : nil
        guard watchFilter == .all || watched != nil, !needsMetadata || metadata != nil,
              filterSelection.isEmpty || filtered != nil else { return nil }
        let yearOnly = !filterSelection.years.isEmpty && filterSelection.activeCount == filterSelection.years.count
        let visible = entries.filter { entry in
            if let watched, watchFilter != .all, watched.contains(entry.id) != (watchFilter == .watched) { return false }
            guard let filtered else { return true }
            if metadata?[entry.id] != nil { return filtered.contains(entry.id) }
            return yearOnly && entry.title?.year.map(filterSelection.years.contains) == true
        }
        if sort.key == .dateAdded { return sort.descending ? visible : Array(visible.reversed()) }
        return visible.map { entry in
            let item = metadata?[entry.id]?.item
            let values = LibrarySort.Values(name: entry.title?.name ?? "",
                                            releaseDate: item?.premiereDate ?? entry.title?.year.map(String.init),
                                            rating: item?.communityRating, runtime: item?.runTimeTicks)
            return (entry: entry, values: values)
        }.sorted { sort.orders($0.values, before: $1.values) ?? false }.map(\.entry)
    }

    private func filtersMenu(_ entries: [WatchlistState.Change]) -> some View {
        let options = availableFacets(entries)
        let groups = LibraryFilterGroups.visible(for: WatchlistLibraryMatch.query, facets: options)
        let active = watchFilter != .all || !filterSelection.isEmpty
        return Menu {
            LibraryCompactFilterOptions(watch: $watchFilter, selection: $filterSelection,
                                        groups: groups, genres: options.genres, sort: sort, onSort: { sort = $0 },
                                        onOpenAll: openAllFilters,
                                        onClear: clearFilters) {
                Divider()
                Button("watchlist.removeWatched", systemImage: "trash") {
                    confirmsWatchedRemoval = true
                }
                .disabled(entries.isEmpty)
            }
        } label: {
            Label {
                Text("library.mobile.filters")
            } icon: {
                if isRemovingWatched {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "line.3.horizontal.decrease")
                }
            }
            .modifier(LibraryGlassPill(isSelected: active))
            .fixedSize(horizontal: true, vertical: false)
        }
        #if os(tvOS)
        .menuStyle(.button)
        .focused($focusedTarget, equals: .filters)
        #endif
        .tint(.primary)
        .libraryToolbarButtonStyle()
        .disabled(isRemovingWatched)
        .accessibilityValue(Text(watchFilter.localizedTitle))
        .accessibilityIdentifier("watchlist.filters")
    }

    private func openAllFilters() {
        filterDraft = filterSelection
        showAllFilters = true
    }

    private func clearFilters() {
        watchFilter = .all
        filterSelection = LibraryFilterSelection()
    }

    private func removeWatched() {
        guard !isRemovingWatched else { return }
        isRemovingWatched = true
        Task {
            defer {
                isRemovingWatched = false
                #if os(tvOS)
                focusFilters()
                #endif
            }
            do {
                let removed = try await dependencies.removeWatchedFromWatchlist(for: profile)
                if removed == 0 { notice = "watchlist.removeWatched.noMatch" }
            } catch is CancellationError {
                return
            } catch {
                notice = "watchlist.saveError"
            }
        }
    }
    #endif

    private func emptyState(_ message: LocalizedStringKey) -> some View {
        ContentUnavailableView {
            Label { displayTitle } icon: { Image(systemName: "bookmark") }
        } description: {
            Text(message)
        }
        #if os(tvOS)
        .focusable()
        .focusEffectDisabled()
        .focused($focusedTarget, equals: .empty)
        #endif
    }

    private func cards(_ entries: [WatchlistState.Change], size: CGSize) -> some View {
        ForEach(entries) { entry in
            if let title = entry.title {
                WatchlistCard(title: title, profile: profile, size: size,
                              onOpen: { if opening == nil { opening = entry } },
                              onRemove: {
                                  do {
                                      try dependencies.removeWatchlistEntries([entry.id], for: profile)
                                      if opening?.id == entry.id { opening = nil }
                                  } catch {
                                      notice = "watchlist.saveError"
                                  }
                              })
                    #if os(tvOS)
                    .focused($focusedTarget, equals: .entry(entry.id))
                    #endif
            }
        }
    }

    #if os(tvOS)
    private func focusFilters() {
        deferOnMain {
            if appState.profileKey == profile { focusedTarget = .filters }
        }
    }

    private func restoreFocus() {
        guard let returnTarget, appState.profileKey == profile else { return }
        self.returnTarget = nil

        let entries = (try? dependencies.watchlistStore.state(for: profile).changes.filter { $0.title != nil }) ?? []
        let visible = onOpenSection == nil ? visibleEntries(entries) ?? [] : entries
        let target: FocusTarget
        if case .entry(let id) = returnTarget, !visible.contains(where: { $0.id == id }) {
            target = visible.first.map { .entry($0.id) } ?? (onOpenSection == nil ? .empty : .heading)
        } else {
            target = returnTarget
        }
        deferOnMain {
            guard appState.profileKey == profile, self.returnTarget == nil else { return }
            focusedTarget = target
        }
    }
    #endif
}

private struct WatchlistCard: View {
    let title: WatchlistTitle
    let profile: ProfileKey
    let size: CGSize
    let onOpen: () -> Void
    let onRemove: () -> Void

    @Environment(\.dependencies) private var dependencies

    var body: some View {
        let libraryIsConnected = title.library.flatMap(dependencies.watchlistSession(for:)) != nil
        let catalogIsConnected = title.tmdbID != nil && dependencies.canOpenWatchlistCatalog(for: profile)
        let status: LocalizedStringKey? = if libraryIsConnected {
            nil
        } else if title.library == nil || catalogIsConnected {
            "watchlist.catalog"
        } else {
            "watchlist.unavailable"
        }
        FocusableCard(opensMenuOnHold: true, action: onOpen, exposesButtonSemantics: true) { isFocused in
            VStack(alignment: .leading, spacing: 4) {
                artwork(isFocused: isFocused, libraryIsConnected: libraryIsConnected, catalogIsConnected: catalogIsConnected)
                    .accessibilityHidden(true)
                #if os(macOS)
                Text(verbatim: title.name).font(.caption.weight(.medium)).lineLimit(1)
                if let status {
                    Text(status).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                } else if let year = title.year {
                    Text(verbatim: String(year)).font(.caption2).foregroundStyle(.secondary)
                }
                #endif
            }
            .frame(width: size.width, alignment: .leading)
            #if os(iOS) || os(tvOS)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title.name.isEmpty ? Text("catalog.request.loadingTitle") : Text(verbatim: title.name))
            .accessibilityValue(status.map { Text($0) } ?? Text(""))
            #else
            .accessibilityElement(children: .combine)
            #endif
        }
        .accessibilityIdentifier("watchlist.card")
        .accessibilityAction(named: Text("watchlist.remove"), onRemove)
        .contextMenu {
            Button("watchlist.remove", systemImage: "bookmark.slash", action: onRemove)
        }
    }

    @ViewBuilder
    private func artwork(isFocused: Bool, libraryIsConnected: Bool, catalogIsConnected: Bool) -> some View {
        if !libraryIsConnected, let media = title.catalogMedia {
            SeerrMediaCard(media: media, isFocused: isFocused,
                           posterURL: catalogIsConnected
                               ? dependencies.seerrImageURLs.poster(path: title.catalogPosterPath, size: .covering(ImageWidth.card))
                               : nil,
                           presentation: .artworkOnly, artworkWidth: size.width)
        } else {
            let library = title.library
            let item = JellyfinItem(id: library?.itemID ?? "", name: title.name, type: title.type,
                                    productionYear: title.year, primaryImageTag: library?.primaryImageTag,
                                    serverID: library?.profile.serverID)
            MediaCard(item: item, imageURL: libraryIsConnected ? dependencies.jellyfinImageService.posterURL(for: item) : nil,
                      isFocused: isFocused, presentation: .artworkOnly, artworkSize: size)
        }
    }
}
