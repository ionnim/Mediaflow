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
    var offersAdministrativeQueue = false
    var opensLibraryDetail = false
    @State private var selectedMedia: SeerrMedia?
    #if os(iOS)
    @State private var showsAllRequests = false
    #endif

    var body: some View {
        Group {
            #if os(iOS)
            if showsArtworkGrid {
                mobileContent
                    .mobileLoadingTransition(viewModel.isLoadingRequests && viewModel.myRequests.isEmpty)
            } else {
                classicContent
            }
            #elseif os(tvOS)
            if showsArtworkGrid, !viewModel.myRequests.isEmpty {
                televisionRequestGrid
            } else {
                classicContent
            }
            #else
            classicContent
            #endif
        }
        // Full-screen cover (over the tab bar) instead of a push: the bar is never hidden/removed, so it is never re-templated gray on return (tvOS 26). See detailCover.
        .detailCover(item: $selectedMedia) { media in
            CatalogDetailView(media: media, opensLibraryDetail: opensLibraryDetail)
        }
        #if os(iOS)
        .navigationDestination(isPresented: $showsAllRequests) {
            CatalogAllRequestsView(viewModel: viewModel)
                .navigationTitle("catalog.tab.allRequests")
                .navigationBarTitleDisplayMode(.inline)
            .detailCoverPush(hidesTabBar: false)
            .task {
                await viewModel.loadAllRequests()
                await viewModel.refreshAllRequestsCounts()
            }
        }
        #endif
    }

    @ViewBuilder
    private var classicContent: some View {
        if viewModel.myRequests.isEmpty {
            requestStatus
        } else {
            requestList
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

    #if os(iOS)
    @ViewBuilder
    private var mobileContent: some View {
        let title = Text(artworkTitle)
        let action = offersAdministrativeQueue && appState.activeSeerrUser?.canManageRequests == true
            ? MobileBrowseAction(title: "catalog.tab.allRequests", symbol: "tray.full", perform: { showsAllRequests = true })
            : nil
        if viewModel.myRequests.isEmpty && !viewModel.isLoadingRequests {
            MobileBrowsePage(title: title, action: action) { requestStatus.padding(.top, 32) }
        } else {
            MobileHomeRequestsGrid(viewModel: viewModel, title: title, action: action, onSelect: handleSelect)
        }
    }
    #endif

    #if os(tvOS)
    private var televisionRequestGrid: some View {
        let posterWidth = metrics.posterSize.width
        return ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: posterWidth), spacing: metrics.gridSpacing)],
                      spacing: metrics.gridSpacing) {
                ForEach(Array(viewModel.myRequests.enumerated()), id: \.element.id) { index, request in
                    FocusableCard(action: { handleSelect(request) }, exposesButtonSemantics: true) { isFocused in
                        televisionRequestCard(request, width: posterWidth, isFocused: isFocused)
                    }
                    .onAppear {
                        if index >= viewModel.myRequests.count - 5 {
                            Task { await viewModel.loadMoreMyRequests() }
                        }
                    }
                }
            }
            .padding(.horizontal, metrics.gridInset)
            .padding(.vertical, 36)
        }
        .drivesShellBar()
    }

    private func televisionRequestCard(_ request: SeerrRequest, width: CGFloat, isFocused: Bool) -> some View {
        let media = SeerrMedia.stub(tmdbID: request.media?.tmdbId ?? request.id, mediaType: request.type,
                                    title: viewModel.title(for: request))
        let poster = viewModel.posterURL(for: request, using: dependencies.seerrImageURLs)
        return VStack(alignment: .leading, spacing: 8) {
            SeerrMediaCard(media: media, isFocused: isFocused, posterURL: poster, presentation: .artworkOnly,
                           artworkWidth: width)
                .overlay(alignment: .bottomLeading) { SeerrEffectiveRequestBadge(request: request).padding(10) }
            Text(verbatim: media.displayTitle.isEmpty ? String(localized: "catalog.request.loadingTitle") : media.displayTitle)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .frame(width: width, alignment: .leading)
    }
    #endif

    private var requestList: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                ForEach(Array(viewModel.myRequests.enumerated()), id: \.element.id) { index, request in
                    SeerrRequestRow(
                        request: request, title: viewModel.title(for: request), year: viewModel.year(for: request),
                        posterURL: viewModel.posterURL(for: request, using: dependencies.seerrImageURLs),
                        onSelect: { handleSelect(request) }
                    )
                    .onAppear {
                        if index >= viewModel.myRequests.count - 5 {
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

private struct SeerrRequestRow: View {
    let request: SeerrRequest
    let title: String?
    let year: String?
    let posterURL: URL?
    let onSelect: () -> Void

    var body: some View {
        // FocusableCard so the focus engine can land here; without a focusable child the ScrollView won't scroll on the remote.
        FocusableCard(action: onSelect) { isFocused in
            HStack(spacing: 20) {
                poster

                VStack(alignment: .leading, spacing: 6) {
                    Text(resolvedTitle)
                        .font(.body)
                        .fontWeight(.semibold)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    HStack(spacing: 10) {
                        Image(systemName: typeIcon)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(typeLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let year {
                            Text("·").foregroundStyle(.tertiary)
                            Text(year)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Text("·").foregroundStyle(.tertiary)
                        Text("#\(request.id)")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .monospacedDigit()
                    }

                    // Collapses request.status + media.status into one badge (incl. "Removed" when completed-request media was later deleted server-side).
                    SeerrEffectiveRequestBadge(request: request)
                }

                Spacer()
            }
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .fill(.white.opacity(0.05))
            )
            .focusStroke(cornerRadius: 16, isFocused: isFocused)
        }
    }

    @ViewBuilder
    private var poster: some View {
        if let posterURL {
            AsyncCachedImage(url: posterURL) { image in
                image.resizable().aspectRatio(contentMode: .fill)
            } placeholder: {
                placeholderPoster
            }
            .frame(width: 64, height: 96)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        } else {
            placeholderPoster
                .frame(width: 64, height: 96)
        }
    }

    private var placeholderPoster: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.Theme.restFill)
            Image(systemName: typeIcon)
                .font(.title3)
                .foregroundStyle(.tint)
        }
    }

    private var typeIcon: String {
        switch request.type {
        case .movie: "film"
        case .tv: "tv"
        case .person, .unknown: "person"
        }
    }

    private var typeLabel: String {
        switch request.type {
        case .movie:
            String(localized: "catalog.request.movie", defaultValue: "Movie")
        case .tv:
            String(localized: "catalog.request.tv", defaultValue: "Series")
        case .person, .unknown:
            ""
        }
    }

    /// Real title once the detail fetch returns, else a neutral "Loading…" placeholder (the old "Movie Request · #42" read like a bug).
    private var resolvedTitle: String {
        if let title, !title.isEmpty { return title }
        return String(
            localized: "catalog.request.loadingTitle",
            defaultValue: "Loading…"
        )
    }
}
