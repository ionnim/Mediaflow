import Foundation

enum StatisticsFailure: Equatable {
    case access, unavailable, invalid, connection, futurePeriod
    var message: String {
        switch self {
        case .access: String(localized: "stats.server.accessDenied", defaultValue: "Access was denied. Check this account's permissions on the selected server.")
        case .unavailable: String(localized: "stats.server.reportingMissing", defaultValue: "Playback Reporting is not available on this server. History starts when a server source begins collecting it.")
        case .invalid: String(localized: "stats.server.invalidSource", defaultValue: "The source returned an unsupported report. No totals were calculated.")
        case .connection: String(localized: "stats.server.connectionError", defaultValue: "Could not refresh statistics. Check the connection and try again.")
        case .futurePeriod: String(localized: "stats.observed.futurePeriod", defaultValue: "This period has not started yet. Select an earlier date.")
        }
    }
}

@Observable @MainActor
final class StatisticsViewModel {
    private(set) var role: StatisticsRole = .checking
    private(set) var streams: [StatisticsLiveStream]?
    private(set) var updatedAt: Date?
    private(set) var historyRows: [StatisticsHistoryRow] = []
    private(set) var historyHasMore = false
    private(set) var report: StatisticsPlaybackReport?
    private(set) var users: [JellyfinUser] = []
    private(set) var downloadEvents: [StatisticsDownloadEvent] = []
    private(set) var downloadsScanned = 0
    private(set) var downloadsTotal = 0
    private(set) var isLoading = false
    private(set) var failure: StatisticsFailure?
    private(set) var library: StatisticsLibrarySnapshot?

    var section: StatisticsSection = .live
    var range = StatisticsRange()
    var personalRange = StatisticsRange()
    var historySource: StatisticsHistorySource = .observed
    var historyFilters = StatisticsObservedHistoryFilters()
    var personalFilters = StatisticsObservedHistoryFilters()
    private(set) var observedAvailable: Bool?
    private var observedHistory: StatisticsObservedHistory?

    var displayedObservedHistory: StatisticsObservedHistoryPage? {
        guard let observedHistory else { return nil }
        let selection = observedHistory.request
        let personal = role == .viewer || (role == .administrator && section == .personal)
        if personal {
            guard selection.scope == .personal, selection.range == personalRange, selection.filters == personalFilters else { return nil }
        } else {
            guard role == .administrator, section == .history, historySource == .observed,
                  selection.scope == .admin, selection.range == range, selection.filters == historyFilters else { return nil }
        }
        return observedHistory.page
    }

    private let service: any JellyfinStatisticsProviding
    private var generation = UUID()

    init(service: any JellyfinStatisticsProviding) { self.service = service }

    func loadSelection() async {
        let request = UUID()
        generation = request
        let section = section, range = range, personalRange = personalRange
        let historySource = historySource, historyFilters = historyFilters, personalFilters = personalFilters
        isLoading = true
        failure = nil
        observedHistory = nil
        if [.history, .activity, .users].contains(section) {
            report = nil
            historyRows = []
            historyHasMore = false
        }
        defer { if generation == request { isLoading = false } }
        do {
            let viewer = try await service.viewer()
            try check(request)
            let freshRole: StatisticsRole = viewer.policy?.isAdministrator == true ? .administrator : .viewer
            if freshRole != .administrator { clearAdministrativeData() }
            role = freshRole
            if freshRole == .viewer || section == .personal {
                try await loadObservedHistory(scope: .personal, range: personalRange, filters: personalFilters, generation: request)
                return
            }
            switch section {
            case .live, .traffic:
                let result = try await service.liveStreams()
                try check(request)
                streams = result
                updatedAt = .now
            case .history:
                if historySource == .observed,
                   try await loadObservedHistory(scope: .admin, range: range, filters: historyFilters, generation: request) {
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
            case .activity, .users:
                let result = try await service.playbackReport(range: range)
                try check(request)
                report = result
                if section == .users {
                    let names = try await service.users()
                    try check(request)
                    users = names
                }
            case .downloads:
                downloadEvents = []
                downloadsScanned = 0
                downloadsTotal = 0
                let names = try await service.users()
                let page = try await service.downloads(startIndex: 0)
                try check(request)
                users = names
                applyDownloads(page)
            case .library:
                library = nil
                let result = try await service.librarySnapshot()
                try check(request)
                library = result
            case .personal: break
            }
        } catch is CancellationError {
            // A later selection/context owns state. A return to this page starts another load.
        } catch {
            guard generation == request, !Task.isCancelled else { return }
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
            window: StatisticsObservedHistoryWindow(range: range, asOf: asOf))
        if let from = selection.window.from, from >= selection.window.to {
            failure = .futurePeriod
            return true
        }
        let page = try await service.observedHistory(selection, cursor: nil)
        try check(generation)
        observedHistory = .init(request: selection, page: page)
        return true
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
        guard !isLoading, downloadsScanned < downloadsTotal else { return }
        let request = generation
        isLoading = true
        failure = nil
        defer { if generation == request { isLoading = false } }
        do {
            let page = try await service.downloads(startIndex: downloadsScanned)
            try check(request)
            applyDownloads(page)
        } catch is CancellationError { } catch {
            guard generation == request, !Task.isCancelled else { return }
            handle(error)
        }
    }

    func invalidate() {
        generation = UUID()
        role = .checking
        clearAdministrativeData()
        observedHistory = nil
        observedAvailable = nil
        failure = nil
        isLoading = false
    }

    func userName(_ id: String) -> String {
        users.first { JellyfinStatisticsService.sameID($0.id, id) }?.name
            ?? String(localized: "stats.user.unknown", defaultValue: "Unknown user")
    }

    private func check(_ request: UUID) throws {
        try Task.checkCancellation()
        guard generation == request else { throw CancellationError() }
    }

    private func handle(_ error: Error) {
        if case StatisticsServiceError.accessDenied = error {
            role = .denied
            clearAdministrativeData()
            observedHistory = nil
            observedAvailable = nil
            failure = .access
        } else if let api = error as? APIError, api.isUnauthorized {
            role = .denied
            clearAdministrativeData()
            observedHistory = nil
            observedAvailable = nil
            failure = .access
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
        streams = nil
        updatedAt = nil
        report = nil
        historyRows = []
        historyHasMore = false
        users = []
        downloadEvents = []
        downloadsScanned = 0
        downloadsTotal = 0
        library = nil
    }

    private func applyDownloads(_ page: StatisticsDownloadPage) {
        let known = Set(downloadEvents.map(\.id))
        downloadEvents.append(contentsOf: page.events.filter { !known.contains($0.id) })
        downloadsScanned += page.scannedCount
        downloadsTotal = page.scannedCount == 0 ? downloadsScanned : page.totalCount
    }
}
