import SwiftUI

/// Seerr collection page (upstream #52): all parts of a TMDB movie collection with their availability, plus a bulk
/// request for the ones the library is missing. Entered from a Catalog movie detail whose `/movie/{id}` payload
/// carried a `collection` stub, so the parts are fetched only when the page is actually opened.
struct CatalogCollectionView: View {
    let collection: SeerrCollectionRef

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass

    @State private var detail: SeerrCollection?
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var selectedMedia: SeerrMedia?

    /// Radarr defaults for the bulk request, seeded from the pushing movie detail so the options are on screen from
    /// the first frame; only a cold entry has to resolve them here.
    @State private var options: SeerrRequestOptions

    @State private var requestPlan: SeerrCollectionRequestPlan?
    @State private var isCheckingReleases = false
    @State private var showUnconfirmedReleases = false
    @State private var isSubmitting = false
    @State private var requestError: String?
    @State private var bulkResult: BulkRequestResult?

    /// First-screen focus, seeded onto the action button so nothing below the fold claims it and auto-scrolls the page on open.
    @FocusState private var focusedField: Focus?
    private enum Focus: Hashable { case action, confirm }

    private var metrics: LayoutMetrics { LayoutMetrics.current(hSizeClass) }
    private var isPhonePortrait: Bool {
        #if os(iOS)
        hSizeClass == .compact && vSizeClass != .compact
        #else
        false
        #endif
    }

    init(
        collection: SeerrCollectionRef,
        serviceDetails: SeerrServiceDetails? = nil,
        profileID: Int? = nil,
        rootFolder: String? = nil,
        implicitOptions: SeerrRequestDefaults.Implicit? = nil
    ) {
        self.collection = collection
        _options = State(initialValue: SeerrRequestOptions(
            details: serviceDetails,
            profileID: profileID,
            rootFolder: rootFolder,
            implicit: implicitOptions
        ))
    }

    var body: some View {
        content
        .themedRootBackground()
        .titleDetailChrome()
        .hidesToolbarBackground()
        .hidesShellTabBar()
        .navigationDestination(item: $selectedMedia) { media in
            CatalogDetailView(media: media, opensLibraryDetail: true)
                .detailCoverPush()
        }
        .menuPresentation(item: $requestPlan, panel: .plain) { plan in
            requestOptionsSheet(plan)
        }
        .alert("catalog.request.release.title", isPresented: $showUnconfirmedReleases) {
            Button("common.ok", role: .cancel) {}
        } message: {
            Text("catalog.collection.release.unconfirmed")
        }
        .onChange(of: isLoading) { _, loading in
            // Defer dodges the focus-commit race, same as the movie detail.
            if loading == false {
                deferOnMain(by: 0.1) { focusedField = .action }
            }
        }
        .task { await load() }
        .task(id: isCheckingReleases) {
            if isCheckingReleases { await prepareRequest() }
        }
    }

    @ViewBuilder
    private var content: some View {
        if let errorMessage {
            errorState(message: errorMessage)
        } else {
            let poster = dependencies.seerrImageURLs.poster(path: detail?.posterPath ?? collection.posterPath, size: .w780)
            TitleDetailPage(
                backdrop: dependencies.seerrImageURLs.backdrop(path: detail?.backdropPath ?? collection.backdropPath),
                portraitBackdrop: poster,
                poster: poster,
                fitsWidePortraitArtwork: true,
                genres: [],
                certification: nil,
                synopsis: nil
            ) {
                Text(detail?.name ?? collection.name).font(.largeTitle.bold())
            } actions: {
                if !isLoading { actionBlock }
            } metadata: {
                if !parts.isEmpty {
                    Text("detail.collection.itemCount \(parts.count)").font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } sections: {
                if let overview = detail?.overview, !overview.isEmpty {
                    ExpandableTextBox(text: overview)
                        .padding(.horizontal, metrics.rowInset)
                }
                if !isLoading { partsList }
            }
        }
    }

    /// One focusable button in every state, so a Menu press on the first screen pops back instead of exiting the app
    /// and the seeded focus never lands in the grid below the fold. Deliberately not an if/else over two buttons: the
    /// bulk request empties `missingParts` while the sheet is closing, and swapping the view identity underneath
    /// would drop focus into the grid and auto-scroll the page.
    private var actionBlock: some View {
        VStack(alignment: .leading, spacing: 12) {
            GlassActionButton(
                title: actionTitle,
                systemImage: hasMissingParts ? "tray.and.arrow.down" : "checkmark.circle.fill",
                isProminent: hasMissingParts,
                isLoading: isCheckingReleases || isSubmitting,
                disablesWhileLoading: false,
                alwaysShowsLabel: true,
                artworkGlass: .labeled,
                action: {
                    guard !isCheckingReleases, !isSubmitting else { return }
                    if hasMissingParts {
                        isCheckingReleases = true
                    } else {
                        dismiss()
                    }
                }
            )
            .focused($focusedField, equals: .action)
            .frame(maxWidth: isPhonePortrait ? .infinity : nil)

            if let bulkResult {
                Text("catalog.collection.requestResult \(bulkResult.requested) \(bulkResult.attempted)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let requestError {
                Text(requestError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private var partsList: some View {
        VStack(alignment: .leading, spacing: 16) {
            MediaRowHeading(title: Text("detail.collection.items"))
            if parts.isEmpty {
                Text("catalog.collection.empty").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 100)
            } else {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(parts, id: \.stableKey) { part in
                        Button { selectedMedia = part } label: {
                            HStack(alignment: .top, spacing: 16) {
                                SeerrMediaCard(media: part, presentation: .artworkOnly,
                                               artworkWidth: metrics.listPosterSize.width)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(part.displayTitle).font(metrics.listTitleFont.weight(.semibold))
                                    if let year = part.displayYear {
                                        Text(year).font(.subheadline).foregroundStyle(.secondary)
                                    }
                                    if let overview = part.overview, !overview.isEmpty {
                                        Text(overview).font(metrics.listOverviewFont).foregroundStyle(.secondary)
                                            .lineLimit(3)
                                    }
                                    if let status = part.mediaInfo?.displayStatus, status != .unknown {
                                        SeerrStatusBadge(status: status, compact: true)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                Image(systemName: "chevron.forward").font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                            .padding(12)
                        }
                        .buttonStyle(CollectionRowButtonStyle())
                    }
                }
                .focusSectionCompat()
            }
        }
        .padding(.horizontal, metrics.rowInset)
    }

    // MARK: - Request options sheet

    private func requestOptionsSheet(_ plan: SeerrCollectionRequestPlan) -> some View {
        SeerrRequestPanel(
            title: Text(verbatim: detail?.name ?? collection.name),
            subtitle: Text("catalog.collection.release.eligible \(plan.movies.count)"),
            isSubmitting: isSubmitting,
            onCancel: { requestPlan = nil }
        ) {
            if plan.skippedCount > 0 {
                Label("catalog.collection.release.skipped \(plan.skippedCount)", systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            SeerrRequestOptionsForm(options: options)
        } confirm: {
            SeerrRequestConfirmButton(
                title: "catalog.button.request",
                systemImage: "tray.and.arrow.down",
                isLoading: isSubmitting,
                action: {
                    Task {
                        await submitMissing(plan)
                        requestPlan = nil
                    }
                }
            )
            .focused($focusedField, equals: .confirm)
            .disabled(isSubmitting || options.isLoading)
        }
        .onAppear { deferOnMain(by: 0.1) { focusedField = .confirm } }
        .onChange(of: appState.activeSeerrUser) { _, requester in options.setRequester(requester) }
        .task { await options.load(service: dependencies.seerrServiceConfigService, mediaType: .movie) }
    }

    private func errorState(message: String) -> some View {
        // tvOS Menu pops the nav level only with something focusable; a text-only error screen would exit the app instead.
        VStack(spacing: 20) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: hSizeClass == .compact ? 32 : 40))
                .foregroundStyle(.secondary)
            Text(message)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 600)
            HStack(spacing: 16) {
                Button {
                    Task { await load() }
                } label: {
                    Text("home.retry")
                        .padding(.horizontal, 24)
                        .padding(.vertical, 10)
                }
                .buttonStyle(SettingsTileButtonStyle())
                Button {
                    dismiss()
                } label: {
                    Text("common.back")
                        .padding(.horizontal, 24)
                        .padding(.vertical, 10)
                }
                .buttonStyle(SettingsTileButtonStyle())
            }
        }
        .frame(maxWidth: .infinity)
        .screenContentInset()
    }

    // MARK: - Derived

    private var parts: [SeerrMedia] {
        detail?.parts ?? []
    }

    private var missingParts: [SeerrMedia] {
        SeerrCollectionRequestPlan.missingParts(in: parts)
    }

    private var hasMissingParts: Bool { !missingParts.isEmpty }

    private var actionTitle: LocalizedStringKey {
        if hasMissingParts { return "catalog.collection.requestMissing" }
        return bulkResult == nil ? "catalog.collection.allPresent" : "catalog.collection.requested"
    }

    // MARK: - Actions

    private func load() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        // Fire-and-forget: the grid must not wait on best-effort Radarr config that only feeds optional dropdowns.
        options.setRequester(appState.activeSeerrUser)
        Task {
            await options.load(service: dependencies.seerrServiceConfigService, mediaType: .movie)
        }

        do {
            detail = try await dependencies.seerrMediaService.collection(collectionID: collection.id)
        } catch {
            errorMessage = ErrorText.user(for: error)
        }
    }

    private func prepareRequest() async {
        defer { isCheckingReleases = false }
        let profile = appState.activeSeerrProfile
        let serverID = appState.activeSeerrServer?.id
        let requesterID = appState.activeSeerrUser?.id
        let service = dependencies.seerrMediaService
        let plan = await SeerrCollectionRequestPlan.resolve(in: parts, loadReleases: { id in
            try await service.movieDetail(tmdbID: id).releases
        })
        guard !Task.isCancelled,
              appState.activeSeerrProfile == profile,
              appState.activeSeerrServer?.id == serverID,
              appState.activeSeerrUser?.id == requesterID
        else { return }
        guard !plan.movies.isEmpty else {
            showUnconfirmedReleases = true
            return
        }
        options.setRequester(appState.activeSeerrUser)
        requestPlan = plan
    }

    /// Seerr accepts one POST per movie. Send the reviewed set in order.
    private func submitMissing(_ plan: SeerrCollectionRequestPlan) async {
        guard !isSubmitting, !options.isLoading else { return }
        let profile = appState.activeSeerrProfile
        let serverID = appState.activeSeerrServer?.id
        let requesterID = appState.activeSeerrUser?.id

        isSubmitting = true
        requestError = nil
        defer { isSubmitting = false }

        var requested = 0
        var firstFailure: String?

        for movie in plan.movies {
            guard !Task.isCancelled,
                  appState.activeSeerrProfile == profile,
                  appState.activeSeerrServer?.id == serverID,
                  appState.activeSeerrUser?.id == requesterID
            else { break }
            options.setRequester(appState.activeSeerrUser)
            let draft = SeerrRequestDraft(
                mediaType: .movie, tmdbID: movie.id,
                movieReleaseDate: movie.releaseDate, options: options
            )
            do {
                try await draft.send(using: dependencies.seerrRequestService)
                requested += 1
            } catch SeerrRequestError.noSeasonsAvailable {
                // 202: this title turned out to be requested or available after all. Not an error, just nothing to do.
                continue
            } catch {
                // Keep going: one title Radarr cannot take (very new releases are a common case) must not strand the rest.
                if firstFailure == nil { firstFailure = ErrorText.user(for: error) }
            }
        }

        bulkResult = BulkRequestResult(requested: requested, attempted: plan.movies.count)
        requestError = firstFailure

        if requested > 0 {
            // My Requests / the admin queue hold their rows until told.
            NotificationCenter.default.post(name: .seerrRequestsDidChange, object: nil)
        }
        await refreshAfterRequest()
    }

    /// Re-fetches the collection so the part badges pick up their new pending state.
    private func refreshAfterRequest() async {
        guard let refreshed = try? await dependencies.seerrMediaService.collection(
            collectionID: collection.id
        ) else { return }
        detail = refreshed
    }

    private struct BulkRequestResult {
        let requested: Int
        let attempted: Int
    }
}

/// Entry point on a Catalog movie detail: backdrop strip carrying the collection name.
struct SeerrCollectionBanner: View {
    @Environment(\.dependencies) private var dependencies
    let collection: SeerrCollectionRef
    let action: () -> Void

    @Environment(\.horizontalSizeClass) private var hSizeClass

    private var bannerHeight: CGFloat {
        hSizeClass == .compact ? 120 : 200
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("catalog.collection.partOf")
                .font(.title3)
                .fontWeight(.semibold)

            FocusableCard(action: action) { focused in
                ZStack(alignment: .bottomLeading) {
                    AsyncCachedImage(url: dependencies.seerrImageURLs.backdrop(path: collection.backdropPath)) { image in
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } placeholder: {
                        Rectangle().fill(Color.Theme.surface)
                    }
                    .frame(height: bannerHeight)
                    .frame(maxWidth: .infinity)
                    .clipped()

                    LinearGradient(
                        colors: [.clear, .black.opacity(0.5), .black.opacity(0.8)],
                        startPoint: .top,
                        endPoint: .bottom
                    )

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(collection.name)
                                .font(.headline)
                                .lineLimit(2)
                            Text("catalog.collection.view")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(hSizeClass == .compact ? 12 : 20)
                }
                .frame(height: bannerHeight)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: ArtworkCorner.radius))
                .overlay(
                    MediaFocusRing(
                        cornerRadius: ArtworkCorner.radius,
                        isFocused: focused
                    )
                )
            }
        }
    }
}
