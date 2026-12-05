#if os(tvOS)
import SwiftUI

struct TVHomeAssistantSection: View {
    let isShown: Bool
    let viewModel: HomeViewModel
    let onSelect: (JellyfinItem) -> Void

    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focus: Control?
    @State private var isVisible = false
    @State private var request: UUID?
    @State private var films: [JellyfinItem]?
    @State private var suggestion: JellyfinItem?
    @State private var shown = Set<String>()
    @State private var reactions: [String: Int] = [:]
    @State private var message: LocalizedStringKey?

    private enum Control: Hashable { case find, suggestion }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            MediaRowHeading(title: Text("home.mobile.assistant"))
            banner
            if let suggestion {
                HStack(spacing: 16) {
                    reactionButton(1, item: suggestion, title: "home.mobile.assistant.like", icon: "hand.thumbsup")
                    reactionButton(-1, item: suggestion, title: "home.mobile.assistant.dislike", icon: "hand.thumbsdown")
                }
                .buttonStyle(.glass)
                .foregroundStyle(.primary)
                .font(.subheadline)
            }
        }
        .padding(.leading, LayoutMetrics.tv.rowLeading(shellPaysLeading: shellPaysLeading))
        .padding(.trailing, LayoutMetrics.tv.rowInset)
        .focusSection()
        .task(id: request) {
            if let request { await recommend(for: request) }
        }
        .onScrollVisibilityChange(threshold: 0.2) { isVisible = $0 }
        .onChange(of: isShown) { _, visible in
            if !visible { request = nil }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { request = nil }
        }
        .onChange(of: viewModel.loadGeneration) { _, _ in
            request = nil
            films = nil
            suggestion = nil
            message = nil
        }
    }

    private var banner: some View {
        Color.clear
            .containerRelativeFrame(.vertical) { height, _ in max(height * 0.32, 312) }
            .overlay {
                if let suggestion {
                    suggestionContent(suggestion)
                } else {
                    invitation
                }
            }
            .background {
                HomeAssistantArtwork(animates: suggestion == nil && isShown && isVisible
                                     && !reduceMotion && scenePhase == .active)
                    .clipShape(.rect(cornerRadius: 22))
            }
            .foregroundStyle(.white)
    }

    private var invitation: some View {
        VStack(spacing: 12) {
            Image(systemName: "sparkles")
                .font(.system(size: 48, weight: .light))
                .shadow(color: .pink.opacity(0.75), radius: 17)
                .accessibilityHidden(true)
            Text("home.mobile.assistant.prompt")
                .font(.title2.weight(.semibold))
            Text(message ?? "home.mobile.assistant.tv.subtitle")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.82))
            Button(action: startRequest) {
                assistantLabel(request == nil ? "home.mobile.assistant.action" : "home.mobile.assistant.loading",
                               background: .white.opacity(0.16))
            }
            .buttonStyle(GhostTileButtonStyle(cornerRadius: 32))
            .focused($focus, equals: .find)
            .accessibilityIdentifier("home.assistant.find")
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 28)
    }

    private func suggestionContent(_ item: JellyfinItem) -> some View {
        GeometryReader { geometry in
            Button { onSelect(item) } label: {
                MediaCard(item: item, imageURL: viewModel.imageService.backdropURL(for: item),
                          presentation: .imageOnly, artworkSize: geometry.size)
                    .clipShape(.rect(cornerRadius: 22))
            }
            .buttonStyle(GhostTileButtonStyle(cornerRadius: 22))
            .focused($focus, equals: .suggestion)
            .accessibilityLabel(item.name)
            .accessibilityIdentifier("home.assistant.suggestion")
            .overlay(alignment: .bottom) {
                HStack(spacing: 16) {
                    Button(action: startRequest) {
                        assistantLabel(request == nil ? "home.mobile.assistant.next" : "home.mobile.assistant.loading",
                                       background: .black.opacity(0.7))
                    }
                    .accessibilityIdentifier("home.assistant.next")
                    Button {
                        request = nil
                        suggestion = nil
                        message = nil
                        focus = .find
                    } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 64, height: 64)
                            .background(.black.opacity(0.7), in: Circle())
                    }
                    .accessibilityLabel(Text("common.close"))
                    .accessibilityIdentifier("home.assistant.close")
                }
                .buttonStyle(GhostTileButtonStyle(cornerRadius: 32))
                .padding(22)
            }
        }
    }

    private func assistantLabel(_ title: LocalizedStringKey, background: Color) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 24)
            .frame(minHeight: 64)
            .background(background, in: Capsule())
            .overlay { Capsule().strokeBorder(.white.opacity(0.32)) }
    }

    private func reactionButton(_ value: Int, item: JellyfinItem, title: LocalizedStringKey, icon: String) -> some View {
        Button {
            guard request == nil else { return }
            for genre in item.genres ?? [] { reactions[genre, default: 0] += value }
            startRequest()
        } label: {
            Label(title, systemImage: icon)
                .frame(minHeight: 54)
        }
        .accessibilityIdentifier(value > 0 ? "home.assistant.like" : "home.assistant.dislike")
    }

    private func startRequest() {
        guard request == nil else { return }
        message = nil
        request = UUID()
    }

    private func recommend(for request: UUID) async {
        defer { if self.request == request { self.request = nil } }
        let pool: [JellyfinItem]?
        if let films {
            pool = films
        } else {
            pool = await viewModel.loadTVAssistantFilms()
        }
        guard !Task.isCancelled, self.request == request else { return }
        guard let pool else {
            suggestion = nil
            message = "home.mobile.assistant.failed"
            focus = .find
            return
        }
        films = pool
        let next = pool.enumerated().filter { !shown.contains(Self.key(for: $0.element)) }.max { left, right in
            score(left.element, position: left.offset) < score(right.element, position: right.offset)
        }?.element
        suggestion = next
        if let next {
            shown.insert(Self.key(for: next))
            focus = .suggestion
        } else {
            message = shown.isEmpty ? "home.mobile.assistant.empty" : "home.mobile.assistant.feedback.empty"
            focus = .find
        }
    }

    private func score(_ item: JellyfinItem, position: Int) -> Double {
        let reaction = (item.genres ?? []).reduce(0) { $0 + reactions[$1, default: 0] }
        return Double(reaction) + (item.userData?.isFavorite == true ? 0.5 : 0) + 1 / Double(position + 1)
    }

    private static func key(for item: JellyfinItem) -> String {
        HomeMerger.dedupeKey(item) ?? item.originKey
    }
}

private extension HomeViewModel {
    func loadTVAssistantFilms() async -> [JellyfinItem]? {
        let serverPicks = recommendedMovies
        let results = await SourceFanOut.collect(sources, deadline: secondaryDeadline) { source in
            let query = ItemQuery(includeItemTypes: [.movie], sortBy: "CommunityRating", sortOrder: "Descending",
                                  limit: 40, filters: ["IsUnplayed"], fields: JellyfinEndpoint.homeRowFields + ",Genres")
            return try await source.libraryService.getItems(userID: source.userID, query: query).items
                .map { $0.stamped(serverID: source.serverID) }
        }
        let libraries = results.compactMap { outcome -> [JellyfinItem]? in
            if case .value(let films) = outcome { return films }
            return nil
        }
        guard !Task.isCancelled, serverPicks != nil || !libraries.isEmpty else { return nil }
        let candidates = libraries.flatMap { $0 }
        let metadata = Dictionary(candidates.map { ($0.originKey, $0) }, uniquingKeysWith: { first, _ in first })
        let preferred = (serverPicks ?? []).map { metadata[$0.originKey] ?? $0 }
        var seen = Set<String>()
        return (preferred + candidates).filter { item in
            item.type == .movie && !item.isVirtual && item.userData?.played != true
                && (item.userData?.playbackPositionTicks ?? 0) == 0
                && (item.userData?.playedPercentage ?? 0) == 0
                && seen.insert(HomeMerger.dedupeKey(item) ?? item.originKey).inserted
        }
    }
}
#endif
