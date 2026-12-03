import Foundation
import Observation

/// The line-up both Live TV screens read (audit LTM-R203): the channel pages for the active filter,
/// the search and genre/category narrowing, and the program rows fetched for a moving time window.
/// `GuideViewModel` (tvOS and iPad grid) and `ChannelListViewModel` (iPhone, compact iPad, Mac) keep
/// only what is theirs, the axis and anchor or the schedule days.
@Observable
@MainActor
final class LiveLineup {

    /// What the screens render: the fetched set narrowed by kind, category, genre and search.
    var channels: [JellyfinChannel] { libraryChannels + visibleServerChannels }
    /// Only fetched server rows. Use programs(for:) for either source.
    private(set) var programsByChannel: [String: [JellyfinProgram]] = [:]
    var isLoadingChannels: Bool { fetchingGeneration != nil || library?.isLoadingSchedule == true }
    private(set) var channelsComplete = false
    private(set) var loadError: String?
    /// Latched: a favourites-only list without a radio channel must not take the chip away again.
    private(set) var hasRadioChannels = false
    private(set) var filter: GuideFilter
    private(set) var searchText = ""
    /// Bumped whenever the program rows are re-opened for fetching, so a list row that is already
    /// on screen can ask again (LTM-206).
    private(set) var requestEpoch = 0

    let timers: LiveTimerStore
    let genres: GuideGenreController
    let categories: GuideCategoryController
    let hasExternalChannels: Bool

    /// The window the program rows are fetched for.
    private(set) var windowStart: Date
    private(set) var windowEnd: Date

    private let service: JellyfinLiveTvServiceProtocol
    private let userID: String
    private let library: LibraryChannelStore?
    private var libraryFilterDate: Date
    private var visibleServerChannels: [JellyfinChannel] = []
    private var fetchedChannels: [JellyfinChannel] = []
    private var providerGenres: [String: String]?
    @ObservationIgnored private var librarySchedules: [String: LibraryScheduleRow] = [:]
    private var requestedProgramChannelIDs: Set<String> = []
    private var loadGeneration = 0
    /// The generation whose fetch loop is running. Re-entry is refused per generation only: a filter
    /// switch mid-paging has to start its own loop while the old one is still suspended in its request,
    /// which then finds itself outdated and quits.
    private var fetchingGeneration: Int?

    private struct LibraryScheduleRow {
        let channelName: String
        let scheduleRevision: UUID
        let programs: [JellyfinProgram]
    }

    init(service: JellyfinLiveTvServiceProtocol, userID: String, timers: LiveTimerStore,
         windowStart: Date, windowEnd: Date, library: LibraryChannelStore? = nil,
         hasExternalChannels: Bool = true, now: Date = .now, initialFilter: GuideFilter = .default) {
        self.service = service
        self.userID = userID
        self.timers = timers
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.library = library
        self.hasExternalChannels = hasExternalChannels
        self.libraryFilterDate = now
        self.filter = initialFilter
        self.genres = GuideGenreController(service: service, userID: userID, hasExternalChannels: hasExternalChannels)
        self.categories = GuideCategoryController(service: service, userID: userID)
        genres.guideWindow = { [unowned self] in (self.windowStart, self.windowEnd) }
        genres.libraryGenreNames = { [unowned self] scope in libraryGenreNames(for: scope) }
        genres.onChannelsChanged = { [unowned self] in
            refreshLibraryFilters()
            recomputeVisibleChannels()
        }
        categories.onChannelsChanged = { [unowned self] in recomputeVisibleChannels() }
    }

    var hasFetchedChannels: Bool { !fetchedChannels.isEmpty }

    func libraryChannel(for guideID: String) -> LibraryChannel? { library?.channel(forGuideID: guideID) }

    func genre(for channel: JellyfinChannel) -> String {
        if let library, let local = libraryChannel(for: channel.id) { return library.genre(for: local) }
        if let declared = LiveTVChannelGenre.declared(on: channel) { return declared }
        if let sampled = providerGenres?[channel.id] { return sampled }
        return channel.currentProgram.flatMap {
            LiveTVChannelGenre.russianNames(LiveTVChannelGenre.programmeGenres($0)).first
        } ?? LiveTVChannelGenre.unspecified
    }

    /// Browsing groups by the channel's own genre first. For the other channels, use a short
    /// programme sample so one show on air does not decide the group.
    func loadProviderGenres(now: Date = .now) async {
        guard hasExternalChannels, providerGenres == nil else { return }
        let channelIDs = Set(fetchedChannels.lazy.filter { LiveTVChannelGenre.declared(on: $0) == nil }.map(\.id))
        guard !channelIDs.isEmpty else { return }
        let generation = loadGeneration
        let window = GuideProgramWindow.range(start: now, end: now.addingTimeInterval(6 * 3600))
        guard let programs = try? await service.getProgramIndex(
            userID: userID, window: window, genres: nil, category: nil, cap: GuideViewModel.channelHardCap),
            generation == loadGeneration, !Task.isCancelled else { return }

        var votes: [String: [[String]]] = [:]
        for program in programs {
            guard let id = program.channelId, channelIDs.contains(id) else { continue }
            votes[id, default: []].append(LiveTVChannelGenre.programmeGenres(program))
        }
        providerGenres = votes.compactMapValues { LiveTVChannelGenre.mostCommon(in: $0) }
    }

    private var libraryChannels: [JellyfinChannel] {
        guard let library, filter.kind != .radio else { return [] }
        let genre = genres.filter
        return library.playableChannels.compactMap { channel in
            let entry = channel.guideChannel
            guard !filter.favoritesOnly || library.favoriteChannelIDs.contains(entry.id),
                  GuideViewModel.matches(channel: entry, query: searchText) else { return nil }
            if filter.category == nil && !genre.isActive { return entry }
            let airing = airingLibraryProgram(for: channel, in: library, at: libraryFilterDate)
            if let category = filter.category, !category.matches(airing) { return nil }
            if genre.isActive {
                let programs = genre.scope == .guide
                    ? libraryPrograms(for: channel, in: library) : [airing].compactMap { $0 }
                guard programs.contains(where: genre.matches) else { return nil }
            }
            return entry
        }
    }

    func refreshLibraryFilters(now: Date = .now) {
        guard library != nil, filter.category != nil || (genres.filter.isActive && genres.filter.scope == .now) else { return }
        libraryFilterDate = now
    }

    private func libraryGenreNames(for scope: GuideGenreFilter.Scope) -> [String] {
        guard let library else { return [] }
        let now = Date()
        let programs = library.playableChannels.flatMap { channel in
            switch scope {
            case .now: [airingLibraryProgram(for: channel, in: library, at: now)].compactMap { $0 }
            case .guide: libraryPrograms(for: channel, in: library)
            }
        }
        return GuideGenreFilter.genreNames(in: programs)
    }

    private func airingLibraryProgram(for channel: LibraryChannel, in library: LibraryChannelStore,
                                      at date: Date) -> JellyfinProgram? {
        library.schedule(for: channel).currentProgram(at: date)?
            .guideProgram(channel: channel, serverID: library.profile.serverID)
    }

    // MARK: - Window

    /// Move the window. Programs that ended before the new start leave, the rows are re-opened so they
    /// are requested again (that is also what brings a long-running screen a fresh EPG), and the
    /// genre and category matches, which describe the old moment, are revalidated.
    func setWindow(start: Date, end: Date) {
        windowStart = start
        windowEnd = end
        librarySchedules.removeAll()
        programsByChannel = programsByChannel.mapValues { programs in
            programs.filter { ($0.endDate ?? .distantFuture) > start }
        }
        reopenProgramRows()
        genres.invalidate()
        categories.invalidate()
    }

    /// The window end only (the server's EPG horizon arrived).
    func reopenProgramRows() {
        requestedProgramChannelIDs = []
        requestEpoch += 1
    }

    // MARK: - Channels

    func clearLoadError() { loadError = nil }

    /// Pull to refresh: the set is re-asked, `channels` stays standing until the first page lands so
    /// the list does not blink empty. A "now" genre or category match is as old as its moment.
    func refresh() async {
        loadGeneration += 1
        fetchedChannels = []
        providerGenres = nil
        channelsComplete = false
        reopenProgramRows()
        genres.invalidate()
        categories.invalidate()
        await fetchChannels()
    }

    func reload() async {
        loadGeneration += 1
        fetchedChannels = []
        visibleServerChannels = []
        providerGenres = nil
        programsByChannel = [:]
        requestedProgramChannelIDs = []
        channelsComplete = false
        await fetchChannels()
    }

    func apply(filter newFilter: GuideFilter) async {
        guard newFilter != filter else { return }
        let refetch = newFilter.queryItems != filter.queryItems
        filter = newFilter
        refreshLibraryFilters()
        guard hasExternalChannels else { return }
        if refetch {
            async let resolved: Void = categories.apply(newFilter.category)
            await reload()
            await resolved
        } else {
            // Kind and category narrow what is already fetched. The category's resolve empties the
            // set in the same turn, so the screen never shows the unnarrowed list in between.
            recomputeVisibleChannels()
            await categories.apply(newFilter.category)
        }
    }

    func apply(searchText newValue: String) {
        searchText = newValue
        recomputeVisibleChannels()
    }

    /// Fetch every page for the active filter, appending progressively so the first page renders
    /// while the rest arrives.
    func fetchChannels() async {
        guard hasExternalChannels else {
            channelsComplete = true
            return
        }
        let generation = loadGeneration
        guard fetchingGeneration != generation else { return }
        fetchingGeneration = generation
        defer { if fetchingGeneration == generation { fetchingGeneration = nil } }
        var startIndex = fetchedChannels.count
        while !channelsComplete, startIndex < GuideViewModel.channelHardCap {
            do {
                let favoriteRevision = timers.favoriteRevision
                let response = try await service.getChannels(
                    userID: userID, startIndex: startIndex, limit: GuideViewModel.pageSize, filter: filter)
                // A filter switch during the loop invalidates everything fetched after it.
                guard generation == loadGeneration else { return }
                fetchedChannels.append(contentsOf: response.items)
                timers.seedFavorites(from: response.items, requestedAt: favoriteRevision)
                // Read off the channels themselves: Jellyfin drops a Type=Radio filter, so a probe
                // for one answered yes on every server with Live TV (#201).
                if response.items.contains(where: { $0.kind == .radio }) { hasRadioChannels = true }
                startIndex += response.pageCount
                // A page that came back empty also ends the loop, or a server that ignores
                // StartIndex would spin here forever.
                if response.pageCount < GuideViewModel.pageSize { channelsComplete = true }
                loadError = nil
                recomputeVisibleChannels()
            } catch {
                guard generation == loadGeneration else { return }
                loadError = ErrorText.user(for: error)
                return
            }
        }
        channelsComplete = true
    }

    private func recomputeVisibleChannels() {
        let query = searchText
        visibleServerChannels = fetchedChannels.filter { channel in
            filter.admits(kindOf: channel) && categories.admits(channel) && genres.admits(channel)
                && (query.isEmpty || GuideViewModel.matches(channel: channel, query: query))
        }
    }

    // MARK: - Programs

    func programs(for guideID: String) -> [JellyfinProgram] {
        if let library, let channel = libraryChannel(for: guideID) {
            return libraryPrograms(for: channel, in: library)
        }
        return programsByChannel[guideID] ?? []
    }

    private func libraryPrograms(for channel: LibraryChannel, in library: LibraryChannelStore) -> [JellyfinProgram] {
        let schedule = library.schedule(for: channel)
        if let cached = librarySchedules[channel.id],
           cached.scheduleRevision == schedule.revision, cached.channelName == channel.name {
            return cached.programs
        }
        let programs = schedule.programs(in: windowStart..<windowEnd).map {
            $0.guideProgram(channel: channel, serverID: library.profile.serverID)
        }
        librarySchedules[channel.id] = LibraryScheduleRow(channelName: channel.name,
                                                          scheduleRevision: schedule.revision, programs: programs)
        return programs
    }

    /// Fetch programs for not-yet-requested channels as their rows come into view.
    func ensurePrograms(for channelIDs: [String]) async {
        guard hasExternalChannels else { return }
        let missing = channelIDs.filter {
            LibraryChannel.id(fromGuideID: $0) == nil && !requestedProgramChannelIDs.contains($0)
        }
        guard !missing.isEmpty else { return }
        missing.forEach { requestedProgramChannelIDs.insert($0) }
        do {
            let programs = try await service.getPrograms(
                channelIDs: missing, userID: userID, start: windowStart, end: windowEnd)
            var grouped = programsByChannel
            // A row can be requested a second time after the window moved. Replace it: appending
            // would leave the old and the new copy of a program side by side, and two entries that
            // overlap without covering each other both survive GuideRowMath.
            missing.forEach { grouped[$0] = [] }
            for program in programs {
                guard let channelID = program.channelId else { continue }
                // The MinEndDate overlap query is inclusive, so a program ending exactly at the window
                // start has zero span and would render as a one-point sliver. Read live, after the
                // await, which is also what keeps a response that was requested for the PREVIOUS
                // window from putting its expired programs back into a row.
                if let end = program.endDate, end <= windowStart { continue }
                grouped[channelID, default: []].append(program)
            }
            for channelID in missing {
                guard var row = grouped[channelID] else { continue }
                row.sort { ($0.startDate ?? .distantPast) < ($1.startDate ?? .distantPast) }
                // Overlapping EPG entries stack two cells on the same pixels, and the one behind
                // stays focusable while being invisible. Sanitized here so the anchor's program
                // index and the rendered cells count the same programs.
                let kept = GuideRowMath.keptIndices(row.map(\.guideTimeRange))
                grouped[channelID] = kept.map { row[$0] }
            }
            programsByChannel = grouped
            timers.seedTimers(from: programs)
        } catch {
            // Leave the rows program-less and allow a retry.
            missing.forEach { requestedProgramChannelIDs.remove($0) }
        }
    }
}
