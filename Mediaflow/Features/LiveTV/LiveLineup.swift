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
    /// Channels eligible for a genre choice before applying the selected genres themselves.
    var genreChannelIDs: Set<String> {
        let serverIDs = fetchedChannels.lazy.filter(matchesServerFilters).map(\.id)
        return Set(serverIDs).union(matchingLibraryChannels.map(\.guideID))
    }
    /// Only fetched server rows. Use programs(for:) for either source.
    private(set) var programsByChannel: [String: [JellyfinProgram]] = [:]
    var isLoadingChannels: Bool { fetchingGeneration != nil || library?.isLoadingSchedule == true }
    private(set) var channelsComplete = false
    private(set) var loadError: String?
    var stoppedPartway: Bool { loadError != nil && !isLoadingChannels && (hasFetchedChannels || !channels.isEmpty) }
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
    @ObservationIgnored private var paging = LiveChannelPaging()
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
        // A picker or a delayed guide-index refresh may survive a change of server.
        // Late callbacks must never dereference the old lineup or reach the new one.
        genres.guideWindow = { [weak self] in
            guard let self else { return (windowStart, windowEnd) }
            return (self.windowStart, self.windowEnd)
        }
        genres.libraryGenreNames = { [weak self] scope, ids in
            self?.libraryGenreNames(for: scope, channelIDs: ids) ?? []
        }
        genres.onChannelsChanged = { [weak self] in
            guard let self else { return }
            refreshLibraryFilters()
            recomputeVisibleChannels()
        }
        categories.onChannelsChanged = { [weak self] in self?.recomputeVisibleChannels() }
    }

    var hasFetchedChannels: Bool { !fetchedChannels.isEmpty }

    func libraryChannel(for guideID: String) -> LibraryChannel? { library?.channel(forGuideID: guideID) }

    private var matchingLibraryChannels: [LibraryChannel] {
        guard let library, filter.kind != .radio else { return [] }
        return library.playableChannels.filter { channel in
            guard !filter.favoritesOnly || library.favoriteChannelIDs.contains(channel.guideID),
                  GuideViewModel.matches(channel: channel.guideChannel, query: searchText) else { return false }
            guard let category = filter.category else { return true }
            return category.matches(airingLibraryProgram(for: channel, in: library, at: libraryFilterDate))
        }
    }

    private var libraryChannels: [JellyfinChannel] {
        let matching = matchingLibraryChannels
        let genre = genres.filter
        guard let library, genre.isActive else { return matching.map(\.guideChannel) }
        return matching.compactMap { channel in
            let programs = genre.scope == .guide ? libraryPrograms(for: channel, in: library)
                : [airingLibraryProgram(for: channel, in: library, at: libraryFilterDate)].compactMap { $0 }
            return programs.contains(where: genre.matches) ? channel.guideChannel : nil
        }
    }

    func refreshLibraryFilters(now: Date = .now) {
        guard library != nil, filter.category != nil || (genres.filter.isActive && genres.filter.scope == .now) else { return }
        libraryFilterDate = now
    }

    private func libraryGenreNames(for scope: GuideGenreFilter.Scope, channelIDs: Set<String>?) -> [String] {
        guard let library else { return [] }
        let now = Date()
        let programs = library.playableChannels.filter { channel in
            channelIDs?.contains(channel.guideID) ?? true
        }.flatMap { channel -> [JellyfinProgram] in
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
        paging = LiveChannelPaging()
        fetchedChannels = []
        channelsComplete = false
        reopenProgramRows()
        genres.invalidate()
        categories.invalidate()
        await fetchChannels()
    }

    func reload() async {
        loadGeneration += 1
        paging = LiveChannelPaging()
        fetchedChannels = []
        visibleServerChannels = []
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
        while !paging.isComplete {
            do {
                try Task.checkCancellation()
                let limit = paging.limit
                let favoriteRevision = timers.favoriteRevision
                let response = try await service.getChannels(
                    userID: userID, startIndex: paging.startIndex, limit: limit, filter: filter)
                // A filter switch during the loop invalidates everything fetched after it.
                guard generation == loadGeneration else { return }
                if paging.startIndex == 0 { visibleServerChannels = [] }
                let fresh = paging.record(response, requestedLimit: limit)
                fetchedChannels.append(contentsOf: fresh)
                timers.seedFavorites(from: fresh, requestedAt: favoriteRevision)
                // Read off the channels themselves: Jellyfin drops a Type=Radio filter, so a probe
                // for one answered yes on every server with Live TV (#201).
                if fresh.contains(where: { $0.kind == .radio }) { hasRadioChannels = true }
                loadError = nil
                // Changes to the filters already re-evaluate the earlier pages.
                let visible = fresh.filter { isVisible($0) }
                if !visible.isEmpty { visibleServerChannels.append(contentsOf: visible) }
            } catch {
                guard generation == loadGeneration else { return }
                if !Task.isCancelled, paging.recordFailure(error) { continue }
                loadError = ErrorText.user(for: error)
                return
            }
        }
        channelsComplete = true
    }

    private func recomputeVisibleChannels() {
        visibleServerChannels = fetchedChannels.filter { isVisible($0) }
    }

    private func isVisible(_ channel: JellyfinChannel) -> Bool {
        matchesServerFilters(channel) && genres.admits(channel)
    }

    private func matchesServerFilters(_ channel: JellyfinChannel) -> Bool {
        filter.admits(kindOf: channel) && categories.admits(channel)
            && (searchText.isEmpty || GuideViewModel.matches(channel: channel, query: searchText))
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
