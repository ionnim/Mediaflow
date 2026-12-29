import SwiftUI

#if os(iOS) || os(tvOS)

// SwiftUI can read ForEach identifiers off the main actor.
nonisolated struct TitleReviewEntry: Identifiable, Sendable {
    let review: JellyfinEnhancedReview?
    let privateRating: Double?

    var id: String { review.map { "review.\($0.id)" } ?? "private-rating" }

    static func entries(reviews: [JellyfinEnhancedReview], ownReview: JellyfinEnhancedReview?,
                        personalRating: Double?) -> [Self] {
        var entries = reviews.map { Self(review: $0, privateRating: nil) }
        guard let personalRating, (1...10).contains(personalRating), ownReview?.score == nil else { return entries }
        if let ownReview {
            entries.removeAll { $0.review?.id == ownReview.id }
        }
        entries.insert(Self(review: ownReview, privateRating: personalRating), at: 0)
        return entries
    }
}

struct TitleReviewsSection: View {
    @Environment(\.detailReviewsModel) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var showsReviews = false

    let item: JellyfinItem
    let title: String
    let backdrop: URL?
    let poster: URL?

    private var inset: CGFloat { LayoutMetrics.current(sizeClass).rowInset }
    private var entries: [TitleReviewEntry] {
        TitleReviewEntry.entries(reviews: model?.visibleReviews ?? [], ownReview: model?.ownReview,
                                 personalRating: item.userData?.rating)
    }

    var body: some View {
        let entries = entries
        Group {
            if !entries.isEmpty {
                previews(entries, serverID: model?.serverID ?? item.serverID)
            }
        }
        .navigationDestination(isPresented: $showsReviews) {
            TitleReviewsPage(model: model, item: item, title: title, backdrop: backdrop, poster: poster)
                .modifier(ReviewActionHost())
                .detailCoverPush()
        }
    }

    private func previews(_ entries: [TitleReviewEntry], serverID: String?) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            Button {
                showsReviews = true
            } label: {
                HStack(spacing: 9) {
                    Text("reviews.feed.title").font(.title2.bold())
                    Image(systemName: "chevron.forward")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            #if os(tvOS)
            .buttonStyle(SectionHeadingButtonStyle())
            #else
            .buttonStyle(.plain)
            #endif
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("mediaflow.title-reviews.open")
            .padding(.horizontal, inset)

            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(entries.prefix(8)) { entry in
                        Button {
                            showsReviews = true
                        } label: {
                            TitleReviewCard(entry: entry, serverID: serverID, isPreview: true)
                        }
                        #if os(tvOS)
                        .buttonStyle(GhostTileButtonStyle(cornerRadius: 18))
                        #else
                        .buttonStyle(.plain)
                        #endif
                        .accessibilityIdentifier(entry.review == nil ? "mediaflow.title-reviews.personal-rating" : "mediaflow.title-reviews.preview")
                        .modifier(ReviewCardMenu(source: .title(entry.review, model, item)))
                        .containerRelativeFrame(.horizontal) { width, _ in
                            #if os(tvOS)
                            min(630, max(1, width - (entries.count > 1 ? 36 : 0)))
                            #else
                            min(440, max(1, width - (entries.count > 1 ? 34 : 0)))
                            #endif
                        }
                    }
                }
            }
            .contentMargins(.horizontal, inset, for: .scrollContent)
            #if os(tvOS)
            .contentMargins(.vertical, 12, for: .scrollContent)
            #endif
            .scrollIndicators(.hidden)
            .focusSectionCompat()
        }
    }
}

private struct TitleReviewsPage: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.pageBackground) private var pageBackground

    let model: DetailReviewsModel?
    let item: JellyfinItem
    let title: String
    let backdrop: URL?
    let poster: URL?

    private var inset: CGFloat { LayoutMetrics.current(sizeClass).rowInset }

    var body: some View {
        #if os(tvOS)
        let refresh: MobileBrowseAction? = model.map { model in
            MobileBrowseAction(title: "reviews.feed.refresh", symbol: "arrow.clockwise") {
                Task { await model.refresh() }
            }
        }
        MobileBrowsePage(title: Text("reviews.feed.title"), action: refresh) {
            hero
            reviewList
        }
        .accessibilityIdentifier("mediaflow.title-reviews.page")
        #else
        ScrollView {
            hero
            reviewList
        }
        .background { pageBackground.ignoresSafeArea() }
        .modifier(MobileInlineTitle(title: Text("reviews.feed.title")))
        .toolbar(.visible, for: .navigationBar)
        .tint(.primary)
        .refreshable { await model?.refresh() }
        #endif
    }

    private var reviewList: some View {
        let entries = TitleReviewEntry.entries(reviews: model?.visibleReviews ?? [], ownReview: model?.ownReview,
                                               personalRating: item.userData?.rating)
        #if os(tvOS)
        let contentWidth: CGFloat = 1100
        #else
        let contentWidth: CGFloat = 680
        #endif
        return LazyVStack(alignment: .leading, spacing: 12) {
            #if os(tvOS)
            if model?.isRefreshing == true { ProgressView("reviews.feed.loading") }
            #endif
            if let error = model?.refreshError {
                Text(error).font(.callout).foregroundStyle(.secondary)
            }
            if entries.isEmpty {
                Text("reviews.feed.empty").foregroundStyle(.secondary)
            }
            ForEach(entries) { entry in
                TitleReviewCard(entry: entry, serverID: model?.serverID ?? item.serverID)
                    .modifier(ReviewCardMenu(source: .title(entry.review, model, item)))
            }
        }
        .frame(maxWidth: contentWidth, alignment: .leading)
        .padding(.horizontal, inset)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity)
        .focusSectionCompat()
    }

    private var hero: some View {
        ContentLogoTitle(itemID: item.id, logo: .from(imageTags: item.imageTags, hasFullDetail: true),
                         maximumLogoHeight: 96) {
            Text(verbatim: title)
                .font(.largeTitle.bold())
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
        }
        .environment(\.colorScheme, .dark)
        .frame(maxWidth: 640, alignment: .leading)
        .padding(.horizontal, inset)
        .padding(.vertical, 22)
        .frame(maxWidth: .infinity, minHeight: sizeClass == .compact ? 242 : 330, alignment: .bottomLeading)
        .background {
            GeometryReader { geometry in
                AsyncCachedImage(url: backdrop ?? poster, fallbackURL: backdrop == nil ? nil : poster) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.Theme.surface
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
                .overlay {
                    LinearGradient(colors: [.black.opacity(0.08), .clear, .black.opacity(0.9)],
                                   startPoint: .top, endPoint: .bottom)
                }
            }
            .accessibilityHidden(true)
        }
    }
}

enum ReviewCardAccess: Equatable {
    case author, moderator, readOnly

    static func resolve(isAuthor: Bool, isAdministrator: Bool, canModerate: Bool) -> Self {
        if isAuthor { return .author }
        return isAdministrator && canModerate ? .moderator : .readOnly
    }
}

struct ReviewCardMenu: ViewModifier {
    enum Source {
        case title(JellyfinEnhancedReview?, DetailReviewsModel?, JellyfinItem)
        case activity(JellyfinEnhancedActivityReview, ProfileRef, Bool)
    }

    let source: Source
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.reviewActions) private var actions

    private var access: ReviewCardAccess {
        switch source {
        case let .title(review?, model?, _):
            return .resolve(isAuthor: review.isBy(model.profile.userID),
                            isAdministrator: model.isAdministrator(in: appState), canModerate: review.revision != nil)
        case let .activity(review, profile, canModerate):
            guard review.title.supportsDetailNavigation, dependencies.isActiveProfile(profile),
                  appState.activeServer?.id == profile.serverID, appState.activeUser?.id == profile.userID else { return .readOnly }
            return .resolve(isAuthor: review.isBy(profile.userID),
                            isAdministrator: appState.activeUser?.policy?.isAdministrator == true,
                            canModerate: canModerate || review.revision != nil)
        default: return .readOnly
        }
    }

    func body(content: Content) -> some View {
        let access = access
        content.contextMenu {
            if access == .author {
                Button { perform(edit: true) } label: { Label("reviews.edit", systemImage: "square.and.pencil") }
            }
            if access != .readOnly {
                Button(role: .destructive) { perform(edit: false) } label: {
                    Label("reviews.delete.title", systemImage: "trash")
                }
            }
        }
    }

    private func perform(edit: Bool) {
        guard let actions, !actions.isBusy, edit ? access == .author : access != .readOnly else { return }
        switch source {
        case let .title(review?, model?, item):
            present(review, model: model, item: item, edit: edit, actions: actions)
        case let .activity(row, profile, _):
            actions.isBusy = true
            Task {
                defer { actions.isBusy = false }
                do {
                    let item = try await row.title.loadItem(profile: profile, appState: appState, dependencies: dependencies)
                    guard let key = JellyfinEnhancedReviewKey(item) else { throw APIError.invalidResponse }
                    let model = DetailReviewsModel(key: key, session: dependencies.sessionRegistry.active,
                        profile: ProfileKey(serverID: profile.serverID, userID: profile.userID), appState: appState)
                    await model.refresh()
                    guard dependencies.isActiveProfile(profile) else { return }
                    if case .failed(let reason) = model.phase {
                        actions.error = reason
                        return
                    }
                    guard let review = model.visibleReviews.first(where: row.matches) else {
                        actions.error = String(localized: "reviews.changedOnServer")
                        return
                    }
                    present(review, model: model, item: item, edit: edit, actions: actions)
                } catch is CancellationError {
                    return
                } catch {
                    if dependencies.isActiveProfile(profile) { actions.error = ErrorText.user(for: error) }
                }
            }
        default: break
        }
    }

    private func present(_ review: JellyfinEnhancedReview, model: DetailReviewsModel, item: JellyfinItem,
                         edit: Bool, actions: ReviewActions) {
        guard model.visibleReviews.contains(review) else {
            actions.error = String(localized: "reviews.changedOnServer")
            return
        }
        if edit {
            guard review == model.ownReview else { return }
            actions.open(model, item: item, editText: true)
        } else {
            actions.deletion = .init(model: model, item: item, review: review)
        }
    }
}

private struct TitleReviewCard: View {
    let entry: TitleReviewEntry
    let serverID: String?
    var isPreview = false
    #if os(tvOS)
    @Environment(\.dependencies) private var dependencies
    @FocusState private var isFocused: Bool
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let review = entry.review, let serverID {
                ReviewAuthorHeader(userID: review.userId, name: review.userName, date: review.date,
                                   score: review.score, serverID: serverID, isPreview: isPreview)
            }
            if let privateRating = entry.privateRating {
                TitlePersonalRatingLabel(score: privateRating, title: "reviews.privateRating")
                    .accessibilityIdentifier("mediaflow.title-reviews.personal-rating-value")
            }
            if let review = entry.review {
                let content = review.content ?? ""
                if (isPreview && entry.privateRating == nil) || !content.isEmpty {
                    ReviewSpoilerText(text: content, isSpoiler: review.isSpoiler, isPreview: isPreview).readableReview
                        .font(.callout)
                }
            }
        }
        .reviewCardSurface()
        #if os(tvOS)
        .focusStroke(cornerRadius: 18, isFocused: isFocused)
        .focusResponse(.row, isFocused: isFocused)
        .focusableSurface(!isPreview && !ReviewSpoilerText.needsReader(entry.review?.content)
            && !(entry.review?.isSpoiler == true && dependencies.appearancePreferences.spoilerHideReviews))
        .focused($isFocused)
        #endif
    }
}

struct ReviewAuthorHeader: View {
    @Environment(\.dependencies) private var dependencies
    let userID: String
    let name: String
    let date: Date?
    let score: Double?
    let serverID: String
    var hasProfileImage: Bool? = nil
    var isPreview = false

    var body: some View {
        ReviewAuthorLine(name: name, date: date, score: score, avatarURL: avatarURL, isPreview: isPreview)
    }

    private var avatarURL: URL? {
        guard hasProfileImage != false else { return nil }
        return dependencies.jellyfinImageService.userProfileImageURL(
            userID: userID, tag: nil, serverID: serverID, allowMissingTag: true
        )
    }
}
#endif

extension ReviewSpoilerText {
    @ViewBuilder var readableReview: some View {
        #if os(tvOS)
        if !isPreview && Self.needsReader(text) {
            TVReviewReader(text: text, isSpoiler: isSpoiler)
        } else {
            self
        }
        #else
        self
        #endif
    }

    #if os(tvOS)
    static func needsReader(_ text: String?) -> Bool {
        guard let text else { return false }
        return text.utf16.count > 180 || text.lazy.filter(\.isNewline).prefix(4).count == 4
    }
    #endif
}

#if os(tvOS)
/// Long reviews can extend below the last focusable item in a feed. Reuse the
/// biography reader so each remote move exposes another block, including the end.
private struct TVReviewReader: View {
    let text: String
    let isSpoiler: Bool
    @Environment(\.dependencies) private var dependencies
    @State private var showsText = false

    var body: some View {
        let protected = isSpoiler && dependencies.appearancePreferences.spoilerHideReviews
        VStack(alignment: .leading, spacing: 10) {
            ReviewSpoilerText(text: text, isSpoiler: isSpoiler, isPreview: true)
            Button { showsText = true } label: {
                Label(protected ? "reviews.spoiler.reveal" : "detail.title.more",
                      systemImage: protected ? "eye" : "text.alignleft")
                    .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.glass)
            .tint(.primary)
            .accessibilityIdentifier(protected ? "reviews.spoiler.visibility" : "reviews.read")
        }
        .fullScreenCover(isPresented: $showsText) {
            TextOverlay(text: text, isPresented: $showsText, usesTextOnlyFocus: true)
        }
    }
}
#endif

struct ReviewAuthorLine: View {
    @Environment(\.dynamicTypeSize) private var typeSize

    let name: String
    let date: Date?
    let score: Double?
    let avatarURL: URL?
    var isPreview = false
    var graphicScale: CGFloat = 1

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 10))
        layout {
            HStack(spacing: 10) {
                ProfileAvatar(name: name, url: avatarURL, diameter: 40 * graphicScale, font: .subheadline.weight(.semibold),
                              fill: AnyShapeStyle(Color.Theme.titleDetailCardFill))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: name).font(.subheadline.weight(.semibold))
                        .lineLimit(isPreview ? 1 : nil)
                    if let date {
                        Text(date, format: .dateTime.day().month(.wide).year())
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(isPreview ? 1 : nil)
                    } else if isPreview {
                        Text(verbatim: " ").font(.caption).hidden().accessibilityHidden(true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let score, (1...10).contains(score) {
                stars(score)
            } else if isPreview {
                stars(0).hidden().accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func stars(_ score: Double) -> some View {
        HStack(spacing: 1) {
            ForEach(JellyfinEnhancedReviewDraft.scores, id: \.self) { position in
                let points = score - Double(position - 1)
                let symbol = points >= 1 ? "star.fill" : points >= 0.5 ? "star.leadinghalf.filled" : "star"
                Image(systemName: symbol)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 11 * graphicScale, height: 11 * graphicScale)
                    .foregroundStyle(points >= 0.5 ? Color.yellow : Color.white.opacity(0.55))
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 6)
        .background(Color.Theme.scrim, in: .capsule)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(RatingPickerSheet.label(score)))
    }
}

extension View {
    func reviewCardSurface() -> some View {
        padding(15)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.Theme.titleDetailCardFill, in: .rect(cornerRadius: 18))
            .overlay {
                RoundedRectangle(cornerRadius: 18)
                    .strokeBorder(.primary.opacity(0.06))
                    .allowsHitTesting(false)
            }
    }
}
