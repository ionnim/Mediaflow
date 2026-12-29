import CoreText
import SwiftUI

extension EnvironmentValues {
    @Entry var detailReviewsModel: DetailReviewsModel? = nil
    @Entry var reviewActions: ReviewActions? = nil
    @Entry var episodeRating: EpisodeRatingAction? = nil
}

struct EpisodeRatingAction {
    let source: ProfileKey
    let finish: (JellyfinItem) -> Void
}

/// Episode lists and direct playback from Home have no title star to receive a prompt.
/// Present from the page that launched playback, above its changing action rows.
struct SeriesRatingAfterPlayback: ViewModifier {
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @State private var pending: Completion?
    @State private var waitingForPlayer = false
    @State private var editor: ReviewActions.Editor?

    let session: ServerSession
    let isPlaying: Bool

    private struct Completion: Identifiable {
        let id = UUID()
        let item: JellyfinItem
        let source: ProfileKey
    }

    private struct Context: Equatable {
        let profile: ProfileKey
        let source: ProfileKey
        let session: ObjectIdentifier
        let token: String
        let dismissal: Int
    }

    private var context: Context? {
        guard let profile = appState.profileKey, let server = session.server?.id,
              let user = session.detailUserID(appState: appState),
              let token = session.client.accessToken, !token.isEmpty else { return nil }
        return Context(profile: profile, source: ProfileKey(serverID: server, userID: user),
                       session: ObjectIdentifier(session), token: token, dismissal: appState.requestPlayerDismissal)
    }

    private func action(for launch: Context?) -> EpisodeRatingAction? {
        guard let launch else { return nil }
        return EpisodeRatingAction(source: launch.source) { item in
            guard context == launch, dependencies.playbackPreferences.askForRatingAfterMovie,
                  !session.isActive || !appState.serverReachability.isFailure,
                  !item.isVirtual, item.type == .movie || (item.type == .episode &&
                    (item.parentIndexNumber ?? 0) > 0 && (item.indexNumber ?? 0) > 0 &&
                    item.seriesId?.isEmpty == false) else { return }
            waitingForPlayer = PlayerModalPresence.isPlayerActive
            pending = Completion(item: item, source: launch.source)
        }
    }

    func body(content: Content) -> some View {
        let launch = context
        let playerGone = !isPlaying && !waitingForPlayer
        #if os(iOS)
        // Start checking for a later episode while the player backdrop fades.
        let ready = playerGone || MobilePlayerCoordinator.shared.isClosing ? pending : nil
        #else
        let ready = playerGone ? pending : nil
        #endif
        content
            .environment(\.episodeRating, action(for: launch))
            .onChange(of: launch) { _, _ in
                pending = nil
                editor = nil
            }
            .onChange(of: isPlaying) { _, playing in
                if playing { pending = nil }
            }
            .onReceive(NotificationCenter.default.publisher(for: .playerModalPresenceDidChange)) { _ in
                if waitingForPlayer && !PlayerModalPresence.isPlayerActive { waitingForPlayer = false }
            }
            .task(id: ready?.id) {
                guard let ready, let launch, ready.source == launch.source else { return }
                let result = await resolve(ready.item, for: launch)
                #if os(iOS)
                if result != nil { await MobilePlayerCoordinator.shared.waitForRatingPresentation() }
                #endif
                guard !Task.isCancelled, pending?.id == ready.id, context == launch else { return }
                pending = nil
                guard !PlayerModalPresence.isPlayerActive, dependencies.playbackPreferences.askForRatingAfterMovie,
                      editor == nil else { return }
                editor = result
            }
            .menuPresentation(item: $editor, panel: .plain) { editor in
                DetailReviewsSheet(model: editor.model, item: editor.item, serverID: editor.model.serverID,
                                   refreshOnOpen: false)
            }
    }

    private func resolve(_ item: JellyfinItem, for launch: Context) async -> ReviewActions.Editor? {
        let title: JellyfinItem
        if item.type == .movie {
            title = item
        } else {
            guard let series = await Self.lastAvailableSeries(for: item, session: session, user: launch.source.userID,
                                                              isCurrent: { context == launch }) else { return nil }
            title = series
        }
        guard let key = JellyfinEnhancedReviewKey(title) else { return nil }
        let model = DetailReviewsModel(key: key, session: session, profile: launch.source, appState: appState)
        guard await model.prepareRatingPrompt(privateScore: title.userData?.rating) else { return nil }
        return ReviewActions.Editor(model: model, item: title, editText: false)
    }

    static func lastAvailableSeries(for episode: JellyfinItem, session: ServerSession, user: String,
                                    isCurrent: () -> Bool) async -> JellyfinItem? {
        guard let seriesID = episode.seriesId, !seriesID.isEmpty, episode.type == .episode, !episode.isVirtual,
              (episode.parentIndexNumber ?? 0) > 0, (episode.indexNumber ?? 0) > 0, isCurrent() else { return nil }
        // One lightweight, fresh listing across all seasons. The absence of an
        // autoplay suggestion alone is not evidence that the viewer is caught up.
        let query = ItemQuery(parentID: seriesID, includeItemTypes: [.episode], enableTotalRecordCount: true,
                              enableUserData: false, enableImages: false, isMissing: false, isVirtualItem: false,
                              fields: "", bypassesResponseCache: true)
        guard let episodes = try? await session.itemService.getCollectionItems(userID: user, query: query),
              !Task.isCancelled, isCurrent(), EpisodeSuccession.isLastAvailable(episode, in: episodes),
              let series = try? await session.itemService.getItemDetail(userID: user, itemID: seriesID),
              !Task.isCancelled, isCurrent(), series.id == seriesID, series.type == .series else { return nil }
        return series
    }
}

/// Keeps the editor and both community surfaces on the same per-title response.
struct TitleDetailReviews: ViewModifier {
    @Environment(\.appState) private var appState
    @Environment(\.scenePhase) private var scenePhase
    @State private var loaded: (identity: Identity, model: DetailReviewsModel)?

    let item: JellyfinItem?
    let session: ServerSession

    private struct Identity: Hashable {
        let session: ObjectIdentifier
        let profile: ProfileKey
        let title: JellyfinEnhancedReviewKey
        let token: String
    }

    private var identity: Identity? {
        guard let item, let title = JellyfinEnhancedReviewKey(item),
              let serverID = session.server?.id, let userID = session.detailUserID(appState: appState),
              let token = session.client.accessToken, !token.isEmpty else { return nil }
        return Identity(session: ObjectIdentifier(session), profile: ProfileKey(serverID: serverID, userID: userID),
                        title: title, token: token)
    }

    func body(content: Content) -> some View {
        let identity = identity
        let model = loaded?.identity == identity ? loaded?.model : nil
        content
            // The portrait and landscape action rows have different view identities.
            // Keep the sheet and its draft above both rows, including after playback.
            .modifier(ReviewActionHost())
            .environment(\.detailReviewsModel, model)
            .task(id: identity) {
                guard let identity else {
                    loaded = nil
                    return
                }
                if let model {
                    await model.refresh()
                } else {
                    let model = DetailReviewsModel(key: identity.title, session: session, profile: identity.profile, appState: appState)
                    loaded = (identity, model)
                    await model.refresh()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active, let model else { return }
                Task { await model.refresh() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .jellyfinEnhancedReviewDidChange)) { note in
                guard note.object as? JellyfinClient === session.client, let model, !model.isWriting,
                      let changed = note.userInfo?["title"] as? JellyfinEnhancedReviewKey,
                      changed == identity?.title else { return }
                Task { await model.refresh() }
            }
    }
}

struct DetailReviewsButton: View {
    @Environment(\.detailReviewsModel) private var model
    @State private var isShowingMissingMatch = false

    let item: JellyfinItem
    let hasFullDetail: Bool
    var afterPlayback: Binding<RatingPrompt?> = .constant(nil)
    var artworkGlass: ArtworkGlassStyle? = nil
    var onDismiss: (() -> Void)? = nil
    #if !os(iOS)
    var legacyRating: Double? = nil
    var onLegacyRating: ((RatingPrompt) -> Void)? = nil
    #endif

    var body: some View {
        if item.type == .movie || item.type == .series {
            if let model {
                #if !os(iOS)
                if case .unavailable = model.phase, let onLegacyRating {
                    legacyRatingButton(onLegacyRating)
                } else {
                    enhancedReviewButton(model)
                }
                #else
                enhancedReviewButton(model)
                #endif
            } else if !hasFullDetail || JellyfinEnhancedReviewKey(item) != nil {
                // Library rows can arrive without ProviderIds.
                GlassActionButton(title: "reviews.title", systemImage: "star",
                                  isLoading: true, artworkGlass: artworkGlass, action: {})
            } else {
                #if !os(iOS)
                if let onLegacyRating {
                    legacyRatingButton(onLegacyRating)
                } else {
                    missingMatchButton
                }
                #else
                missingMatchButton
                #endif
            }
        }
    }

    private func enhancedReviewButton(_ model: DetailReviewsModel) -> some View {
        EnhancedReviewButton(model: model, afterPlayback: afterPlayback, item: item,
                             artworkGlass: artworkGlass, onDismiss: onDismiss)
            .id(ObjectIdentifier(model))
    }

    private var missingMatchButton: some View {
        let rating = item.userData?.rating
        return GlassActionButton(title: "reviews.title", systemImage: rating == nil ? "star" : "star.fill",
                                 artworkGlass: artworkGlass, symbolColor: rating != nil ? .yellow : nil) {
            isShowingMissingMatch = true
        }
        .accessibilityValue(rating.map(RatingPickerSheet.label) ?? "")
        .alert("reviews.title", isPresented: $isShowingMissingMatch) {
            Button("common.done", role: .cancel) {}
        } message: {
            Text("reviews.missingTmdb")
        }
    }

    #if !os(iOS)
    private func legacyRatingButton(_ action: @escaping (RatingPrompt) -> Void) -> some View {
        let rating = legacyRating
        return GlassActionButton(title: rating == nil ? "detail.rate" : "detail.rating",
                                 systemImage: rating == nil ? "star" : "star.fill",
                                 subtitle: rating.map(RatingPickerSheet.label), artworkGlass: artworkGlass,
                                 symbolColor: rating != nil ? .yellow : nil) {
            action(RatingPrompt(itemID: item.id))
        }
        .accessibilityValue(rating.map(RatingPickerSheet.label) ?? "")
        .onChange(of: afterPlayback.wrappedValue?.id, initial: true) { _, _ in
            guard let prompt = afterPlayback.wrappedValue, prompt.itemID == item.id else { return }
            afterPlayback.wrappedValue = nil
            if rating == nil { action(prompt) }
        }
    }
    #endif
}

private struct EnhancedReviewButton: View {
    @Environment(\.reviewActions) private var actions
    @Environment(\.titleDetailPersonalScore) private var serverScore
    let model: DetailReviewsModel
    @Binding var afterPlayback: RatingPrompt?

    let item: JellyfinItem
    let artworkGlass: ArtworkGlassStyle?
    let onDismiss: (() -> Void)?

    private var status: PersonalReviewStatus {
        PersonalReviewStatus(own: model.ownReview, serverScore: serverScore, privateScore: item.userData?.rating)
    }

    var body: some View {
        let status = status
        GlassActionButton(
            title: "reviews.title",
            systemImage: status.hasReviewOrRating ? "star.fill" : "star",
            subtitle: status.label,
            artworkGlass: artworkGlass,
            symbolColor: status.hasReviewOrRating ? .yellow : nil
        ) {
            actions?.open(model, item: item, onDismiss: onDismiss)
        }
        .accessibilityValue(status.label ?? "")
        #if os(iOS)
        .task(id: model.phase == .loading ? nil : afterPlayback?.id) {
            guard model.phase != .loading, let prompt = afterPlayback else { return }
            await MobilePlayerCoordinator.shared.waitForRatingPresentation()
            guard !Task.isCancelled, afterPlayback?.id == prompt.id else { return }
            presentAfterPlayback(prompt)
        }
        #else
        .onChange(of: model.phase == .loading ? nil : afterPlayback?.id, initial: true) { _, pendingID in
            guard pendingID != nil, let prompt = afterPlayback else { return }
            presentAfterPlayback(prompt)
        }
        #endif
    }

    private func presentAfterPlayback(_ prompt: RatingPrompt) {
        afterPlayback = nil
        #if os(iOS)
        guard !PlayerModalPresence.isPlayerActive else { return }
        #endif
        guard prompt.itemID == item.id, actions?.editor == nil, case .available = model.phase,
              status.score == nil else { return }
        actions?.open(model, item: item, onDismiss: onDismiss)
    }
}

@Observable
final class DetailReviewsModel {
    enum Phase: Equatable {
        case loading
        case unavailable
        case available([JellyfinEnhancedReview])
        case failed(String)
    }

    enum Comparisons {
        case loading
        case unavailable
        case loaded([Double: [JellyfinEnhancedPersonalRating]])
        case failed
    }

    private(set) var phase: Phase = .loading
    private(set) var comparisons: Comparisons = .loading
    private(set) var supportsSpoilers = false
    private(set) var isRefreshing = false
    private(set) var isWriting = false
    private(set) var refreshError: String?
    var writeError: String?

    private let key: JellyfinEnhancedReviewKey
    private let session: ServerSession
    let profile: ProfileKey
    private let service: JellyfinEnhancedReviewsService
    private var hasCurrentReviews = false
    @ObservationIgnored private var comparisonRequestID: UUID?

    var serverID: String { profile.serverID }

    func isAdministrator(in appState: AppState) -> Bool {
        let user = session.isActive ? appState.activeUser : session.user
        return session.server?.id == serverID && user?.id == profile.userID && user?.policy?.isAdministrator == true
    }

    convenience init(key: JellyfinEnhancedReviewKey, session: ServerSession, profile: ProfileKey, appState: AppState) {
        let service = JellyfinEnhancedReviewsService(client: session.client, viewerID: profile.userID) {
            session.server?.id == profile.serverID && session.detailUserID(appState: appState) == profile.userID
        }
        self.init(key: key, session: session, profile: profile, service: service)
    }

    var visibleReviews: [JellyfinEnhancedReview] {
        guard case .available(let reviews) = phase else { return [] }
        return reviews
    }

    var ownReview: JellyfinEnhancedReview? { service.ownReview(in: visibleReviews) }
    var isBusy: Bool { isRefreshing || isWriting }
    var canWrite: Bool { hasCurrentReviews && !isBusy }
    var hasReviewPanel: Bool {
        if case .available = phase { return true }
        return false
    }

    init(key: JellyfinEnhancedReviewKey, session: ServerSession, profile: ProfileKey,
         service: JellyfinEnhancedReviewsService) {
        self.key = key
        self.session = session
        self.profile = profile
        self.service = service
    }

    func refresh() async {
        guard !isBusy else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        do {
            let snapshot = try await service.availableReviews(for: key)
            phase = snapshot.map { .available($0.reviews) } ?? .unavailable
            supportsSpoilers = snapshot?.supportsSpoilers ?? false
            hasCurrentReviews = snapshot != nil
            refreshError = nil
        } catch is CancellationError {
            return
        } catch {
            hasCurrentReviews = false
            let message = ErrorText.user(for: error)
            if case .available = phase {
                refreshError = message
            } else {
                phase = .failed(message)
            }
        }
    }

    /// An existing score can also come from the server summary when the
    /// viewer's row isn't included in the visible reviews.
    func prepareRatingPrompt(privateScore: Double?) async -> Bool {
        if let privateScore, (1...10).contains(privateScore) { return false }
        await refresh()
        guard !Task.isCancelled, case .available = phase else { return false }
        if let ownReview { return ownReview.score == nil }
        do {
            return try await service.titleScores(for: key, showCommunity: false)?.personal == nil
        } catch {
            return false
        }
    }

    func loadComparisons(refresh: Bool = false) async {
        let requestID = UUID()
        comparisonRequestID = requestID
        let cached = session.cachedReviewRatings(for: profile)
        if let cached {
            showComparisons(cached)
        } else {
            comparisons = .loading
        }
        do {
            let entry = try await session.loadReviewRatings(for: profile, refresh: refresh)
            guard !Task.isCancelled, comparisonRequestID == requestID else { return }
            showComparisons(entry)
        } catch is CancellationError {
            return
        } catch {
            if cached == nil, !Task.isCancelled, comparisonRequestID == requestID {
                comparisons = .failed
            }
        }
    }

    private func showComparisons(_ entry: FilterCache.ReviewRatingsEntry) {
        guard let ratings = entry.ratings else {
            comparisons = .unavailable
            return
        }
        comparisons = .loaded(Dictionary(grouping: ratings.filter { $0.key != key }, by: \.score))
    }

    func titles(matching score: Double) -> [JellyfinEnhancedPersonalRating] {
        guard case .loaded(let ratings) = comparisons else { return [] }
        return ratings[score, default: []]
    }

    func write(_ draft: JellyfinEnhancedReviewDraft?, replacing original: JellyfinEnhancedReview?,
               item: JellyfinItem, moderating: Bool = false) async -> Bool {
        guard canWrite else { return false }
        isWriting = true
        writeError = nil
        defer { isWriting = false }

        do {
            switch try await service.write(draft, replacing: original, for: key, moderating: moderating) {
            case .saved:
                // A failed follow-up read must not leave the deleted card on screen.
                if draft == nil, let original {
                    phase = .available(visibleReviews.filter { !$0.isBy(original.userId) })
                }
                if moderating {
                    session.invalidateReviewActivity(for: profile)
                } else {
                    session.updateCachedReviewRating(for: profile, item: item, score: draft?.score)
                }
                hasCurrentReviews = false
                return true
            case .changedOnServer(let reviews):
                phase = .available(reviews)
                writeError = String(localized: "reviews.changedOnServer")
            case .unavailable:
                phase = .unavailable
                hasCurrentReviews = false
            case .spoilersUnavailable:
                supportsSpoilers = false
                writeError = String(localized: "reviews.spoiler.unavailable")
            }
        } catch is CancellationError {
            return false
        } catch {
            writeError = ErrorText.user(for: error)
        }
        return false
    }
}

/// One presenter per screen, independent of lazy cards and their position in the feed.
@MainActor @Observable
final class ReviewActions {
    struct Editor: Identifiable {
        let id = UUID()
        let model: DetailReviewsModel
        let item: JellyfinItem
        let editText: Bool
    }

    struct Deletion {
        let model: DetailReviewsModel
        let item: JellyfinItem
        let review: JellyfinEnhancedReview
    }

    var editor: Editor?
    var deletion: Deletion?
    var error: String?
    var isBusy = false
    var onDismiss: (() -> Void)?

    func open(_ model: DetailReviewsModel, item: JellyfinItem, editText: Bool = false, onDismiss: (() -> Void)? = nil) {
        guard editor == nil else { return }
        self.onDismiss = onDismiss
        editor = Editor(model: model, item: item, editText: editText)
    }

    func delete(_ target: Deletion, appState: AppState) async {
        let model = target.model
        let moderating = !target.review.isBy(model.profile.userID)
        guard !isBusy, !moderating || model.isAdministrator(in: appState) else { return }
        isBusy = true
        defer { isBusy = false }
        if await model.write(nil, replacing: target.review, item: target.item, moderating: moderating) {
            await model.refresh()
        } else {
            error = model.writeError ?? model.refreshError ?? String(localized: "reviews.changedOnServer")
        }
    }
}

struct ReviewActionHost: ViewModifier {
    @Environment(\.detailReviewsModel) private var model
    @Environment(\.appState) private var appState
    @State private var actions = ReviewActions()

    func body(content: Content) -> some View {
        @Bindable var actions = actions
        content
            .environment(\.reviewActions, actions)
            .overlay { if actions.isBusy { ProgressView().padding().background(.regularMaterial, in: Capsule()) } }
            .menuPresentation(item: $actions.editor, panel: .plain, onDismiss: {
                actions.onDismiss?()
                actions.onDismiss = nil
            }) { editor in
                DetailReviewsSheet(model: editor.model, item: editor.item, serverID: editor.model.serverID,
                                   editText: editor.editText)
            }
            .alert("reviews.delete.title", isPresented: Binding(
                get: { actions.deletion != nil }, set: { if !$0 { actions.deletion = nil } }
            ), presenting: actions.deletion) { target in
                Button("delete.confirm.deleteButton", role: .destructive) {
                    Task { await actions.delete(target, appState: appState) }
                }
                Button("common.cancel", role: .cancel) {}
            } message: { target in
                Text(verbatim: target.review.userName + " · " + target.item.name)
            }
            .alert("reviews.title", isPresented: Binding(
                get: { actions.error != nil }, set: { if !$0 { actions.error = nil } }
            )) { Button("common.close", role: .cancel) {} } message: {
                Text(verbatim: actions.error ?? "")
            }
            .onChange(of: appState.profileKey) { _, _ in self.actions = ReviewActions() }
            .onChange(of: model.map(ObjectIdentifier.init)) { previous, _ in
                if previous != nil { self.actions = ReviewActions() }
            }
    }
}

struct DetailReviewsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dependencies) private var dependencies
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    // TextEditor may retain its binding while SwiftUI takes it off screen.
    @State private var draft: JellyfinEnhancedReviewDraft
    @State private var original: JellyfinEnhancedReview?
    @State private var isEditingText = false
    @State private var awaitingSavedReview = false
    @State private var reviewToDelete: JellyfinEnhancedReview?
    @State private var confirmDeletion = false
    @State private var isRatingLightOn = false
    @FocusState private var isReviewTextFocused: Bool

    let model: DetailReviewsModel
    let item: JellyfinItem
    let serverID: String
    #if os(tvOS)
    private let contentWidth: CGFloat = 1440
    private let horizontalInset: CGFloat = 44
    private let comparisonPosterWidth: CGFloat = 116
    #else
    private let contentWidth: CGFloat = 560
    private let horizontalInset: CGFloat = 22
    private let comparisonPosterWidth: CGFloat = 86
    #endif

    private let refreshOnOpen: Bool

    init(model: DetailReviewsModel, item: JellyfinItem, serverID: String, editText: Bool = false,
         refreshOnOpen: Bool = true) {
        self.refreshOnOpen = refreshOnOpen
        self.model = model
        self.item = item
        self.serverID = serverID
        _original = State(initialValue: model.ownReview)
        _draft = State(initialValue: JellyfinEnhancedReviewDraft(review: model.ownReview))
        _isEditingText = State(initialValue: editText)
    }

    private var savedDraft: JellyfinEnhancedReviewDraft { JellyfinEnhancedReviewDraft(review: original) }
    private var privateRating: Double? { model.ownReview?.score == nil ? item.userData?.rating : nil }
    private var hasEditedReview: Bool { draft.content != savedDraft.content || draft.marksSpoiler != savedDraft.marksSpoiler }
    private var hasChanges: Bool { hasEditedReview || draft.score != savedDraft.score }
    private var hasConflict: Bool { hasChanges && original != model.ownReview && !awaitingSavedReview }
    private var isSaving: Bool { model.isWriting || (awaitingSavedReview && model.isRefreshing) }
    private var canSave: Bool {
        model.canWrite && !awaitingSavedReview && !hasConflict && hasChanges && draft.canSave
            && (model.supportsSpoilers || !draft.marksSpoiler)
    }

    var body: some View {
        VStack(spacing: 0) {
            #if !os(tvOS)
            header
            #endif

            ScrollView {
                #if os(tvOS)
                header.focusSection()
                #endif
                VStack(alignment: .leading, spacing: 24) {
                    titleCard
                    reviewPanel
                }
                .frame(maxWidth: contentWidth, alignment: .leading)
                .padding(.horizontal, horizontalInset)
                .padding(.top, 12)
                .padding(.bottom, 28)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await model.refresh() }
            #endif

            if model.hasReviewPanel, isSaving || (hasChanges && !awaitingSavedReview) {
                saveBar
            }
        }
        #if os(iOS)
        .background {
            ratingLight.ignoresSafeArea()
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground {
            if reduceTransparency {
                Color.Theme.surface
            } else {
                Rectangle().fill(.ultraThinMaterial)
                    .overlay { Color.Theme.surface.opacity(0.54) }
                    .environment(\.colorScheme, .dark)
            }
        }
        #elseif os(tvOS)
        .frame(maxWidth: 1600, maxHeight: .infinity)
        .background {
            let shape = RoundedRectangle(cornerRadius: 36)
            shape.fill(Color.Theme.surface)
                .overlay { ratingLight.clipShape(shape) }
                .overlay { shape.strokeBorder(Color.Theme.panelEdge, lineWidth: 1) }
        }
        .padding(.horizontal, 72)
        .padding(.vertical, 38)
        #else
        .frame(width: 624)
        .frame(minHeight: 500, idealHeight: 700)
        .background { ratingLight.ignoresSafeArea() }
        .presentationBackground(Material.detailSheet)
        #endif
        .onAppear {
            isRatingLightOn = true
            if isEditingText { isReviewTextFocused = true }
        }
        // Keep the glass editor dark without changing the presenting title's
        // appearance during the sheet transition.
        .environment(\.colorScheme, .dark)
        .task { if refreshOnOpen { await model.refresh() } }
        .task(id: model.hasReviewPanel) {
            guard model.hasReviewPanel else { return }
            await model.loadComparisons()
        }
        .onChange(of: model.ownReview) { _, latest in
            if !hasChanges && !awaitingSavedReview && !model.isWriting {
                loadDraft(latest)
            }
        }
        .onChange(of: model.canWrite) { _, canWrite in
            if canWrite && awaitingSavedReview {
                loadDraft(model.ownReview)
            }
        }
        .alert("reviews.delete.title", isPresented: $confirmDeletion, presenting: reviewToDelete) { review in
            Button("delete.confirm.deleteButton", role: .destructive) {
                Task { await write(nil, replacing: review) }
            }
            Button("common.cancel", role: .cancel) {}
        } message: { _ in
            Text("reviews.delete.message")
        }
    }

    private var ratingLight: some View {
        ReviewRatingIllumination(level: draft.score ?? 0)
            .opacity(isRatingLightOn ? 1 : 0)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.65), value: isRatingLightOn)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.34), value: draft.score)
    }

    private var header: some View {
        HStack(spacing: 16) {
            Text("reviews.title")
                .font(.title3.weight(.bold))
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("reviews.editor.title")
            Spacer(minLength: 0)
            #if os(iOS)
            GlassCloseButton { dismiss() }
                .tint(.white)
                .accessibilityLabel(Text("common.close"))
            #else
            GlassActionButton(title: "common.close", systemImage: "xmark", action: { dismiss() })
            #endif
        }
        .frame(maxWidth: contentWidth)
        .padding(.horizontal, horizontalInset)
        .padding(.top, 20)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
    }

    private var titleCard: some View {
        HStack(alignment: .center, spacing: 17) {
            ReviewPoster(item: item, serverID: serverID, width: 88)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: item.name)
                    .font(.title2.weight(.bold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if let year = item.productionYear {
                    Text(year, format: .number.grouping(.never))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if let privateRating {
                    TitlePersonalRatingLabel(score: privateRating, title: "reviews.privateRating")
                        .accessibilityIdentifier("reviews.private-rating")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(13)
        .background(Color.Theme.restFillFaint, in: RoundedRectangle(cornerRadius: 24))
        .overlay {
            RoundedRectangle(cornerRadius: 24)
                .strokeBorder(Color.Theme.panelEdge, lineWidth: 1)
        }
    }

    @ViewBuilder
    private var reviewPanel: some View {
        switch model.phase {
        case .loading:
            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 30)
        case .unavailable:
            Text("reviews.unavailable").foregroundStyle(.secondary)
        case .failed(let message):
            refreshMessage(message)
        case .available(let reviews):
            ratingSection
            if let score = draft.score {
                comparisonSection(score: score)
            }
            textSection
            let otherReviews = reviews.filter { $0.userId != model.ownReview?.userId }
            if !otherReviews.isEmpty {
                communitySection(otherReviews)
            }
        }
    }

    private var ratingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(privateRating == nil ? "rating.title" : "reviews.publicRating")
                .font(.headline)
                .accessibilityHidden(true)
            ReviewRatingPicker(score: $draft.score, originalScore: original?.score)
                .disabled(model.isWriting || awaitingSavedReview)
            if let message = model.refreshError {
                refreshMessage(message)
            }
            if !hasChanges, let message = model.writeError {
                Text(verbatim: message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func comparisonSection(score: Double) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("reviews.sameScore \(score.formatted(.number.precision(.fractionLength(0...2))))")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            switch model.comparisons {
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            case .unavailable:
                Text("reviews.sameScore.unavailable")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            case .failed:
                Text("reviews.sameScore.failed")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("home.retry") { Task { await model.loadComparisons(refresh: true) } }
                    .font(.subheadline.weight(.semibold))
            case .loaded:
                let matches = model.titles(matching: score)
                if matches.isEmpty {
                    Text("reviews.sameScore.empty")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: 12) {
                            ForEach(matches) { match in
                                VStack(alignment: .leading, spacing: 6) {
                                    ReviewPoster(rating: match, serverID: serverID, width: comparisonPosterWidth)
                                        .accessibilityHidden(true)
                                    Text(verbatim: match.name)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(2)
                                }
                                .frame(width: comparisonPosterWidth, alignment: .leading)
                                .accessibilityElement(children: .combine)
                                #if os(tvOS)
                                .focusable()
                                #endif
                            }
                        }
                        #if os(tvOS)
                        .padding(.vertical, 8)
                        .padding(.horizontal, 4)
                        #endif
                    }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .accessibilityIdentifier("reviews.sameScore.rail")
                }
            }
        }
    }

    private var textSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Text("reviews.mine")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if let review = model.ownReview, !awaitingSavedReview {
                    #if os(tvOS)
                    GlassActionButton(title: "reviews.delete.title", systemImage: "trash", isDestructive: true) {
                        reviewToDelete = review
                        confirmDeletion = true
                    }
                    .disabled(!model.canWrite)
                    #else
                    Menu {
                        Button(role: .destructive) {
                            reviewToDelete = review
                            confirmDeletion = true
                        } label: {
                            Label("reviews.delete.title", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.body.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .background(Color.Theme.restFill, in: Circle())
                    }
                    .accessibilityLabel(Text("reviews.actions"))
                    .disabled(!model.canWrite)
                    #endif
                }
            }

            if isEditingText {
                spoilerMarkButton
                #if os(tvOS)
                TextField("reviews.text", text: $draft.text)
                    .focused($isReviewTextFocused)
                    .textInputAutocapitalization(.sentences)
                    .disabled(model.isWriting)
                    .accessibilityIdentifier("reviews.text")
                #else
                TextEditor(text: $draft.text)
                    .focused($isReviewTextFocused)
                    #if os(iOS)
                    .textInputAutocapitalization(.sentences)
                    #endif
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(minHeight: 130)
                    .background(Color.Theme.restFill, in: RoundedRectangle(cornerRadius: 15))
                    .accessibilityLabel(Text("reviews.text"))
                    .accessibilityIdentifier("reviews.text")
                    .disabled(model.isWriting)
                #endif
                HStack {
                    Button("common.cancel") {
                        draft.text = savedDraft.text
                        draft.isSpoiler = savedDraft.isSpoiler
                        isReviewTextFocused = false
                        isEditingText = false
                    }
                    .disabled(model.isWriting)
                    Spacer()
                    Text(verbatim: "\(draft.content.utf16.count)/\(JellyfinEnhancedReviewDraft.maximumContentLength)")
                        .monospacedDigit()
                        .foregroundStyle(draft.exceedsContentLimit ? Color.red : Color.secondary)
                }
                .font(.footnote)
            } else {
                if !draft.content.isEmpty {
                    ReviewSpoilerText(text: draft.content, isSpoiler: draft.marksSpoiler).readableReview
                }
                Button {
                    isEditingText = true
                    isReviewTextFocused = true
                } label: {
                    Label(draft.content.isEmpty ? "reviews.add" : "reviews.edit", systemImage: "square.and.pencil")
                        .font(.subheadline.weight(.semibold))
                }
                #if os(tvOS)
                .buttonStyle(.glass)
                .tint(.primary)
                #else
                .tint(.white)
                #endif
                .disabled(!model.canWrite || awaitingSavedReview)
            }
        }
        .padding(15)
        .background(Color.Theme.restFill, in: RoundedRectangle(cornerRadius: 20))
    }

    private var spoilerMarkButton: some View {
        let status: LocalizedStringKey = draft.isSpoiler ? "reviews.spoiler.state.present" : "reviews.spoiler.state.absent"
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Button {
                    draft.isSpoiler.toggle()
                } label: {
                    Label("reviews.spoiler.mark", systemImage: draft.isSpoiler ? "checkmark.circle.fill" : "eye.slash")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.glass)
                .tint(.primary)
                .disabled(!model.supportsSpoilers || !model.canWrite || awaitingSavedReview)
                .accessibilityAddTraits(draft.isSpoiler ? .isSelected : [])
                .accessibilityValue(Text(status))
                .accessibilityIdentifier("reviews.spoiler.mark")

                Spacer(minLength: 0)
                Text(status)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
            }

            if !model.supportsSpoilers {
                Text("reviews.spoiler.unavailable")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func communitySection(_ reviews: [JellyfinEnhancedReview]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("reviews.community")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            ForEach(reviews, id: \.userId) { review in
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: review.userName)
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let score = review.score {
                            let tint = communityScoreColor(score)
                            Text(RatingPickerSheet.label(score))
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .foregroundStyle(tint)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(tint.opacity(0.14), in: Capsule())
                        }
                    }
                    if let content = review.content, !content.isEmpty {
                        ReviewSpoilerText(text: content, isSpoiler: review.isSpoiler).readableReview
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(14)
                .background(Color.Theme.restFillFaint, in: RoundedRectangle(cornerRadius: 16))
                #if os(tvOS)
                .focusable(!ReviewSpoilerText.needsReader(review.content)
                    && !(review.isSpoiler && dependencies.appearancePreferences.spoilerHideReviews))
                #endif
            }
        }
    }

    private func communityScoreColor(_ score: Double) -> Color {
        switch score {
        case ..<5: RGBColor(hex: 0xFFA29A).color
        case ..<7: RGBColor(hex: 0xF9C776).color
        case ..<9: RGBColor(hex: 0x8AE5A6).color
        default: RGBColor(hex: 0x68DCCD).color
        }
    }

    private var saveBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if hasConflict {
                Text("reviews.changedOnServer")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("reviews.loadServerVersion") {
                    loadDraft(model.ownReview)
                    model.writeError = nil
                }
                    .font(.subheadline.weight(.semibold))
                    .disabled(!model.canWrite)
            } else if let message = model.writeError {
                Text(verbatim: message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Button {
                let proposed = draft
                let base = original
                isReviewTextFocused = false
                Task { await write(proposed, replacing: base) }
            } label: {
                ZStack {
                    Text(hasEditedReview ? "common.save" : "reviews.saveRating")
                        .font(.headline)
                        .multilineTextAlignment(.center)
                        .opacity(isSaving ? 0 : 1)
                    if isSaving {
                        ProgressView().tint(.white)
                    }
                }
                .padding(.horizontal, 26)
                .padding(.vertical, 12)
                .frame(minWidth: 176, minHeight: 48)
                .foregroundStyle(.primary)
            }
            #if os(iOS)
            .environment(\.colorScheme, .dark)
            .detailArtworkGlass()
            #else
            .buttonStyle(.glass)
            .tint(.primary)
            #endif
            .disabled(!canSave)
            .opacity(canSave || isSaving ? 1 : 0.48)
            .accessibilityIdentifier("reviews.save")
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: contentWidth)
        .padding(.horizontal, horizontalInset)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
    }

    private func refreshMessage(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: message)
                .foregroundStyle(.secondary)
            Button("home.retry") { Task { await model.refresh() } }
                .disabled(model.isBusy)
        }
        .font(.subheadline)
    }

    private func write(_ value: JellyfinEnhancedReviewDraft?, replacing review: JellyfinEnhancedReview?) async {
        guard await model.write(value, replacing: review, item: item) else { return }
        isReviewTextFocused = false
        isEditingText = false
        awaitingSavedReview = true
        if value == nil { draft = JellyfinEnhancedReviewDraft(review: nil) }
        await model.refresh()
        if model.canWrite { loadDraft(model.ownReview) }
    }

    private func loadDraft(_ review: JellyfinEnhancedReview?) {
        original = review
        draft = JellyfinEnhancedReviewDraft(review: review)
        awaitingSavedReview = false
    }
}

private struct ReviewRatingPicker: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.isEnabled) private var isEnabled
    #if os(tvOS)
    @ScaledMetric(relativeTo: .title) private var figureHeight: CGFloat = 200
    @FocusState private var isScoreFocused: Bool
    @State private var showsScores = false
    #else
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @ScaledMetric(relativeTo: .title) private var figureHeight: CGFloat = 216
    @GestureState private var dragFraction: Double?
    #if os(iOS)
    @State private var feedbackCount = 0
    #endif
    #endif

    @Binding var score: Double?
    let originalScore: Double?

    private var choices: [Double?] {
        var values = JellyfinEnhancedReviewDraft.scores.map(Double.init)
        // Keep a fractional score imported from another server without rounding it.
        if let originalScore, !values.contains(originalScore) {
            values.append(originalScore)
            values.sort()
        }
        return [nil] + values.map(Optional.some)
    }

    var body: some View {
        let text = score?.formatted(.number.precision(.fractionLength(0...2))) ?? "–"

        VStack(spacing: 0) {
            ZStack {
                ReviewRatingDust()

                GlassEffectContainer(spacing: 0) {
                    ZStack {
                        ReviewGlassNumeral(text: text)
                            .id(text)
                            .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    }
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.21), value: text)
                }
            }
            .frame(height: figureHeight)
            .accessibilityHidden(true)

            slider
        }
        #if os(tvOS)
        .defaultFocus($isScoreFocused, true)
        #endif
    }

    #if !os(tvOS)
    private var slider: some View {
        let options = choices
        let selected = options.firstIndex(of: score) ?? 0
        let lastIndex = options.count - 1

        return VStack(spacing: 0) {
            GeometryReader { geometry in
                let trackHeight: CGFloat = 36
                let thumbDiameter: CGFloat = 29.5
                let inset = trackHeight / 2
                let travel = max(1, geometry.size.width - inset * 2)
                let position = dragFraction ?? Double(selected) / Double(lastIndex)
                let thumbX = inset + CGFloat(position) * travel

                ZStack(alignment: .leading) {
                    Capsule().fill(.black.opacity(reduceTransparency ? 0.40 : 0.20))
                        .overlay { Capsule().strokeBorder(.white.opacity(0.10)) }
                        .frame(height: trackHeight)

                    Circle().fill(.white.opacity(reduceTransparency ? 1 : 0.90))
                        .frame(width: thumbDiameter, height: thumbDiameter)
                        .glassEffect(reduceTransparency ? .identity : .clear, in: .circle)
                        .offset(x: thumbX - thumbDiameter / 2)
                        .animation(reduceMotion || dragFraction != nil ? nil : .smooth(duration: 0.18),
                                   value: position)
                        .allowsHitTesting(false)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($dragFraction) { touch, fraction, _ in
                            fraction = trackFraction(at: touch.location.x, inset: inset, travel: travel)
                        }
                        .onChanged { touch in
                            let fraction = trackFraction(at: touch.location.x, inset: inset, travel: travel)
                            select(Int((fraction * Double(lastIndex)).rounded()), from: options)
                        },
                    including: isEnabled ? .all : .none
                )
            }
            .frame(height: 44)

            HStack {
                Text(verbatim: "–")
                Spacer()
                Text(10, format: .number)
            }
            .font(.caption.monospacedDigit().weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 9)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("rating.title"))
        .accessibilityValue(Text(score.map(RatingPickerSheet.label) ?? String(localized: "rating.none")))
        .accessibilityIdentifier("reviews.score")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: select(selected + 1, from: options)
            case .decrement: select(selected - 1, from: options)
            @unknown default: break
            }
        }
        #if os(iOS)
        .sensoryFeedback(trigger: feedbackCount) { _, _ in
            guard let score else { return nil }
            let weight: SensoryFeedback.Weight = switch score {
            case ..<4: .light
            case ..<7: .medium
            default: .heavy
            }
            let level = min(10, max(1, score))
            let intensity = 0.24 + (min(level, 7) - 1) * (0.76 / 9) + max(0, level - 7) * 0.021
            return .impact(weight: weight, intensity: intensity)
        }
        #endif
        .padding(.horizontal, horizontalSizeClass == .regular ? 28 : 18)
    }

    private func trackFraction(at x: CGFloat, inset: CGFloat, travel: CGFloat) -> Double {
        Double(min(1, max(0, (x - inset) / travel)))
    }
    #else
    private var slider: some View {
        let options = choices
        let selected = options.firstIndex(of: score) ?? 0
        let last = options.count - 1
        return Button {
            showsScores = true
        } label: {
            HStack(spacing: 18) {
                sliderArrow("chevron.left", enabled: selected > 0)
                VStack(spacing: 5) {
                    GeometryReader { geometry in
                        let trackHeight: CGFloat = 42
                        let thumbDiameter: CGFloat = 34
                        let inset = trackHeight / 2
                        let travel = max(1, geometry.size.width - inset * 2)
                        let thumbX = inset + CGFloat(selected) / CGFloat(last) * travel

                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(.black.opacity(reduceTransparency ? 0.40 : 0.20))
                                .overlay { Capsule().strokeBorder(.white.opacity(0.10)) }
                                .focusStroke(Capsule(), isFocused: isScoreFocused)

                            Circle()
                                .fill(.white.opacity(reduceTransparency ? 1 : 0.90))
                                .frame(width: thumbDiameter, height: thumbDiameter)
                                .glassEffect(reduceTransparency ? .identity : .clear, in: .circle)
                                .offset(x: thumbX - thumbDiameter / 2)
                                .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: selected)
                        }
                    }
                    .frame(height: 42)

                    HStack {
                        Text(verbatim: "–")
                        Spacer()
                        Text(10, format: .number)
                    }
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                }
                sliderArrow("chevron.right", enabled: selected < last)
            }
            .padding(.horizontal, 20)
            .frame(maxWidth: 800)
            .contentShape(Rectangle())
        }
        .buttonStyle(BareButtonStyle())
        .frame(maxWidth: .infinity, alignment: .center)
        .focused($isScoreFocused)
        .onMoveCommand { direction in
            switch direction {
            case .left: select(selected - 1, from: options)
            case .right: select(selected + 1, from: options)
            default: break
            }
        }
        .accessibilityLabel(Text("rating.title"))
        .accessibilityValue(Text(score.map(RatingPickerSheet.label) ?? String(localized: "rating.none")))
        .accessibilityIdentifier("reviews.score")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: select(selected + 1, from: options)
            case .decrement: select(selected - 1, from: options)
            @unknown default: break
            }
        }
        .menuPresentation(isPresented: $showsScores, onDismiss: { isScoreFocused = true }) {
            CatalogPickerSheet(
                title: LocalizedStringKey("rating.title"),
                options: options.enumerated().map { index, value in
                    .init(id: String(index), label: value.map(RatingPickerSheet.label) ?? String(localized: "rating.none"))
                },
                selectedID: String(selected),
                onSelect: { id in
                    if let index = Int(id) { select(index, from: options) }
                    showsScores = false
                },
                onCancel: { showsScores = false }
            )
        }
    }

    private func sliderArrow(_ systemName: String, enabled: Bool) -> some View {
        Image(systemName: systemName)
            .font(.callout.weight(.semibold))
            .foregroundStyle(.primary.opacity(enabled && isScoreFocused ? 0.9 : 0.28))
            .padding(.bottom, 30)
            .accessibilityHidden(true)
    }
    #endif

    private func select(_ index: Int, from options: [Double?]) {
        guard isEnabled, options.indices.contains(index), options[index] != score else { return }
        score = options[index]
        #if os(iOS)
        feedbackCount &+= 1
        #endif
    }
}

private struct ReviewGlassNumeral: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    #if !os(macOS)
    private static let font: CTFont = {
        let base = UIFont.systemFont(ofSize: 100, weight: .semibold)
        let descriptor = base.fontDescriptor.withDesign(.rounded) ?? base.fontDescriptor
        return UIFont(descriptor: descriptor, size: base.pointSize) as CTFont
    }()
    #endif

    let text: String

    var body: some View {
        #if os(macOS)
        Text(verbatim: text)
            .font(.system(size: 144, weight: .semibold, design: .rounded))
            .foregroundStyle(.white.opacity(reduceTransparency ? 1 : 0.76))
        #else
        let glyph = MobileRankedNumberStyle.outline(for: text, using: Self.font)
        let shape = ReviewGlassNumeralShape(outline: Path(glyph.path), capHeight: glyph.capHeight)
        let fill = LinearGradient(
            colors: [.white.opacity(reduceTransparency ? 0.66 : 0.29),
                     .white.opacity(reduceTransparency ? 0.28 : 0.035),
                     .white.opacity(reduceTransparency ? 0.46 : 0.19)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
        let reflection = LinearGradient(
            stops: [
                .init(color: .white.opacity(0.82), location: 0),
                .init(color: .white.opacity(0.16), location: 0.36),
                .init(color: .black.opacity(0.24), location: 0.60),
                .init(color: .white.opacity(0.61), location: 1)
            ],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )

        shape.fill(fill)
            .glassEffect(reduceTransparency ? .identity : .clear, in: shape)
            .overlay {
                shape.stroke(reflection, lineWidth: 1.15)
                    .shadow(color: .black.opacity(0.30), radius: 2, x: 0, y: 1)
            }
            .allowsHitTesting(false)
        #endif
    }
}

private nonisolated struct ReviewGlassNumeralShape: Shape {
    let outline: Path
    let capHeight: CGFloat

    func path(in rect: CGRect) -> Path {
        let bounds = outline.boundingRect
        guard bounds.width > 0, bounds.height > 0 else { return Path() }

        let scaleY = rect.height * 0.86 / max(capHeight, bounds.height)
        let scaleX = min(scaleY * 0.76, rect.width * 0.88 / bounds.width)
        return outline.applying(CGAffineTransform(
            a: scaleX, b: 0, c: 0, d: -scaleY,
            tx: rect.midX - bounds.midX * scaleX, ty: rect.midY + bounds.midY * scaleY
        ))
    }
}

private struct ReviewRatingIllumination: View, Animatable {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var level: Double

    var animatableData: Double {
        get { level }
        set { level = newValue }
    }

    static func accent(for level: Double) -> Color {
        let neutral = RGBColor(hex: 0x789BAE).color
        let red = RGBColor(hex: 0xFF4F63).color
        let yellow = RGBColor(hex: 0xF5CE4F).color
        let green = RGBColor(hex: 0x5DDB68).color
        switch level {
        case ..<1: return neutral.mix(with: red, by: max(0, level))
        case ...4: return red
        case ..<5: return red.mix(with: yellow, by: level - 4)
        case ...6: return yellow
        case ..<7: return yellow.mix(with: green, by: level - 6)
        default: return green
        }
    }

    var body: some View {
        let tint = Self.accent(for: level)
        let dark = Color(red: 0.055, green: 0.06, blue: 0.085)
        let position = min(1, max(0, level / 10))

        GeometryReader { geometry in
            let span = max(geometry.size.width, geometry.size.height)
            ZStack {
                LinearGradient(stops: [
                    .init(color: dark.mix(with: tint, by: 0.30), location: 0),
                    .init(color: dark.mix(with: tint, by: 0.44), location: 0.38),
                    .init(color: dark.mix(with: tint, by: 0.27), location: 0.71),
                    .init(color: dark.mix(with: tint, by: 0.48), location: 1)
                ], startPoint: .topLeading, endPoint: .bottomTrailing)

                RadialGradient(
                    colors: [tint.mix(with: .white, by: 0.23).opacity(0.36), tint.opacity(0.12), .clear],
                    center: UnitPoint(x: 0.23 + 0.53 * position, y: 0.46 - 0.10 * position),
                    startRadius: 0, endRadius: span * 0.58
                )

                RadialGradient(
                    colors: [.white.opacity(0.13), .clear],
                    center: UnitPoint(x: 0.14 + 0.25 * position, y: 0.05),
                    startRadius: 0, endRadius: geometry.size.width * 0.84
                )
            }
        }
        .opacity(reduceTransparency ? 1 : 0.87)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct ReviewRatingDust: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var isInViewport = true

    private struct Dust {
        let x: Double
        let y: Double
        let phase: Double
        let radius: Double
        let opacity: Double
    }

    private static let dust = (0..<26).map { index in
        let value = Double(index)
        let angle = value * 2.39996323
        let distance = 0.47 * (value / 26).squareRoot()
        return Dust(x: cos(angle) * distance, y: sin(angle) * distance, phase: value * 1.37,
                    radius: 0.35 + Double(index % 6) * 0.14,
                    opacity: 0.22 + Double(index % 5) * 0.065)
    }

    var body: some View {
        let animates = !reduceMotion && isInViewport && scenePhase == .active
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animates)) { context in
            let time = animates ? context.date.timeIntervalSinceReferenceDate : 0
            Canvas { graphics, size in
                for mote in Self.dust {
                    let x = mote.x + 0.038 * sin(time * 0.31 + mote.phase)
                    let y = mote.y + 0.054 * cos(time * 0.22 + mote.phase)
                    let light = min(1, max(0, (0.49 - hypot(x, y)) * 7))
                    let fade = 0.78 + 0.22 * sin(time * 0.64 + mote.phase)
                    let dot = CGRect(x: (0.5 + x) * size.width - mote.radius,
                                     y: (0.5 + y) * size.height - mote.radius,
                                     width: 2 * mote.radius, height: 2 * mote.radius)
                    graphics.fill(Path(ellipseIn: dot), with: .color(.white.opacity(mote.opacity * light * fade)))
                }
            }
        }
        .onScrollVisibilityChange(threshold: 0.1) { isInViewport = $0 }
        .allowsHitTesting(false)
    }
}

private struct ReviewPoster: View {
    @Environment(\.dependencies) private var dependencies

    let itemID: String
    let imageTag: String?
    let isSeries: Bool
    let serverID: String
    let width: CGFloat

    init(item: JellyfinItem, serverID: String, width: CGFloat) {
        itemID = item.id
        imageTag = item.imageTags?.primary
        isSeries = item.type == .series
        self.serverID = serverID
        self.width = width
    }

    init(rating: JellyfinEnhancedPersonalRating, serverID: String, width: CGFloat) {
        itemID = rating.id
        imageTag = rating.imageTag
        isSeries = rating.key.mediaType == "tv"
        self.serverID = serverID
        self.width = width
    }

    var body: some View {
        let url = DeepLinkRoute.isItemID(itemID) ? dependencies.jellyfinImageService.imageURL(
            itemID: itemID, serverID: serverID, tag: imageTag, maxWidth: ImageWidth.card
        ) : nil
        AsyncCachedImage(url: url, showsLoadingArtwork: true) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            Image(systemName: isSeries ? "tv" : "film")
                .font(.title2)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.Theme.surfaceElevated)
        }
        .frame(width: width, height: width * 1.5)
        .clipShape(RoundedRectangle(cornerRadius: 13))
        .overlay {
            RoundedRectangle(cornerRadius: 13)
                .strokeBorder(Color.Theme.hairline, lineWidth: 1)
        }
    }
}
