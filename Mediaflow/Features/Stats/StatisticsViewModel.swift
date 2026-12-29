import Foundation

enum StatisticsFailure: Equatable {
    case access, libraryAccess, unavailable, invalid, connection, futurePeriod
    var message: String {
        switch self {
        case .access: ErrorText.user(for: StatisticsServiceError.accessDenied)
        case .libraryAccess: ErrorText.user(for: StatisticsServiceError.libraryAccessDenied)
        case .unavailable: ErrorText.user(for: StatisticsServiceError.sourceUnavailable)
        case .invalid: ErrorText.user(for: StatisticsServiceError.invalidReport)
        case .connection: String(localized: "stats.server.connectionError", defaultValue: "Could not refresh statistics. Check the connection and try again.")
        case .futurePeriod: String(localized: "stats.observed.futurePeriod", defaultValue: "This period has not started yet. Select an earlier date.")
        }
    }
}

@Observable @MainActor
final class StatisticsViewModel {
    private(set) var role: StatisticsRole = .checking
    private(set) var streams: [StatisticsLiveStream]?
    private(set) var liveMap: StatisticsLiveMap?
    private(set) var updatedAt: Date?
    private(set) var historyRows: [StatisticsHistoryRow] = []
    private(set) var historyHasMore = false
    private(set) var report: StatisticsPlaybackReport?
    private(set) var users: [JellyfinUser] = []
    private(set) var downloadEvents: [StatisticsDownloadEvent] = []
    private(set) var downloadsScanned = 0
    private(set) var downloadsTotal = 0
    private var nextSavedDownload: StatisticsSavedDownloads.Cursor?
    var downloadsHaveMore: Bool { downloadsScanned < downloadsTotal || nextSavedDownload != nil }
    private(set) var isLoading = false
    private(set) var failure: StatisticsFailure?
    private(set) var library: StatisticsLibrarySnapshot?
    private(set) var libraryHistory: StatisticsLibraryHistory?
    private(set) var activityDashboard: StatisticsDashboardPage<StatisticsDashboardActivity>?
    private(set) var usersDashboard: StatisticsDashboardPage<StatisticsDashboardUsers>?
    private(set) var trafficDashboard: StatisticsDashboardPage<StatisticsDashboardTraffic>?
    private(set) var personalTraffic: StatisticsDashboardPage<StatisticsDashboardTraffic>?
    private(set) var personalTrafficFailed = false
    private(set) var leaderboardCombined: Bool?
    private(set) var personalPodiumRank: Int?
    // Kept only in this server/profile identity. No viewer data goes to shared preferences.
    private var personalCoverage: (data: StatisticsCoverageData, time: ContinuousClock.Instant)?
    var coverageRequest: UUID { generation }
    private(set) var dashboardNeedsUpdate = false
    private var dashboardWindow: StatisticsDashboardWindow?
    private var usesLegacyTraffic = false

    var section: StatisticsSection = .live
    var range = StatisticsRange(period: .all)
    var personalRange = StatisticsRange(period: .all)
    var historyFilters = StatisticsObservedHistoryFilters()
    var personalFilters = StatisticsObservedHistoryFilters()
    private(set) var observedAvailable: Bool?
    private var observedHistory: StatisticsObservedHistory?
    private var archive: StatisticsArchiveHistory?
    private(set) var archiveLoadFailed = false

    var displayedArchive: StatisticsArchiveHistory? {
        displayedObservedHistory == nil ? nil : archive
    }

    var displayedObservedHistory: StatisticsObservedHistoryPage? {
        guard let observedHistory else { return nil }
        let selection = observedHistory.request
        let personal = role == .viewer || (role == .administrator && section == .personal)
        if personal {
            guard selection.scope == .personal, selection.range == personalRange, selection.filters == personalFilters else { return nil }
        } else {
            guard role == .administrator, section == .history,
                  selection.scope == .admin, selection.range == range, selection.filters == historyFilters else { return nil }
        }
        return observedHistory.page
    }

    var historyClients: [String] {
        if observedAvailable == false { return historyRows.map(\.client) }
        return (displayedObservedHistory?.rows.filter { !StatisticsMediaScope.excludes($0.itemType) }.compactMap(\.client) ?? [])
            + (displayedArchive?.rows.compactMap(\.client) ?? [])
    }

    var sessionHistoryRows: [StatisticsSessionHistoryRow] {
        guard let page = displayedObservedHistory, let selection = observedHistory?.request else { return [] }
        let filters = selection.filters
        let recorded = page.rows.filter { !StatisticsMediaScope.excludes($0.itemType) }.map(StatisticsSessionHistoryRow.init)
        let imported = archive.map { history in
            history.rows.compactMap { row -> StatisticsSessionHistoryRow? in
                if selection.scope == .admin, !filters.userID.isEmpty,
                   !JellyfinStatisticsService.sameID(row.userId, filters.userID) { return nil }
                if !filters.client.isEmpty, row.client?.caseInsensitiveCompare(filters.client) != .orderedSame { return nil }
                if !filters.method.isEmpty, StatisticsPlaybackMethod(row.method).rawValue != filters.method { return nil }
                let title = history.titles[row.titleKey]
                let viewer = selection.scope == .admin ? userName(row.userId) : nil
                if !filters.search.isEmpty,
                   ![title, viewer, row.client].compactMap({ $0 }).contains(where: { $0.localizedStandardContains(filters.search) }) {
                    return nil
                }
                return StatisticsSessionHistoryRow(row, title: title, viewer: viewer)
            }
        } ?? []
        return selection.combined ? recorded : (recorded + imported).sorted { $0.sortedBefore($1, by: filters.sort) }
    }

    var sessionHistoryHasMore: Bool {
        displayedObservedHistory?.nextCursor != nil || displayedArchive?.canLoadMore == true
    }

    struct Selection: Hashable {
        let section: StatisticsSection
        let range: StatisticsRange
        let personalRange: StatisticsRange
        let historyFilters: StatisticsObservedHistoryFilters
        let personalFilters: StatisticsObservedHistoryFilters
    }

    var selection: Selection {
        Selection(section: section, range: range, personalRange: personalRange,
                  historyFilters: historyFilters, personalFilters: personalFilters)
    }

    // Scoped to the current StatisticsIdentity. Navigation retains the whole page, including its cursor.
    @ObservationIgnored private var loadedSelection: Selection?
    @ObservationIgnored private var recentHistory: (history: StatisticsObservedHistory, archive: StatisticsArchiveHistory?,
                                                   loaded: ContinuousClock.Instant)?
    @ObservationIgnored private var historyLoadedAt: ContinuousClock.Instant?
    private(set) var requiresRevalidation = false

    private let service: any JellyfinStatisticsProviding
    private var generation = UUID()

    init(service: any JellyfinStatisticsProviding) { self.service = service }

    var yearRecapSource: any YearRecapProviding { service }

    func sessionArtwork(itemIDs: [String]) async throws -> [String: StatisticsSessionItem] {
        try await service.sessionArtwork(itemIDs: itemIDs)
    }

    func canReadHistory(personal: Bool) async throws -> Bool {
        let request = generation
        do {
            let current = try await service.viewer()
            try check(request)
            let admin = current.policy?.isAdministrator == true
            if !admin && role == .administrator {
                invalidate()
                handle(StatisticsServiceError.accessDenied)
            }
            return personal || admin
        } catch {
            try check(request)
            if (error as? APIError)?.isUnauthorized == true || error as? StatisticsServiceError == .accessDenied {
                invalidate()
                handle(error)
            }
            throw error
        }
    }

    func liveSession(_ target: StatisticsLivePlaybackTarget) async throws -> StatisticsLiveSessionDetails? {
        try await service.liveSession(target)
    }

    func sendLiveAction(_ action: StatisticsLiveAction, access: StatisticsLiveSessionAccess) async throws {
        try await service.sendLiveAction(action, access: access)
    }

    func enterBackground() {
        // Keep the screen mounted for scroll restoration, but never expose a cached page
        // after a background transition until the server confirms the role again.
        generation = UUID()
        isLoading = false
        requiresRevalidation = true
    }

    func followSelection() async {
        guard !Task.isCancelled else { return }
        if loadedSelection != selection || (role == .administrator && section == .live) {
            await loadSelection(reuseHistory: true)
        } else if requiresRevalidation {
            let request = generation
            do {
                let current = try await service.viewer()
                try check(request)
                if (current.policy?.isAdministrator == true) != (role == .administrator) {
                    invalidate()
                    await loadSelection()
                } else {
                    requiresRevalidation = false
                }
            } catch is CancellationError {
                return
            } catch {
                guard generation == request, !Task.isCancelled else { return }
                invalidate()
                handle(error)
                return
            }
        }
        while !Task.isCancelled, role == .administrator, section == .live {
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard role == .administrator, section == .live, !Task.isCancelled else { return }
            await loadSelection()
        }
    }

    func loadSelection(reuseHistory: Bool = false) async {
        guard !Task.isCancelled else { return }
        let selected = selection
        if selected.section != .history, loadedSelection?.section == .history,
           let history = observedHistory, history.request.scope == .admin,
           let loaded = historyLoadedAt, !archiveLoadFailed, failure == nil {
            recentHistory = (history, archive, loaded)
        }
        loadedSelection = nil
        historyLoadedAt = nil
        let request = UUID()
        generation = request
        let section = section, range = range, personalRange = personalRange
        let historyFilters = historyFilters, personalFilters = personalFilters
        isLoading = true
        failure = nil
        observedHistory = nil
        archive = nil
        archiveLoadFailed = false
        activityDashboard = nil
        usersDashboard = nil
        trafficDashboard = nil
        personalTraffic = nil
        personalTrafficFailed = false
        leaderboardCombined = nil
        personalPodiumRank = nil
        dashboardNeedsUpdate = false
        dashboardWindow = nil
        if [.history, .activity, .users].contains(section) {
            report = nil
            historyRows = []
            historyHasMore = false
        }
        defer { if generation == request { isLoading = false } }
        do {
            try await service.withSelectionViewer { viewer in
                try check(request)
                let freshRole: StatisticsRole = viewer.policy?.isAdministrator == true ? .administrator : .viewer
                if freshRole != .administrator { clearAdministrativeData() }
                role = freshRole
                requiresRevalidation = false
                if freshRole == .viewer || section == .personal {
                    try await loadObservedHistory(scope: .personal, range: personalRange, filters: personalFilters, generation: request)
                    return
                }
                switch section {
                case .live:
                    let result = try await service.liveStreams(for: viewer)
                    try check(request)
                    // Show the first cards immediately. On refresh keep the last complete pair while
                    // the second request is in flight, then publish the matching streams and map together.
                    if streams == nil {
                        streams = result
                        updatedAt = .now
                    }
                    var map: StatisticsLiveMap?
                    if result.contains(where: { $0.target.userId != nil && $0.itemID != nil }) {
                        do {
                            let report = try await service.liveMap(for: viewer)
                            try check(request)
                            map = try report.map { try StatisticsLiveMap.resolve($0, streams: result) } ?? .needsPlugin
                        } catch {
                            try check(request)
                            if error is CancellationError || (error as? APIError)?.isUnauthorized == true { throw error }
                            if case StatisticsServiceError.accessDenied = error { throw error }
                            map = .failed
                        }
                    }
                    streams = result
                    liveMap = map
                    updatedAt = .now
                case .history:
                    let cached = recentHistory
                    recentHistory = nil
                    if reuseHistory, let cached, cached.loaded.duration(to: .now) < .seconds(60),
                       cached.history.request.range == range, cached.history.request.filters == historyFilters {
                        observedAvailable = true
                        observedHistory = cached.history
                        archive = cached.archive
                        historyLoadedAt = cached.loaded
                        return
                    }
                    if try await loadObservedHistory(scope: .admin, range: range, filters: historyFilters, generation: request) {
                        historyLoadedAt = .now
                        if users.isEmpty {
                            let names = try await service.users()
                            try check(request)
                            users = names
                        }
                        return
                    }
                    let result = try await service.playbackReport(range: range)
                    let page = try await service.history(range: range, before: nil)
                    let names = try await service.users()
                    try check(request)
                    report = result
                    historyRows = page.rows
                    historyHasMore = page.hasMore
                    users = names
                case .activity, .users, .traffic:
                    try await loadDashboard(section: section, range: range, viewer: viewer, generation: request)
                case .downloads:
                    downloadEvents = []
                    downloadsScanned = 0
                    downloadsTotal = 0
                    nextSavedDownload = nil
                    let names = try await service.users()
                    let page = try await service.downloads(startIndex: 0)
                    try check(request)
                    users = names
                    applyDownloads(page)
                    let saved = try await service.savedDownloads(before: nil)
                    try check(request)
                    applySavedDownloads(saved)
                case .library:
                    library = nil
                    libraryHistory = nil
                    let history = try await service.libraryHistory()
                    try check(request)
                    libraryHistory = history
                    let result = try await service.librarySnapshot()
                    try check(request)
                    library = result
                case .personal: break
                }
            }
            try check(request)
            if failure == nil, role != .denied, selection == selected { loadedSelection = selected }
        } catch is CancellationError {
            // A later selection/context owns state.
        } catch {
            guard generation == request, !Task.isCancelled else { return }
            if requiresRevalidation { invalidate() }
            if section == .live { liveMap = .failed }
            handle(error)
        }
    }

    @discardableResult
    private func loadObservedHistory(scope: StatisticsObservedHistoryScope, range: StatisticsRange,
                                     filters: StatisticsObservedHistoryFilters, generation: UUID) async throws -> Bool {
        let capabilities = try await service.observedCapabilities()
        try check(generation)
        observedAvailable = capabilities != nil
        guard let capabilities, let asOf = capabilities.coverage.snapshotDate else { return false }
        let selection = StatisticsObservedHistoryRequest(scope: scope, range: range, filters: filters,
            window: StatisticsObservedHistoryWindow(range: range, asOf: asOf), combined: capabilities.supports("combinedHistory"))
        if let from = selection.window.from, from >= selection.window.to {
            failure = .futurePeriod
            return true
        }
        let page = try await service.observedHistory(selection, cursor: nil)
        try check(generation)
        observedHistory = .init(request: selection, page: page)
        if scope == .personal, capabilities.supports("leaderboard") { leaderboardCombined = selection.combined }
        if !selection.combined, (capabilities.statisticsVersion ?? 0) >= 3 {
            await updateArchive(StatisticsArchiveHistory(query: .init(selection)), generation: generation)
        }
        if scope == .personal, role != .denied,
           capabilities.supports("dashboardTraffic") || capabilities.supports("delivery") {
            do {
                let legacy = !capabilities.supports("dashboardTraffic")
                let window = StatisticsDashboardWindow(range: range, asOf: asOf, legacy: legacy)
                guard window.isValid else { return true }
                let traffic = try await service.dashboardTraffic(window, scope: .personal, legacy: legacy, after: nil)
                try check(generation)
                personalTraffic = traffic
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try check(generation)
                if let api = error as? APIError, api.isUnauthorized { throw error }
                personalTrafficFailed = true
            }
        }
        return true
    }

    private func loadDashboard(section: StatisticsSection, range: StatisticsRange, viewer: JellyfinUser,
                               generation request: UUID) async throws {
        let capabilities = try await service.observedCapabilities()
        try check(request)
        if section == .traffic {
            if let capabilities, let asOf = capabilities.coverage.snapshotDate,
               capabilities.supports("dashboardTraffic") || capabilities.supports("delivery") {
                let legacy = !capabilities.supports("dashboardTraffic")
                let window = StatisticsDashboardWindow(range: range, asOf: asOf, legacy: legacy)
                guard window.isValid else { failure = .futurePeriod; return }
                let page = try await service.dashboardTraffic(window, scope: .admin, legacy: legacy, after: nil)
                try check(request)
                trafficDashboard = page
                usesLegacyTraffic = legacy
                dashboardWindow = window
                if page.data.users?.contains(where: { $0.name == nil }) == true {
                    try await loadDashboardUserNames(generation: request)
                }
            } else {
                let live = try await service.liveStreams(for: viewer)
                try check(request)
                streams = live
                updatedAt = .now
            }
            return
        }

        if let capabilities, let asOf = capabilities.coverage.snapshotDate, capabilities.supports("dashboardHistory") {
            let window = StatisticsDashboardWindow(range: range, asOf: asOf)
            guard window.isValid else { failure = .futurePeriod; return }
            switch section {
            case .activity:
                let page = try await service.dashboardActivity(window)
                try check(request)
                activityDashboard = page
            case .users:
                let page = try await service.dashboardUsers(window, after: nil)
                try check(request)
                usersDashboard = page
                if page.data.rows.contains(where: { $0.name == nil }) {
                    try await loadDashboardUserNames(generation: request)
                }
            default: break
            }
            dashboardWindow = window
        } else if (capabilities?.statisticsVersion ?? 0) >= 3 {
            dashboardNeedsUpdate = true
        } else {
            let legacy = try await service.playbackReport(range: range)
            try check(request)
            report = legacy
            if section == .users { try await loadDashboardUserNames(generation: request) }
        }
    }

    private func loadDashboardUserNames(generation request: UUID) async throws {
        guard users.isEmpty else { return }
        let names = try await service.users()
        try check(request)
        users = names
    }

    func loadMoreDashboardUsers() async {
        guard !isLoading, section == .users, let window = dashboardWindow,
              var report = usersDashboard, let after = report.data.nextUser else { return }
        let request = generation
        isLoading = true
        failure = nil
        defer { if generation == request { isLoading = false } }
        do {
            let next = try await service.dashboardUsers(window, after: after)
            try check(request)
            let ids = Set(report.data.rows.map(\.id))
            report.data.rows += next.data.rows.filter { !ids.contains($0.id) }
            report.data.nextUser = next.data.nextUser
            usersDashboard = report
        } catch is CancellationError { } catch {
            guard generation == request, !Task.isCancelled else { return }
            handle(error)
        }
    }

    func loadMoreTrafficUsers() async {
        guard !isLoading, section == .traffic, let window = dashboardWindow, var report = trafficDashboard,
              let after = report.data.nextUser, let rows = report.data.users else { return }
        let request = generation
        isLoading = true
        failure = nil
        defer { if generation == request { isLoading = false } }
        do {
            let next = try await service.dashboardTraffic(window, scope: .admin, legacy: usesLegacyTraffic, after: after)
            try check(request)
            let ids = Set(rows.map(\.id))
            report.data.users = rows + (next.data.users ?? []).filter { !ids.contains($0.id) }
            report.data.nextUser = next.data.nextUser
            trafficDashboard = report
        } catch is CancellationError { } catch {
            guard generation == request, !Task.isCancelled else { return }
            handle(error)
        }
    }

    func loadMoreArchive() async {
        guard !isLoading, var history = displayedArchive, history.canLoadMore else { return }
        if history.cursor == nil, let earlier = history.query.earlier { history.query = earlier }
        let request = generation
        isLoading = true
        defer { if generation == request { isLoading = false } }
        await updateArchive(history, generation: request)
    }

    func loadMoreSessionHistory() async {
        guard !isLoading else { return }
        let request = generation
        if displayedObservedHistory?.nextCursor != nil { await loadMoreObservedHistory() }
        guard generation == request, !Task.isCancelled else { return }
        if displayedArchive?.canLoadMore == true { await loadMoreArchive() }
    }

    private func updateArchive(_ history: StatisticsArchiveHistory, generation: UUID) async {
        archiveLoadFailed = false
        do {
            let page = try await service.archivedHistory(history.query, before: history.cursor)
            try check(generation)
            guard let page else { return }
            var updated = history
            updated.rows.append(contentsOf: page.rows)
            updated.titles.merge(page.titles) { _, latest in latest }
            updated.posters.merge(page.posters) { _, latest in latest }
            updated.cursor = page.nextCursor
            archive = updated
        } catch is CancellationError { } catch {
            guard self.generation == generation, !Task.isCancelled else { return }
            if case StatisticsServiceError.accessDenied = error {
                handle(error)
            } else if let api = error as? APIError, api.isUnauthorized {
                handle(error)
            } else {
                archiveLoadFailed = true
            }
        }
    }

    func loadMoreObservedHistory() async {
        guard !isLoading, displayedObservedHistory != nil, var history = observedHistory,
              let cursor = history.page.nextCursor else { return }
        let request = generation
        isLoading = true
        failure = nil
        defer { if generation == request { isLoading = false } }
        do {
            var page = try await service.observedHistory(history.request, cursor: cursor)
            try check(request)
            let known = Set(history.page.rows.map(\.id))
            page.rows = history.page.rows + page.rows.filter { !known.contains($0.id) }
            history.page = page
            observedHistory = history
        } catch is CancellationError { } catch {
            guard generation == request, !Task.isCancelled else { return }
            handle(error)
        }
    }

    func loadMoreHistory() async {
        guard !isLoading, historyHasMore else { return }
        let request = generation, range = range
        isLoading = true
        failure = nil
        defer { if generation == request { isLoading = false } }
        do {
            let page = try await service.history(range: range, before: historyRows.last)
            try check(request)
            let known = Set(historyRows.map(\.id))
            historyRows.append(contentsOf: page.rows.filter { !known.contains($0.id) })
            historyHasMore = page.hasMore
        } catch is CancellationError { } catch {
            guard generation == request, !Task.isCancelled else { return }
            handle(error)
        }
    }

    func loadMoreDownloads() async {
        guard !isLoading, downloadsHaveMore else { return }
        let request = generation
        isLoading = true
        failure = nil
        defer { if generation == request { isLoading = false } }
        do {
            if downloadsScanned < downloadsTotal {
                let page = try await service.downloads(startIndex: downloadsScanned)
                try check(request)
                applyDownloads(page)
            }
            if let nextSavedDownload {
                let page = try await service.savedDownloads(before: nextSavedDownload)
                try check(request)
                applySavedDownloads(page)
            }
        } catch is CancellationError { } catch {
            guard generation == request, !Task.isCancelled else { return }
            handle(error)
        }
    }

    func invalidate() {
        generation = UUID()
        loadedSelection = nil
        requiresRevalidation = false
        role = .checking
        clearPersonalCoverage()
        clearAdministrativeData()
        observedHistory = nil
        archive = nil
        archiveLoadFailed = false
        observedAvailable = nil
        personalTraffic = nil
        personalTrafficFailed = false
        leaderboardCombined = nil
        personalPodiumRank = nil
        failure = nil
        isLoading = false
    }

    func userName(_ id: String) -> String {
        users.first { JellyfinStatisticsService.sameID($0.id, id) }?.name
            ?? String(localized: "stats.user.unknown", defaultValue: "Unknown user")
    }

    func leaderboard(_ period: StatisticsLeaderboardPeriod) async throws -> StatisticsLeaderboard? {
        personalPodiumRank = nil
        guard let combined = leaderboardCombined else { return nil }
        let request = generation
        let result = try await service.leaderboard(period, combined: combined)
        try check(request)
        personalPodiumRank = result?.rows.first { $0.isYou == true && (1...3).contains($0.rank) }?.rank
        return result
    }

    func clearPersonalCoverage() { personalCoverage = nil }

    func coverage(personalSource: WatchStatsViewModel?) async throws -> StatisticsCoverageData? {
        let admin = personalSource == nil
        guard !requiresRevalidation, admin ? (role == .administrator && section == .library)
            : (role == .viewer || (role == .administrator && section == .personal)) else { throw CancellationError() }
        if !admin, let personalCoverage, personalCoverage.time.duration(to: .now) < .seconds(600) {
            return personalCoverage.data
        }
        let request = generation
        let data: StatisticsCoverageData
        do {
            if let report = try await service.libraryCoverage(admin: admin) {
                data = .report(report)
            } else if let personalSource {
                try check(request)
                data = .scan(try await personalSource.loadCoverage())
            } else { return nil }
            try check(request)
            if !admin { personalCoverage = (data, .now) }
            return data
        } catch {
            try check(request)
            handleCoverageAccess(error)
            throw error
        }
    }

    func viewerCoverage() async throws -> [StatisticsViewerCoverage] {
        guard !requiresRevalidation, role == .administrator, section == .library else { throw CancellationError() }
        let request = generation
        do {
            let rows = try await service.viewerCoverage()
            try check(request)
            return rows
        } catch {
            try check(request)
            handleCoverageAccess(error)
            throw error
        }
    }

    private func handleCoverageAccess(_ error: Error) {
        if (error as? APIError)?.isUnauthorized == true { handle(error) }
        if case StatisticsServiceError.accessDenied = error { handle(error) }
    }

    private func check(_ request: UUID) throws {
        try Task.checkCancellation()
        guard generation == request else { throw CancellationError() }
    }

    private func handle(_ error: Error) {
        if case StatisticsServiceError.accessDenied = error {
            role = .denied
            clearPersonalCoverage()
            clearAdministrativeData()
            observedHistory = nil
            archive = nil
            observedAvailable = nil
            personalTraffic = nil
            leaderboardCombined = nil
            personalPodiumRank = nil
            failure = .access
        } else if let api = error as? APIError, api.isUnauthorized {
            role = .denied
            clearPersonalCoverage()
            clearAdministrativeData()
            observedHistory = nil
            archive = nil
            observedAvailable = nil
            personalTraffic = nil
            leaderboardCombined = nil
            personalPodiumRank = nil
            failure = .access
        } else if case StatisticsServiceError.libraryAccessDenied = error {
            failure = .libraryAccess
        } else if case StatisticsServiceError.sourceUnavailable = error {
            failure = .unavailable
        } else if case StatisticsServiceError.invalidReport = error {
            failure = .invalid
        } else if case APIError.decodingError = error {
            failure = .invalid
        } else if error is DecodingError {
            failure = .invalid
        } else {
            failure = .connection
        }
    }

    private func clearAdministrativeData() {
        recentHistory = nil
        historyLoadedAt = nil
        loadedSelection = nil
        streams = nil
        liveMap = nil
        updatedAt = nil
        report = nil
        historyRows = []
        historyHasMore = false
        users = []
        downloadEvents = []
        downloadsScanned = 0
        downloadsTotal = 0
        nextSavedDownload = nil
        library = nil
        libraryHistory = nil
        activityDashboard = nil
        usersDashboard = nil
        trafficDashboard = nil
        dashboardWindow = nil
        dashboardNeedsUpdate = false
    }

    private func applyDownloads(_ page: StatisticsDownloadPage) {
        mergeDownloads(page.events)
        downloadsScanned += page.scannedCount
        downloadsTotal = page.scannedCount == 0 ? downloadsScanned : page.totalCount
    }

    private func applySavedDownloads(_ page: StatisticsSavedDownloads?) {
        nextSavedDownload = page?.next
        if let page { mergeDownloads(page.rows.map(\.event)) }
    }

    private func mergeDownloads(_ incoming: [StatisticsDownloadEvent]) {
        var merged = Dictionary(uniqueKeysWithValues: downloadEvents.map { ($0.id, $0) })
        for event in incoming {
            guard let existing = merged[event.id] else {
                merged[event.id] = event
                continue
            }
            merged[event.id] = StatisticsDownloadEvent(id: event.id, name: existing.name ?? event.name,
                shortOverview: existing.shortOverview ?? event.shortOverview, type: event.type,
                date: existing.date, userID: existing.userID ?? event.userID, itemID: existing.itemID ?? event.itemID,
                requestCount: existing.requestCount ?? event.requestCount, deliveredBytes: existing.deliveredBytes ?? event.deliveredBytes,
                client: existing.client ?? event.client, device: existing.device ?? event.device)
        }
        downloadEvents = merged.values.sorted {
            ($0.sortDate ?? .distantPast, $0.id) > ($1.sortDate ?? .distantPast, $1.id)
        }
    }
}
