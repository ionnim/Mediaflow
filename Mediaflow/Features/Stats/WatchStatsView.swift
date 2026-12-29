import SwiftUI

struct WatchStatsView: View {
    let statistics: StatisticsViewModel
    let isSessionCurrent: @MainActor () -> Bool
    let openSession: (StatisticsHistorySelection) -> Void
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies

    @State private var viewModel: WatchStatsViewModel?
    @State private var selectedItem: JellyfinItem?
    @State private var loadedProfile: ProfileRef?
    @State private var showRecap = false
    @State private var showAllRewatched = false

    private var profile: ProfileRef? {
        guard let server = appState.activeServer, let user = appState.activeUser else { return nil }
        return ProfileRef(serverID: server.id, userID: user.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) { content }
        .detailDestination(item: $selectedItem) { item in
            DetailRouterView(item: item)
        }
        .fullScreenCoverCompat(isPresented: $showRecap) {
            YearRecapView(source: statistics.yearRecapSource, isSessionCurrent: isSessionCurrent)
        }
        .task(id: profile) {
            guard let profile else { return }
            if loadedProfile != profile {
                viewModel = nil
                selectedItem = nil
                loadedProfile = profile
            }
            let vm: WatchStatsViewModel
            if let existing = viewModel {
                vm = existing
            } else {
                let source = dependencies.jellyfinClient, token = dependencies.jellyfinClient.accessToken
                let current = { [isSessionCurrent] in isSessionCurrent() && source.accessToken == token }
                let bound = JellyfinClient(httpClient: source.httpClient)
                bound.baseURL = source.baseURL
                bound.accessToken = token
                bound.routeGate = source.routeGate
                bound.baseURLSource = { source.baseURL }
                bound.sessionIsStillCurrent = current
                vm = WatchStatsViewModel(libraryService: JellyfinLibraryService(client: bound),
                    imageService: JellyfinImageService(endpoint: { _ in
                        guard current(), let base = bound.verifiedBaseURL else { return nil }
                        return (base, token)
                    }), userID: profile.userID)
                viewModel = vm
            }
            // A cancel mid-scan (tvOS keeps this view's @State alive across a tab switch but still
            // cancels and re-fires .task) leaves stats nil with no error, sticking the spinner
            // forever on return. Rerun on the same view model instead of the one-shot guard this
            // used to be (Audit 2026-09-25 DIAG-4).
            guard vm.stats == nil, vm.errorMessage == nil else { return }
            await vm.loadStats()
        }
    }

    @ViewBuilder
    private var content: some View {
        recapEntry
        StatisticsObservedHistoryView(model: statistics, personal: true, openSession: openSession)
        if loadedProfile == profile, let vm = viewModel, let stats = vm.stats {
            statsContent(vm: vm, stats: stats)
        } else if let message = viewModel?.errorMessage {
            errorState(message: message)
        } else {
            loadingState
        }
        StatisticsPersonalSourceNotice(traffic: statistics.personalTraffic, trafficFailed: statistics.personalTrafficFailed,
                                       statistics: statistics)
    }

    private var recapEntry: some View {
        Button { showRecap = true } label: {
            HStack(spacing: 16) {
                YearRecapProp(object: .popcorn)
                    .frame(width: 64, height: 64)
                    .rotationEffect(.degrees(8))
                Text("stats.recap.title")
                    .font(.title3.bold())
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward")
                    .font(.body.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .foregroundStyle(.primary)
            .background { YearRecapBackdrop(slide: .cover) }
            .clipShape(RoundedRectangle(cornerRadius: 22))
            .contentShape(RoundedRectangle(cornerRadius: 22))
        }
        #if os(tvOS)
        .buttonStyle(GhostTileButtonStyle(cornerRadius: 22))
        #else
        .buttonStyle(.plain)
        #endif
        .accessibilityIdentifier("statistics.recap.personal")
    }

    // MARK: - States

    private var loadingState: some View {
        VStack(spacing: 20) {
            ProgressView()
            if let count = viewModel?.progressCount, count > 0 {
                Text("stats.scanProgress \(count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .frame(maxWidth: .infinity, minHeight: 180)
    }

    private var emptyState: some View {
        StatisticsNotice(text: String(localized: "stats.empty"), symbol: "chart.bar.xaxis")
    }

    private func errorState(message: String) -> some View {
        VStack(spacing: 16) {
            StatisticsNotice(text: message, symbol: "exclamationmark.triangle")
            Button("stats.error.retry") { Task { await viewModel?.loadStats() } }
                .buttonStyle(.glass)
                .foregroundStyle(.primary)
        }
    }

    // MARK: - Content

    @ViewBuilder
    private func statsContent(vm: WatchStatsViewModel, stats: WatchStats) -> some View {
        if stats.isEmpty { emptyState }
        StatisticsPanel(title: String(localized: "stats.watchTime.estimated"), symbol: "clock", tint: .blue) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) { timeValues(stats) }
                VStack(alignment: .leading, spacing: 4) { timeValues(stats) }
            }
            Text("stats.watchTime.approxNote").font(.footnote).foregroundStyle(.secondary)
            if stats.scanCapped {
                Text("stats.scanCapped \(stats.scannedItemCount)").font(.caption).foregroundStyle(.secondary)
            }
            if stats.missingRuntimeItems > 0 {
                Text("stats.watchTime.missingRuntime \(stats.missingRuntimeItems)")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        let completion = (stats.completionRate * 100).formatted(.number.precision(.fractionLength(0)))
        StatisticsMetricGrid(metrics: [
            .init(title: String(localized: "stats.movies"), value: "\(stats.moviesWatched) / \(stats.totalMovies)", symbol: "film"),
            .init(title: String(localized: "stats.episodes"), value: "\(stats.episodesWatched) / \(stats.totalEpisodes)", symbol: "tv", tint: .blue),
            .init(title: String(localized: "stats.seriesStarted"), value: stats.seriesStarted.formatted(), symbol: "rectangle.stack", tint: .pink),
            .init(title: String(localized: "stats.completion"), value: "\(completion)%", symbol: "checkmark.seal", tint: .mint)
        ])
        StatisticsLibraryCoverageView(model: statistics, personalSource: vm)
        if !stats.topGenres.isEmpty {
            StatisticsPanel(title: String(localized: "stats.topGenres"), symbol: "tag") {
                StatisticsDistribution(values: stats.topGenres, tint: .violet)
            }
        }
        if !stats.mostRewatched.isEmpty {
            StatisticsPanel(title: String(localized: "stats.mostRewatched"), symbol: "repeat", tint: .pink) {
                let items = stats.mostRewatched
                StatisticsCatalogRows(items: showAllRewatched ? items : Array(items.prefix(StatisticsShowMore.previewCount)),
                                      imageService: vm.imageService) { selectedItem = $0 }
                if items.count > StatisticsShowMore.previewCount { StatisticsShowMore(expanded: $showAllRewatched) }
            }
        }
    }

    @ViewBuilder private func timeValues(_ stats: WatchStats) -> some View {
        Text("stats.watchTime.value \(stats.estimatedHours)")
            .font(.system(.title, design: .rounded, weight: .bold)).monospacedDigit()
        Text("stats.watchTime.days \(stats.estimatedDays.formatted(.number.precision(.fractionLength(1))))")
            .font(.subheadline).foregroundStyle(.secondary)
    }
}
