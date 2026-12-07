import SwiftUI

struct CatalogView: View {
    #if os(iOS)
    var profileControls: MobileTabProfileControls? = nil

    private var profileOverlay: MobileTabProfileControls? {
        MobileTabProfileControls.usesToolbar ? nil : profileControls
    }
    #endif
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    private var metrics: LayoutMetrics { LayoutMetrics.current(hSizeClass) }
    private var leadingInset: CGFloat { metrics.rowLeading(shellPaysLeading: shellPaysLeading) }
    @State private var viewModel: CatalogViewModel?
    @State private var selectedMedia: SeerrMedia?
    @State private var selectedFilter: CatalogFilter?
    @State private var selectedSection: Section = .discover
    #if os(tvOS)
    @Environment(\.focusShellTab) private var focusShellTab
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
                } else if let vm = viewModel {
                    #if os(iOS)
                    MobileCatalogView(
                        viewModel: vm,
                        profileControls: profileOverlay,
                        onSelect: { selectedMedia = $0 },
                        onSelectFilter: { selectedFilter = $0 }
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
                            if appState.activeSeerrUser?.canManageRequests == true {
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
                                onSelect: { media in selectedMedia = media },
                                onSelectFilter: { filter in selectedFilter = filter },
                                isCovered: selectedMedia != nil || selectedFilter != nil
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
            .tabletProfileToolbar(profileControls)
            #elseif os(tvOS)
            .overlay(alignment: .topTrailing) {
                if !appState.isSeerrConnected || viewModel == nil {
                    TVProfileButton().padding(.trailing, metrics.rowInset)
                }
            }
            #endif
            // Present details as a full-screen cover (over the tab bar) instead of a push, so the bar is never hidden/removed and thus never re-templated gray on return (the tvOS 26 system bug). See detailCover.
            .catalogCover(item: $selectedMedia) { media in
                #if os(tvOS)
                CatalogDetailView(media: media, opensLibraryDetail: true)
                #else
                CatalogDetailView(media: media)
                #endif
            }
            .catalogCover(item: $selectedFilter) { filter in
                CatalogFilteredGridView(filter: filter, cacheIdentity: appState.cacheIdentity)
            }
            #if os(tvOS)
            .environment(\.returnToCatalogTab, focusShellTab.map { focusTab in
                {
                    selectedSection = .discover
                    focusTab()
                }
            })
            #endif
        }
        .onAppear(perform: bootstrap)
        .onReceive(NotificationCenter.default.publisher(for: .seerrWatchlistDidChange)) { _ in
            Task { await viewModel?.loadWatchlist() }
        }
        .onChange(of: selectedSection) { _, newValue in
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
            if !vm.myRequests.isEmpty, let userID = appState.activeSeerrUser?.id {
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
            viewModel = nil
            selectedMedia = nil
            selectedFilter = nil
            selectedSection = .discover
        }
        .onChange(of: appState.isSeerrConnected) { _, connected in
            // Seerr came online after .onAppear already bailed bootstrap (no connection then); without this trigger the user saw an endless spinner until tab-hopping away and back.
            if connected {
                bootstrap()
            } else {
                viewModel = nil
                selectedMedia = nil
                selectedFilter = nil
                selectedSection = .discover
            }
        }
        .onChange(of: appState.activeSeerrServer?.id) { oldID, newID in
            if oldID != nil, newID != nil {
                selectedSection = .discover
                viewModel = nil
                selectedMedia = nil
                selectedFilter = nil
                bootstrap()
            }
        }
        #if !os(iOS)
        .onChange(of: appState.activeSeerrUser?.id) { oldID, newID in
            guard newID != nil else { return }
            if oldID != nil {
                viewModel = nil
                selectedMedia = nil
                selectedFilter = nil
                selectedSection = .discover
            }
            bootstrap()
        }
        #endif
    }

    #if os(tvOS)
    private func televisionCatalog(_ vm: CatalogViewModel) -> some View {
        CatalogDiscoverView(
            viewModel: vm,
            onSelect: { selectedMedia = $0 },
            onSelectFilter: { selectedFilter = $0 },
            isCovered: selectedMedia != nil || selectedFilter != nil || selectedSection != .discover,
            onOpenWatchlist: { selectedSection = .watchlist },
            onOpenRequests: { selectedSection = .myRequests },
            onOpenDirectory: { selectedSection = .directory($0) }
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
                                          offersAdministrativeQueue: true, opensLibraryDetail: true)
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
        .seerrWatchlistAlert(vm, isActive: selectedSection == .discover && selectedMedia == nil)
    }
    #endif

    private func bootstrap() {
        guard appState.isSeerrConnected else { return }
        if viewModel == nil {
            #if os(iOS) || os(tvOS)
            let requiresRequesterMatch = true
            #else
            let requiresRequesterMatch = false
            #endif
            let vm = CatalogViewModel(
                discoverService: dependencies.seerrDiscoverService,
                requestService: dependencies.seerrRequestService,
                mediaService: dependencies.seerrMediaService,
                cacheIdentity: appState.cacheIdentity,
                requiresRequesterMatch: requiresRequesterMatch
            )
            viewModel = vm
            #if os(tvOS)
            Task {
                async let discover: Void = vm.loadMobileDiscover()
                async let watchlist: Void = vm.loadWatchlist()
                if let userID = appState.activeSeerrUser?.id {
                    await vm.loadMyRequests(userID: userID)
                }
                _ = await (discover, watchlist)
            }
            #elseif !os(iOS)
            Task { await vm.loadDiscover() }
            #endif
        }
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
extension EnvironmentValues {
    @Entry var returnToCatalogTab: (() -> Void)?
}

private struct CatalogCoverPresenter<Item: Identifiable, Destination: View>: ViewModifier {
    @Environment(\.returnToCatalogTab) private var returnToCatalogTab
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
                    {
                        // The shell cannot receive focus while the cover owns the window.
                        returnsToTab = true
                        item = nil
                    }
                })
        }
    }
}
#endif
