#if !os(tvOS)
import SwiftUI

enum WidgetDestination {
    case statistics(StatisticsSection)
    case visibleLibrary(ShelfSnapshot.Library, administrator: Bool)
    case requests(CatalogViewModel)
    case watchlist(ProfileKey)
    case premieres(MobileSearchPremiere.Feed)

    @ViewBuilder var content: some View {
        switch self {
        case .statistics(let section):
            StatisticsView(initialSection: section)
        case .visibleLibrary(let counts, let administrator):
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Доступно этому профилю на текущем сервере").foregroundStyle(.secondary)
                    StatisticsMetricGrid(metrics: [
                        .init(title: String(localized: "search.mobile.movies"), value: counts.movies?.formatted() ?? "—", symbol: "film"),
                        .init(title: String(localized: "search.mobile.shows"), value: counts.series?.formatted() ?? "—", symbol: "tv"),
                        .init(title: String(localized: "player.episodes"), value: counts.episodes?.formatted() ?? "—", symbol: "play.rectangle")
                    ])
                    if let titles = counts.titles {
                        LabeledContent("Фильмы и сериалы вместе", value: titles.formatted())
                    }
                    if let volume = counts.volume {
                        LabeledContent("Объём файлов по данным Jellyfin", value: volume)
                        if counts.partial {
                            Text("Показана нижняя граница. Размер части файлов неизвестен.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if administrator {
                        NavigationLink {
                            StatisticsView(initialSection: .library).detailCoverPush()
                        } label: {
                            Label("Подробная статистика библиотеки", systemImage: "chart.bar")
                        }
                    }
                }.padding()
            }
            .navigationTitle("Медиатеки")
        case .watchlist(let profile):
            WatchlistView(profile: profile)
        case .requests(let model):
            CatalogAllRequestsView(viewModel: model)
                .task {
                    model.allRequestsFilter = .all
                    await model.loadAllRequests()
                    await model.refreshAllRequestsCounts()
                }
        case .premieres(let feed):
            #if os(iOS)
            MobileSearchPremieresPage(currentFeed: { feed })
            #else
            WidgetPremieresList(feed: feed)
            #endif
        }
    }
}

#if os(macOS)
private struct WidgetPremieresList: View {
    let feed: MobileSearchPremiere.Feed
    @Environment(\.dependencies) private var dependencies
    @State private var selected: MobileSearchPremiere?

    var body: some View {
        List(feed.visibleItems) { item in
            Button {
                selected = item
            } label: {
                LabeledContent {
                    Text(item.date, style: .date)
                } label: {
                    Text(verbatim: item.title)
                    if let detail = item.episodeDetail(policy: dependencies.spoilerPolicy(userID: dependencies.activeProfileKey?.userID)) {
                        Text(verbatim: detail).foregroundStyle(.secondary)
                    }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
        .navigationTitle("Скоро")
        .overlay {
            if feed.visibleItems.isEmpty { ContentUnavailableView("Анонсов пока нет", systemImage: "calendar") }
        }
        .detailCover(item: $selected) { premiere in
            switch premiere.source {
            case .movie(let media): CatalogDetailView(media: media)
            case .episode(_, let series): DetailRouterView(item: series)
            }
        }
    }
}
#endif

extension WidgetSession {
    func destination(_ link: ShelfLink) async throws -> DeepLinkPresentation? {
        guard !link.startsPlayback, link.owner == owner, isCurrent else { return nil }
        let viewer = try await viewer()
        guard isCurrent, !Task.isCancelled else { return nil }
        switch link.action {
        case .streams:
            if viewer.policy?.isAdministrator != true {
                publish(.init(owner: owner, kind: .streams, status: .restricted))
            }
            return .widget(.statistics(.live), isCurrent: { isCurrent })
        case .storage, .libraries:
            // Both roles open the same three Jellyfin counts. Scanned files and versions
            // on the administrator's detailed page are different metrics.
            let admin = viewer.policy?.isAdministrator == true
            var counts = try await visibleLibrary()
            guard counts.hasCounts else { throw StatisticsServiceError.sourceUnavailable }
            if admin, link.action == .storage, let saved = ShelfStore.shared?.read(.storage),
               saved.owner == owner, saved.status == .ready, saved.stale > .now, let library = saved.library,
               library.matchesVideoCounts(counts) {
                counts.bytes = library.bytes
                counts.partial = library.partial
            }
            return .widget(.visibleLibrary(counts, administrator: admin), isCurrent: { isCurrent })
        case .watchlist: return .widget(.watchlist(profile), isCurrent: { isCurrent })
        case .saved:
            let changes = try dependencies.watchlistStore.state(for: profile).changes
            guard let change = changes.first(where: { ShelfSnapshot.reference($0.id.uuidString, owner: owner) == link.reference }),
                  let title = change.title, let result = await dependencies.watchlistDestination(for: title, profile: profile),
                  isCurrent, try dependencies.watchlistStore.state(for: profile).isSaved(title) else { return nil }
            switch result {
            case .library(let item): return .library(item, autoPlay: false, isCurrent: { isCurrent })
            case .catalog(let media):
                guard let source = try await catalog() else { return nil }
                return .catalog(media, isCurrent: { source.isCurrent })
            }
        case .requests, .request:
            guard let source = try await catalog() else { return nil }
            if link.action == .request,
               let row = try await source.requests().rows.first(where: { source.reference("request-\($0.id)") == link.reference }),
               let media = row.catalogMedia {
                return .catalog(media, isCurrent: { source.isCurrent })
            }
            return .widget(.requests(source.viewModel()), isCurrent: { source.isCurrent })
        case .premieres, .release:
            guard let source = try await catalog() else { return nil }
            let feed = try await source.feed()
            if let item = feed.visibleItems.first(where: { source.reference($0.id) == link.reference }) {
                switch item.source {
                case .movie(let media): return .catalog(media, isCurrent: { source.isCurrent })
                case .episode(_, let series):
                    // A scheduled episode may be virtual. Revalidate its parent on the active server.
                    guard series.serverID == profile.serverID, source.isCurrent else { return nil }
                    let current = try await dependencies.jellyfinItemService.getItemDetail(userID: profile.userID, itemID: series.id)
                    guard source.isCurrent, current.type == .series, current.id == series.id else { return nil }
                    return .library(current.stamped(serverID: profile.serverID), autoPlay: false, isCurrent: { source.isCurrent })
                }
            }
            return .widget(.premieres(feed), isCurrent: { source.isCurrent })
        default: return nil
        }
    }
}
#endif
