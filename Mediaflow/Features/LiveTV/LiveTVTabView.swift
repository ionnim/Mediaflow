import SwiftUI

enum LiveTVSection: CaseIterable, Hashable {
    case personal
    #if !os(macOS)
    case channels
    #endif
    case guide, overview, recordings

    var title: LocalizedStringKey {
        switch self {
        case .personal: "livetv.segment.personal"
        #if !os(macOS)
        case .channels: "livetv.segment.channels"
        #endif
        case .guide: "livetv.segment.guide"
        case .overview: "livetv.segment.overview"
        case .recordings: "livetv.segment.recordings"
        }
    }
}

struct LiveTVTabView: View {
    /// Whether this tab is the selected one. See TabRootView's call site.
    let isTabSelected: Bool
    /// Participants with Live TV, active first (upstream #85).
    let capableServerIDs: [String]
    #if !os(macOS)
    @State private var allChannelsModel: ChannelListViewModel?
    #endif
    #if os(iOS)
    @State private var isEditingGuideSearch = false
    #elseif os(tvOS)
    @Environment(\.focusShellTab) private var focusShellTab
    @Environment(\.shellPageFocusRequest) private var pageFocusRequest
    @FocusState private var sectionPickerFocused: Bool
    #endif

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    @Environment(\.scenePhase) private var scenePhase
    // Late-bound once the active user is known, then stable across re-renders (matches MusicHomeView);
    // an inline expression would hand State a fresh throwaway vm each render.
    @State private var guideModel: GuideViewModel?
    @State private var channelListModel: ChannelListViewModel?
    @State private var timers: LiveTimerStore?
    @State private var recordingsModel: RecordingsViewModel?
    @State private var programsModel: LiveProgramsViewModel?
    @State private var library: LibraryChannelStore?
    @State private var checkedLibraryGuide = false
    @State private var libraryReloadRevision = 0
    @State private var libraryLaunch: LibraryLaunch?
    @State private var isLibraryPlayerPresented = false
    @State private var liveContext: LivePlaybackContext?
    @State private var isPlayerPresented = false
    @State private var section: LiveTVSection = .personal
    /// Bumped when the player closes. The guide grid uses it to pull focus back off the segment
    /// picker and onto the channel that was being watched.
    @State private var guideFocusRequest = 0
    /// Names the content area as this tab's default focus target. Measured on the device: when the
    /// live player closes, focus is restored from the SwiftUI side onto the segment picker, and a
    /// UIKit-side UIFocusSystem.requestFocusUpdate into the grid is denied from there. So the
    /// preference has to be declared where the restore actually looks.
    /// Takes the segment picker and the filter chips out of the focus engine while the player covers
    /// the screen and for a moment after it closes.
    ///
    /// Measured on the device: on tvOS 26 SwiftUI owns focus. After the player is dismissed it puts
    /// focus on the segment picker, and a UIKit UIFocusSystem.requestFocusUpdate into the grid is
    /// refused for as long as it holds it, with the target cell present and focusable, no ancestor
    /// out of the focus engine, and every controller reporting restoresFocusAfterTransition. Focus
    /// cannot be taken here, only given, so the chrome stops offering itself for that moment and the
    /// grid is what is left. Its remembered index path then does the rest.
    @State private var chromeFocusSuppressed = false
    @State private var chromeFocusRelease: Task<Void, Never>?
    /// Last requestContentReload this view answered (same latch as TabRootView's).
    @State private var lastHandledContentReload = 0
    /// The server the models below were built for (upstream #85).
    @State private var builtForServerID: String?
    @State private var builtForKey: String?
    @State private var rememberedServerID: String?
    /// The profile `rememberedServerID` was read for; nothing is built before it matches, so a stored
    /// secondary is not preceded by a throwaway build against the active server.
    @State private var rememberedLoadedFor: ProfileKey?
    /// The signed-in user on a secondary source, for its rights (nil on the active one).
    @State private var sessionUser: JellyfinUser?
    @State private var isServerPickerPresented = false

    private struct LibraryLaunch {
        let item: JellyfinItem
        let playback: LibraryChannelPlaybackContext
        let userID: String
        let service: any JellyfinPlaybackServiceProtocol
    }

    private var isWatching: Bool { isPlayerPresented || isLibraryPlayerPresented }

    /// Hand the chrome back as soon as the grid has focus, so the picker is only ever disabled for
    /// the handful of frames the restore needs.
    private func releaseChromeFocus() {
        guard chromeFocusSuppressed else { return }
        chromeFocusRelease?.cancel()
        chromeFocusSuppressed = false
    }

    private var tint: Color {
        dependencies.appearancePreferences.effectiveTint
    }

    private var sources: [LiveTVSource] {
        dependencies.activeUserID.map { dependencies.liveTVSources(activeUserID: $0) } ?? []
    }

    private var chosenServerID: String? {
        LiveTVServerChoice.resolve(
            capable: capableServerIDs, available: sources.map(\.serverID), remembered: rememberedServerID,
            pinned: isPlayerPresented ? builtForServerID : nil)
    }

    /// Before the first probe lands this is the active server, exactly as before upstream #85.
    private var source: LiveTVSource? {
        let all = sources
        return all.first { $0.serverID == chosenServerID } ?? all.first { $0.isActive }
    }

    private var modelKey: String? {
        guard let source, let profile = appState.profileKey,
              library?.profile == profile, rememberedLoadedFor == profile else { return nil }
        return "\(source.serverID)|\(source.userID)|\(chosenServerID != nil)"
    }

    private var libraryRefreshKey: String? {
        guard isTabSelected, scenePhase == .active, let library, library.profile == appState.profileKey else { return nil }
        return "\(library.profile.storageScope)|\(libraryReloadRevision)|\(appState.requestContentReload)"
    }

    private var policy: LiveTVPolicy {
        LiveTVPolicy(isActiveSource: source?.isActive ?? true, activeUser: appState.activeUser, sessionUser: sessionUser)
    }

    var body: some View {
        VStack(spacing: 0) {
            #if os(iOS)
            if appState.profileKey != nil {
                mobileHeader
            }
            #elseif os(tvOS)
            // The guide has a fixed time axis. All other pages carry the picker in
            // their own scroll instead of leaving a second title over the channels.
            if section == .guide { scrollingHeader }
            #else
            if appState.profileKey != nil {
                headerRow
                    .padding(.top, 20)
            }
            #endif
            if section == .personal, let library {
                PersonalChannelsView(store: library, tint: tint, onWatch: watch,
                                     onRetry: retryLibraryGuide, sectionHeader: { scrollingHeader })
            } else if section != .personal {
                scheduleContent
            } else {
                #if os(iOS)
                if appState.profileKey != nil {
                    mobilePlaceholder()
                }
                #elseif os(tvOS)
                if appState.profileKey != nil { televisionPlaceholder() }
                #endif
            }
        }
        #if os(tvOS)
        .defaultFocus($sectionPickerFocused, true)
        .onChange(of: pageFocusRequest) {
            guard isTabSelected, !chromeFocusSuppressed else { return }
            sectionPickerFocused = true
        }
        #endif
        #if os(iOS)
        .onChange(of: isTabSelected) { _, selected in
            if !selected { isEditingGuideSearch = false }
        }
        #elseif os(macOS)
        .onChange(of: chosenServerID) { _, id in
            if id == nil, section == .recordings { section = .overview }
        }
        #endif
        .menuPresentation(isPresented: $isServerPickerPresented) {
            CatalogPickerSheet(
                title: String(localized: "multiServer.picker.header.label"),
                options: LiveTVSwitcher.options(capable: capableServerIDs, sources: sources),
                selectedID: chosenServerID,
                onSelect: { serverID in
                    dependencies.rememberLiveTVServer(serverID)
                    rememberedServerID = serverID
                    isServerPickerPresented = false
                },
                onCancel: { isServerPickerPresented = false })
        }
        .task(id: appState.profileKey) {
            guard let profile = appState.profileKey else {
                library = nil
                return
            }
            if library?.profile != profile {
                checkedLibraryGuide = false
                library = LibraryChannelStore(profile: profile, scheduleCache: .shared)
            }
            rememberedServerID = dependencies.rememberedLiveTVServerID()
            rememberedLoadedFor = profile
        }
        .task(id: libraryRefreshKey) {
            guard let library, libraryRefreshKey != nil else { return }
            await library.restoreSavedSchedule()
            while !Task.isCancelled, appState.profileKey == library.profile {
                await library.reload(using: dependencies.jellyfinLibraryService)
                do { try await Task.sleep(for: .seconds(library.waitingForETV ? 10 : 30 * 60)) }
                catch { return }
            }
        }
        .task(id: [library?.hasLoadedCatalog == true && isTabSelected
                   && capableServerIDs.contains(appState.profileKey?.serverID ?? ""), checkedLibraryGuide]) {
            guard let library, library.hasLoadedCatalog, isTabSelected, !checkedLibraryGuide,
                  capableServerIDs.contains(library.profile.serverID) else { return }
            await importLibraryGuide(library)
        }
        .onReceive(NotificationCenter.default.publisher(for: .homeFavoritesDidChange)) { _ in
            libraryReloadRevision += 1
        }
        .task(id: modelKey) {
            guard let key = modelKey, key != builtForKey, let source, let library else { return }
            let hasExternalChannels = chosenServerID != nil
            builtForKey = key
            builtForServerID = source.serverID
            let store = LiveTimerStore(service: source.liveTvService, userID: source.userID, library: library)
            timers = store
            guideModel = GuideViewModel(service: source.liveTvService, userID: source.userID, timers: store,
                                        library: library, hasExternalChannels: hasExternalChannels)
            channelListModel = ChannelListViewModel(
                service: source.liveTvService, userID: source.userID, timers: store,
                library: library, hasExternalChannels: hasExternalChannels)
            #if !os(macOS)
            allChannelsModel = ChannelListViewModel(
                service: source.liveTvService, userID: source.userID, timers: store,
                library: library, hasExternalChannels: hasExternalChannels, initialFilter: .any)
            #endif
            if hasExternalChannels {
                recordingsModel = RecordingsViewModel(
                    liveTvService: source.liveTvService, itemService: source.itemService, userID: source.userID)
                programsModel = LiveProgramsViewModel(service: source.liveTvService, userID: source.userID)
            } else {
                recordingsModel = nil
                programsModel = nil
            }
            sessionUser = nil
            if !source.isActive {
                let client = dependencies.sessionRegistry.session(forServerID: source.serverID).client
                let user = try? await JellyfinAuthService(client: client).getCurrentUser()
                if !Task.isCancelled, builtForKey == key { sessionUser = user }
            }
        }
        // The server is back within a running session (upstream #122): a guide whose load failed while it
        // was away retries, and the Overview rows are asked again.
        .task(id: appState.requestContentReload) {
            let signal = appState.requestContentReload
            guard signal > 0, signal != lastHandledContentReload else { return }
            lastHandledContentReload = signal
            await guideModel?.recover()
            await channelListModel?.recover()
            await programsModel?.refresh()
            #if !os(macOS)
            if section == .channels { await allChannelsModel?.recover() }
            #endif
        }
        .onChange(of: isWatching) { wasPresented, isPresented in
            chromeFocusRelease?.cancel()
            if isPresented {
                chromeFocusSuppressed = true
                return
            }
            // Closing the player, not opening it. SwiftUI restores focus to the segment picker at
            // that point, which is not where the user left it.
            guard wasPresented, section == .guide else {
                chromeFocusSuppressed = false
                return
            }
            guideFocusRequest += 1
            // Normally released the moment the grid reports focus. This is only the backstop for the
            // case where it never does, so the chrome cannot stay disabled.
            chromeFocusRelease = Task {
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled else { return }
                chromeFocusSuppressed = false
            }
        }
        .onChange(of: section) { _, newValue in
            #if os(iOS)
            if newValue != .guide { isEditingGuideSearch = false }
            #endif
            // Recordings can cancel timers/rules the overlay doesn't know; resync on the way back so
            // dots/actions match the server. Übersicht shares the model (and is the default landing), so resync it too.
            // The Overview rows carry snapshots of their own, often for channels the guide never loaded.
            guard newValue == .guide || newValue == .overview, chosenServerID != nil,
                  let guideModel, let timers else { return }
            let overviewPrograms = programsModel?.rows.values.flatMap { $0 } ?? []
            Task { await timers.syncWithServer(knownPrograms: guideModel.allLoadedServerPrograms + overviewPrograms) }
        }
        .overlay {
            // Guard userID at the call site (mirrors MovieDetailView) so the live player never launches blank.
            if let source, chosenServerID != nil {
                LivePlayerLauncher(
                    isPresented: $isPlayerPresented,
                    context: isPlayerPresented ? liveContext : nil,
                    playbackService: source.playbackService,
                    liveTvService: source.liveTvService,
                    userID: source.userID,
                    serverName: source.serverName,
                    preferences: dependencies.playbackPreferences,
                    directStreamMemory: dependencies.liveDirectStreamMemory,
                    canTranscodeAudio: policy.canTranscodeAudio
                )
                .allowsHitTesting(false)
            }
        }
        .overlay {
            if let libraryLaunch {
                PlayerLauncher(isPresented: $isLibraryPlayerPresented, item: libraryLaunch.item,
                               startFromBeginning: true, playbackService: libraryLaunch.service,
                               userID: libraryLaunch.userID, preferences: dependencies.playbackPreferences,
                               libraryPlayback: libraryLaunch.playback)
                    .allowsHitTesting(false)
            }
        }
    }

    private func retryLibraryGuide() {
        checkedLibraryGuide = false
        libraryReloadRevision += 1
    }

    private func importLibraryGuide(_ library: LibraryChannelStore) async {
        do {
            try await OwnerChannelImport.load(store: library, service: dependencies.jellyfinLiveTvService)
            guard !Task.isCancelled else { return }
            await OwnerChannelImport.preserveLogos(store: library, images: dependencies.jellyfinImageService)
            guard !Task.isCancelled else { return }
            checkedLibraryGuide = true
        } catch {
            // External logos and channels are optional. The library lineup is already playable.
        }
    }

    private func watch(_ channel: LibraryChannel) {
        guard let library, appState.profileKey == library.profile,
              let current = library.channel(forGuideID: channel.guideID) else { return }
        let schedule = library.schedule(for: current)
        guard let item = schedule.programs(at: .now, count: 1).first?.item else { return }
        let logoURL = PersonalChannelLogo.imageURL(for: current, using: dependencies.jellyfinImageService,
                                                   serverID: library.profile.serverID, forWatermark: true)
        let playback = LibraryChannelPlaybackContext(channel: current, schedule: schedule, logoURL: logoURL,
                                                      store: schedule.isShared ? library : nil)
        libraryLaunch = LibraryLaunch(item: item, playback: playback, userID: library.profile.userID,
                                      service: dependencies.boundPlaybackService())
        isLibraryPlayerPresented = true
    }

    private func watch(_ context: LivePlaybackContext) {
        if context.channel.isLibraryChannel {
            if let channel = library?.channel(forGuideID: context.channel.id) { watch(channel) }
            return
        }
        liveContext = context
        isPlayerPresented = true
    }

    @ViewBuilder private var scrollingHeader: some View {
        #if os(tvOS)
        if appState.profileKey != nil {
            headerRow.padding(.top, 20)
        }
        #else
        EmptyView()
        #endif
    }

    private var scheduleContent: some View {
        ZStack {
            Group {
                #if os(iOS)
                // Compact gets the channel list: a 2D grid behind a channel column does not fit
                // a phone, and shrinking it further does not fix that.
                if hSizeClass == .compact, let channelListModel {
                    ChannelListView(model: channelListModel, tint: tint,
                                    onWatchLive: watch,
                                    isActive: section == .guide)
                } else if let guideModel {
                    GuideView(
                        model: guideModel,
                        tint: tint,
                        onWatchLive: watch,
                        isActive: section == .guide,
                        focusRequest: guideFocusRequest,
                        chromeFocusSuppressed: chromeFocusSuppressed,
                        onGridFocused: releaseChromeFocus
                    )
                } else {
                    mobilePlaceholder()
                }
                #elseif os(macOS)
                // Same list the phone gets, for the same kind of reason: the guide canvas is a
                // UICollectionView, so there is no grid to draw here.
                if let channelListModel {
                    ChannelListView(model: channelListModel, tint: tint,
                                    onWatchLive: watch,
                                    isActive: section == .guide)
                } else {
                    ProgressView()
                }
                #else
                if let guideModel {
                    GuideView(
                        model: guideModel,
                        tint: tint,
                        onWatchLive: watch,
                        isActive: isTabSelected && section == .guide,
                        focusRequest: guideFocusRequest,
                        chromeFocusSuppressed: chromeFocusSuppressed,
                        onGridFocused: releaseChromeFocus
                    )
                } else {
                    ProgressView()
                }
                #endif
            }
            #if os(iOS)
            .mobileLoadingTransition(channelListModel == nil && guideModel == nil)
            #endif
            // Keep the UIKit grid alive across the toggle (scroll + focus state survive); just hide it.
            .opacity(section == .guide ? 1 : 0)
            .allowsHitTesting(section == .guide)
            #if os(tvOS)
            .disabled(section != .guide)
            #endif
            .accessibilityHidden(section != .guide)

            #if !os(macOS)
            if section == .channels {
                if let allChannelsModel {
                    LiveTVChannelsGrid(model: allChannelsModel, onWatchLive: watch, sectionHeader: { scrollingHeader })
                } else {
                    #if os(iOS)
                    mobilePlaceholder()
                    #else
                    televisionPlaceholder()
                    #endif
                }
            }
            #endif

            if section == .overview, let library, let guideModel, let timers {
                LiveProgramsView(
                    model: programsModel,
                    timers: timers,
                    guideChannels: guideModel.channels,
                    library: library,
                    isPlayerPresented: isWatching,
                    isTabSelected: isTabSelected,
                    onWatchLive: watch,
                    onRetryLibrary: retryLibraryGuide,
                    sectionHeader: { scrollingHeader })
                #if os(tvOS)
                .task { await guideModel.load() }
                #endif
            }
            #if os(iOS)
            if section == .overview, guideModel == nil { mobilePlaceholder() }
            #elseif os(tvOS)
            if section == .overview, guideModel == nil { televisionPlaceholder() }
            #endif

            if section == .recordings, let recordingsModel {
                RecordingsView(model: recordingsModel, sectionHeader: { scrollingHeader })
                    .environment(\.serverSession, builtForServerID.flatMap {
                        dependencies.sessionRegistry.session(forServerID: $0)
                    })
            }
            #if os(iOS)
            if section == .recordings, recordingsModel == nil {
                mobilePlaceholder(recordingsUnavailable: chosenServerID == nil)
            }
            #elseif os(tvOS)
            if section == .recordings, recordingsModel == nil {
                televisionPlaceholder(recordingsUnavailable: chosenServerID == nil)
            }
            #endif
        }
        // Every view below holds its model in @State, so a new server or user needs new views,
        // not just new models; the guide's scroll and focus belong to other channels too.
        .id(builtForKey)
        .environment(\.liveTVPolicy, policy)
    }

    #if os(iOS)
    private var mobileHeader: some View {
        let serverName = section != .personal && LiveTVSwitcher.isVisible(capable: capableServerIDs)
            ? source?.serverName : nil
        return VStack(alignment: .leading, spacing: 0) {
            MobileLiveTVHeader(section: $section, serverName: serverName,
                               onSelectServer: { isServerPickerPresented = true }) {
                if section == .guide { mobileGuideFilters }
            }
            if section == .guide, let searchText = mobileGuideSearchText {
                MobileGlassSearchField(text: searchText, isEditing: $isEditingGuideSearch,
                                       placeholder: String(localized: "livetv.guide.search.placeholder"),
                                       accessibilityID: "liveTV.guide.search")
                    .padding(.vertical, 6)
            }
        }
        .padding(.horizontal, LayoutMetrics.current(hSizeClass).gridInset)
        .disabled(isWatching)
    }

    @ViewBuilder
    private var mobileGuideFilters: some View {
        if hSizeClass == .compact, let model = channelListModel {
            mobileGuideFilters(genres: model.genres, channelIDs: model.genreChannelIDs,
                               filter: model.filter, apply: model.apply(filter:))
        } else if let model = guideModel {
            mobileGuideFilters(genres: model.genres, channelIDs: model.genreChannelIDs,
                               filter: model.filter, apply: model.apply(filter:))
        }
    }

    private func mobileGuideFilters(genres: GuideGenreController, channelIDs: Set<String>, filter: GuideFilter,
                                    apply: @escaping (GuideFilter) async -> Void) -> some View {
        Group {
            MobileGuideGenreMenu(genres: genres, channelIDs: channelIDs,
                                 isActive: isTabSelected && scenePhase == .active)
            Button {
                var next = filter
                next.favoritesOnly.toggle()
                Task { await apply(next) }
            } label: {
                Image(systemName: filter.favoritesOnly ? "star.fill" : "star")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(filter.favoritesOnly ? Color.yellow : Color.primary)
                    .frame(width: 44, height: 44)
                    .glassEffect(.regular.interactive(), in: .circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("livetv.guide.filter.favorites"))
            .accessibilityAddTraits(filter.favoritesOnly ? .isSelected : [])
            .accessibilityIdentifier("liveTV.guide.favorites")
        }
    }

    private var mobileGuideSearchText: Binding<String>? {
        if hSizeClass == .compact, let channelListModel {
            return Binding(get: { channelListModel.searchText }, set: { channelListModel.apply(searchText: $0) })
        }
        if let guideModel {
            return Binding(get: { guideModel.searchText }, set: { guideModel.apply(searchText: $0) })
        }
        return nil
    }

    private func mobilePlaceholder(recordingsUnavailable: Bool = false) -> some View {
        ScrollView {
            VStack(spacing: 12) {
                if recordingsUnavailable {
                    ContentUnavailableView("livetv.recordings.unavailable", systemImage: "record.circle")
                } else {
                    MobileLoadingRows()
                }
            }
            .padding(.horizontal, LayoutMetrics.current(hSizeClass).gridInset)
        }
        .scrollEdgeEffectHidden(true, for: .top)
    }
    #elseif os(tvOS)
    private func televisionPlaceholder(recordingsUnavailable: Bool = false) -> some View {
        VStack(spacing: 0) {
            scrollingHeader
            if recordingsUnavailable {
                ContentUnavailableView("livetv.recordings.unavailable", systemImage: "record.circle")
            } else {
                MobileLoadingGrid(style: .landscape, spacing: LayoutMetrics.tv.itemSpacing, rows: 2)
                    .padding(.horizontal, LayoutMetrics.tv.rowInset)
                    .padding(.top, 24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var headerRow: some View {
        let metrics = LayoutMetrics.current(hSizeClass)
        return HStack(spacing: 24) {
            Menu {
                ForEach(LiveTVSection.allCases, id: \.self) { option in
                    Button {
                        section = option
                    } label: {
                        if option == section {
                            Label(option.title, systemImage: "checkmark")
                        } else {
                            Text(option.title)
                        }
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    Text(section.title).font(.largeTitle.bold())
                    Image(systemName: "chevron.down")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .menuOrder(.fixed)
            .menuStyle(.button)
            .libraryToolbarButtonStyle(showsFocusOutline: false)
            .disabled(chromeFocusSuppressed)
            .focused($sectionPickerFocused)
            .accessibilityIdentifier("liveTV.sectionPicker")

            Spacer(minLength: 0)
            if section != .personal, LiveTVSwitcher.isVisible(capable: capableServerIDs), let source {
                ServerChip(name: source.serverName, tint: tint, isFocusable: !chromeFocusSuppressed) {
                    guard !isWatching else { return }
                    isServerPickerPresented = true
                }
            }
        }
        .padding(.leading, metrics.rowLeading(shellPaysLeading: shellPaysLeading))
        .padding(.trailing, metrics.rowInset)
        .focusSection()
        .onFocusMoveUp(focusShellTab)
    }

    #else
    /// Native segmented control, matching the Catalog tab's bar for consistency. It replaced custom
    /// pills that existed because a segmented control was suspected of fighting the EPG's custom focus
    /// handling; if focus between this picker and the UIKit grid misbehaves, revert this commit
    /// (pill implementation lives in its parent) instead of patching around it.
    private var sectionPicker: some View {
        Picker("", selection: $section) {
            Text(LiveTVSection.personal.title).tag(LiveTVSection.personal)
            Text(LiveTVSection.overview.title).tag(LiveTVSection.overview)
            Text(LiveTVSection.guide.title).tag(LiveTVSection.guide)
            if chosenServerID != nil {
                Text(LiveTVSection.recordings.title).tag(LiveTVSection.recordings)
            }
        }
        .pickerStyle(.segmented)
        // Disabled, not .focusable(false): the latter makes SwiftUI treat the segmented control as a
        // single focus item and its own left/right segment selection dies with it, at any value.
        // Only while the player covers the screen and for a moment after it closes, see
        // chromeFocusSuppressed.
        .disabled(chromeFocusSuppressed)
        .accessibilityIdentifier("liveTV.sectionPicker")
    }

    private var headerRow: some View {
        HStack(spacing: hSizeClass == .compact ? 12 : 24) {
            sectionPicker
            if section != .personal, LiveTVSwitcher.isVisible(capable: capableServerIDs), let source {
                ServerChip(name: source.serverName, tint: tint,
                               isFocusable: !chromeFocusSuppressed) {
                    guard !isWatching else { return }
                    isServerPickerPresented = true
                }
            }
        }
        // tvOS/iPad keep the wide inset; compact uses a phone-scale margin so the control fits ~393pt.
        .padding(.horizontal, hSizeClass == .compact ? 16 : 80)
    }
    #endif
}

#if os(iOS)
private struct MobileLiveTVHeader<Accessory: View>: View {
    @Binding var section: LiveTVSection
    let serverName: String?
    let onSelectServer: () -> Void
    @ViewBuilder let accessory: Accessory

    var body: some View {
        HStack(spacing: 8) {
            sectionPicker
            Spacer(minLength: 0)
            accessory
            if let serverName {
                Button(action: onSelectServer) {
                    Image(systemName: "server.rack")
                        .modifier(LibraryGlassPill())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("multiServer.picker.header.label"))
                .accessibilityValue(Text(verbatim: serverName))
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private var sectionPicker: some View {
        Menu {
            ForEach(LiveTVSection.allCases, id: \.self) { option in
                Button {
                    section = option
                } label: {
                    if option == section {
                        Label(option.title, systemImage: "checkmark")
                    } else {
                        Text(option.title)
                    }
                }
            }
        } label: {
            MobileLibraryPickerLabel(title: Text(section.title))
        }
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        .accessibilityIdentifier("liveTV.sectionPicker")
    }
}

extension View {
    func mobileLiveTVChannelBackground(focusedTint: Color? = nil) -> some View {
        background(focusedTint ?? Color.primary.opacity(0.08), in: .rect(cornerRadius: 16))
    }
}
#endif

#if !os(macOS)
private struct LiveTVChannelsGrid<Header: View>: View {
    let model: ChannelListViewModel
    let onWatchLive: (LivePlaybackContext) -> Void
    @ViewBuilder let sectionHeader: () -> Header

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dependencies) private var dependencies

    #if os(iOS)
    private var usesTabletGrid: Bool { UIDevice.current.userInterfaceIdiom == .pad && sizeClass == .regular }
    #endif

    var body: some View {
        ScrollView {
            sectionHeader()
            VStack(alignment: .leading, spacing: 14) {
                if model.stoppedPartway {
                    // This grid can already contain thousands of tiles. Keep Retry within reach
                    // and resume at the failed page without replacing the channels on screen.
                    Button {
                        Task { await model.recover() }
                    } label: {
                        Label("livetv.channels.loadRemaining", systemImage: "arrow.clockwise")
                            .foregroundStyle(.primary)
                    }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("liveTV.channels.loadRemaining")
                }
                if !model.channels.isEmpty {
                    LazyVGrid(columns: columns, spacing: rowSpacing) {
                        ForEach(model.channels) { channelTile($0) }
                    }
                    .focusSectionCompat()
                }
                if model.channels.isEmpty, let error = model.loadError {
                    ContentUnavailableView {
                        Label("livetv.loadFailed.title", systemImage: "tv.slash")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("home.retry") { Task { await model.recover() } }
                    }
                } else if model.channels.isEmpty {
                    if model.isLoading || !model.channelsComplete {
                        MobileLoadingGrid(style: .square, columns: columns, rowSpacing: rowSpacing,
                                          reservesCaptionSpace: true)
                    } else {
                        ContentUnavailableView("livetv.channels.empty", systemImage: "tv.slash")
                    }
                }
            }
            .padding(.horizontal, horizontalInset)
            #if os(iOS)
            .padding(.vertical, 12)
            #else
            .padding(.vertical, 24)
            #endif
        }
        #if os(iOS)
        .scrollEdgeEffectHidden(true, for: .top)
        #endif
        .drivesShellBar()
        .task {
            if model.loadError != nil {
                await model.recover()
            } else if !model.channelsComplete {
                await model.refresh()
            }
        }
        #if os(iOS)
        .refreshable {
            await model.refresh()
        }
        #endif
    }

    private var columns: [GridItem] {
        #if os(iOS)
        Array(repeating: GridItem(.flexible(minimum: 0), spacing: 10, alignment: .top),
              count: usesTabletGrid ? 8 : 3)
        #else
        Array(repeating: GridItem(.flexible(minimum: 0), spacing: 28, alignment: .top), count: 8)
        #endif
    }

    private var rowSpacing: CGFloat {
        #if os(iOS)
        20
        #else
        34
        #endif
    }

    private var horizontalInset: CGFloat {
        #if os(iOS)
        LayoutMetrics.current(sizeClass).gridInset
        #else
        80
        #endif
    }

    private var captionFont: Font {
        #if os(iOS)
        usesTabletGrid ? .caption : .subheadline
        #else
        .caption
        #endif
    }

    private func channelTile(_ channel: JellyfinChannel) -> some View {
        let isFavorite = model.timers.isFavorite(channel.id)
        let libraryChannel = model.libraryChannel(for: channel.id)
        let action = {
            let program = libraryChannel == nil ? model.currentProgram(for: channel) : nil
            onWatchLive(LivePlaybackContext(channel: channel, program: program, zapFilter: .any))
        }
        return channelControl(action: action) { isFocused in
            channelLabel(channel, libraryChannel: libraryChannel, isFavorite: isFavorite, isFocused: isFocused)
        }
        .foregroundStyle(.primary)
        .accessibilityIdentifier("liveTV.channels.\(channel.id)")
        .contextMenu {
            Button {
                model.timers.toggleFavorite(channelID: channel.id)
            } label: {
                Label(isFavorite ? "livetv.unfavorite" : "livetv.favorite",
                      systemImage: isFavorite ? "star.slash" : "star")
            }
        }
    }

    private func channelControl<Label: View>(action: @escaping () -> Void,
                                             @ViewBuilder label: @escaping (Bool) -> Label) -> some View {
        #if os(iOS)
        Button(action: action) { label(false) }.buttonStyle(.plain)
        #else
        FocusableCard(opensMenuOnHold: true, action: action, exposesButtonSemantics: true, content: label)
        #endif
    }

    private func channelLabel(_ channel: JellyfinChannel, libraryChannel: LibraryChannel?,
                              isFavorite: Bool, isFocused: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        return VStack(alignment: .leading, spacing: 7) {
            shape.fill(Color.primary.opacity(isFocused ? 0.18 : 0.1))
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    GeometryReader { tile in
                        let logoSize = CGSize(width: tile.size.width * 0.68, height: tile.size.height * 0.72)
                        channelLogo(channel, libraryChannel: libraryChannel, size: logoSize)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .overlay { shape.strokeBorder(Color.primary.opacity(0.14)) }
                .focusStroke(cornerRadius: 12, isFocused: isFocused)
                .overlay(alignment: .topTrailing) {
                    if isFavorite {
                        Image(systemName: "star.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.yellow)
                            .padding(8)
                    }
                }
                .accessibilityHidden(true)
            Text(verbatim: channel.name.epgDisplayText)
                .font(captionFont)
                .lineLimit(2, reservesSpace: true)
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func channelLogo(_ channel: JellyfinChannel, libraryChannel: LibraryChannel?, size: CGSize) -> some View {
        if let libraryChannel {
            PersonalChannelLogo(channel: libraryChannel, gridSize: size)
        } else {
            let url = dependencies.jellyfinImageService.imageURL(
                itemID: channel.id, serverID: channel.serverID, tag: channel.primaryImageTag,
                maxHeight: ImageWidth.card)
            AsyncCachedImage(url: url, trimsTransparentMargin: true) { image, _ in
                image.resizable().scaledToFit()
            } placeholder: {
                Image(systemName: channel.kind == .radio ? "antenna.radiowaves.left.and.right" : "tv")
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }
            .frame(width: size.width, height: size.height)
        }
    }
}
#endif
