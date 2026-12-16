import SwiftUI

struct WatchStatsView: View {
    let statistics: StatisticsViewModel
    let isSessionCurrent: @MainActor () -> Bool
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var hSizeClass

    @State private var viewModel: WatchStatsViewModel?
    @State private var selectedItem: JellyfinItem?
    @State private var loadedProfile: ProfileRef?
    @State private var showRecap = false

    private var profile: ProfileRef? {
        guard let server = appState.activeServer, let user = appState.activeUser else { return nil }
        return ProfileRef(serverID: server.id, userID: user.id)
    }

    var body: some View {
        page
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
    private var page: some View {
        #if os(iOS)
        MobileSettingsForm(title: "settings.stats.title") {
            content
        }
        #elseif os(tvOS)
        TVSettingsPage(title: Text("settings.stats.title")) { content }
        #else
        ScrollView {
            VStack(alignment: .leading, spacing: 40) {
                Text("stats.title")
                    .font(.title2)
                    .fontWeight(.bold)
                    .frame(maxWidth: .infinity)
                content
            }
            .screenContentInset()
        }
        #endif
    }

    @ViewBuilder
    private var content: some View {
        #if os(iOS)
        Section { recapEntry.mobileSettingsRow() }
        Section { StatisticsObservedHistoryView(model: statistics, personal: true).mobileSettingsRow() }
        #else
        recapEntry
        StatisticsObservedHistoryView(model: statistics, personal: true)
        #endif
        if loadedProfile == profile, let vm = viewModel, let stats = vm.stats {
            statsContent(vm: vm, stats: stats)
        } else if let message = viewModel?.errorMessage {
            errorState(message: message)
            #if os(iOS)
                .mobileSettingsRow()
            #endif
        } else {
            loadingState
            #if os(iOS)
                .mobileSettingsRow()
            #endif
        }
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
        .frame(maxWidth: .infinity, minHeight: 400)
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "chart.bar.xaxis")
                .font(.system(size: 60))
                .foregroundStyle(.tertiary)
            Text("stats.empty")
                .font(.title3)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 400)
    }

    private func errorState(message: String) -> some View {
        VStack(spacing: 20) {
            Text(message)
                .font(.body)
                .foregroundStyle(.secondary)
            Button("stats.error.retry") {
                Task { await viewModel?.loadStats() }
            }
            .buttonStyle(SettingsTileButtonStyle())
        }
        .frame(maxWidth: .infinity, minHeight: 400)
    }

    // MARK: - Content

    @ViewBuilder
    private func statsContent(vm: WatchStatsViewModel, stats: WatchStats) -> some View {
        #if os(iOS)
        if stats.isEmpty { Section { emptyState.mobileSettingsRow() } }
        Section {
            watchTimeHeadline(stats).mobileSettingsRow()
            countGrid(stats).mobileSettingsRow()
        }
        Section { StatisticsPersonalCoverageView(model: vm).mobileSettingsRow() }
        if !stats.topGenres.isEmpty {
            Section { topGenres(stats).mobileSettingsRow() }
        }
        if !stats.mostRewatched.isEmpty {
            Section {
                itemRail(title: "stats.mostRewatched", items: stats.mostRewatched, vm: vm)
                    .mobileSettingsRow()
            }
        }
        if !stats.recentlyWatched.isEmpty {
            Section {
                itemRail(title: "stats.recentlyWatched", items: stats.recentlyWatched, vm: vm)
                    .mobileSettingsRow()
            }
        }
        Section { StatisticsPersonalSourceNotice(traffic: statistics.personalTraffic, trafficFailed: statistics.personalTrafficFailed,
                                                 statistics: statistics).mobileSettingsRow() }
        #else
        VStack(alignment: .leading, spacing: 48) {
            if stats.isEmpty { emptyState }
            watchTimeHeadline(stats)
            countGrid(stats)
            StatisticsPersonalCoverageView(model: vm)
            if !stats.topGenres.isEmpty { topGenres(stats) }
            if !stats.mostRewatched.isEmpty {
                itemRail(title: "stats.mostRewatched", items: stats.mostRewatched, vm: vm)
            }
            if !stats.recentlyWatched.isEmpty {
                itemRail(title: "stats.recentlyWatched", items: stats.recentlyWatched, vm: vm)
            }
            StatisticsPersonalSourceNotice(traffic: statistics.personalTraffic, trafficFailed: statistics.personalTrafficFailed,
                                           statistics: statistics)
        }
        #endif
    }

    private func watchTimeHeadline(_ stats: WatchStats) -> some View {
        VStack(spacing: 8) {
            Text("stats.watchTime.estimated").font(.subheadline).foregroundStyle(.secondary)
            Text("stats.watchTime.value \(stats.estimatedHours)")
                .font(.system(size: hSizeClass == .compact ? 30 : 48, weight: .bold, design: .rounded))
                .monospacedDigit()
            Text("stats.watchTime.days \(stats.estimatedDays.formatted(.number.precision(.fractionLength(1))))")
                .font(.title3)
                .foregroundStyle(.secondary)
            Text("stats.watchTime.approxNote")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
            if stats.scanCapped {
                Text("stats.scanCapped \(stats.scannedItemCount)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            if stats.missingRuntimeItems > 0 {
                Text("stats.watchTime.missingRuntime \(stats.missingRuntimeItems)")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func countGrid(_ stats: WatchStats) -> some View {
        let columns = Array(repeating: GridItem(.flexible()), count: hSizeClass == .compact ? 2 : 4)
        let completion = (stats.completionRate * 100).formatted(.number.precision(.fractionLength(0)))
        return LazyVGrid(columns: columns, spacing: 16) {
            StatTile(icon: "film", value: "\(stats.moviesWatched) / \(stats.totalMovies)", label: "stats.movies", tint: .violet)
            StatTile(icon: "tv", value: "\(stats.episodesWatched) / \(stats.totalEpisodes)", label: "stats.episodes", tint: .blue)
            StatTile(icon: "rectangle.stack", value: "\(stats.seriesStarted)", label: "stats.seriesStarted", tint: .pink)
            StatTile(icon: "checkmark.seal", value: "\(completion)%", label: "stats.completion", tint: .mint)
        }
    }

    private func topGenres(_ stats: WatchStats) -> some View {
        return VStack(alignment: .leading, spacing: 16) {
            Text("stats.topGenres")
                .font(.title3).fontWeight(.semibold)
            StatisticsDistribution(values: stats.topGenres, tint: .violet)
        }
    }

    private func itemRail(title: LocalizedStringKey, items: [JellyfinItem], vm: WatchStatsViewModel) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.title3).fontWeight(.semibold)
            VStack(spacing: 12) {
                ForEach(items) { item in
                    CollectionItemRow(
                        item: item,
                        imageURL: vm.imageService.posterURL(for: item, maxWidth: ImageWidth.thumbnail),
                        onSelect: { selectedItem = item }
                    )
                }
            }
        }
    }
}
