import SwiftUI

struct CatalogMyRequestsView: View {
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    private var metrics: LayoutMetrics { LayoutMetrics.current(hSizeClass) }
    @Bindable var viewModel: CatalogViewModel
    var showsArtworkGrid = false
    var artworkTitle: LocalizedStringKey = "catalog.tab.myRequests"
    var offersAllRequests = false
    var opensLibraryDetail = false
    var usesCatalogControls = true
    @State private var selectedMedia: SeerrMedia?
    @State private var browsing = CatalogBrowseState()
    @FocusState private var searchFocused: Bool
    #if os(iOS) || os(tvOS)
    @State private var showsAllRequests = false
    #endif

    var body: some View {
        Group {
            #if os(iOS) || os(tvOS)
            if showsArtworkGrid {
                mobileContent
                    .mobileLoadingTransition(viewModel.isLoadingRequests && viewModel.myRequests.isEmpty)
            } else {
                classicContent
            }
            #else
            classicContent
            #endif
        }
        .observingSeerrQueue()
        // Full-screen cover (over the tab bar) instead of a push: the bar is never hidden/removed, so it is never re-templated gray on return (tvOS 26). See detailCover.
        .catalogCover(item: $selectedMedia) { media in
            CatalogDetailView(media: media, opensLibraryDetail: opensLibraryDetail)
        }
        #if os(iOS) || os(tvOS)
        .navigationDestination(isPresented: $showsAllRequests) {
            CatalogAllRequestsView(viewModel: viewModel)
                #if os(iOS)
                .detailCoverPush(hidesTabBar: false)
                #else
                .navigationTitle("catalog.tab.allRequests")
                .hidesShellTabBar()
                .themedNavigationDestination()
                #endif
                .task {
                    await viewModel.loadAllRequests()
                    await viewModel.refreshAllRequestsCounts()
                }
        }
        #endif
    }

    @ViewBuilder
    private var classicContent: some View {
        let results = CatalogRequestSearch(viewModel: viewModel, browsing: browsing)
        let requests = results.matches
        VStack(spacing: 16) {
            if usesCatalogControls {
                HStack {
                    Spacer()
                    CatalogBrowseControls(state: $browsing, sortKeys: [.title], showsMediaType: true)
                }
                .padding(.horizontal, metrics.rowInset)
                if browsing.showsSearch {
                    TextField("tab.search", text: $browsing.searchText)
                        .focused($searchFocused)
                        .task { searchFocused = true }
                        .frame(maxWidth: 420)
                }
            }
            if dependencies.seerrQueue.hasContent {
                ScrollView {
                    SeerrQueueBlock(viewModel: viewModel).padding(.horizontal, metrics.rowInset)
                }.frame(maxHeight: 380)
            }
            if viewModel.myRequests.isEmpty {
                if !dependencies.seerrQueue.hasContent || viewModel.myRequestsError != nil { requestStatus }
            } else if requests.isEmpty {
                results.emptyState
            } else {
                requestList(requests)
            }
            if browsing.narrowsResults { results.paginationControl }
        }
    }

    @ViewBuilder
    private var requestStatus: some View {
        if viewModel.isLoadingRequests {
            ProgressView().frame(maxWidth: .infinity, minHeight: 120)
        } else if let error = viewModel.myRequestsError {
            errorState(message: error)
        } else {
            emptyState
        }
    }

    #if os(iOS) || os(tvOS)
    @ViewBuilder
    private var mobileContent: some View {
        let title = Text(artworkTitle)
        let canOpenQueue = offersAllRequests && viewModel.requestAccess != .unavailable
        let action: MobileBrowseAction? = usesCatalogControls ? .control(AnyView(HStack(spacing: 8) {
            CatalogBrowseControls(state: $browsing, sortKeys: [.title], showsMediaType: true)
            if canOpenQueue {
                Button { showsAllRequests = true } label: {
                    CatalogBrowseControlIcon(symbol: "tray.full")
                }
                .accessibilityLabel(Text("catalog.tab.allRequests"))
                .accessibilityIdentifier("catalog.myRequests.allRequests")
                #if os(tvOS)
                .tvIconButtonStyle()
                #else
                .buttonStyle(.plain)
                #endif
            }
        })) : nil
        if viewModel.myRequests.isEmpty && !viewModel.isLoadingRequests {
            MobileBrowsePage(title: title, search: browsing.showsSearch ? $browsing.searchText : nil,
                             action: action, searchFocus: $searchFocused) {
                if dependencies.seerrQueue.hasContent {
                    SeerrQueueBlock(viewModel: viewModel).padding(.horizontal, metrics.rowInset)
                } else {
                    requestStatus.padding(.top, 32)
                }
            }
        } else {
            MobileHomeRequestsGrid(viewModel: viewModel, title: title, action: action,
                                   browsing: usesCatalogControls ? $browsing : nil,
                                   searchFocus: usesCatalogControls ? $searchFocused : nil, onSelect: handleSelect)
        }
    }
    #endif

    private func requestList(_ requests: [SeerrRequest]) -> some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                ForEach(Array(requests.enumerated()), id: \.element.id) { index, request in
                    SeerrRequestRow(
                        request: request, title: viewModel.title(for: request), year: viewModel.year(for: request),
                        posterURL: viewModel.posterURL(for: request, using: dependencies.seerrImageURLs),
                        delivery: viewModel.delivery(for: request), onSelect: { handleSelect(request) }
                    )
                    .onAppear {
                        if !browsing.narrowsResults, index >= requests.count - 5 {
                            Task { await viewModel.loadMoreMyRequests() }
                        }
                    }
                }
            }
            .padding(.leading, metrics.rowLeading(shellPaysLeading: shellPaysLeading))
            .padding(.trailing, 50)
            .padding(.vertical, 40)
        }
    }

    private func handleSelect(_ request: SeerrRequest) {
        guard let media = request.media, let tmdbID = media.tmdbId else { return }
        let mediaType: SeerrMediaType = (request.type == .tv) ? .tv : .movie
        selectedMedia = SeerrMedia.stub(tmdbID: tmdbID, mediaType: mediaType, title: viewModel.title(for: request),
                                       mediaInfo: SeerrMediaInfo(requestMedia: media))
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "tray")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text("catalog.empty.noRequests")
                .font(.headline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorState(message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 600)
            Button {
                guard let userID = appState.activeSeerrUser?.id else { return }
                Task { await viewModel.loadMyRequests(userID: userID) }
            } label: {
                Text("home.retry")
                    .font(.body)
                    .padding(.horizontal, 32)
                    .padding(.vertical, 12)
            }
            .buttonStyle(SettingsTileButtonStyle())
            .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct CatalogRequestSearch {
    let viewModel: CatalogViewModel
    let browsing: CatalogBrowseState

    var matches: [SeerrRequest] {
        let mediaType = browsing.options.mediaType
        return browsing.directoryEntries(viewModel.myRequests.filter { mediaType == nil || $0.type == mediaType }) {
            viewModel.title(for: $0) ?? ""
        }
    }

    @ViewBuilder
    var emptyState: some View {
        if viewModel.hasMoreMyRequests {
            ContentUnavailableView("catalog.browse.noMatchesYet", systemImage: "magnifyingglass")
        } else if !browsing.query.isEmpty {
            ContentUnavailableView.search(text: browsing.query)
        } else {
            ContentUnavailableView("library.filter.noMatch", systemImage: "line.3.horizontal.decrease")
        }
    }

    @ViewBuilder
    var paginationControl: some View {
        if viewModel.isLoadingMoreRequests {
            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 12)
        } else if viewModel.hasMoreMyRequests {
            Button("catalog.browse.searchMore") { Task { await viewModel.loadMoreMyRequests() } }
                .buttonStyle(.glass)
                .tint(.primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
        }
    }
}

/// Shared by the personal history, filtered requests, and the catalog queue.
struct SeerrRequestArtwork: View {
    let url: URL?
    let type: SeerrMediaType
    let width: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: width > 60 ? 12 : 8, style: .continuous)
        Color.primary.opacity(0.055)
            .frame(width: width, height: width * 1.5)
            .overlay {
                AsyncCachedImage(url: url, showsLoadingArtwork: true) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Image(systemName: type == .tv ? "tv" : "film")
                        .font(.title3).foregroundStyle(.secondary)
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(.primary.opacity(0.08)))
            .accessibilityHidden(true)
    }
}

struct SeerrRequestRow: View {
    let request: SeerrRequest
    let title: String?
    let year: String?
    let posterURL: URL?
    var delivery: SeerrDelivery? = nil
    let onSelect: () -> Void
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var metrics: LayoutMetrics { LayoutMetrics.current(sizeClass) }

    var body: some View {
        FocusableCard(action: onSelect, exposesButtonSemantics: true) { focused in
            HStack(spacing: metrics.rowVerticalPadding) {
                SeerrRequestArtwork(url: posterURL, type: request.type, width: metrics.listPosterSize.width)
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: QueueText.name(title, kind: request.type, id: request.media?.tmdbId ?? 0))
                        .font(metrics.listTitleFont.weight(.semibold))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    Text(verbatim: QueueText.metadata(request.type, year: year, seasons: request.seasons?.map(\.seasonNumber)))
                        .font(metrics.listOverviewFont)
                        .foregroundStyle(.secondary)
                    if let delivery {
                        Text(verbatim: QueueText.delivery(delivery)).font(metrics.listOverviewFont)
                    }
                    if let raw = request.createdAt, let date = ISODateParser.parse(raw) {
                        Label {
                            Text(date, format: .dateTime.day().month(.abbreviated).year())
                        } icon: {
                            Image(systemName: "calendar")
                        }
                        .font(metrics.listOverviewFont)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(Text("queue.requestedOn"))
                        .accessibilityValue(Text(date, style: .date))
                    }
                    SeerrEffectiveRequestBadge(request: request, usesSubtleStyle: true)
                        .padding(.top, 2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .multilineTextAlignment(.leading)
                if request.catalogMedia != nil && !dynamicTypeSize.isAccessibilitySize {
                    Image(systemName: "chevron.forward")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .padding(metrics.rowVerticalPadding)
            .background(Color.Theme.titleDetailCardFill, in: .rect(cornerRadius: 20))
            .contentShape(.rect(cornerRadius: 20))
            .focusStroke(cornerRadius: 20, isFocused: focused)
            .accessibilityElement(children: .combine)
        }
    }
}
