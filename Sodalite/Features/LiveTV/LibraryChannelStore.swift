import Foundation
import Observation

@MainActor
@Observable
final class LibraryChannelStore {
    let profile: ProfileKey
    private(set) var channels: [LibraryChannel]
    private(set) var favoriteChannelIDs: Set<String>
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private var catalog = LibraryChannelCatalog()
    var libraryItems: [JellyfinItem] { catalog.libraryItems }
    var sources: [LibraryChannelOption] { catalog.options }
    var pickerTitles: [JellyfinItem] { catalog.pickerTitles }
    var pickerFavorites: Set<String> { catalog.pickerFavorites }
    var pickerCatalogDate: Date? { loadedAt }
    private var automaticLineups: [String: [String]] = [:]
    private var loadedAt: Date?
    private var restored: RestoredSchedule?
    var hasLoadedCatalog: Bool { loadedAt != nil }
    var hasSchedule: Bool { hasLoadedCatalog || restored != nil }
    var isLoadingSchedule: Bool { isLoading && !hasSchedule }
    var usesUnratedExamples: Bool { restored?.usesUnratedExamples ?? catalog.usesUnratedExamples }
    var visibleChannels: [LibraryChannel] { channels.filter { !$0.isHidden && isAvailable($0) } }
    var playableChannels: [LibraryChannel] { visibleChannels.filter { schedule(for: $0).itemCount > 0 } }
    var visibleChannelGroups: [LiveTVChannelGroup<LibraryChannel>] {
        LiveTVChannelGroup.group(visibleChannels, by: genre(for:))
    }

    func genre(for channel: LibraryChannel) -> String {
        if case .genres(let names) = channel.source,
           let genre = LiveTVChannelGenre.russianNames(names).first {
            return genre
        }
        if let number = catalog.automaticNumber(for: channel),
           let genre = LibraryChannelCatalog.automaticGenre(for: number) {
            return genre
        }
        let lineup = schedule(for: channel)
        if let cached = scheduleGenres[channel.id], cached.revision == lineup.revision { return cached.genre }
        let genres = lineup.cycleItems.lazy.map { [catalog] in Array(catalog.genres(of: $0)) }
        let genre = LiveTVChannelGenre.mostCommon(in: genres) ?? LiveTVChannelGenre.unspecified
        scheduleGenres[channel.id] = (lineup.revision, genre)
        return genre
    }

    func channel(forGuideID guideID: String) -> LibraryChannel? {
        guard let id = LibraryChannel.id(fromGuideID: guideID) else { return nil }
        return channels.first { $0.id == id && !$0.isHidden && isAvailable($0) }
    }

    func automaticItemIDs(for channel: LibraryChannel) -> [String] {
        guard catalog.automaticNumber(for: channel) != nil else { return [] }
        if let schedule = restoredSchedule(for: channel) { return schedule.cycleItems.map(\.id) }
        return automaticLineups[channel.id] ?? []
    }

    func sourceName(_ source: LibraryChannelSource) -> String? { catalog.sourceName(source) }

    func isAvailable(_ channel: LibraryChannel) -> Bool {
        let isAutomatic = catalog.automaticNumber(for: channel) != nil
        if isAutomatic || channel.isExample, let schedule = restoredSchedule(for: channel) {
            return schedule.itemCount > 0
        }
        if isAutomatic { return automaticLineups[channel.id]?.isEmpty == false }
        if channel.isExample, let ids = automaticLineups[channel.id] { return !ids.isEmpty }
        return true
    }

    var themes: [LibraryChannel] {
        catalog.themes.compactMap { theme in
            guard let ids = automaticLineups[theme.id] else { return theme }
            guard !ids.isEmpty else { return nil }
            var template = theme
            template.source = .lineup(ids)
            return template
        }
    }

    private struct RestoredSchedule {
        let fetchedAt: Date
        let lineups: [String: (definition: LibraryChannelScheduleSnapshot.Definition, schedule: LibraryChannelSchedule)]
        let usesUnratedExamples: Bool
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let scheduleCache: FilterCache?
    @ObservationIgnored private var reloadID = UUID()
    // Key by channel ID, replacing an old draft when the source or order changes.
    @ObservationIgnored private var schedules: [String: (LibraryChannelSource, LibraryChannelOrder, Date?, LibraryChannelWeek?, LibraryChannelSchedule)] = [:]
    @ObservationIgnored private var scheduleGenres: [String: (revision: UUID, genre: String)] = [:]

    init(profile: ProfileKey, defaults: UserDefaults = .standard, scheduleCache: FilterCache? = nil) {
        self.profile = profile
        self.defaults = defaults
        self.scheduleCache = scheduleCache
        let key = Self.storageKey(for: profile)
        favoriteChannelIDs = Set(defaults.stringArray(forKey: key + ".favorites") ?? [])
        let saved = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([LibraryChannel].self, from: $0) } ?? []
        let updated = saved.filter { !LibraryChannelCatalog.retiredPresetIDs.contains($0.id) }.map { savedChannel in
            var channel = OwnerChannelImport.removingOldLogoCache(from: savedChannel)
            if channel.id == LibraryChannelCatalog.fantasyID, channel.name == "Фантастика и приключения" {
                channel.name = LibraryChannelCatalog.fantasyName
            }
            return channel
        }
        self.channels = updated.contains { $0.id == LibraryChannel.favoritesID } ? updated : updated + [.favorites]
        if updated != saved { persist() }
    }

    private static func storageKey(for profile: ProfileKey) -> String {
        "libraryChannels.v1.\(profile.storageScope)"
    }

    private var cacheIdentity: CacheIdentity { .init(serverID: profile.serverID, userID: profile.userID) }

    func restoreSavedSchedule(now: Date = .now) async {
        guard !hasSchedule, let scheduleCache else { return }
        let identity = cacheIdentity
        let snapshot = await Task.detached(priority: .userInitiated) {
            scheduleCache.librarySchedule(identity: identity)
        }.value
        guard !Task.isCancelled, !hasSchedule, let snapshot,
              Self.canDisplaySchedule(fetchedAt: snapshot.fetchedAt, now: now) else { return }
        let videos = snapshot.items.compactMapValues { $0.video(serverID: identity.serverID) }
        let lineups = snapshot.lineups.compactMapValues { entry -> (LibraryChannelScheduleSnapshot.Definition, LibraryChannelSchedule)? in
            let ordered = entry.itemIDs.compactMap { videos[$0] }
            guard ordered.count == entry.itemIDs.count else { return nil }
            return (entry.definition, LibraryChannelSchedule(orderedVideos: ordered, anchor: entry.definition.anchor,
                                                              week: entry.definition.week))
        }
        restored = RestoredSchedule(fetchedAt: snapshot.fetchedAt, lineups: lineups,
                                    usesUnratedExamples: snapshot.usesUnratedExamples)
    }

    private static func canDisplaySchedule(fetchedAt: Date, now: Date) -> Bool {
        (0..<GuideAxis.defaultSpan).contains(now.timeIntervalSince(fetchedAt))
    }

    func reload(using service: any JellyfinLibraryServiceProtocol, force: Bool = false) async {
        let request = UUID()
        reloadID = request
        isLoading = true
        errorMessage = nil
        defer { if reloadID == request { isLoading = false } }
        if let fetchedAt = loadedAt ?? restored?.fetchedAt,
           !Self.canDisplaySchedule(fetchedAt: fetchedAt, now: .now) { clearSchedule() }
        do {
            if !force, let loadedAt, (0..<300).contains(Date.now.timeIntervalSince(loadedAt)) {
                let favorites = try await LibraryChannelCatalog.fetchFavoriteIDs(profile: profile, service: service)
                guard !Task.isCancelled, reloadID == request else { return }
                guard catalog.replaceFavorites(with: favorites) else { return }
                schedules = schedules.filter { $0.value.0 != .favorites }
                persistSchedule()
                return
            }
            let fresh = try await LibraryChannelCatalog.load(profile: profile, service: service)
            guard !Task.isCancelled, reloadID == request else { return }
            schedules.removeAll()
            scheduleGenres.removeAll()
            restored = nil
            loadedAt = .now
            catalog = fresh
            let existingIDs = Set(channels.map(\.id))
            let existingNumbers = Set(channels.compactMap(\.sourceNumber))
            let baseCandidates = LibraryChannelCatalog.baseChannels.filter { base in
                !existingIDs.contains(base.id) && base.sourceNumber.map { !existingNumbers.contains($0) } == true
            }
            let exampleCandidates = fresh.themes.filter { !existingIDs.contains($0.id) }
            let allocations = fresh.automaticLineups(channels: channels + baseCandidates + exampleCandidates)
            let newBase = baseCandidates.filter { allocations[$0.id]?.isEmpty == false }
            let examples = exampleCandidates.filter { allocations[$0.id]?.isEmpty != true }
            // Existing editions keep their relative order, including imported equivalents.
            if !newBase.isEmpty || !examples.isEmpty {
                if channels == [.favorites] { channels.insert(contentsOf: examples, at: 0) }
                else { channels.append(contentsOf: examples) }
                let position = channels.lastIndex { $0.sourceNumber != nil }.map { $0 + 1 } ?? 0
                channels.insert(contentsOf: newBase, at: position)
                persist()
            }
            automaticLineups = allocations
            persistSchedule()
        } catch {
            guard !Task.isCancelled, reloadID == request else { return }
            if Self.isTemporaryFailure(error), let fetchedAt = loadedAt ?? restored?.fetchedAt,
               Self.canDisplaySchedule(fetchedAt: fetchedAt, now: .now) { return }
            clearSchedule()
            scheduleCache?.removeLibrarySchedule(identity: cacheIdentity)
            errorMessage = "Не удалось загрузить медиатеку Jellyfin."
        }
    }

    private func clearSchedule() {
        schedules.removeAll()
        scheduleGenres.removeAll()
        restored = nil
        loadedAt = nil
        automaticLineups = [:]
        catalog = LibraryChannelCatalog()
    }

    private static func isTemporaryFailure(_ error: Error) -> Bool {
        switch error as? APIError {
        case .networkError, .serverUnreachable, .timeout, .localNetworkDenied: true
        case .httpError(let code, _): code == 408 || code == 429 || (500..<600).contains(code)
        default: false
        }
    }

    func loadCollections(using service: any JellyfinLibraryServiceProtocol) async throws -> [NamedItem] {
        let source = HomeSource(serverID: profile.serverID, serverName: "", userID: profile.userID,
                                libraryService: service, isActive: true)
        let query = ItemQuery(includeItemTypes: [.boxSet], sortBy: "SortName", sortOrder: "Ascending", fields: "")
        let collections = try await FilteredGridView.loadTitlePages(source: source, query: query)
        return collections.map { .init(id: $0.id, name: $0.name) }
    }

    func loadPickerStudios(using service: any JellyfinLibraryServiceProtocol) async throws -> [JellyfinItem] {
        let source = HomeSource(serverID: profile.serverID, serverName: "", userID: profile.userID,
                                libraryService: service, isActive: true)
        let query = ItemQuery(includeItemTypes: [.movie, .series], sortBy: "SortName", sortOrder: "Ascending", fields: "Studios")
        return try await FilteredGridView.loadTitlePages(source: source, query: query)
    }

    func loadPickerPeoplePreview(using service: any JellyfinLibraryServiceProtocol) async throws -> [JellyfinItem] {
        let ranked = pickerTitles.sorted { ($0.communityRating ?? 0) > ($1.communityRating ?? 0) }
        let movieIDs = ranked.lazy.filter { $0.type == .movie }.prefix(36).map(\.id)
        let showIDs = ranked.lazy.filter { $0.type == .series }.prefix(12).map(\.id)
        let ids = Array(movieIDs) + Array(showIDs)
        guard !ids.isEmpty else { return [] }
        let query = ItemQuery(ids: ids, includeItemTypes: [.movie, .series], limit: ids.count,
                              enableTotalRecordCount: false, fields: "People")
        return try await service.getItems(userID: profile.userID, query: query).items
    }

    func loadPickerTitles(creditedTo people: Set<String>, using service: any JellyfinLibraryServiceProtocol) async throws -> Set<String> {
        let source = HomeSource(serverID: profile.serverID, serverName: "", userID: profile.userID,
                                libraryService: service, isActive: true)
        let ids = people.sorted()
        var matches: Set<String> = []
        for start in stride(from: 0, to: ids.count, by: 40) {
            let batch = Array(ids[start..<min(start + 40, ids.count)])
            let query = ItemQuery(includeItemTypes: [.movie, .series], sortBy: "SortName", sortOrder: "Ascending",
                                  personIDs: batch, fields: "People")
            let titles = try await FilteredGridView.loadTitlePages(source: source, query: query)
            matches.formUnion(titles.lazy.filter { item in
                item.people?.contains { people.contains($0.id) && PersonalChannelFacets.isCastOrDirector($0) } == true
            }.map(\.id))
        }
        return matches
    }

    /// Resolve only the chosen collection. A snapshot of its playable IDs persists with the rule;
    /// each reload intersects it with the current profile's catalog, just as a manual lineup does.
    func collectionSource(_ collection: NamedItem, using service: any JellyfinLibraryServiceProtocol) async throws -> LibraryChannelSource {
        let source = HomeSource(serverID: profile.serverID, serverName: "", userID: profile.userID,
                                libraryService: service, isActive: true)
        var pending = [collection.id]
        var visited = Set<String>()
        var selected = Set<String>()
        while let id = pending.popLast() {
            guard visited.insert(id).inserted else { continue }
            let query = ItemQuery(parentID: id, sortBy: "PremiereDate,ProductionYear,SortName",
                                  sortOrder: "Ascending", fields: "", recursive: false)
            let entries = try await FilteredGridView.loadTitlePages(source: source, query: query)
            for item in entries {
                switch item.type {
                case .boxSet: pending.append(item.id)
                case .series: selected.formUnion(catalog.matches(.series(item.id)).map(\.item.id))
                case .season: selected.formUnion(catalog.libraryItems.lazy.filter { $0.seasonId == item.id }.map(\.id))
                case .movie, .episode, .video: selected.insert(item.id)
                default: continue
                }
            }
        }
        let accessible = catalog.matches(.lineup(selected.sorted())).map(\.item.id)
        return .collection(id: collection.id, name: collection.name, itemIDs: accessible)
    }

    func schedule(for channel: LibraryChannel) -> LibraryChannelSchedule {
        if let schedule = restoredSchedule(for: channel) { return schedule }
        // Register the observable dependency even on a cache hit. The values in the cache are
        // immutable and replaced together when a fresh library snapshot arrives.
        let current = catalog
        var selection = channel.source
        if current.automaticNumber(for: channel) != nil {
            selection = .lineup(automaticItemIDs(for: channel))
        } else if channel.isExample, let saved = channels.first(where: { $0.id == channel.id }), saved.source == channel.source,
                  let ids = automaticLineups[channel.id] {
            selection = .lineup(ids)
        }
        if let (source, order, anchor, week, schedule) = schedules[channel.id],
           source == selection, order == channel.order, anchor == channel.anchor, week == channel.week {
            return schedule
        }
        let result = LibraryChannelSchedule(videos: current.matches(selection), channel: channel)
        if !channels.contains(where: { $0.id == channel.id }) {
            let saved = Set(channels.map(\.id))
            schedules = schedules.filter { saved.contains($0.key) }
        }
        schedules[channel.id] = (selection, channel.order, channel.anchor, channel.week, result)
        return result
    }

    private func scheduleDefinition(_ channel: LibraryChannel) -> LibraryChannelScheduleSnapshot.Definition {
        .init(channel, automaticNumber: catalog.automaticNumber(for: channel))
    }

    private func restoredSchedule(for channel: LibraryChannel) -> LibraryChannelSchedule? {
        guard let entry = restored?.lineups[channel.id], entry.definition == scheduleDefinition(channel) else { return nil }
        return entry.schedule
    }

    func save(_ draft: LibraryChannel) {
        var channel = draft
        channel.name = channel.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !channel.name.isEmpty else { return }
        if channel.id == LibraryChannel.favoritesID { channel.source = .favorites }
        let affectsStock: Bool
        let changesSchedule: Bool
        if let index = channels.firstIndex(where: { $0.id == channel.id }) {
            let previous = channels[index]
            changesSchedule = scheduleDefinition(previous) != scheduleDefinition(channel)
            affectsStock = previous.isExample != channel.isExample ||
                previous.sourceChannelID != channel.sourceChannelID ||
                (previous.source != channel.source && (channel.isExample || channel.sourceNumber != nil))
            channels[index] = channel
        } else {
            changesSchedule = true
            affectsStock = channel.isExample || channel.sourceNumber != nil || channel.sourceChannelID != nil
            channels.append(channel)
        }
        if affectsStock { rebuildAutomaticLineups() }
        persist()
        if changesSchedule || affectsStock { persistSchedule() }
    }

    func addPresets(_ presets: [LibraryChannel]) {
        let existing = Set(channels.map(\.id))
        let new = presets.filter { !existing.contains($0.id) }
        guard !new.isEmpty else { return }
        channels.insert(contentsOf: new, at: 0)
        rebuildAutomaticLineups()
        persist()
        persistSchedule()
    }

    func attachOriginalLogos(from sources: [JellyfinChannel]) {
        var changed = false
        let symbols = Dictionary(uniqueKeysWithValues: LibraryChannelCatalog.baseChannels.map { ($0.id, $0.symbol) })
        for source in sources {
            guard let tag = source.primaryImageTag, let number = source.channelNumber,
                  let index = channels.firstIndex(where: { $0.id == "builtin." + number }),
                  channels[index].sourceChannelID == nil, OwnerChannelImport.logoData(for: channels[index]) == nil,
                  channels[index].hasCustomLogo != true,
                  channels[index].symbol == symbols[channels[index].id] else { continue }
            channels[index].sourceChannelID = source.id
            channels[index].sourceImageTag = tag
            changed = true
        }
        if changed { persist() }
    }

    func setHidden(_ hidden: Bool, id: String) {
        guard let index = channels.firstIndex(where: { $0.id == id }) else { return }
        channels[index].isHidden = hidden
        persist()
    }

    func toggleFavorite(guideID: String) {
        guard channel(forGuideID: guideID) != nil else { return }
        if favoriteChannelIDs.remove(guideID) == nil { favoriteChannelIDs.insert(guideID) }
        defaults.set(favoriteChannelIDs.sorted(), forKey: Self.storageKey(for: profile) + ".favorites")
    }

    func move(id: String, by offset: Int) {
        guard let index = channels.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard channels.indices.contains(target), target != index else { return }
        let channel = channels.remove(at: index)
        channels.insert(channel, at: target)
        persist()
    }

    private func rebuildAutomaticLineups() {
        let fresh = catalog.automaticLineups(channels: channels)
        guard fresh != automaticLineups else { return }
        schedules.removeAll()
        automaticLineups = fresh
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(channels) else { return }
        defaults.set(data, forKey: Self.storageKey(for: profile))
    }

    private func persistSchedule() {
        guard let scheduleCache, let loadedAt else { return }
        var items: [String: LibraryChannelScheduleSnapshot.CachedItem] = [:]
        var lineups: [String: LibraryChannelScheduleSnapshot.Lineup] = [:]
        for channel in channels {
            let itemIDs = schedule(for: channel).cycleItems.map { item in
                if items[item.id] == nil { items[item.id] = .init(item) }
                return item.id
            }
            lineups[channel.id] = .init(definition: scheduleDefinition(channel), itemIDs: itemIDs)
        }
        scheduleCache.setLibrarySchedule(.init(fetchedAt: loadedAt, lineups: lineups, items: items,
                                              usesUnratedExamples: catalog.usesUnratedExamples), identity: cacheIdentity)
    }
}
