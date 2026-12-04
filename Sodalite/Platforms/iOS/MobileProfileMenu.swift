import SwiftUI

enum MobileProfileDestination: String, Identifiable {
    case settings, account, profiles, quickConnect, statistics, reviews, seerr
    var id: Self { self }
}

struct MobileProfileMenu: View {
    let onOpen: (MobileProfileDestination) -> Void
    let onSwitchUser: (RememberedUser) -> Void

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @State private var isExpanded = false
    @ScaledMetric(relativeTo: .body) private var rowHeight = 44

    var body: some View {
        VStack(spacing: 3) {
            header
            if isExpanded {
                Divider().padding(.horizontal, 9).padding(.vertical, 4)
                profiles
                action("settings.mobile.profile.manage", symbol: "person.2", destination: .profiles)
            } else {
                action("auth.quickConnect.title", symbol: "person.badge.key", destination: .quickConnect)
                action("reviews.feed.title", symbol: "text.bubble", destination: .reviews)
                action("settings.stats.title", symbol: "chart.bar.xaxis", destination: .statistics)
                action("tab.settings", symbol: "gearshape", destination: .settings)
            }
        }
        .padding(12)
        .frame(width: 265)
        .foregroundStyle(.primary)
        .presentationCompactAdaptation(.popover)
    }

    private var header: some View {
        Button {
            withAnimation(.snappy(duration: 0.25)) { isExpanded.toggle() }
        } label: {
            HStack(spacing: 11) {
                currentAvatar
                Text(verbatim: appState.activeUser?.name ?? String(localized: "settings.profile.title"))
                    .fontWeight(.semibold)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: isExpanded ? "chevron.down" : "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .frame(minHeight: rowHeight)
            .padding(.horizontal, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("mobile.profile.expand")
    }

    @ViewBuilder
    private var profiles: some View {
        if let server = appState.activeServer {
            let users = dependencies.listRememberedUsers(serverID: server.id).filter { $0.id != appState.activeUser?.id }
            ScrollView {
                VStack(spacing: 3) {
                    row { onOpen(.account) } icon: {
                        currentAvatar
                    } title: {
                        Text("settings.mobile.profile.mine")
                    }
                    ForEach(users) { user in
                        row { onSwitchUser(user) } icon: {
                            avatar(name: user.name, imageURL: dependencies.profileAvatarURL(
                                userID: user.id, tag: user.imageTag, baseURL: dependencies.preferredURL(for: server)
                            ))
                        } title: {
                            Text(verbatim: user.name).lineLimit(1)
                        }
                    }
                }
            }
            .frame(height: min(280, CGFloat(1 + users.count) * (rowHeight + 3)))
        }
    }

    private var currentAvatar: some View {
        let user = appState.activeUser
        return avatar(name: user?.name ?? "", imageURL: user.flatMap {
            dependencies.activeProfileAvatarURL(userID: $0.id, tag: $0.primaryImageTag)
        })
    }

    private func avatar(name: String, imageURL: URL?) -> some View {
        ProfileAvatar(name: name, url: imageURL, diameter: 31, font: .subheadline.weight(.semibold),
                      fill: AnyShapeStyle(.gray), textStyle: AnyShapeStyle(.white))
            .accessibilityHidden(true)
    }

    private func action(_ title: LocalizedStringKey, symbol: String, destination: MobileProfileDestination) -> some View {
        row { onOpen(destination) } icon: {
            Image(systemName: symbol).font(.body.weight(.medium)).frame(width: 31)
                .accessibilityHidden(true)
        } title: {
            Text(title)
        }
    }

    private func row<Icon: View, Title: View>(_ action: @escaping () -> Void,
                                           @ViewBuilder icon: () -> Icon, @ViewBuilder title: () -> Title) -> some View {
        Button(action: action) {
            HStack(spacing: 11) {
                icon()
                title()
                Spacer(minLength: 0)
            }
            .frame(minHeight: rowHeight)
            .padding(.horizontal, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct MobileReviewsFeedSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.pageBackground) private var pageBackground
    @State private var phase = Phase.loading
    @State private var isLoading = false
    @State private var loadRevision = 0
    @State private var refreshFailed = false
    @State private var selectedTitle: JellyfinEnhancedActivityReview.Title?

    let profile: ProfileRef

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
            List {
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
                                .listRowInsets(.init(top: 6, leading: inset, bottom: 6, trailing: inset))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                        }
                    case .failed(let message):
                        Text(message).foregroundStyle(.secondary)
                        Button("home.retry", action: retry)
                            .disabled(isLoading)
                    }
                }
            }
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
                    if isLoading, case .loaded = phase {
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
            .refreshable { await load(revision: loadRevision, refresh: true) }
            .navigationDestination(item: $selectedTitle) { title in
                MobileReviewedTitle(title: title, profile: profile)
            }
        }
        .task(id: loadRevision) { [loadRevision] in
            await load(revision: loadRevision, refresh: loadRevision != 0)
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
                .buttonStyle(.plain)
            } else {
                artwork
            }
            if let content = review.content, !content.isEmpty {
                Text(verbatim: content)
                    .font(.callout)
                    .textSelection(.enabled)
            }
        }
        .reviewCardSurface()
        .frame(maxWidth: 620)
        .frame(maxWidth: .infinity)
    }

    private func retry() {
        guard !isLoading else { return }
        loadRevision &+= 1
    }

    private func load(revision: Int, refresh: Bool) async {
        guard !Task.isCancelled, revision == loadRevision, !isLoading, matchesActiveProfile else { return }
        guard dependencies.isActiveProfile(profile) else {
            phase = .failed(ErrorText.user(for: APIError.unauthorized(message: nil)))
            return
        }
        let key = ProfileKey(serverID: profile.serverID, userID: profile.userID)
        let session = dependencies.sessionRegistry.active
        refreshFailed = false
        if let cached = session.cachedActivityReviews(for: key) {
            phase = .loaded(ReviewRow.make(for: cached.reviews))
            guard refresh || cached.shouldRefresh else { return }
        } else {
            phase = .loading
        }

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
        let item = item
        let images = images
        let name = dependencies.spoilerPolicy(userID: appState.activeUser?.id).displayName(of: item)
        GeometryReader { geometry in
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

struct MobileQuickConnectSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dependencies) private var dependencies
    @FocusState private var isEditing: Bool
    @State private var authorization = QuickConnectAuthorization()

    var body: some View {
        ScrollView {
            VStack(spacing: 25) {
                Text("auth.quickConnect.title")
                    .font(.title3.bold())
                    .frame(minHeight: 44)
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .trailing) {
                        Button { dismiss() } label: {
                            Image(systemName: "xmark").font(.headline)
                                .foregroundStyle(.primary)
                                .frame(width: 44, height: 44)
                                .glassEffect(.regular.interactive(), in: .circle)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("common.close"))
                    }

                codeField

                Text("settings.mobile.quickConnect.instructions")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                if authorization.authorized {
                    Label("settings.mobile.quickConnect.success", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else if let failure = authorization.failure {
                    Text(failure).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
                }

                Button { Task { await authorize() } } label: {
                    Group {
                        if authorization.isSubmitting {
                            ProgressView()
                        } else {
                            Text("settings.mobile.quickConnect.authorize").font(.headline)
                        }
                    }
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!authorization.canSubmit)
                .opacity(authorization.code.count == 6 && !authorization.authorized ? 1 : 0.52)
            }
            .padding(20)
            .frame(maxWidth: 410)
            .frame(maxWidth: .infinity)
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(.ultraThinMaterial)
        .presentationDragIndicator(.visible)
    }

    private var codeField: some View {
        @Bindable var authorization = authorization
        let digits = Array(authorization.code)
        return HStack(spacing: 8) {
            ForEach(0..<6) { index in
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(index == digits.count && isEditing ? Color.primary : Color.secondary.opacity(0.35))
                    .overlay {
                        if digits.indices.contains(index) {
                            Text(String(digits[index])).font(.title2.monospacedDigit().weight(.semibold))
                        }
                    }
                    .frame(maxWidth: 50)
                    .frame(height: 52)
            }
        }
        .accessibilityHidden(true)
        .overlay {
            TextField("", text: $authorization.code)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .foregroundStyle(.clear)
                .tint(.clear)
                .focused($isEditing)
                .accessibilityLabel(Text("settings.mobile.quickConnect.code"))
                .accessibilityIdentifier("mobile.quickConnect.code")
                .disabled(authorization.isSubmitting || authorization.authorized)
        }
        .onChange(of: authorization.code) {
            authorization.normalizeCode()
            if authorization.code.count == 6 { isEditing = false }
        }
    }

    private func authorize() async {
        isEditing = false
        await authorization.authorize(in: dependencies)
    }
}
