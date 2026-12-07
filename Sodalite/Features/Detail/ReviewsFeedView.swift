import SwiftUI

#if os(iOS) || os(tvOS)

struct MobileReviewsFeedSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState
    @Environment(\.horizontalSizeClass) private var sizeClass
    #if os(iOS)
    @Environment(\.pageBackground) private var pageBackground
    #endif
    @State private var phase: Phase
    @State private var isLoading = false
    @State private var loadRevision = 0
    @State private var refreshFailed = false
    @State private var selectedTitle: JellyfinEnhancedActivityReview.Title?

    let profile: ProfileRef

    init(profile: ProfileRef, cachedReviews: [JellyfinEnhancedActivityReview]?) {
        self.profile = profile
        _phase = State(initialValue: cachedReviews.map { .loaded(ReviewRow.make(for: $0)) } ?? .loading)
    }

    private enum Phase {
        case loading, waitingForServer, unavailable, loaded([ReviewRow]), failed(String)
    }

    private struct ReviewRow: Identifiable {
        let review: JellyfinEnhancedActivityReview
        let occurrence: Int
        var id: String { "\(review.id)|\(occurrence)" }

        static func make(for reviews: [JellyfinEnhancedActivityReview]) -> [ReviewRow] {
            var occurrences: [String: Int] = [:]
            return reviews.map { review in
                let occurrence = occurrences[review.id, default: 0]
                occurrences[review.id] = occurrence + 1
                return ReviewRow(review: review, occurrence: occurrence)
            }
        }
    }

    var body: some View {
        NavigationStack {
            page
                .navigationDestination(item: $selectedTitle) { title in
                    MobileReviewedTitle(title: title, profile: profile)
                }
        }
        .task(id: loadRevision) { [loadRevision] in
            await load(revision: loadRevision)
        }
        .task(id: loadRevision) { [loadRevision] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled, loadRevision == self.loadRevision, case .loading = phase else { return }
            phase = .waitingForServer
        }
        .onChange(of: appState.profileKey) { _, _ in
            if !matchesActiveProfile { dismiss() }
        }
    }

    @ViewBuilder
    private var page: some View {
        #if os(tvOS)
        MobileBrowsePage(
            title: Text("reviews.feed.title"),
            action: MobileBrowseAction(title: "reviews.feed.refresh", symbol: "arrow.clockwise", perform: retry)
        ) {
            LazyVStack(alignment: .leading, spacing: 22) {
                if isRefreshing {
                    ProgressView("reviews.feed.loading")
                }
                feedContents
            }
            .padding(.horizontal, inset)
            .frame(maxWidth: 980)
            .frame(maxWidth: .infinity)
            // The header's Back and Refresh controls sit outside the centered cards.
            .focusSection()
        }
        .onExitCommandIfEnabled(selectedTitle == nil) { dismiss() }
        #else
        List { feedContents }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background { pageBackground.ignoresSafeArea() }
            .navigationTitle("reviews.feed.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.done") { dismiss() }
                        .tint(.primary)
                        .foregroundStyle(.primary)
                }
                ToolbarItem(placement: .primaryAction) {
                    if isRefreshing {
                        ProgressView().accessibilityLabel(Text("reviews.feed.loading"))
                    } else {
                        Button("reviews.feed.refresh", systemImage: "arrow.clockwise", action: retry)
                            .tint(.primary)
                            .foregroundStyle(.primary)
                            .disabled(isLoading)
                            .accessibilityIdentifier("mediaflow.reviews.refresh")
                    }
                }
            }
            .refreshable { await load(revision: loadRevision) }
        #endif
    }

    @ViewBuilder
    private var feedContents: some View {
        if matchesActiveProfile {
            switch phase {
            case .loading:
                ProgressView("reviews.feed.loading")
            case .waitingForServer:
                ProgressView("reviews.feed.waiting")
            case .unavailable:
                Text("reviews.feed.unavailable").foregroundStyle(.secondary)
            case .loaded(let reviews):
                if refreshFailed {
                    Text("reviews.feed.refreshFailed").foregroundStyle(.secondary)
                }
                if reviews.isEmpty {
                    Text("reviews.feed.empty").foregroundStyle(.secondary)
                }
                ForEach(reviews) { row in
                    reviewRow(row.review)
                    #if os(iOS)
                        .listRowInsets(.init(top: 6, leading: inset, bottom: 6, trailing: inset))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    #endif
                }
            case .failed(let message):
                Text(message).foregroundStyle(.secondary)
                Button("home.retry", action: retry)
                    #if os(tvOS)
                    .buttonStyle(SettingsTileButtonStyle())
                    #endif
                    .disabled(isLoading)
            }
        }
    }

    private var isRefreshing: Bool { isLoading && hasLoadedReviews }

    private var hasLoadedReviews: Bool {
        if case .loaded = phase { return true }
        return false
    }

    private var matchesActiveProfile: Bool {
        appState.activeServer?.id == profile.serverID && appState.activeUser?.id == profile.userID
    }

    private var inset: CGFloat { LayoutMetrics.current(sizeClass).rowInset }

    private func reviewRow(_ review: JellyfinEnhancedActivityReview) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ReviewAuthorHeader(userID: review.userID, name: review.userName, date: review.date, score: review.score,
                               serverID: profile.serverID, hasProfileImage: review.userHasPrimaryImage)
            let artwork = MobileReviewedArtwork(title: review.title, serverID: profile.serverID)
            if review.title.supportsDetailNavigation {
                Button {
                    selectedTitle = review.title
                } label: {
                    artwork
                }
                #if os(tvOS)
                .buttonStyle(GridCardButtonStyle())
                .accessibilityIdentifier("mediaflow.reviews.title.\(review.title.id)")
                #else
                .buttonStyle(.plain)
                #endif
            } else {
                artwork
            }
            if let content = review.content, !content.isEmpty {
                Text(verbatim: content)
                    .font(.callout)
                    #if os(tvOS)
                    .fixedSize(horizontal: false, vertical: true)
                    #else
                    .textSelection(.enabled)
                    #endif
            }
        }
        .reviewCardSurface()
        #if os(iOS)
        .frame(maxWidth: 620)
        .frame(maxWidth: .infinity)
        #endif
    }

    private func retry() {
        guard !isLoading else { return }
        loadRevision &+= 1
    }

    private func load(revision: Int) async {
        guard !Task.isCancelled, revision == loadRevision, !isLoading, matchesActiveProfile else { return }
        guard dependencies.isActiveProfile(profile) else {
            phase = .failed(ErrorText.user(for: APIError.unauthorized(message: nil)))
            return
        }
        let key = ProfileKey(serverID: profile.serverID, userID: profile.userID)
        let session = dependencies.sessionRegistry.active
        refreshFailed = false
        if !hasLoadedReviews { phase = .loading }

        isLoading = true
        defer { if revision == loadRevision { isLoading = false } }
        do {
            let reviews = try await session.refreshActivityReviews(for: key)
            guard !Task.isCancelled, revision == loadRevision, matchesActiveProfile,
                  dependencies.isActiveProfile(profile) else { return }
            phase = reviews.map { .loaded(ReviewRow.make(for: $0)) } ?? .unavailable
        } catch {
            guard !Task.isCancelled, revision == loadRevision, matchesActiveProfile,
                  dependencies.isActiveProfile(profile) else { return }
            if case .loaded = phase, (error as? APIError)?.isUnauthorized != true {
                refreshFailed = true
            } else {
                phase = .failed(ErrorText.user(for: error))
            }
        }
    }
}

private struct MobileReviewedArtwork: View {
    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState
    #if os(tvOS)
    @Environment(\.isFocused) private var isFocused
    @FocusState private var isReadOnlyFocused: Bool
    #endif

    let title: JellyfinEnhancedActivityReview.Title
    let serverID: String

    private var item: JellyfinItem {
        JellyfinItem(id: title.id, name: title.name, type: ItemType(rawValue: title.type) ?? .unknown, serverID: serverID)
    }

    private var images: (wide: URL?, poster: URL?) {
        guard DeepLinkRoute.isItemID(title.id) else { return (nil, nil) }
        let service = dependencies.jellyfinImageService
        let wide = service.imageURL(itemID: title.id, serverID: serverID,
                                    imageType: title.hasThumbImage == true ? .thumb : .backdrop, maxWidth: ImageWidth.wideCard)
        let poster = title.hasPrimaryImage == false ? nil : service.imageURL(
            itemID: title.id, serverID: serverID, maxWidth: ImageWidth.wideCard
        )
        return (wide, poster)
    }

    var body: some View {
        #if os(tvOS)
        if title.supportsDetailNavigation {
            artwork.focusStroke(cornerRadius: ArtworkCorner.radius, isFocused: isFocused)
        } else {
            artwork
                .focusStroke(cornerRadius: ArtworkCorner.radius, isFocused: isReadOnlyFocused)
                .focusResponse(.card, isFocused: isReadOnlyFocused)
                .focusableSurface()
                .focused($isReadOnlyFocused)
        }
        #else
        artwork
        #endif
    }

    private var artwork: some View {
        let item = item
        let images = images
        let name = dependencies.spoilerPolicy(userID: appState.activeUser?.id).displayName(of: item)
        return GeometryReader { geometry in
            MediaCard(item: item, imageURL: images.wide, fallbackURL: images.poster, style: .landscape,
                      showsSeriesArtwork: item.type == .series, presentation: .imageOnly, artworkSize: geometry.size)
                .accessibilityHidden(true)
                .overlay(alignment: .bottomLeading) {
                    HStack(spacing: 8) {
                        Text(verbatim: name)
                            .font(.headline)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                        if title.supportsDetailNavigation {
                            Image(systemName: "chevron.forward")
                                .font(.caption.weight(.semibold))
                                .accessibilityHidden(true)
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.top, 24)
                    .padding(.bottom, 11)
                    .background {
                        LinearGradient(colors: [.clear, .black.opacity(0.82)], startPoint: .top, endPoint: .bottom)
                    }
                }
        }
        .aspectRatio(16.0 / 9, contentMode: .fit)
        .clipShape(.rect(cornerRadius: ArtworkCorner.radius))
        .contentShape(.rect(cornerRadius: ArtworkCorner.radius))
    }
}

private struct MobileReviewedTitle: View {
    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState
    @State private var item: JellyfinItem?
    @State private var failure: String?

    let title: JellyfinEnhancedActivityReview.Title
    let profile: ProfileRef

    var body: some View {
        Group {
            if let item {
                DetailRouterView(item: item)
            } else if let failure {
                VStack(spacing: 12) {
                    Text(failure).foregroundStyle(.secondary)
                    Button("home.retry") { Task { await load() } }
                        #if os(tvOS)
                        .buttonStyle(SettingsTileButtonStyle())
                        #endif
                }
                .padding()
            } else {
                ProgressView()
            }
        }
        .task { await load() }
    }

    private func load() async {
        failure = nil
        let client = dependencies.jellyfinClient
        guard let token = client.accessToken else { return }
        let isCurrent = {
            appState.activeServer?.id == profile.serverID && appState.activeUser?.id == profile.userID
                && dependencies.isActiveProfile(profile) && client.accessToken == token
        }
        guard isCurrent() else { return }
        do {
            let loaded = try await client.request(
                endpoint: JellyfinEndpoint.itemDetail(userID: profile.userID, itemID: title.id),
                responseType: JellyfinItem.self,
                sessionIsCurrent: isCurrent
            )
            try Task.checkCancellation()
            guard isCurrent() else { return }
            item = loaded
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, isCurrent() else { return }
            failure = ErrorText.user(for: error)
        }
    }
}

#endif
