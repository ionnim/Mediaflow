import Foundation
import Observation

/// Catalog seasons are picker entries only. Never pass a TMDB ID to
/// Jellyfin's playback, download, or season management endpoints.
enum SeriesSeasonChoice: Identifiable {
    enum ID: Hashable {
        case library(String)
        case catalog(Int)
    }

    case library(JellyfinItem)
    case catalog(SeerrSeason)

    var id: ID {
        switch self {
        case .library(let season): .library(season.id)
        case .catalog(let season): .catalog(season.seasonNumber)
        }
    }

    var name: String {
        switch self {
        case .library(let season): season.name
        case .catalog(let season): String(localized: "detail.title.season \(season.seasonNumber)")
        }
    }

    var number: Int? {
        switch self {
        case .library(let season): season.indexNumber
        case .catalog(let season): season.seasonNumber
        }
    }

    var missing: SeerrSeason? {
        if case .catalog(let season) = self { return season }
        return nil
    }

    static func merge(_ library: [JellyfinItem], catalog: [SeerrSeason]) -> [Self] {
        var seen = Set<Int>()
        let numbered = catalog.filter { $0.seasonNumber > 0 && seen.insert($0.seasonNumber).inserted }
        guard !numbered.isEmpty else { return library.map(Self.library) }
        let local = library.filter { season in
            guard let n = season.indexNumber, seen.contains(n) else { return true }
            // Jellyfin sometimes includes empty or virtual season folders.
            return !season.isVirtual && season.childCount != 0
        }
        let available = Set(local.compactMap(\.indexNumber))
        let missing = numbered.filter { !available.contains($0.seasonNumber) }
        guard !missing.isEmpty else { return local.map(Self.library) }
        return (local.map(Self.library) + missing.map(Self.catalog))
            .sorted { ($0.number ?? .max) < ($1.number ?? .max) }
    }
}

@Observable
final class DetailViewModel {
    var item: JellyfinItem
    var isFavorite: Bool
    var isPlayed: Bool
    /// The viewer's own 0 to 10 rating of the top-level item, nil when unrated.
    var rating: Double?
    /// A rating write is in flight, so a detail refetch landing meanwhile must not put the old value back.
    private var isWritingRating = false
    /// Bumped by every favourite / watched write. A detail response that started before the bump
    /// describes the old state and must not overwrite the optimistic value (audit DET-207).
    private var favoriteWrites = 0
    private var playedWrites = 0
    @ObservationIgnored private var playbackRevision = 0
    @ObservationIgnored private var playbackMutations = 0
    private var isWritingFavorite = false
    private var queuedFavorite: Bool?
    private var queuedPlayed: Bool?
    private var isWritingPlayed = false
    /// Played overrides keyed by item/episode/season ID; live-updates the watched badge without mutating the immutable JellyfinItem (same "pass state to the card" pattern as isFocused/isCurrent).
    var playedOverrides: [String: Bool] = [:]
    /// Favorite overrides keyed by episode ID; same reason as playedOverrides, the heart badge has to update without mutating the item.
    var favoriteOverrides: [String: Bool] = [:]
    /// Rating overrides keyed by episode ID, for the same reason; an inner nil is a cleared rating.
    var ratingOverrides: [String: Double?] = [:]
    var seasons: [JellyfinItem] = [] {
        didSet { loadSelectedSeasonExtras() }
    }
    var episodes: [JellyfinItem] = []
    /// Cache-miss episode fetch for the selected season in flight; drives the skeleton row instead of a blank ("grey then everything at once" slow-CDN symptom).
    var isLoadingEpisodes = false
    /// Season list still loading (no tabs yet); drives the skeleton season bar + episode row so the structure paints at the snapshot deadline instead of a blank gap on a slow CDN.
    var isLoadingSeasons = false
    private(set) var hasLoadedSeasons = false
    private(set) var catalogSeries: SeerrTVDetail?
    private var requestedSeasonNumbers: Set<Int> = []

    func missingSeasonStatus(_ number: Int) -> SeerrMediaStatus? {
        let status = SeerrSeasonStatusResolver.status(seasonNumber: number, mediaInfo: catalogSeries?.mediaInfo)
        if requestedSeasonNumbers.contains(number) { return .pending }
        // Like Catalog, trust Jellyfin if Seerr still thinks a removed season is available.
        if status == .available || status == .partiallyAvailable { return .deleted }
        return status
    }

    func didRequestSeason(_ number: Int) async {
        guard let id = catalogSeries?.id, let ratingsService else { return }
        requestedSeasonNumbers.insert(number)
        guard let detail = try? await ratingsService.tvDetail(tmdbID: id),
              detail.id == id, catalogSeries?.id == id else { return }
        catalogSeries = detail
        let status = SeerrSeasonStatusResolver.status(seasonNumber: number, mediaInfo: detail.mediaInfo)
        if status == .pending || status == .processing { requestedSeasonNumbers.remove(number) }
    }
    var collectionItems: [JellyfinItem] = []
    var containingCollections: [JellyfinItem] = []
    @ObservationIgnored private var collectionsMovieID: String?
    var currentEpisodeID: String?
    /// Full next-up episode, populated when getNextUp lands; lets the play button render "S1E5 · 12:34" + resume bar before loadEpisodes fills `episodes` (else a flicker on the first focused tile).
    var nextUpEpisode: JellyfinItem?
    var similarItems: [JellyfinItem] = []
    /// Extras from the item's clips/extras folders (upstream #179). Fetched only when the detail reports a SpecialFeatureCount.
    var specialFeatures: [JellyfinItem] = []
    /// Every local trailer, for the Trailers & Extras row (upstream #195). Fetched only when the detail reports a LocalTrailerCount.
    var localTrailers: [JellyfinItem] = []
    /// Similar titles the server does NOT have, from Jellyseerr. Empty unless the catalog is connected and visible, the item carries a TMDB id, and something survives the dedupe.
    var catalogSimilar: [SeerrMedia] = []
    /// TMDB, IMDb and RT scores from Jellyseerr for a movie or series; nil until they land or when there is no ratings service.
    var externalRatings: ExternalRatings?
    private(set) var originalLanguage: String?
    private(set) var movieFinances: TechFacts.MovieFinances?
    /// A ratings fetch is out, so the metadata line holds the server's star back. Capped by a deadline so a slow Seerr cannot keep it hidden.
    var isAwaitingExternalRatings = false
    var selectedSeasonID: String? {
        didSet { loadSelectedSeasonExtras() }
    }
    /// A season's own extras, from the `extras` folder inside its folder (upstream #243), keyed by season id.
    /// Filled per season on first selection; a failed fetch leaves no entry, so the next selection retries.
    private(set) var seasonExtras: [String: [JellyfinItem]] = [:]
    @ObservationIgnored private var seasonExtrasInFlight: Set<String> = []
    var isLoading = false
    /// True once full-detail settles (success or failure). isLoading can flip false at the snapshot deadline while the detail roundtrip is still in flight, so views key overview/secondary placeholders on this to reserve space (upstream #15).
    var hasFullDetail = false
    /// Carries the id it was fetched for; see `PrefetchedPlaybackInfo`. Every writer below is a place
    /// where the play target moved without the prefetch following it (upstream #71).
    var cachedPlaybackInfo: PrefetchedPlaybackInfo?

    /// Server reported at least one local trailer.
    var hasLocalTrailer: Bool {
        (item.localTrailerCount ?? 0) > 0
    }

    /// The YouTube trailers the page embeds when the server has no local one (upstream #195). A local
    /// trailer is usually the same film's trailer, so it wins rather than sitting beside its double.
    /// Always empty on tvOS: it has no WebKit, and a deep link into the YouTube app did not work there.
    var remoteTrailers: [YouTubeTrailer] {
        #if os(tvOS)
        []
        #else
        hasLocalTrailer ? [] : item.youTubeTrailers
        #endif
    }

    /// Whether the Trailers & Extras row has anything to show.
    var hasTrailersOrExtras: Bool {
        !localTrailers.isEmpty || !remoteTrailers.isEmpty || !specialFeatures.isEmpty
    }

    /// Season the tab bar currently has selected; the season synopsis box reads its overview.
    var selectedSeason: JellyfinItem? {
        selectedSeasonID.flatMap { id in seasons.first(where: { $0.id == id }) }
    }

    /// Extras of the season on screen; empty while they load and for a season without any.
    var selectedSeasonExtras: [JellyfinItem] {
        selectedSeasonID.flatMap { seasonExtras[$0] } ?? []
    }

    private let itemService: JellyfinItemServiceProtocol
    private let libraryService: JellyfinLibraryServiceProtocol?
    private let playbackService: JellyfinPlaybackServiceProtocol?
    /// The rung a play from this page would start on (upstream #87), read per prefetch so a network
    /// change between two prefetches is followed.
    private let streamingQuality: @MainActor () -> StreamingQuality
    private let imageService: JellyfinImageService
    /// nil when Seerr is not connected, or when the caller does not want a catalog row (collections, playlists).
    private let seerrMediaService: SeerrMediaServiceProtocol?
    /// Seerr for title metadata and named scores, independent of the Catalog suggestions row.
    private let ratingsService: SeerrMediaServiceProtocol?
    private let fetchExternalScores: Bool
    private let userID: String
    private let sourceServerID: String?
    /// Episode the detail was opened from (vs the series tile); loadSeasons lands on its season instead of running next-up logic.
    private let initialEpisode: JellyfinItem?
    /// In-flight season-prefetch task, cancelled on deinit so a disappearing view doesn't keep self alive.
    private var prefetchTask: Task<Void, Never>?
    /// Separate slot from prefetchTask: when shared, loadSeasons scheduling startSeasonPrefetch right after prefetchPlaybackInfo cancelled the PlaybackInfo fetch immediately, leaving cachedPlaybackInfo nil and the play button paying the full round trip.
    private var playbackInfoPrefetchTask: Task<Void, Never>?

    /// Per-season episode cache; an already-visited (or prefetched) season tab switches in instantly instead of a round trip.
    private var episodesCache: [String: [JellyfinItem]] = [:]

    /// Per-episode full-detail cache. The list is slim (no MediaStreams/MediaSources), so an episode opened into episode mode fetches full detail once for the TechInfoBox.
    private var episodeDetailCache: [String: JellyfinItem] = [:]

    isolated deinit {
        prefetchTask?.cancel()
        playbackInfoPrefetchTask?.cancel()
    }

    init(
        item: JellyfinItem,
        itemService: JellyfinItemServiceProtocol,
        imageService: JellyfinImageService,
        userID: String,
        libraryService: JellyfinLibraryServiceProtocol? = nil,
        playbackService: JellyfinPlaybackServiceProtocol? = nil,
        seerrMediaService: SeerrMediaServiceProtocol? = nil,
        ratingsService: SeerrMediaServiceProtocol? = nil,
        fetchExternalScores: Bool = true,
        initialEpisode: JellyfinItem? = nil,
        streamingQuality: @escaping @MainActor () -> StreamingQuality = { .original }
    ) {
        self.streamingQuality = streamingQuality
        self.sourceServerID = item.serverID
        self.item = item
        self.isFavorite = item.userData?.isFavorite ?? false
        self.isPlayed = item.userData?.played ?? false
        self.rating = item.userData?.rating
        self.itemService = itemService
        self.libraryService = libraryService
        self.playbackService = playbackService
        self.imageService = imageService
        self.seerrMediaService = seerrMediaService
        self.ratingsService = ratingsService
        self.fetchExternalScores = fetchExternalScores
        self.userID = userID
        self.initialEpisode = initialEpisode
    }

    func loadFullDetail() async {
        // Episode deep-links arrive with the full episode in hand, enough to paint the first frame, so skip the loading gate and let seasons/cast/similar fade in (the episode path's "grey then everything at once" on slow CDNs). No next-up resolution runs here, so it's safe from the series-path repaint storm.
        isLoading = (initialEpisode == nil)

        let itemID = item.id
        let itemType = item.type
        let favoriteWritesAtStart = favoriteWrites
        let playedWritesAtStart = playedWrites

        // Avoid `async let`: @MainActor service calls crossing back into this non-isolated @Observable crash the task-local allocator with swift_task_dealloc_specific SIGABRT "freed pointer was not the last allocation". Task{}.value keeps each call on its own allocator while staying parallel.
        let detailTask = Task { try? await itemService.getItemDetail(userID: userID, itemID: itemID) }

        // Series content depends only on the item ID (already in hand), so run it parallel with the detail fetch and the play button's "Fortsetzen + S1E5 · 12:34" subtitle arrives with the rest of the panel.
        let seriesContentTask: Task<Void, Never>? = (itemType == .series) ? Task {
            await loadSeasons()
        } : nil
        let collectionContentTask: Task<Void, Never>? = (itemType == .boxSet) ? Task {
            await loadCollectionItems()
        } : nil
        let playlistContentTask: Task<Void, Never>? = (itemType == .playlist) ? Task {
            await loadPlaylistItems()
        } : nil

        // Similar items sit below the fold; fire without awaiting so they don't gate isLoading flipping false. Row appears progressively when the response lands.
        let snapshotTmdbID = item.tmdbID
        Task { [weak self] in
            guard let self else { return }
            // With "external content in suggestions" on, the server mixes guide programs and channel trailers
            // into this list; neither is a library item, so the tap lands on a page whose Play fails with 400.
            let similar = try? await itemService.getSimilarItems(itemID: itemID, userID: userID, limit: 20)
            let libraryItems = (similar?.items ?? []).filter { $0.type != .unknown }
            if similar != nil {
                await MainActor.run { self.similarItems = libraryItems }
            }
            // The catalog half waits for the detail fetch: the snapshot a Home row navigated with often
            // carries no ProviderIds, and the TMDB id is read off the fetched detail rather than off
            // self.item so it cannot race the outer assignment.
            let detail = await detailTask.value
            await self.loadCatalogSimilar(
                tmdbID: detail?.tmdbID ?? snapshotTmdbID,
                itemType: itemType,
                excluding: libraryItems
            )
        }

        if let mediaType = Self.seerrMediaType(for: itemType), ratingsService != nil {
            isAwaitingExternalRatings = fetchExternalScores
            Task { [weak self] in
                // Same reason as the catalog row: the TMDB id comes off the fetched detail.
                let detail = await detailTask.value
                await self?.loadSeerrMetadata(tmdbID: detail?.tmdbID ?? snapshotTmdbID, mediaType: mediaType)
            }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                self?.isAwaitingExternalRatings = false
            }
        }

        // Snapshot-paint deadline (500ms): if the fetches haven't settled, flip isLoading=false and paint from the navigating-row JellyfinItem snapshot. Fast servers complete first and keep the quiet single-render path; slow CDN libraries (10+ s, upstream #12) stop showing the 30 s spinner and fade content in as fetches settle. Tradeoff: a brief field-fill repaint vs the hard wall (upstream #15).
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, self.isLoading else { return }
            self.isLoading = false
        }

        if let detail = await detailTask.value {
            item = detail
            applyFetchedUserState(detail, favoriteWrites: favoriteWritesAtStart, playedWrites: playedWritesAtStart)
            if (detail.localTrailerCount ?? (itemType == .movie ? 1 : 0)) > 0 {
                loadLocalTrailers(for: itemID)
            }
            if (detail.specialFeatureCount ?? 0) > 0 {
                loadSpecialFeatures(for: itemID)
            }
        }
        // Settled either way: on failure nothing more arrives, so placeholders must stop reserving space.
        hasFullDetail = true

        if itemType != .series && itemType != .boxSet && itemType != .playlist {
            prefetchPlaybackInfo(for: itemID)
        }

        // Wait on the parallel chains so isLoading flips false once every section has data (no-op if the deadline above already flipped it).
        await seriesContentTask?.value
        await collectionContentTask?.value
        await playlistContentTask?.value

        isLoading = false
    }

    /// Same shape as the extras, which the trailers share a row with.
    private func loadLocalTrailers(for itemID: String) {
        Task { [weak self] in
            guard let self else { return }
            let trailers = (try? await itemService.getLocalTrailers(userID: userID, itemID: itemID)) ?? []
            await MainActor.run { self.localTrailers = trailers }
        }
    }

    /// Below the fold like the similar row, so it lands progressively instead of gating isLoading.
    private func loadSpecialFeatures(for itemID: String) {
        Task { [weak self] in
            guard let self else { return }
            let extras = (try? await itemService.getSpecialFeatures(userID: userID, itemID: itemID)) ?? []
            await MainActor.run { self.specialFeatures = extras }
        }
    }

    /// Runs on every change of the selection or the season list, because either can land first: an
    /// episode deep link selects its season before getSeasons has said whether it has extras.
    private func loadSelectedSeasonExtras() {
        guard let season = selectedSeason, (season.specialFeatureCount ?? 0) > 0,
              seasonExtras[season.id] == nil, !seasonExtrasInFlight.contains(season.id) else { return }
        let seasonID = season.id
        seasonExtrasInFlight.insert(seasonID)
        Task { [weak self] in
            guard let self else { return }
            let extras = try? await itemService.getSpecialFeatures(userID: userID, itemID: seasonID)
            seasonExtrasInFlight.remove(seasonID)
            if let extras { seasonExtras[seasonID] = extras }
        }
    }

    private func loadSeerrMetadata(tmdbID: Int?, mediaType: SeerrMediaType) async {
        defer { isAwaitingExternalRatings = false }
        guard let ratingsService, let tmdbID else { return }
        let detailTask = Task { () -> (voteAverage: Double?, originalLanguage: String?, finances: TechFacts.MovieFinances?)? in
            switch mediaType {
            case .movie:
                guard let detail = try? await ratingsService.movieDetail(tmdbID: tmdbID) else { return nil }
                return (detail.voteAverage, detail.originalLanguage,
                        TechFacts.MovieFinances(budget: detail.budget, revenue: detail.revenue))
            case .tv:
                guard let detail = try? await ratingsService.tvDetail(tmdbID: tmdbID),
                      detail.id == tmdbID else { return nil }
                self.catalogSeries = detail
                return (detail.voteAverage, detail.originalLanguage, nil)
            case .person, .unknown: return nil
            }
        }
        let ratingsTask = Task {
            fetchExternalScores ? try? await ratingsService.ratings(mediaType: mediaType, tmdbID: tmdbID) : nil
        }
        let detail = await detailTask.value
        originalLanguage = detail?.originalLanguage
        movieFinances = detail?.finances
        guard fetchExternalScores else { return }
        let ratings = await ratingsTask.value
        let result = ExternalRatings(
            tmdb: detail?.voteAverage,
            imdb: ratings?.imdb?.criticsScore,
            rottenTomatoes: ratings?.rt?.criticsScore
        )
        if result != ExternalRatings() { externalRatings = result }
    }

    /// Catalog counterpart of the similar row: what Jellyseerr suggests and the server does not have.
    /// Recommendations first with a fallback to similar, the same order and reasoning as CatalogDetailView.
    /// Inert without a Seerr service (not connected, or the caller hid the catalog), without a TMDB id,
    /// and for anything that is not a movie or a series.
    private func loadCatalogSimilar(tmdbID: Int?, itemType: ItemType, excluding libraryItems: [JellyfinItem]) async {
        guard let seerrMediaService,
              let tmdbID,
              let mediaType = Self.seerrMediaType(for: itemType) else { return }

        let candidates = await SeerrLibraryDedupe.suggestions(
            service: seerrMediaService, mediaType: mediaType, tmdbID: tmdbID)
        // Second net against the library row right above it: Jellyseerr's own sync can be stale or
        // unconfigured, and the same title in both rows is the thing this split was meant to end.
        let result = SeerrLibraryDedupe.removing(candidates, matching: libraryItems)
        await MainActor.run { self.catalogSimilar = result }
    }

    private static func seerrMediaType(for type: ItemType) -> SeerrMediaType? {
        switch type {
        case .movie: .movie
        case .series: .tv
        default: nil
        }
    }

    func loadSeasons() async {
        guard item.type == .series else { return }

        // Skeleton the season bar while getSeasons is in flight (the view shows the real section whenever seasons is non-empty, so the flip can't leave a skeleton over real content).
        isLoadingSeasons = true
        defer { isLoadingSeasons = false }

        // Three fetches keyed off the series ID: getSeasons (tabs), getNextUp (resume target), loadEpisodes (needs a season ID, which next-up supplies, so wait only on next-up, not on getSeasons).
        let seasonsTask = Task { try? await itemService.getSeasons(seriesID: item.id, userID: userID) }

        // Opened from a specific episode: land on its season and select it, skipping next-up selection. The view sets selectedEpisode = initialEpisode.
        if let initialEpisode, let seasonID = initialEpisode.seasonId {
            selectedSeasonID = seasonID
            await loadEpisodes(seasonID: seasonID)
            currentEpisodeID = initialEpisode.id
            prefetchPlaybackInfo(for: initialEpisode.id)
            if let seasonsResponse = await seasonsTask.value {
                seasons = seasonsResponse.items
                hasLoadedSeasons = true
            }
            startSeasonPrefetch()
            return
        }

        let nextUpTask: Task<JellyfinItemsResponse?, Never>? = libraryService.map { libService in
            Task { try? await libService.getNextUp(userID: userID, seriesID: item.id, limit: 1) }
        }

        // On next-up resolve: publish nextUpEpisode + fire loadEpisodes for its season parallel to the still-pending getSeasons, else the three round-trips serialise into the critical path.
        let earlyEpisodesTask: Task<Void, Never>? = nextUpTask.map { task in
            Task { @MainActor [weak self] in
                guard let self,
                      let nextEp = await task.value?.items.first else { return }
                self.nextUpEpisode = nextEp
                // A season the viewer already picked while Next Up was out stays (audit DET-204).
                // Play still targets Next Up either way, so its id and PlaybackInfo are set regardless.
                if let seasonID = nextEp.seasonId, self.selectedSeasonID == nil {
                    self.selectedSeasonID = seasonID
                    await self.loadEpisodes(seasonID: seasonID)
                }
                if nextEp.seasonId != nil {
                    self.currentEpisodeID = nextEp.id
                    self.prefetchPlaybackInfo(for: nextEp.id)
                }
            }
        }

        // getSeasons is the slowest of the three (full metadata per season image tag).
        let seasonsResponse = await seasonsTask.value
        if let seasonsResponse {
            seasons = seasonsResponse.items
            hasLoadedSeasons = true
        }

        // Let the early-episodes task settle before the no-next-up fallback.
        await earlyEpisodesTask?.value

        // Fallback: no next-up means no watch history. Land on season 1 with episodes loaded so there's something to focus into.
        if nextUpEpisode == nil, episodes.isEmpty,
           let firstSeasonID = seasons.first?.id {
            selectedSeasonID = firstSeasonID
            await loadEpisodes(seasonID: firstSeasonID)
            if let firstEp = episodes.first?.id {
                prefetchPlaybackInfo(for: firstEp)
            }
        }

        startSeasonPrefetch()
    }

    /// Re-fetch seasons after a deletion. Unlike loadSeasons(), skips next-up/initial-episode selection: keeps the surviving selected season (else first remaining). Drops the whole episode cache (deleted seasons leave stale entries).
    func refreshSeasons() async {
        guard item.type == .series else { return }

        episodesCache.removeAll()

        guard let response = try? await itemService.getSeasons(seriesID: item.id, userID: userID) else {
            return
        }
        seasons = response.items
        let survivingSeasonIDs = Set(seasons.map(\.id))

        // The season Next Up was pointing at is gone: without this, Play kept the deleted episode
        // as its target (prefetched PlaybackInfo included) and launched a file the server just
        // removed (Audit 2026-09-25 BROWSE-7).
        if let nextUpSeasonID = nextUpEpisode?.seasonId, !survivingSeasonIDs.contains(nextUpSeasonID) {
            if currentEpisodeID == nextUpEpisode?.id { currentEpisodeID = nil }
            if cachedPlaybackInfo?.itemID == nextUpEpisode?.id { cachedPlaybackInfo = nil }
            nextUpEpisode = nil
        }

        // Keep the selected season if it survived, else the first remaining.
        let survivingSelection = selectedSeasonID.flatMap { id in
            seasons.first(where: { $0.id == id })?.id
        }
        if let seasonID = survivingSelection ?? seasons.first?.id {
            await loadEpisodes(seasonID: seasonID)
        } else {
            // Every season was deleted: nothing left to show.
            selectedSeasonID = nil
            episodes = []
        }
    }

    /// Re-fetch the resume position after playback so the Play button shows where the user stopped, not the launch spot (issue #24). Driven by .playbackProgressDidChange (posted once Jellyfin confirms PlaybackStopped). Lighter than loadFullDetail(): never touches isLoading so returning from the player doesn't reflash the spinner.
    func refreshResumePosition() async {
        // All observed-state assignments hop onto MainActor explicitly: with isLoading untouched (by design) the @Observable mutation is the only re-render trigger, and a continuation after a @MainActor service await resumes off-main on this non-isolated class, where an @Observable mutation doesn't reliably invalidate the view (issue #24 follow-up: model updated but Play-button timestamp stayed stale). loadFullDetail() escapes this only because it also flips isLoading.
        switch item.type {
        case .series:
            // Series Play resumes the next-up/current EPISODE, so position lives on the episode's userData. Refresh next-up + the on-screen season + drop the episode detail cache so an open panel re-enriches fresh.
            let nextUp = try? await libraryService?.getNextUp(userID: userID, seriesID: item.id, limit: 1)
            let seasonEpisodes: (seasonID: String, items: [JellyfinItem])?
            if let seasonID = selectedSeasonID,
               let response = try? await itemService.getEpisodes(seriesID: item.id, seasonID: seasonID, userID: userID) {
                seasonEpisodes = (seasonID, response.items)
            } else {
                seasonEpisodes = nil
            }
            await MainActor.run {
                episodeDetailCache.removeAll()
                if let nextUp {
                    nextUpEpisode = nextUp.items.first
                    currentEpisodeID = nextUpEpisode?.id
                }
                if let seasonEpisodes {
                    episodesCache[seasonEpisodes.seasonID] = seasonEpisodes.items
                    // The viewer may have picked another season while the two requests ran (audit DET-203).
                    if selectedSeasonID == seasonEpisodes.seasonID {
                        episodes = seasonEpisodes.items
                    }
                }
            }
        default:
            let favoriteWritesAtStart = favoriteWrites
            let playedWritesAtStart = playedWrites
            if let detail = try? await itemService.getItemDetail(userID: userID, itemID: item.id) {
                await MainActor.run {
                    item = detail
                    applyFetchedUserState(detail, favoriteWrites: favoriteWritesAtStart, playedWrites: playedWritesAtStart)
                }
            }
        }
    }

    /// Takes favourite, watched and rating from a fetched detail unless a write of ours overtook the
    /// request. Fresh watched data also retires the mark this page made on the item itself.
    private func applyFetchedUserState(_ detail: JellyfinItem, favoriteWrites favoriteStamp: Int, playedWrites playedStamp: Int) {
        if !isWritingFavorite, favoriteStamp == favoriteWrites {
            isFavorite = detail.userData?.isFavorite ?? false
        }
        if !isWritingPlayed, playedStamp == playedWrites {
            isPlayed = detail.userData?.played ?? false
            playedOverrides[detail.id] = nil
        }
        if !isWritingRating { rating = detail.userData?.rating }
    }

    /// The episode after `episode` in disc order, crossing into the next season (upstream #230). Reads
    /// the season lists the page already holds and fetches only a list it has never loaded.
    func successor(of episode: JellyfinItem) async -> JellyfinItem? {
        guard let seasonID = episode.seasonId else { return nil }
        // A season list that failed to load says nothing about the season being over.
        guard let list = await seasonEpisodes(seasonID: seasonID) else { return nil }
        if let next = EpisodeSuccession.next(after: episode, in: list) { return next }
        guard let nextSeason = EpisodeSuccession.season(after: seasonID, in: seasons),
              let list = await seasonEpisodes(seasonID: nextSeason.id) else { return nil }
        return EpisodeSuccession.first(in: list)
    }

    private func seasonEpisodes(seasonID: String) async -> [JellyfinItem]? {
        if let cached = episodesCache[seasonID] { return cached }
        return try? await itemService.getEpisodes(seriesID: item.id, seasonID: seasonID, userID: userID).items
    }

    /// Patch in-memory resume position for `itemID` straight from the playback-stop payload (issue #24). Deterministic counterpart to refreshResumePosition(): patches playbackPositionTicks on every in-memory copy rather than racing the server commit / ETag cache (re-fetch left the movie button stale ~10% and the episode button stale every time). Patches all holders (movie, next-up/current episode, loaded list, cached). @MainActor + synchronous so the @Observable mutation reliably re-renders.
    @MainActor
    func applyPlaybackPosition(itemID: String, ticks: Int64) {
        playbackRevision += 1
        func patch(_ candidate: inout JellyfinItem) {
            guard candidate.id == itemID else { return }
            candidate.setResumePosition(ticks)
        }
        patch(&item)
        if item.id == itemID { isPlayed = item.userData?.played ?? isPlayed }
        // Playback writes the real state, so a mark made on this page no longer describes it
        // (audit DET-206).
        playedOverrides[itemID] = nil
        if var next = nextUpEpisode { patch(&next); nextUpEpisode = next }
        for index in episodes.indices { patch(&episodes[index]) }
        for index in collectionItems.indices { patch(&collectionItems[index]) }
        for (key, var list) in episodesCache {
            for index in list.indices { patch(&list[index]) }
            episodesCache[key] = list
        }
        if var cached = episodeDetailCache[itemID] {
            patch(&cached)
            episodeDetailCache[itemID] = cached
        }
    }

    /// A playback stop for `itemID` arrived (`.playbackProgressDidChange`): patch from the payload,
    /// reconcile with the server, patch again so a stale cached refetch cannot put the old position
    /// back (issue #24). Every detail page goes through this (audit DET-R204). `beforeRefresh` is
    /// the series page's advance past a finished episode; `patchView` re-applies the position to
    /// copies the page holds itself.
    @MainActor
    func handlePlaybackStop<T>(
        itemID: String?, ticks: Int64?, seriesID: String? = nil,
        patchView: () -> Void = {},
        beforeRefresh: () async -> T
    ) async -> T {
        // A stop for another show says nothing about this page.
        if let seriesID, item.type == .series, seriesID != item.id {
            return await beforeRefresh()
        }
        playbackRevision += 1
        playbackMutations += 1
        defer { playbackMutations -= 1 }
        func patch() {
            if let itemID, let ticks { applyPlaybackPosition(itemID: itemID, ticks: ticks) }
            patchView()
        }
        patch()
        let result = await beforeRefresh()
        await refreshResumePosition()
        patch()
        return result
    }

    @MainActor
    func handlePlaybackStop(itemID: String?, ticks: Int64?, seriesID: String? = nil) async {
        await handlePlaybackStop(itemID: itemID, ticks: ticks, seriesID: seriesID, beforeRefresh: {})
    }

    /// Replace every copy of a title or episode currently held on this page.
    private func replaceDetailCopies(staleID: String, newItem: JellyfinItem) {
        func swap(_ candidate: inout JellyfinItem) {
            guard candidate.id == staleID else { return }
            candidate = newItem
        }
        swap(&item)
        if var next = nextUpEpisode { swap(&next); nextUpEpisode = next }
        for index in episodes.indices { swap(&episodes[index]) }
        for index in collectionItems.indices { swap(&collectionItems[index]) }
        for (key, var list) in episodesCache {
            for index in list.indices { swap(&list[index]) }
            episodesCache[key] = list
        }
    }

    /// A metadata edit updates the same file. Keep local playback, rating and favourite writes.
    @MainActor
    func applyMetadataEdit(_ detail: JellyfinItem) {
        let changedMatch = detail.id == item.id && detail.tmdbID != item.tmdbID
        replaceDetailCopies(staleID: detail.id, newItem: detail)
        if detail.type == .episode { episodeDetailCache[detail.id] = detail }
        guard changedMatch else { return }
        externalRatings = nil
        originalLanguage = nil
        movieFinances = nil
        catalogSimilar = []
        guard let mediaType = Self.seerrMediaType(for: detail.type) else { return }
        Task {
            await loadSeerrMetadata(tmdbID: detail.tmdbID, mediaType: mediaType)
            await loadCatalogSimilar(tmdbID: detail.tmdbID, itemType: detail.type, excluding: similarItems)
        }
    }

    /// A *arr upgrade rewrote the file behind an episode: Jellyfin ids items by path, so the library holds
    /// a NEW item and the id sitting in these lists is a corpse that fails playback again on the next tap.
    /// Swap it in place across the same holders `applyPlaybackPosition` patches; the player already has the
    /// authoritative replacement, so this needs no re-fetch.
    @MainActor
    func applyItemReplacement(staleID: String, newItem: JellyfinItem) {
        replaceDetailCopies(staleID: staleID, newItem: newItem)
        // Overrides and the enriched copy described the file that is gone; the replacement carries its own
        // server-side state.
        episodeDetailCache[staleID] = nil
        playedOverrides[staleID] = nil
        favoriteOverrides[staleID] = nil
        ratingOverrides[staleID] = nil
        if currentEpisodeID == staleID { currentEpisodeID = newItem.id }
        // The replacement is a different file, so the response fetched for the id that died describes
        // neither it nor its successor.
        if cachedPlaybackInfo?.itemID == staleID { cachedPlaybackInfo = nil }
    }

    func loadEpisodes(seasonID: String) async {
        selectedSeasonID = seasonID

        if let cached = episodesCache[seasonID] {
            episodes = cached
            isLoadingEpisodes = false
            // Keep warming, re-anchored on the season now on screen.
            startSeasonPrefetch()
            return
        }

        // Cache miss the user is waiting on: cancel the background prefetch first so it isn't holding HTTPClient slots this foreground fetch needs (the "switching to season 2 takes forever" regression).
        prefetchTask?.cancel()

        // Drop the prior season's list and show skeletons so the wrong season's episodes don't sit under the newly selected tab.
        episodes = []
        isLoadingEpisodes = true

        do {
            let response = try await itemService.getEpisodes(seriesID: item.id, seasonID: seasonID, userID: userID)
            episodesCache[seasonID] = response.items
            // A newer selection may have superseded this in-flight fetch (fast tab-mashing): keep the cache entry but don't clobber the on-screen season, and let the superseding call own the prefetch restart.
            guard selectedSeasonID == seasonID else { return }
            episodes = response.items
            isLoadingEpisodes = false
        } catch {
            guard selectedSeasonID == seasonID else { return }
            isLoadingEpisodes = false
        }

        // Foreground done: resume warming the remaining seasons, nearest first.
        startSeasonPrefetch()
    }

    /// (Re)start the background season prefetch, cancelling any prior run; called after the foreground season settles so prefetch trails the user instead of hogging the request budget.
    private func startSeasonPrefetch() {
        guard item.type == .series, seasons.count > 1 else { return }
        prefetchTask?.cancel()
        prefetchTask = Task { [weak self] in await self?.prefetchRemainingSeasons() }
    }

    /// Warm the per-season episode cache for unopened seasons. Two properties learned from the regression where blanket prefetch starved the user-driven switch on slow CDNs:
    /// 1. Nearest-first: warm by distance from the on-screen season so the likely next pick is ready first.
    /// 2. Sequential + cancellable: one in-flight request leaves the HTTPClient budget free, and a cancel lands after at most one request, not a whole fan-out.
    func prefetchRemainingSeasons() async {
        guard item.type == .series else { return }

        // Yield the network to the foreground first-paint fetch first.
        try? await Task.sleep(for: .milliseconds(300))
        if Task.isCancelled { return }

        let seriesID = item.id
        let uid = userID
        let service = itemService

        let order = seasons.map(\.id)
        let anchor = selectedSeasonID.flatMap { order.firstIndex(of: $0) } ?? 0
        let pending = order.enumerated()
            .filter { episodesCache[$0.element] == nil }
            .sorted { abs($0.offset - anchor) < abs($1.offset - anchor) }
            .map(\.element)

        for seasonID in pending {
            if Task.isCancelled { return }
            // A foreground switch may have cached this season meanwhile.
            guard episodesCache[seasonID] == nil else { continue }
            guard let response = try? await service.getEpisodes(seriesID: seriesID, seasonID: seasonID, userID: uid) else { continue }
            if Task.isCancelled { return }
            episodesCache[seasonID] = response.items
        }
    }

    /// Full episode detail (MediaStreams/MediaSources) for an episode opened into episode mode; the slim list lacks it. Cached per episode, falls back to the slim item on fetch failure.
    func enrichedEpisode(for episode: JellyfinItem) async -> JellyfinItem {
        if let cached = episodeDetailCache[episode.id] { return cached }
        let revision = playbackRevision
        let response = try? await itemService.getItemDetail(userID: userID, itemID: episode.id)
        var detail = response ?? episode
        if revision != playbackRevision || response == nil {
            if let fresh = episodes.first(where: { $0.id == episode.id }) ?? episodeDetailCache[episode.id] {
                detail.userData = fresh.userData
            }
            return detail
        }
        episodeDetailCache[episode.id] = detail
        return detail
    }

    func loadContainingCollections(serverID: String?) async {
        guard item.type == .movie else { return }
        let writes = collectionWrites
        let itemID = item.id
        // Returning from a collection starts the view task again. Keep its focused
        // poster in place during the refresh, but never across an item replacement.
        if collectionsMovieID != itemID {
            collectionsMovieID = itemID
            containingCollections = []
        }
        guard let collections = try? await itemService.collectionsContainingMovie(userID: userID, itemID: itemID),
              !Task.isCancelled, item.id == itemID else { return }
        guard collectionWrites == writes else { return }
        containingCollections = collections.map { collection in
            serverID.map { collection.stamped(serverID: $0) } ?? collection
        }
    }

    private var collectionWrites = 0

    func addedToCollection(_ collection: JellyfinItem, itemID: String) {
        guard item.id == itemID, !containingCollections.contains(where: { $0.id == collection.id }) else { return }
        collectionWrites += 1
        containingCollections.append(collection)
    }

    func loadCollectionItems() async {
        guard item.type == .boxSet else { return }

        do {
            // Chronological oldest-first: franchise box-sets read in release order; SortName would put "Avengers" before "Iron Man". PremiereDate is Jellyfin's original theatrical/first-air date.
            var query = ItemQuery(
                parentID: item.id,
                sortBy: "PremiereDate,ProductionYear,SortName",
                sortOrder: "Ascending",
                limit: CollectionMembers.pageSize,
                // Full set on purpose: Play/Shuffle enqueue these members verbatim and the player
                // reads chapters, trickplay, mediaStreams and mediaSources off the queue entry
                // with no re-fetch (upstream #68).
                fields: JellyfinEndpoint.detailFields
            )
            // The first page paints at once; a long collection fills in behind it.
            var members: [JellyfinItem] = []
            var seen = Set<String>()
            while true {
                query.startIndex = members.count
                let page = try await itemService.getCollectionItems(userID: userID, query: query).items
                let fresh = page.filter { seen.insert($0.id).inserted }
                members += fresh
                collectionItems = members
                // A page of nothing new is a server ignoring StartIndex: stop rather than spin.
                if fresh.isEmpty || CollectionMembers.isLastPage(received: page.count, loaded: members.count) { break }
            }
        } catch {
        }
    }

    func loadPlaylistItems() async {
        guard item.type == .playlist else { return }

        do {
            let pageSize = 200
            var items: [JellyfinItem] = []
            while true {
                let page = try await itemService.getPlaylistItems(
                    playlistID: item.id, userID: userID, startIndex: items.count, limit: pageSize)
                items += page.items
                if page.items.count < pageSize || items.count >= page.totalRecordCount { break }
            }
            collectionItems = items
        } catch {
            // Leave collectionItems empty; the view shows its empty state.
        }
    }

    private func favoriteChange(_ target: JellyfinItem, _ value: Bool) -> FavoriteChange {
        FavoriteChange(itemID: target.id, serverID: target.serverID ?? sourceServerID,
                       userID: userID, isFavorite: value)
    }

    func toggleFavorite() async {
        // A press while a write is out is not lost: the heart flips now and the last wanted value
        // goes out when the running write ends (audit review R-DET-6).
        if isWritingFavorite {
            isFavorite.toggle()
            queuedFavorite = isFavorite
            favoriteChange(item, isFavorite).preview()
            return
        }
        var confirmed = isFavorite
        isFavorite.toggle()
        favoriteChange(item, isFavorite).preview()
        var target = isFavorite
        isWritingFavorite = true
        defer { isWritingFavorite = false }
        while true {
            favoriteWrites += 1
            do {
                try await itemService.setFavorite(userID: userID, itemID: item.id, isFavorite: target)
                confirmed = target
                favoriteChange(item, target).commit()
            } catch {
                queuedFavorite = nil
                isFavorite = confirmed
                favoriteChange(item, confirmed).preview()
                return
            }
            guard let next = queuedFavorite else { return }
            queuedFavorite = nil
            if next == confirmed { return }
            target = next
        }
    }

    /// nil clears the rating. Optimistic like the favorite toggle, rolled back if the server refuses.
    func setRating(_ newValue: Double?) async {
        let oldValue = rating
        guard newValue != oldValue else { return }
        rating = newValue
        isWritingRating = true
        defer { isWritingRating = false }
        do {
            try await itemService.setRating(userID: userID, itemID: item.id, rating: newValue)
        } catch {
            rating = oldValue
        }
    }

    /// Effective rating of an episode: in-session override wins over the server snapshot.
    func rating(of item: JellyfinItem) -> Double? {
        if let override = ratingOverrides[item.id] { return override }
        return item.userData?.rating
    }

    /// nil clears the episode's rating. Optimistic, rolled back if the server refuses.
    func setEpisodeRating(_ episode: JellyfinItem, rating newValue: Double?) async {
        guard newValue != rating(of: episode) else { return }
        let oldValue = ratingOverrides[episode.id]
        ratingOverrides[episode.id] = .some(newValue)
        do {
            try await itemService.setRating(userID: userID, itemID: episode.id, rating: newValue)
        } catch {
            ratingOverrides[episode.id] = oldValue
        }
    }

    /// What a page shows for an item: the server snapshot with this session's own writes on top.
    /// The one place Play, Resume, the checkmarks and the hearts read, so the pages cannot drift
    /// (audit DET-R203).
    struct EffectiveState: Equatable {
        var isPlayed: Bool
        var positionTicks: Int64
        var isFavorite: Bool
    }

    func effectiveState(of candidate: JellyfinItem) -> EffectiveState {
        let isTop = candidate.id == item.id
        let override = playedOverrides[candidate.id]
        return EffectiveState(
            isPlayed: override ?? (isTop ? isPlayed : (candidate.userData?.played ?? false)),
            // Marking played or unplayed makes the server drop the resume position, so the old one
            // is not part of the effective state (audit DET-205).
            positionTicks: override != nil ? 0 : (candidate.userData?.playbackPositionTicks ?? 0),
            isFavorite: favoriteOverrides[candidate.id] ?? (isTop ? isFavorite : (candidate.userData?.isFavorite ?? false))
        )
    }

    /// The item with this session's played mark applied to its userData, for handing to the player,
    /// which reads the resume position off the item (audit DET-205).
    func resolvedForPlayback(_ candidate: JellyfinItem) -> JellyfinItem {
        guard let override = playedOverrides[candidate.id] else { return candidate }
        return Self.marked(candidate, played: override)
    }

    /// The item as the server holds it after a mark: played flag set, resume position gone.
    private static func marked(_ candidate: JellyfinItem, played: Bool) -> JellyfinItem {
        var copy = candidate
        let base = copy.userData ?? UserItemData(
            playbackPositionTicks: nil, playCount: nil, isFavorite: nil,
            played: nil, unplayedItemCount: nil, playedPercentage: nil, lastPlayedDate: nil
        )
        copy.userData = base.with(playbackPositionTicks: 0, playedPercentage: played ? 100 : 0, played: played)
        return copy
    }

    /// Effective favorite state: in-session override wins over the server snapshot.
    func isFavorite(_ item: JellyfinItem) -> Bool {
        effectiveState(of: item).isFavorite
    }

    /// Toggle a single episode. `isFavorite` is the desired new state.
    func setEpisodeFavorite(_ episode: JellyfinItem, isFavorite: Bool) async {
        let oldValue = favoriteOverrides[episode.id]
        favoriteOverrides[episode.id] = isFavorite
        let change = favoriteChange(episode, isFavorite)
        change.preview()

        do {
            try await itemService.setFavorite(
                userID: userID, itemID: episode.id, isFavorite: isFavorite)
            change.commit()
        } catch {
            favoriteOverrides[episode.id] = oldValue
            favoriteChange(episode, oldValue ?? episode.userData?.isFavorite ?? false).preview()
        }
    }

    /// Effective played state: in-session override wins over the server snapshot.
    func isPlayed(_ item: JellyfinItem) -> Bool {
        effectiveState(of: item).isPlayed
    }

    /// Did the viewer mark this watched or unwatched in THIS session? A narrower question than
    /// ``isPlayed(_:)``, and the only one the resume indicator may ask. Either mark makes the server
    /// drop the item's resume position, so the capsule has to go before the refetch; a `played` that
    /// arrived FROM the server alongside a position is a re-watch and keeps its capsule.
    func wasMarkedPlayedInSession(_ item: JellyfinItem) -> Bool {
        playedOverrides[item.id] != nil
    }

    /// Toggle the top-level item (movie or whole series).
    func togglePlayed() async {
        // Same last-press-wins rule as the favourite (audit review R-DET-6).
        if isWritingPlayed {
            isPlayed.toggle()
            playedOverrides[item.id] = isPlayed
            queuedPlayed = isPlayed
            return
        }
        var confirmed = isPlayed
        var confirmedOverride = playedOverrides[item.id]
        isPlayed.toggle()
        playedOverrides[item.id] = isPlayed
        var target = isPlayed
        isWritingPlayed = true
        defer { isWritingPlayed = false }
        while true {
            playedWrites += 1
            do {
                try await itemService.setPlayed(userID: userID, itemID: item.id, isPlayed: target)
                // The item copy takes the mark too, so a later playback patch cannot flip isPlayed
                // back to what the page opened with (audit review R-DET-4).
                item = Self.marked(item, played: target)
                confirmed = target
                confirmedOverride = target
                NotificationCenter.default.post(name: .homePlayedDidChange, object: nil)
            } catch {
                queuedPlayed = nil
                isPlayed = confirmed
                playedOverrides[item.id] = confirmedOverride
                return
            }
            guard let next = queuedPlayed else { return }
            queuedPlayed = nil
            if next == confirmed { return }
            target = next
        }
    }

    /// Toggle a single episode. `isPlayed` is the desired new state.
    func setEpisodePlayed(_ episode: JellyfinItem, isPlayed: Bool) async {
        playbackRevision += 1
        playbackMutations += 1
        defer { playbackMutations -= 1 }
        let oldValue = playedOverrides[episode.id]
        playedOverrides[episode.id] = isPlayed

        do {
            try await itemService.setPlayed(userID: userID, itemID: episode.id, isPlayed: isPlayed)
            NotificationCenter.default.post(name: .homePlayedDidChange, object: nil)
        } catch {
            playedOverrides[episode.id] = oldValue
        }
    }

    /// Toggle a whole season. The server cascades to children; we also flip the override for every loaded episode of that season so badges update live.
    func setSeasonPlayed(seasonID: String, isPlayed: Bool) async {
        playbackRevision += 1
        playbackMutations += 1
        defer { playbackMutations -= 1 }
        var affected = Set((episodesCache[seasonID] ?? []).map(\.id))
        if selectedSeasonID == seasonID {
            affected.formUnion(episodes.map(\.id))
        }

        // Roll back only the keys this call set, so a toggle made meanwhile survives (audit DET-207).
        let touched = affected.union([seasonID])
        let previous = Dictionary(uniqueKeysWithValues: touched.map { ($0, playedOverrides[$0]) })
        for id in touched { playedOverrides[id] = isPlayed }

        do {
            try await itemService.setPlayed(userID: userID, itemID: seasonID, isPlayed: isPlayed)
            NotificationCenter.default.post(name: .homePlayedDidChange, object: nil)
        } catch {
            for (id, old) in previous where playedOverrides[id] == isPlayed { playedOverrides[id] = old }
        }
    }

    // MARK: - Playback Info Pre-fetch

    func prefetchPlaybackInfo(for itemID: String) {
        guard let playbackService else { return }
        // Cancel any older prefetch, only the latest item matters.
        playbackInfoPrefetchTask?.cancel()
        // Drop the previous target's response before the new one is in flight: the play button can fire
        // inside that window, and a response that names a different item is worse than none.
        cachedPlaybackInfo = nil
        playbackInfoPrefetchTask = Task { [weak self] in
            guard let self else { return }
            let quality = self.streamingQuality()
            let response = try? await playbackService.getPlaybackInfo(
                itemID: itemID, userID: self.userID,
                profile: DirectPlayProfile.current(maxStreamingBitrate: quality.maxStreamingBitrate)
            )
            if Task.isCancelled { return }
            self.cachedPlaybackInfo = response.map {
                PrefetchedPlaybackInfo(itemID: itemID, quality: quality, response: $0)
            }
            // AetherEngine#551: the response is already in hand and the URL builders are pure, so
            // warming the source the play button would open costs no further round trip. This is the
            // cheapest warm in the app, and the one with the shortest odds: the viewer is looking at
            // the page whose play button opens exactly this.
            guard let response, let playbackService = self.playbackService,
                  let source = PlaybackStreamSelection.defaultSource(in: response) else { return }
            await PlaybackStreamSelection.warm(itemID: itemID, source: source, using: playbackService)
        }
    }

    func posterURL(for item: JellyfinItem) -> URL? {
        imageService.posterURL(for: item)
    }

    /// High-resolution poster for the full-bleed portrait hero: a phone screen at 3x, which is
    /// wider than any card and so has no family in `ImageWidth`. The card width fills it visibly
    /// upscaled.
    func heroPosterURL(for item: JellyfinItem) -> URL? {
        imageService.posterURL(for: item, maxWidth: 1290)
    }

    /// The series poster while `item` may still be the stub an episode link opens on: the stub has
    /// no image tags, but the episode names its series' primary image, and that is the same URL the
    /// loaded series produces, so the hero does not swap pictures when the series arrives.
    func seriesHeroPosterURL(for item: JellyfinItem, episode: JellyfinItem?) -> URL? {
        if let url = heroPosterURL(for: item) { return url }
        guard let episode, let seriesID = episode.seriesId, let tag = episode.seriesPrimaryImageTag else { return nil }
        return imageService.imageURL(itemID: seriesID, serverID: episode.serverID, imageType: .primary, tag: tag, maxWidth: 1290)
    }

    func backdropURL(for item: JellyfinItem, maxWidth: Int = ImageWidth.fullBleed) -> URL? {
        imageService.backdropURL(for: item, maxWidth: maxWidth)
    }
}

extension DetailViewModel {
    @MainActor
    func acceptsPlayback(_ binding: UserDataBinding) -> Bool {
        binding.userID == userID && (sourceServerID == nil || binding.serverID == sourceServerID)
    }

    /// Keep a full detail DTO (versions, people and tracks) intact. Only the server's
    /// user state and the series play target should change under an open page.
    @MainActor
    func refreshVisiblePlayback(ids: Set<String>, selectedID: String? = nil,
                                current: () -> Bool, updateSelection: (String, UserItemData) -> Void = { _, _ in }) async -> Bool {
        guard current(), !Task.isCancelled, !isWritingPlayed, playbackMutations == 0 else { return false }
        let title = item.id
        let isSeries = item.type == .series
        let normalized = JellyfinUserDataMessage.normalized
        if !isSeries, !ids.isEmpty, !ids.contains(normalized(title)) { return true }
        let revision = playbackRevision
        let played = playedWrites
        let favorites = favoriteWrites
        let season = selectedSeasonID
        func valid() -> Bool {
            !Task.isCancelled && current() && item.id == title && selectedSeasonID == season &&
                playedWrites == played && !isWritingPlayed && playbackMutations == 0 && playbackRevision == revision
        }
        if !isSeries {
            guard let service = itemService as? UserItemDataServing,
                  let data = try? await service.userData(itemID: title, userID: userID), valid() else { return false }
            if item.userData != data { item.userData = data }
            applyFetchedUserState(item, favoriteWrites: favorites, playedWrites: played)
            playbackRevision += 1
            return true
        }
        guard let libraryService else { return false }
        let known = [title, selectedID, nextUpEpisode?.id].compactMap { $0 } + seasons.map(\.id) + episodes.map(\.id)
        // New episodes may belong to a different season. Resolve unknown ids in one
        // small request, so unrelated movies do not trigger a complete season read.
        if !ids.isEmpty, ids.count <= 64, ids.isDisjoint(with: known.map(normalized)) {
            let query = ItemQuery(ids: Array(ids), enableTotalRecordCount: false, enableImages: false,
                                  fields: "", bypassesResponseCache: true)
            guard let changed = try? await libraryService.getItems(userID: userID, query: query), valid() else { return false }
            if !changed.items.isEmpty && !changed.items.contains(where: { $0.seriesId == title }) { return true }
        }
        let next = Task { try? await libraryService.getNextUp(userID: userID, seriesID: title, limit: 1) }
        defer { next.cancel() }
        var values: [String: UserItemData] = [:]
        let targets = Array(Set(known))
        for start in stride(from: 0, to: targets.count, by: 64) {
            let query = ItemQuery(ids: Array(targets.dropFirst(start).prefix(64)), enableTotalRecordCount: false,
                                  enableUserData: true, enableImages: false, fields: "", bypassesResponseCache: true)
            guard let result = try? await libraryService.getItems(userID: userID, query: query), valid() else { return false }
            for candidate in result.items { values[candidate.id] = candidate.userData }
        }
        let nextResponse = await next.value
        guard valid() else { return false }
        if let target = nextResponse?.items.first, let data = target.userData { values[target.id] = data }
        func refreshed(_ old: JellyfinItem) -> JellyfinItem {
            guard let data = values[old.id], old.userData != data else { return old }
            var copy = old
            copy.userData = data
            return copy
        }
        if let data = values[title] {
            if item.userData != data { item.userData = data }
            applyFetchedUserState(item, favoriteWrites: favorites, playedWrites: played)
        }
        for key in values.keys where playedOverrides[key] != nil { playedOverrides[key] = nil }
        let updatedSeasons = seasons.map(refreshed)
        if updatedSeasons != seasons { seasons = updatedSeasons }
        let updatedEpisodes = episodes.map(refreshed)
        if updatedEpisodes != episodes { episodes = updatedEpisodes }
        // Keep the selected season, invalidate off-screen snapshots that would put
        // stale marks back when the viewer changes tabs.
        prefetchTask?.cancel()
        episodesCache.removeAll()
        if let season, !episodes.isEmpty { episodesCache[season] = episodes }
        episodeDetailCache = episodeDetailCache.filter { values[$0.key] != nil }.mapValues(refreshed)
        if let nextResponse {
            let candidate = nextResponse.items.first
            if nextUpEpisode != candidate { nextUpEpisode = candidate }
            if currentEpisodeID != candidate?.id { currentEpisodeID = candidate?.id }
        } else {
            nextUpEpisode = nextUpEpisode.map(refreshed)
        }
        if let selectedID, let data = values[selectedID] { updateSelection(selectedID, data) }
        playbackRevision += 1
        return nextResponse != nil && !values.isEmpty
    }
}
