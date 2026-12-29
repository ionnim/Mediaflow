import SwiftUI

enum CatalogDestination: Identifiable {
    case media(SeerrMedia)
    #if os(tvOS)
    case preview(TVCatalogSelection)
    #endif
    case filter(CatalogFilter)
    case search

    var id: String {
        switch self {
        case .media(let media): "media-\(media.stableKey)"
        #if os(tvOS)
        case .preview(let selection): "preview-\(selection.id)"
        #endif
        case .filter(let filter): "filter-\(filter.id)"
        case .search: "search"
        }
    }
}

struct CatalogView: View {
    @Binding var destination: CatalogDestination?

    #if os(iOS)
    var profileControls: MobileTabProfileControls? = nil

    private var catalogProfileControls: MobileTabProfileControls? {
        var controls = profileControls
        controls?.onOpenCatalogSearch = openSearch
        return controls
    }

    private var profileOverlay: MobileTabProfileControls? {
        MobileTabProfileControls.usesToolbar ? nil : catalogProfileControls
    }
    #endif
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.shellPageIsShown) private var isShown
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    private var metrics: LayoutMetrics { LayoutMetrics.current(hSizeClass) }
    private var leadingInset: CGFloat { metrics.rowLeading(shellPaysLeading: shellPaysLeading) }
    #if os(iOS) || os(tvOS)
    private var openSearch: (() -> Void)? {
        guard appState.isSeerrConnected else { return nil }
        return { destination = .search }
    }
    #endif
    @State private var viewModel: CatalogViewModel?
    private var requestAccess: CatalogViewModel.RequestAccess {
        guard let profile = appState.profileKey,
              appState.activeSeerrProfile == ProfileRef(serverID: profile.serverID, userID: profile.userID)
        else { return .unavailable }
        return .init(appState.activeSeerrUser)
    }
    @State private var initialLoad: Task<Void, Never>?
    @State private var opening: PerformanceSpan?
    @State private var selectedSection: Section = .discover
    #if os(tvOS)
    @Environment(\.focusShellTab) private var focusShellTab
    @Namespace private var catalogFocusOwner
    #endif

    private enum Section: Hashable {
        case discover, myRequests, allRequests, watchlist
        #if os(tvOS)
        case directory(TVCatalogDirectory)
        #endif
    }

    var body: some View {
        ThemeNavigationStack {
            Group {
                if !appState.isSeerrConnected {
                    notConnectedState
                } else if let vm = viewModel, vm.requestAccess == requestAccess {
                    #if os(iOS)
                    MobileCatalogView(
                        viewModel: vm,
                        profileControls: profileOverlay,
                        onSelect: { destination = .media($0) },
                        onSelectFilter: { destination = .filter($0) }
                    )
                    .id(ObjectIdentifier(vm))
                    #elseif os(tvOS)
                    televisionCatalog(vm)
                    #else
                    VStack(spacing: 0) {
                        Picker("", selection: $selectedSection) {
                            Text("catalog.tab.discover").tag(Section.discover)
                            Text("catalog.mobile.watchlist").tag(Section.watchlist)
                            Text("catalog.tab.myRequests").tag(Section.myRequests)
                            if vm.requestAccess != .unavailable {
                                Text("catalog.tab.allRequests").tag(Section.allRequests)
                            }
                        }
                        .pickerStyle(.segmented)
                        .padding(.leading, leadingInset)
                        .padding(.trailing, metrics.rowInset)
                        .padding(.top, 20)

                        switch selectedSection {
                        case .discover:
                            CatalogDiscoverView(
                                viewModel: vm,
                                onSelect: { destination = .media($0) },
                                onSelectFilter: { destination = .filter($0) },
                                isCovered: destination != nil,
                                onOpenRequests: { selectedSection = .myRequests }
                            )
                        case .myRequests:
                            CatalogMyRequestsView(viewModel: vm)
                        case .allRequests:
                            CatalogAllRequestsView(viewModel: vm)
                        case .watchlist:
                            CatalogWatchlistPage(viewModel: vm)
                        }
                    }
                    #endif
                } else {
                    #if os(iOS)
                    MobileLoadingGrid()
                        .padding(.horizontal, metrics.rowInset)
                        .padding(.top, profileOverlay == nil ? 14 : TabRootView.profileChromeHeight)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    #else
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    #endif
                }
            }
            #if os(iOS)
            .mobileLoadingTransition(appState.isSeerrConnected && viewModel == nil)
            #endif
            .reservesShellChrome()
            #if os(iOS)
            .overlay(alignment: .topTrailing) {
                if !appState.isSeerrConnected || viewModel == nil { profileOverlay }
            }
            .tabletProfileToolbar(catalogProfileControls)
            #elseif os(tvOS)
            .overlay(alignment: .topTrailing) {
                if !appState.isSeerrConnected || viewModel == nil {
                    TVCatalogHeaderActions(onSearch: openSearch).padding(.trailing, metrics.rowInset)
                }
            }
            #endif
            // Present details as a full-screen cover (over the tab bar) instead of a push, so the bar is never hidden/removed and thus never re-templated gray on return (the tvOS 26 system bug). See detailCover.
            .catalogCover(item: $destination) { entry in
                switch entry {
                case .media(let media):
                    #if os(tvOS)
                    CatalogDetailView(media: media, opensLibraryDetail: true)
                    #else
                    CatalogDetailView(media: media)
                    #endif
                #if os(tvOS)
                case .preview(let selection):
                    TVCatalogPosterPage(selection: selection, catalog: viewModel)
                #endif
                case .filter(let filter):
                    CatalogFilteredGridView(filter: filter, cacheIdentity: appState.cacheIdentity, catalog: viewModel)
                case .search:
                    CatalogSearchView()
                }
            }
            #if os(tvOS)
            .environment(\.returnToCatalogTab, focusShellTab.map { focusTab in
                ViewAction(owner: catalogFocusOwner) {
                    selectedSection = .discover
                    focusTab()
                }
            })
            #endif
        }
        .observingSeerrQueue()
        .onAppear {
            measureOpening()
            bootstrap()
        }
        .onChange(of: isShown) { _, shown in
            if shown { measureOpening() } else { cancelOpening() }
        }
        .onChange(of: cardResult) { _, result in
            if let result { opening?.finish(result) }
        }
        .onDisappear { cancelOpening() }
        .onChange(of: isShown && scenePhase == .active) { _, visible in
            guard visible, let viewModel else { return }
            Task { await viewModel.refreshUpcomingSections(missingOnly: true) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .seerrWatchlistDidChange)) { _ in
            Task { await viewModel?.loadWatchlist() }
        }
        .onChange(of: selectedSection) { _, newValue in
            if newValue == .discover { measureOpening() } else { cancelOpening() }
            guard let vm = viewModel else { return }
            switch newValue {
            case .myRequests:
                guard vm.myRequests.isEmpty,
                      let userID = appState.activeSeerrUser?.id else { return }
                Task { await vm.loadMyRequests(userID: userID) }
            case .allRequests:
                guard vm.allRequests.isEmpty else { return }
                Task {
                    await vm.loadAllRequests()
                    await vm.refreshAllRequestsCounts()
                }
            case .discover:
                break
            case .watchlist:
                Task { await vm.loadWatchlist() }
            #if os(tvOS)
            case .directory:
                break
            #endif
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .seerrRequestsDidChange)) { _ in
            // Section-switch handlers only load EMPTY lists, so refresh already-loaded ones here; empty lists load on next switch.
            guard let vm = viewModel else { return }
            #if os(tvOS)
            if let userID = appState.activeSeerrUser?.id {
                Task { await vm.loadMyRequests(userID: userID) }
            }
            #elseif !os(iOS)
            if let userID = appState.activeSeerrUser?.id {
                Task { await vm.loadMyRequests(userID: userID) }
            }
            #endif
            if !vm.allRequests.isEmpty {
                Task {
                    await vm.loadAllRequests()
                    await vm.refreshAllRequestsCounts()
                }
            }
        }
        .onChange(of: appState.activeUser?.id) { _, _ in
            // Profile switch: cached Seerr state (permission-scoped discover, prior-user My Requests) is stale; reset so bootstrap() rebuilds once Seerr reconnects.
            resetCatalog()
        }
        .onChange(of: appState.isSeerrConnected) { _, connected in
            // Seerr came online after .onAppear already bailed bootstrap (no connection then); without this trigger the user saw an endless spinner until tab-hopping away and back.
            if connected {
                bootstrap()
            } else {
                resetCatalog()
            }
        }
        .onChange(of: appState.activeSeerrServer?.id) { oldID, newID in
            if oldID != nil, newID != nil {
                resetCatalog()
                bootstrap()
            }
        }
        .onChange(of: appState.activeSeerrUser?.id) { oldID, newID in
            guard newID != nil else { return }
            if oldID != nil { resetCatalog() }
            bootstrap()
        }
        .onChange(of: requestAccess) { _, access in
            guard let viewModel, viewModel.requestAccess != access else { return }
            resetCatalog()
            bootstrap()
        }
    }

    #if os(tvOS)
    private func televisionCatalog(_ vm: CatalogViewModel) -> some View {
        CatalogDiscoverView(
            viewModel: vm,
            onSelect: { destination = .media($0) },
            onSelectFilter: { destination = .filter($0) },
            isCovered: destination != nil || selectedSection != .discover,
            onOpenWatchlist: { selectedSection = .watchlist },
            onOpenRequests: { selectedSection = .myRequests },
            onOpenDirectory: { selectedSection = .directory($0) },
            onOpenPreview: { destination = .preview($0) },
            onOpenSearch: openSearch
        )
        .navigationDestination(item: Binding(
            get: { selectedSection == .discover ? nil : selectedSection },
            set: { selectedSection = $0 ?? .discover }
        )) { section in
            Group {
                switch section {
                case .watchlist:
                    CatalogWatchlistPage(viewModel: vm)
                case .myRequests:
                    CatalogMyRequestsView(viewModel: vm, showsArtworkGrid: true,
                                          offersAllRequests: true, opensLibraryDetail: true)
                case .allRequests:
                    CatalogAllRequestsView(viewModel: vm)
                case .directory(let directory):
                    TVCatalogDirectoryPage(directory: directory, viewModel: vm)
                case .discover:
                    EmptyView()
                }
            }
            .hidesShellTabBar()
            .themedNavigationDestination()
        }
        .seerrWatchlistAlert(vm, isActive: selectedSection == .discover && destination == nil)
    }
    #endif

    private var cardResult: PerformanceReport.Outcome? {
        guard isShown, selectedSection == .discover, appState.isSeerrConnected, let vm = viewModel else { return nil }
        #if os(iOS) || os(tvOS)
        let hasCards = vm.mobileSections.values.contains { !$0.isEmpty }
        #else
        let hasCards = [vm.trending, vm.popularMovies, vm.popularTV, vm.upcomingMovies, vm.upcomingTV]
            .contains { !$0.items.isEmpty }
        #endif
        if hasCards { return .success }
        guard vm.finishedFirstDiscover else { return nil }
        return vm.errorMessage == nil ? .empty : .failed
    }

    private func measureOpening() {
        guard isShown, selectedSection == .discover, appState.isSeerrConnected, opening == nil else { return }
        opening = PerformanceIntervals.shared.begin(.catalog)
        if let result = cardResult { opening?.finish(result) }
    }

    private func cancelOpening() {
        opening?.finish(.cancelled)
        opening = nil
    }

    private func bootstrap() {
        guard appState.isSeerrConnected, viewModel == nil else { return }
        measureOpening()
        let vm = CatalogViewModel(
            discoverService: dependencies.seerrDiscoverService,
            requestService: dependencies.seerrRequestService,
            mediaService: dependencies.seerrMediaService,
            cacheIdentity: appState.cacheIdentity,
            requestAccess: requestAccess
        )
        viewModel = vm
        // The catalog session owns this load, so a tab change cannot interrupt the shelves.
        #if os(iOS) || os(tvOS)
        let userID = dependencies.myRequestsSeerrUserID
        initialLoad = Task { await vm.refreshMobileCatalog(userID: userID) }
        #else
        initialLoad = Task {
            await vm.loadDiscover()
            if let userID = dependencies.myRequestsSeerrUserID { await vm.loadMyRequests(userID: userID) }
        }
        #endif
    }

    private func resetCatalog() {
        cancelOpening()
        initialLoad?.cancel()
        initialLoad = nil
        viewModel?.cancelUpcomingLoads()
        viewModel = nil
        destination = nil
        selectedSection = .discover
    }

    private var notConnectedState: some View {
        VStack(spacing: 24) {
            Image(systemName: "tray.and.arrow.down")
                .font(.system(size: 60))
                .foregroundStyle(.secondary)
            Text("catalog.empty.noServer.title")
                .font(.headline)
            Text("catalog.empty.noServer.description")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 600)

            // Quick-jump into Seerr setup so first-time users have a path forward; pushed inside Catalog's own NavigationStack so back returns to the tab.
            // themedNavigationDestination for the same reason every Settings push carries it: the
            // pushed host paints its own opaque background on iOS, which shows as a black page over
            // the app backdrop.
            NavigationLink {
                SeerrSettingsView()
                    .hidesShellTabBar()
                    .themedNavigationDestination()
            } label: {
                Label {
                    Text(String(
                        localized: "catalog.empty.noServer.setup",
                        defaultValue: "Set up Seerr"
                    ))
                } icon: {
                    Image(systemName: "arrow.right.circle")
                }
                .font(.body)
                .fontWeight(.medium)
                .padding(.horizontal, 32)
                .padding(.vertical, 16)
            }
            .buttonStyle(SettingsTileButtonStyle())
            .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }
}

extension View {
    func catalogCover<Item: Identifiable, Destination: View>(
        item: Binding<Item?>,
        @ViewBuilder destination: @escaping (Item) -> Destination
    ) -> some View {
        #if os(tvOS)
        modifier(CatalogCoverPresenter(item: item, destination: destination))
        #else
        detailCover(item: item, content: destination)
        #endif
    }
}

#if os(tvOS)
struct TVCatalogHeaderActions: View {
    let onSearch: (() -> Void)?
    @Environment(\.shellProvidesProfileButton) private var shellProvidesProfileButton

    var body: some View {
        if !shellProvidesProfileButton {
            HStack(spacing: 10) {
                if let onSearch { CatalogSearchButton(action: onSearch) }
                TVProfileButton()
            }
        }
    }
}

extension EnvironmentValues {
    @Entry var returnToCatalogTab: ViewAction<Namespace.ID>?
}

private struct CatalogCoverPresenter<Item: Identifiable, Destination: View>: ViewModifier {
    @Environment(\.returnToCatalogTab) private var returnToCatalogTab
    @Namespace private var coverFocusOwner
    @State private var returnsToTab = false
    @Binding var item: Item?
    let destination: (Item) -> Destination

    func body(content: Content) -> some View {
        content.detailCoverModal(item: $item, onDismiss: {
            guard returnsToTab else { return }
            returnsToTab = false
            // tvOS restores the presenting card's focus as the cover leaves.
            deferOnMain(by: 0.15) { returnToCatalogTab?() }
        }) { value in
            destination(value)
                .environment(\.returnToCatalogTab, returnToCatalogTab.map { _ in
                    ViewAction(owner: coverFocusOwner) {
                        // The shell cannot receive focus while the cover owns the window.
                        returnsToTab = true
                        item = nil
                    }
                })
        }
    }
}
#endif
