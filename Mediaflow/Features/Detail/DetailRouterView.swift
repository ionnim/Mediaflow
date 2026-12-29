import SwiftUI

struct DetailRouterView: View {
    @Environment(\.appState) private var appState
    @Environment(\.serverSession) private var inheritedSession
    let item: JellyfinItem
    /// TopShelf playAction: start playback as soon as the detail view model is ready. Collections and playlists ignore it; the shelf never emits them and "play a collection" is not a defined action.
    var autoPlay: Bool = false
    /// With `autoPlay`: start at zero instead of the resume position (a card menu's "Play from Beginning").
    var autoPlayFromBeginning: Bool = false
    var sharedSeconds: Int?
    var sharedVersion: String?

    private struct Identity: Hashable {
        let profile: ProfileKey?
        let server: String?
        let type: ItemType
        let id: String
    }

    var body: some View {
        DetailRoutePage(item: item, autoPlay: autoPlay, autoPlayFromBeginning: autoPlayFromBeginning,
                        sharedSeconds: sharedSeconds, sharedVersion: sharedVersion)
            .id(Identity(profile: appState.profileKey, server: item.serverID ?? inheritedSession?.server?.id,
                         type: item.type, id: item.id))
    }
}

private struct DetailRoutePage: View {
    @Environment(\.dependencies) private var dependencies
    @Environment(\.serverSession) private var inheritedSession
    let item: JellyfinItem
    let autoPlay: Bool
    let autoPlayFromBeginning: Bool
    let sharedSeconds: Int?
    let sharedVersion: String?

    /// The copy of the film on another combined server the viewer picked a version of (upstream #240).
    /// The page moves over to it whole, so progress, favourite and playback all answer to that
    /// server and never mix two servers' state on one screen.
    @State private var twinRoute: TwinRoute?

    private struct TwinRoute {
        let item: JellyfinItem
        let sourceID: String
    }

    private var shown: JellyfinItem { twinRoute?.item ?? item }

    var body: some View {
        Group {
            switch item.type {
            case .movie:
                MovieDetailView(
                    item: shown,
                    autoPlay: autoPlay && twinRoute == nil,
                    autoPlayFromBeginning: autoPlayFromBeginning,
                    initialSourceID: twinRoute?.sourceID ?? sharedVersion,
                    sharedSeconds: twinRoute == nil ? sharedSeconds : nil,
                    onSwitchToServerTwin: selectServerTwin
                )
                // A fresh page, not an updated one: its view model, version pick and twin lookup
                // all belong to the item they were built for.
                .id(shown.originKey)
            case .series:
                SeriesDetailView(item: item, autoPlay: autoPlay, autoPlayFromBeginning: autoPlayFromBeginning)
            #if !os(tvOS)
            case .person:
                let name = PersonName.usesRussian ? PersonName.russianSpelling(in: [item.name]) : nil
                PersonDetailView(route: PersonRoute(
                    tmdbID: item.tmdbID, jellyfinPersonID: item.id, name: item.name, confirmedName: name,
                    portrait: PersonPortrait(jellyfinID: item.id, tag: item.imageTags?.primary)
                ))
            #endif
            case .episode:
                if let seriesId = item.seriesId {
                    SeriesDetailView(
                        item: JellyfinItem(seriesStub: seriesId, name: item.seriesName ?? ""),
                        initialEpisode: item,
                        autoPlay: autoPlay,
                        autoPlayFromBeginning: autoPlayFromBeginning,
                        sharedSeconds: sharedSeconds
                    )
                } else {
                    // No parent series to show: fall back to the
                    // standalone episode page.
                    MovieDetailView(
                        item: item, autoPlay: autoPlay, autoPlayFromBeginning: autoPlayFromBeginning,
                        onSwitchToServerTwin: selectServerTwin
                    )
                }
            case .boxSet:
                CollectionDetailView(item: item)
            case .playlist:
                PlaylistDetailView(item: item)
            default:
                MovieDetailView(
                    item: item, autoPlay: autoPlay, autoPlayFromBeginning: autoPlayFromBeginning,
                    onSwitchToServerTwin: selectServerTwin
                )
            }
        }
        .hidesShellTabBar()
        .environment(\.serverSession, session)
        .modifier(ThemeSongClaim(itemID: themeSongItemID, session: session))
    }

    private func selectServerTwin(_ twin: ServerTwin, _ source: MediaSource) {
        let ownServer = item.serverID ?? (inheritedSession ?? dependencies.sessionRegistry.active).server?.id
        twinRoute = twin.serverID == ownServer && twin.item.id == item.id
            ? nil : TwinRoute(item: twin.item, sourceID: source.id)
    }

    /// upstream #219. An episode plays its series' song (the server inherits it); a playlist has none.
    private var themeSongItemID: String? {
        switch item.type {
        case .movie, .series, .season, .boxSet: shown.id
        case .episode: item.seriesId
        default: nil
        }
    }

    /// An item without a `ServerId` (the series stub built for an episode) stays on the session it
    /// was opened from.
    private var session: ServerSession {
        guard shown.serverID != nil else { return inheritedSession ?? dependencies.sessionRegistry.active }
        return dependencies.sessionRegistry.session(for: shown)
    }
}

struct DetailPlaybackUpdates: ViewModifier {
    @Environment(\.dependencies) private var dependencies
    @Environment(\.scenePhase) private var scenePhase
    let model: DetailViewModel?
    let session: ServerSession
    let playing: Bool
    var selection: Binding<JellyfinItem?> = .constant(nil)

    private struct Key: Equatable {
        let session: UserDataBinding
        let model: ObjectIdentifier
        let title: String
    }

    private var subscription: Key? {
        guard scenePhase == .active, !playing, let model, model.hasFullDetail, !model.isLoadingSeasons,
              !model.isLoadingEpisodes, let key = UserDataBinding(session, dependencies),
              model.acceptsPlayback(key) else { return nil }
        return Key(session: key, model: ObjectIdentifier(model), title: model.item.id)
    }

    func body(content: Content) -> some View {
        let key = subscription
        content.task(id: key) { @MainActor in
            guard let key, let model else { return }
            let queue = UserDataRefreshQueue { ids in
                await model.refreshVisiblePlayback(ids: ids, selectedID: selection.wrappedValue?.id,
                                                   current: { subscription == key }) { id, data in
                    guard selection.wrappedValue?.id == id, selection.wrappedValue?.userData != data else { return }
                    selection.wrappedValue?.userData = data
                }
            }
            defer { queue.stop() }
            await session.userDataFeed.follow(key.session, session: session, dependencies: dependencies) { event in
                queue.submit(event)
            }
        }
    }
}
