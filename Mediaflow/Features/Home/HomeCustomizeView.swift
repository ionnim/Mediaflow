import SwiftUI

struct HomeCustomizeView: View {
    var librariesOnly = false
    #if os(iOS) || os(tvOS)
    @State private var mobileLayout = MobileHomeLayout()
    @State private var autoRemoveWatchedMovies = true
    #endif
    #if os(iOS)
    @State private var mobileEditMode: EditMode = .inactive
    #endif
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @State private var configs: [HomeRowConfig] = []
    @State private var movingID: String?
    @State private var mergeCWNextUp = false
    @State private var collectionGrouping: CollectionGrouping = .system
    @State private var heroMode: HomeHeroMode = .default
    /// Libraries left out of the banner, by `JellyfinLibrary.originKey` (upstream #238).
    @State private var heroExcluded: Set<String> = []
    /// My Media's libraries across every combined server, and their order and hidden flags (upstream #85).
    @State private var libraries: [JellyfinLibrary] = []
    @State private var librarySources: [HomeSource] = []
    @State private var layout = LibraryLayout(entries: [])
    @State private var movingLibrary: String?
    @State private var droppedSeries: [DroppedSeries] = []
    @State private var renaming: HomeRowRenameTarget?

    private var scope: String {
        appState.profileKey?.storageScope ?? ""
    }

    /// tvOS 10-foot row inset; iPhone compact needs phone scale or the row content overflows.
    private var hInset: CGFloat { hSizeClass == .compact ? 16 : 50 }

    var body: some View {
        content
        .hidesNavigationBarChrome()
        .hidesShellTabBar()
        .menuPresentation(item: $renaming) { target in
            if let config = configs.first(where: { $0.id == target.id }) {
                HomeRowRenameSheet(
                    originalTitle: originalTitle(config),
                    customTitle: config.customTitle
                ) { title in
                    rename(id: target.id, to: title)
                }
            }
        }
        .onAppear {
            #if os(iOS) || os(tvOS)
            mobileLayout = MobileHomeLayout.load(scope: scope)
            autoRemoveWatchedMovies = HomeRowConfig.autoRemoveWatchedMovies(scope: scope)
            #else
            configs = HomeRowConfig.loadFromStorage(scope: scope)
            #endif
            heroMode = HomeHeroMode.storedForHome(scope: scope)
            mergeCWNextUp = HomeRowConfig.mergeContinueWatchingNextUp(scope: scope)
            collectionGrouping = HomeRowConfig.collectionGrouping(scope: scope)
            heroExcluded = HomeHeroLibraries.excluded(scope: scope)
            layout = LibraryLayout.load(scope: scope)
            droppedSeries = DroppedSeriesStore.load(scope: scope)
            // Per-library rows are otherwise discovered only on Home load, so Customize showed a stale list right after a server add/switch. Reconcile here too.
            Task { await reconcileLibraries() }
        }
    }

    @ViewBuilder
    private var content: some View {
        #if os(iOS)
        if librariesOnly {
            MobileSettingsForm(title: "settings.mobile.library.customize") {
                mobileResetSection
                Section { collectionGroupingRow }
                librarySection
            }
        } else {
            mobileHomeSettings
        }
        #elseif os(tvOS)
        TVSettingsPage(title: Text(librariesOnly ? "settings.mobile.library.customize" : "settings.mobile.home.title")) {
            Button("home.customize.resetDefaults", systemImage: "arrow.counterclockwise", action: restoreDefaults)
                .buttonStyle(TVSettingsActionStyle())
            if movingID != nil || movingLibrary != nil {
                Text("home.customize.moveTip").font(.subheadline).foregroundStyle(.secondary)
            }
            if librariesOnly {
                TVSettingsGroup { collectionGroupingRow }
                librarySection
            } else {
                televisionHomeSettings
            }
        }
        .onExitCommandIfEnabled(movingID != nil || movingLibrary != nil) {
            movingID = nil
            movingLibrary = nil
        }
        #else
        ScrollView {
            VStack(spacing: 28) {
                header
                if librariesOnly {
                    collectionGroupingRow
                    librarySection
                } else {
                    homeSettings
                }
            }
            .padding(.vertical, 40)
        }
        #endif
    }

    #if os(macOS)
    private var homeSettings: some View {
        Group {
            heroRow
            heroLibrarySection
            mergeRowToggle
            rowList
            droppedSeriesSection
        }
    }
    #endif

    /// Fold new per-library rows into the config, mirroring HomeViewModel. Additive (keeps toggles/order); persists only on success so a transient failure can't wipe the dynamic rows.
    private func reconcileLibraries() async {
        let scope = self.scope
        guard let userID = appState.activeUser?.id else { return }
        let sources = dependencies.homeSources(activeUserID: userID)
        guard let result = await CustomizeLibraryList.fetch(sources, secondaryDeadline: .seconds(4)),
              // `configs` were loaded for this scope; a switch during the fetch must not save them into the next.
              scope == self.scope
        else { return }
        librarySources = sources
        #if os(iOS) || os(tvOS)
        libraries = librariesOnly ? MyMediaLibraries.mobileTiles(result.libraries) : MyMediaLibraries.browsable(result.libraries)
        #else
        libraries = MyMediaLibraries.tiles(result.libraries)
        // A server missing from the list would retire its per-library rows for good.
        guard !librariesOnly, result.complete else { return }
        let reconciled = HomeRowConfig.reconciled(
            stored: configs,
            libraries: result.libraries,
            isFreshInstall: !HomeRowConfig.hasStoredConfig(scope: scope)
        )
        if reconciled != configs {
            configs = reconciled
            HomeRowConfig.saveToStorage(reconciled, scope: scope)
        }
        #endif
    }

    // MARK: - Header

    private var header: some View {
        #if os(iOS)
        let title: LocalizedStringKey = "settings.mobile.library.customize"
        #elseif os(tvOS)
        let title: LocalizedStringKey = librariesOnly ? "settings.mobile.library.customize" : "settings.mobile.home.title"
        #else
        let title: LocalizedStringKey = librariesOnly ? "settings.mobile.library.customize" : "settings.mobile.home.title"
        #endif
        return HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.title3)
                    .fontWeight(.semibold)

                Text(headerDescription)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            FocusableTile(action: restoreDefaults) { isFocused in
                Label("home.customize.resetDefaults", systemImage: "arrow.counterclockwise")
                    .font(.subheadline)
                    .foregroundStyle(isFocused ? .primary : .secondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(
                        Capsule().fill(isFocused ? Color.Theme.focusFill : .white.opacity(0.05))
                    )
            }
        }
        .padding(.horizontal, hInset)
    }

    private var headerDescription: LocalizedStringKey {
        if movingID != nil || movingLibrary != nil { return "home.customize.moveTip" }
        #if os(tvOS)
        if librariesOnly { return "settings.mobile.library.customizeSubtitle" }
        #elseif os(macOS)
        if librariesOnly { return "home.customize.libraries.description" }
        #endif
        return "home.customize.description"
    }

    private func restoreDefaults() {
        movingID = nil
        movingLibrary = nil
        if librariesOnly {
            withAnimation(.easeInOut(duration: 0.25)) { layout = LibraryLayout(entries: []) }
            LibraryLayout.reset(scope: scope)
            NotificationCenter.default.post(name: .homeConfigDidChange, object: nil)
            return
        }
        mergeCWNextUp = false
        HomeRowConfig.setMergeContinueWatchingNextUp(false, scope: scope)
        #if os(iOS) || os(tvOS)
        autoRemoveWatchedMovies = true
        HomeRowConfig.setAutoRemoveWatchedMovies(true, scope: scope)
        withAnimation(.easeInOut(duration: 0.25)) { mobileLayout = MobileHomeLayout() }
        saveMobileLayout()
        #else
        withAnimation(.easeInOut(duration: 0.25)) {
            configs = HomeRowConfig.resetToDefault(current: configs)
        }
        save()
        #endif
    }

    // MARK: - Banner

    private var heroRow: some View {
        #if os(iOS) || os(tvOS)
        let title: LocalizedStringKey = "home.customize.carousel"
        let subtitle: LocalizedStringKey = "home.customize.carousel.subtitle"
        #else
        let title: LocalizedStringKey = "home.customize.hero"
        let subtitle: LocalizedStringKey = "home.customize.hero.subtitle"
        #endif
        return ValuePickerRow(
            icon: "rectangle.topthird.inset.filled",
            title: title,
            subtitle: subtitle,
            options: HomeHeroMode.availableModes,
            selection: Binding(
                get: { heroMode },
                set: { newValue in
                    movingID = nil
                    movingLibrary = nil
                    heroMode = newValue
                    HomeHeroMode.setStored(newValue, scope: scope)
                    NotificationCenter.default.post(name: .homeConfigDidChange, object: nil)
                }
            ),
            label: { $0.localizedLabel }
        )
        #if os(macOS)
        .padding(.horizontal, hInset)
        #endif
    }

    #if os(iOS) || os(tvOS)
    private var heroTrailerToggle: some View {
        @Bindable var device = dependencies.devicePreferences
        return SettingsToggleRow(
            icon: "film",
            title: "home.customize.carousel.showTrailer",
            subtitle: "home.customize.carousel.showTrailer.subtitle",
            value: $device.showCarouselTrailers
        )
        .settingsValueScope(.device)
        .accessibilityIdentifier("home.customize.carousel.showTrailer")
    }

    private var watchlistToggle: some View {
        SettingsToggleRow(
            icon: "bookmark",
            title: "home.customize.autoRemoveWatchedMovies",
            subtitle: "home.customize.autoRemoveWatchedMovies.subtitle",
            value: Binding(
                get: { autoRemoveWatchedMovies },
                set: { enabled in
                    autoRemoveWatchedMovies = enabled
                    HomeRowConfig.setAutoRemoveWatchedMovies(enabled, scope: scope)
                    NotificationCenter.default.post(name: .homeConfigDidChange, object: nil)
                }
            )
        )
        .accessibilityIdentifier("home.customize.autoRemoveWatchedMovies")
        .onReceive(NotificationCenter.default.publisher(for: .cloudSyncDidApplyChanges)) { _ in
            autoRemoveWatchedMovies = HomeRowConfig.autoRemoveWatchedMovies(scope: scope)
        }
    }
    #endif

    private var heroLibraries: [JellyfinLibrary] {
        HomeHeroLibraries.eligible(layout.ordered(libraries, fallbackServerID: activeServerID))
    }

    /// Which libraries feed the banner. Hidden while the banner is off, and while there is only one
    /// library to pick, since leaving that out would just be Off with extra steps.
    @ViewBuilder
    private var heroLibrarySection: some View {
        if heroMode != .off, heroLibraries.count > 1 {
            #if os(iOS)
            Section {
                ForEach(heroLibraries, id: \.originKey, content: heroLibraryRow)
            } footer: {
                Text("home.customize.carousel.libraries")
            }
            #elseif os(tvOS)
            TVSettingsGroup("home.customize.carousel.libraries", separatorLeading: 72) {
                ForEach(heroLibraries, id: \.originKey, content: heroLibraryRow)
            }
            #else
            VStack(alignment: .leading, spacing: 6) {
                Text("home.customize.heroLibraries.description")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, hInset)
                    .padding(.bottom, 4)
                ForEach(heroLibraries, id: \.originKey) { library in
                    heroLibraryRow(library)
                }
            }
            #endif
        }
    }

    private func heroLibraryRow(_ library: JellyfinLibrary) -> some View {
        let isOn = !heroExcluded.contains(libraryKey(library))
        #if os(tvOS)
        return TVHomeSettingRow(
            symbol: Self.libraryIcon(library), title: Text(verbatim: library.name),
            server: CustomizeLibraryList.serverLabel(for: library, in: libraries, sources: librarySources),
            isOn: isOn
        ) { toggleHeroLibrary(library) }
        #else
        return HStack(spacing: 16) {
            FocusableTile(action: { toggleHeroLibrary(library) }) { isFocused in
                tileShell(isFocused: isFocused, isMoving: false, isEnabled: isOn) {
                    Image(systemName: MyMediaLibraries.aggregateType(library).map { $0 == .movie ? HomeRowType.allMovies.systemImage : HomeRowType.allSeries.systemImage }
                        ?? Self.libraryIcon(library.collectionType))
                        .font(.title3)
                        .frame(width: 44)
                        .foregroundStyle(isOn ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                    Text(library.name)
                        .font(.body)
                        .foregroundStyle(isOn ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                    if let label = CustomizeLibraryList.serverLabel(for: library, in: libraries, sources: librarySources) {
                        Text(label)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.Theme.restFill))
                    }
                }
            }
            RowToggleButton(isOn: isOn, label: Text(verbatim: library.name)) { toggleHeroLibrary(library) }
        }
        #if os(iOS)
        .mobileSettingsRow()
        #else
        .padding(.horizontal, hInset)
        #endif
        #endif
    }

    /// The last library left on stays on: a banner with nothing to draw from is what Off is for.
    private func toggleHeroLibrary(_ library: JellyfinLibrary) {
        movingID = nil
        movingLibrary = nil
        let key = libraryKey(library)
        var next = heroExcluded
        if next.contains(key) {
            next.remove(key)
        } else {
            let remaining = heroLibraries.filter { !next.contains(libraryKey($0)) }
            guard remaining.count > 1 else { return }
            next.insert(key)
        }
        withAnimation(.easeInOut(duration: 0.2)) { heroExcluded = next }
        HomeHeroLibraries.setExcluded(next, scope: scope)
        NotificationCenter.default.post(name: .homeConfigDidChange, object: nil)
    }

    // MARK: - Merge toggle

    /// Combined row toggle: folds Next Up into Continue Watching. Here not Appearance because it changes which rows exist. ValuePickerRow (left/right), not a tap-toggle, per app convention.
    private var mergeRowToggle: some View {
        SettingsToggleRow(
            icon: "arrow.triangle.merge",
            title: "home.customize.mergeCwNextUp",
            subtitle: "home.customize.mergeCwNextUp.subtitle",
            value: Binding(
                get: { mergeCWNextUp },
                set: { newValue in
                    movingID = nil
                    movingLibrary = nil
                    withAnimation(.easeInOut(duration: 0.25)) {
                        mergeCWNextUp = newValue
                    }
                    if newValue {
                        // A combined shelf needs a visible destination. Preserve the Next Up slot for later.
                        #if os(iOS) || os(tvOS)
                        var options = mobileOptions
                        if let index = options.firstIndex(where: { $0.section == .row(.continueWatching) }),
                           !options[index].isEnabled {
                            options[index].isEnabled = true
                            mobileLayout.update(options)
                            mobileLayout.save(scope: scope)
                        }
                        #else
                        if let index = configs.firstIndex(where: { $0.type == .continueWatching }), !configs[index].isEnabled {
                            configs[index].isEnabled = true
                            HomeRowConfig.saveToStorage(configs, scope: scope)
                        }
                        #endif
                    }
                    HomeRowConfig.setMergeContinueWatchingNextUp(newValue, scope: scope)
                    NotificationCenter.default.post(name: .homeConfigDidChange, object: nil)
                }
            ),
            labels: SettingsToggleRow.commonLabel
        )
        #if os(macOS)
        .padding(.horizontal, hInset)
        #endif
    }

    // MARK: - Collection grouping

    /// Jellyfin's server-wide "Group movies into collections" for the My Media grids (upstream #44). Server default sends no CollapseBoxSetItems at all, which is the only way the server option applies; the other two override it on this device.
    private var collectionGroupingRow: some View {
        ValuePickerRow(
            icon: "rectangle.stack",
            title: "home.customize.collectionGrouping",
            subtitle: "home.customize.collectionGrouping.subtitle",
            options: CollectionGrouping.allCases,
            selection: Binding(
                get: { collectionGrouping },
                set: { newValue in
                    movingID = nil
                    movingLibrary = nil
                    collectionGrouping = newValue
                    HomeRowConfig.setCollectionGrouping(newValue, scope: scope)
                    // The grids cache per mode, so no stale shape survives; Home still reloads for the My Media tiles.
                    NotificationCenter.default.post(name: .homeConfigDidChange, object: nil)
                }
            ),
            label: { $0.localizedLabel }
        )
        #if os(macOS)
        .padding(.horizontal, hInset)
        #endif
    }

    // MARK: - Row list

    #if os(iOS)
    private var mobileResetSection: some View {
        Section {
            Button("home.customize.resetDefaults", systemImage: "arrow.counterclockwise", action: restoreDefaults)
                .mobileSettingsRow()
        }
    }

    private var mobileHomeSettings: some View {
        let options = visibleMobileOptions
        let enabled = options.filter(\.isEnabled)
        return ScrollViewReader { scroll in
            List {
                mobileResetSection
                Section {
                    heroRow
                    heroTrailerToggle
                }
                heroLibrarySection
                Section { watchlistToggle }
                Section { mergeRowToggle }
                mobileRows(enabled: enabled, available: options.filter { !$0.isEnabled })
                droppedSeriesSection
            }
            .listStyle(.insetGrouped)
            .mobileSettingsAppearance()
            .onChange(of: mobileEditMode) { _, mode in
                if mode == .active, let first = enabled.first {
                    withAnimation { scroll.scrollTo(first.id, anchor: .top) }
                }
            }
        }
        .mobileSettingsTitle("settings.mobile.home.title")
        .toolbar {
            if enabled.count > 1 || mobileEditMode.isEditing {
                ToolbarItem(placement: .topBarTrailing) {
                    EditButton()
                        .tint(.primary)
                        .accessibilityIdentifier("home.settings.editOrder")
                }
            }
        }
        .environment(\.editMode, $mobileEditMode)
    }

    @ViewBuilder
    private func mobileRows(enabled: [MobileHomeLayout.Option], available: [MobileHomeLayout.Option]) -> some View {
        if !enabled.isEmpty {
            Section {
                ForEach(enabled, content: mobileRow)
                    .onMove { source, destination in
                        let moved = mobileLayout.moveEnabledSections(
                            from: source, to: destination, visibleIDs: enabled.map(\.id), libraries: visibleHomeLibraries
                        )
                        if moved { saveMobileLayout() }
                    }
            } header: {
                Text("home.customize.mobile.enabled").textCase(nil)
            } footer: {
                if mobileEditMode.isEditing {
                    Text("home.customize.mobile.reorderHint")
                }
            }
        }
        if !available.isEmpty {
            Section {
                ForEach(available, content: mobileRow)
            } header: {
                Text("home.customize.inactive").textCase(nil)
            }
        }
    }

    private func mobileRow(_ option: MobileHomeLayout.Option) -> some View {
        Group {
            if mobileEditMode.isEditing {
                mobileRowLabel(option)
            } else {
                let isEnabled = Binding(get: { option.isEnabled }, set: { setMobileRow(option.id, isEnabled: $0) })
                Button {
                    isEnabled.wrappedValue = !option.isEnabled
                } label: {
                    HStack {
                        mobileRowLabel(option)
                        Spacer(minLength: 12)
                        // The switch's thumb animation can outlive the row when it changes sections.
                        Toggle(isOn: .constant(option.isEnabled)) { EmptyView() }
                            .labelsHidden()
                            .mobileSettingsSwitch()
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityRepresentation {
                    Toggle(isOn: isEnabled) { option.title }
                }
            }
        }
        .mobileSettingsRow()
    }

    private func mobileRowLabel(_ option: MobileHomeLayout.Option) -> some View {
        HStack(spacing: 20) {
            Image(systemName: option.systemImage)
                .font(.title3)
                .frame(width: 44)
                .foregroundStyle(option.isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                .accessibilityHidden(true)
            option.title
                .foregroundStyle(option.isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
        }
        .padding(.vertical, 6)
    }
    #endif

    #if os(tvOS)
    private var televisionHomeSettings: some View {
        let options = visibleMobileOptions
        let enabled = options.filter(\.isEnabled)
        let available = options.filter { !$0.isEnabled }
        return Group {
            TVSettingsGroup {
                heroRow
                heroTrailerToggle
            }
            heroLibrarySection
            TVSettingsGroup {
                watchlistToggle
                mergeRowToggle
            }
            if !enabled.isEmpty {
                TVSettingsGroup("home.customize.mobile.enabled", separatorLeading: 72) {
                    ForEach(enabled) { option in
                        TVHomeSettingRow(
                            symbol: option.systemImage, title: option.title, isOn: true,
                            isMoving: movingID == option.id,
                            move: enabled.count > 1 ? { selectSectionForMove(option, enabled: enabled) } : nil
                        ) { setMobileRow(option.id, isEnabled: false) }
                    }
                }
            }
            if !available.isEmpty {
                TVSettingsGroup("home.customize.inactive", separatorLeading: 72) {
                    ForEach(available) { option in
                        TVHomeSettingRow(symbol: option.systemImage, title: option.title, isOn: false) {
                            setMobileRow(option.id, isEnabled: true)
                        }
                    }
                }
            }
            droppedSeriesSection
        }
    }

    private func selectSectionForMove(_ target: MobileHomeLayout.Option, enabled: [MobileHomeLayout.Option]) {
        guard let movingID else {
            guard enabled.count > 1 else { return }
            withAnimation(.easeInOut(duration: 0.2)) { self.movingID = target.id }
            return
        }
        self.movingID = nil
        guard movingID != target.id,
              let source = enabled.firstIndex(where: { $0.id == movingID }),
              let destination = enabled.firstIndex(where: { $0.id == target.id }) else { return }

        let moved = withAnimation(.easeInOut(duration: 0.25)) {
            mobileLayout.moveEnabledSections(
                from: IndexSet(integer: source), to: destination + (source < destination ? 1 : 0),
                visibleIDs: enabled.map(\.id), libraries: visibleHomeLibraries
            )
        }
        if moved { saveMobileLayout() }
    }
    #endif

    #if os(iOS) || os(tvOS)
    private var visibleHomeLibraries: [JellyfinLibrary] {
        layout.visible(libraries, fallbackServerID: activeServerID)
    }

    private var mobileOptions: [MobileHomeLayout.Option] {
        mobileLayout.options(libraries: visibleHomeLibraries)
    }

    private var visibleMobileOptions: [MobileHomeLayout.Option] {
        let showsRequests = !dependencies.appearancePreferences.isTabHidden(.catalog)
        return mobileLayout.options(libraries: visibleHomeLibraries, mergingNextUp: mergeCWNextUp)
            .filter { $0.section != .requests || showsRequests }
    }

    private func setMobileRow(_ id: String, isEnabled: Bool) {
        var options = mobileOptions
        guard let index = options.firstIndex(where: { $0.id == id }), options[index].isEnabled != isEnabled else { return }
        var updated = options.remove(at: index)
        updated.isEnabled = isEnabled
        options.append(updated)
        // Moving between list sections would animate two copies of the native switch.
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            movingID = nil
            mobileLayout.update(options)
        }
        saveMobileLayout()
    }

    private func saveMobileLayout() {
        mobileLayout.save(scope: scope)
        NotificationCenter.default.post(name: .homeConfigDidChange, object: nil)
    }
    #endif

    /// Unified ordered list; disabled rows sink below a divider. Two focus targets per row (body reorders/re-enables, trailing switch shows/hides) so each stays a plain clickpad press the Siri Remote delivers reliably; one element with a directional toggle made the reorder click ambiguous and swallowed it.
    private var rowList: some View {
        VStack(spacing: 6) {
            ForEach(Array(enabledRows.enumerated()), id: \.element.id) { index, config in
                enabledRow(config, at: index)
            }

            if !disabledRows.isEmpty {
                inactiveDivider
                ForEach(disabledRows) { config in
                    disabledRow(config)
                }
            }
        }
    }

    /// Thin "Inactive" separator so the two groups read as one list.
    private var inactiveDivider: some View {
        HStack(spacing: 12) {
            Text("home.customize.inactive")
                .font(.caption)
                .foregroundStyle(.tertiary)
            Rectangle()
                .fill(.white.opacity(0.1))
                .frame(height: 1)
        }
        .padding(.horizontal, hInset)
        .padding(.top, 18)
        .padding(.bottom, 2)
    }

    // MARK: - Enabled row

    private func enabledRow(_ config: HomeRowConfig, at index: Int) -> some View {
        HStack(spacing: 16) {
            FocusableTile(
                isHighlighted: movingID == config.id,
                action: { handleRowTap(config.id, at: index) }
            ) { isFocused in
                rowBody(config, isFocused: isFocused, isEnabled: true)
            }

            RowRenameButton {
                movingID = nil
                movingLibrary = nil
                renaming = HomeRowRenameTarget(id: config.id)
            }

            RowToggleButton(isOn: true, label: config.customTitle.map(Text.init(verbatim:)) ?? originalTitle(config)) {
                movingID = nil
                movingLibrary = nil
                toggle(id: config.id)
            }
        }
        #if os(iOS)
        .mobileSettingsRow()
        #else
        .padding(.horizontal, hInset)
        #endif
    }

    // MARK: - Disabled row

    /// Disabled rows have no Home position, so the body click also re-activates the row (forgiving target).
    private func disabledRow(_ config: HomeRowConfig) -> some View {
        HStack(spacing: 16) {
            FocusableTile(action: { toggle(id: config.id) }) { isFocused in
                rowBody(config, isFocused: isFocused, isEnabled: false)
            }

            RowToggleButton(isOn: false, label: config.customTitle.map(Text.init(verbatim:)) ?? originalTitle(config)) {
                toggle(id: config.id)
            }
        }
        #if os(iOS)
        .mobileSettingsRow()
        #else
        .padding(.horizontal, hInset)
        #endif
    }

    /// Shared left side of a row: icon, label and the "moving" indicator.
    private func rowBody(_ config: HomeRowConfig, isFocused: Bool, isEnabled: Bool) -> some View {
        tileShell(isFocused: isFocused, isMoving: movingID == config.id, isEnabled: isEnabled) {
            Image(systemName: config.systemImage)
                .font(.title3)
                .frame(width: 44)
                .foregroundStyle(isEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))

            rowLabel(config)
                .font(.body)
                .foregroundStyle(isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
        }
    }

    /// The tile every reorderable entry shares: rows and libraries alike.
    private func tileShell<Leading: View>(
        isFocused: Bool, isMoving: Bool, isEnabled: Bool, @ViewBuilder leading: () -> Leading
    ) -> some View {
        HStack(spacing: 20) {
            leading()

            Spacer()

            if isMoving {
                Text("home.customize.moving")
                    .font(.caption)
                    .foregroundStyle(.tint)
            }
        }
        #if os(iOS)
        .padding(.vertical, 6)
        .background(.primary.opacity(isMoving ? 0.08 : 0), in: .rect(cornerRadius: 8))
        .contentShape(Rectangle())
        #else
        .padding(.vertical, 14)
        .padding(.horizontal, 20)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(tileBackground(isFocused: isFocused, isMoving: isMoving, isEnabled: isEnabled))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(isMoving ? AnyShapeStyle(.tint.opacity(0.6)) : AnyShapeStyle(Color.clear), lineWidth: 2)
        )
        // When focused and picked up, this opaque stroke dominates the thinner move ring above.
        .focusStroke(cornerRadius: 12, isFocused: isFocused)
        #endif
    }

    // MARK: - Helpers

    private func tileBackground(isFocused: Bool, isMoving: Bool, isEnabled: Bool) -> AnyShapeStyle {
        if isMoving { return AnyShapeStyle(TintShapeStyle.tint.opacity(0.12)) }
        if isFocused { return AnyShapeStyle(Color.Theme.focusFill) }
        return AnyShapeStyle(isEnabled ? Color.white.opacity(0.05) : Color.white.opacity(0.02))
    }

    /// Up Next drops from both lists while merge is on (it rides inside Continue Watching then; an orderable-but-inert row would confuse).
    private var enabledRows: [HomeRowConfig] {
        configs
            .filter(\.isEnabled)
            .filter { !(mergeCWNextUp && $0.type == .nextUp) }
            .filter { !hidesWithItsLibrary($0) }
            .sorted { $0.sortOrder < $1.sortOrder }
    }

    private var disabledRows: [HomeRowConfig] {
        configs.filter {
            !$0.isEnabled && !(mergeCWNextUp && $0.type == .nextUp) && !hidesWithItsLibrary($0)
        }
    }

    /// A "Latest in X" row leaves the list while its library is hidden, and comes back as it was.
    private func hidesWithItsLibrary(_ config: HomeRowConfig) -> Bool {
        guard config.type == .libraryLatest, let id = config.libraryID else { return false }
        return layout.hidesLatestRow(libraryID: id)
    }

    /// The custom title leads; the built-in one stays beside it so the row is still recognisable.
    @ViewBuilder
    private func rowLabel(_ config: HomeRowConfig) -> some View {
        if let customTitle = config.customTitle {
            HStack(spacing: 12) {
                Text(verbatim: customTitle)
                    .lineLimit(1)
                originalTitle(config)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        } else {
            originalTitle(config)
        }
    }

    private func originalTitle(_ config: HomeRowConfig) -> Text {
        if config.type == .libraryLatest, config.collectionType == "boxsets" {
            return Text(verbatim: config.libraryName ?? "")
        } else if config.type == .libraryLatest {
            return Text(
                String(
                    format: String(localized: "home.libraryLatest.format", defaultValue: "Latest in %@"),
                    config.libraryName ?? ""
                )
            )
        } else {
            return Text(config.type.localizedTitle)
        }
    }

    // MARK: - Actions

    private func handleRowTap(_ id: String, at index: Int) {
        movingLibrary = nil
        if let moving = movingID {
            if moving != id {
                withAnimation(.easeInOut(duration: 0.25)) {
                    placeRow(id: moving, at: index)
                }
            }
            withAnimation(.easeInOut(duration: 0.2)) {
                movingID = nil
                movingLibrary = nil
            }
        } else {
            withAnimation(.easeInOut(duration: 0.2)) {
                movingID = id
            }
        }
    }

    private func placeRow(id: String, at targetIndex: Int) {
        var enabled = enabledRows
        guard let sourceIndex = enabled.firstIndex(where: { $0.id == id }) else { return }
        let item = enabled.remove(at: sourceIndex)
        enabled.insert(item, at: min(targetIndex, enabled.count))
        for (i, row) in enabled.enumerated() {
            if let ci = configs.firstIndex(where: { $0.id == row.id }) {
                configs[ci].sortOrder = i
            }
        }
        save()
    }

    private func toggle(id: String) {
        movingLibrary = nil
        guard let index = configs.firstIndex(where: { $0.id == id }) else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            configs[index].isEnabled.toggle()
            if configs[index].isEnabled {
                let maxOrder = configs.filter(\.isEnabled).map(\.sortOrder).max() ?? 0
                configs[index].sortOrder = maxOrder + 1
            }
        }
        save()
    }

    private func rename(id: String, to title: String?) {
        guard let index = configs.firstIndex(where: { $0.id == id }),
              configs[index].customTitle != title
        else { return }
        configs[index].customTitle = title
        save()
    }

    private func save() {
        HomeRowConfig.saveToStorage(configs, scope: scope)
        NotificationCenter.default.post(name: .homeConfigDidChange, object: nil)
    }

    // MARK: - Libraries (upstream #85)

    private var activeServerID: String { appState.activeServer?.id ?? "" }

    private func libraryKey(_ library: JellyfinLibrary) -> String {
        "\(library.serverID ?? activeServerID)|\(library.id)"
    }

    private var visibleLibraries: [JellyfinLibrary] {
        let visible = layout.visible(libraries, fallbackServerID: activeServerID)
        #if os(iOS) || os(tvOS)
        #if os(tvOS)
        guard librariesOnly else { return visible }
        #endif
        let appearance = dependencies.appearancePreferences
        return MyMediaLibraries.prioritizingMobilePins(visible, pins: appearance.pinnedLibraryTabs,
                                                       tabOrder: appearance.tabOrder)
        #else
        return visible
        #endif
    }

    private var hiddenLibraries: [JellyfinLibrary] {
        layout.ordered(libraries, fallbackServerID: activeServerID)
            .filter { layout.isHidden($0, fallbackServerID: activeServerID) }
    }

    @ViewBuilder
    private var librarySection: some View {
        if !libraries.isEmpty {
            #if os(iOS)
            Section {
                ForEach(visibleLibraries, id: \.originKey) { library in
                    libraryRow(library, isVisible: true) { handleLibraryTap(library) }
                }
            } header: {
                Text("home.myMedia").textCase(nil)
            } footer: {
                Text("library.mobile.customize.libraries.subtitle")
            }
            if !hiddenLibraries.isEmpty {
                Section {
                    ForEach(hiddenLibraries, id: \.originKey) { library in
                        libraryRow(library, isVisible: false) { toggleLibrary(library) }
                    }
                } header: {
                    Text("home.customize.inactive").textCase(nil)
                }
            }
            #elseif os(tvOS)
            if !visibleLibraries.isEmpty {
                TVSettingsGroup("home.myMedia", separatorLeading: 72) {
                    ForEach(visibleLibraries, id: \.originKey) { library in
                        libraryRow(library, isVisible: true) { handleLibraryTap(library) }
                    }
                }
                Text("library.mobile.customize.libraries.subtitle")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 22)
            }
            if !hiddenLibraries.isEmpty {
                TVSettingsGroup("home.customize.inactive", separatorLeading: 72) {
                    ForEach(hiddenLibraries, id: \.originKey) { library in
                        libraryRow(library, isVisible: false) { toggleLibrary(library) }
                    }
                }
            }
            #else
            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("home.myMedia")
                        .font(.title3)
                        .fontWeight(.semibold)
                    Text("home.customize.libraries.description")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, hInset)
                .padding(.top, 28)
                .padding(.bottom, 10)

                ForEach(visibleLibraries, id: \.originKey) { library in
                    libraryRow(library, isVisible: true) { handleLibraryTap(library) }
                }
                if !hiddenLibraries.isEmpty {
                    inactiveDivider
                    ForEach(hiddenLibraries, id: \.originKey) { library in
                        libraryRow(library, isVisible: false) { toggleLibrary(library) }
                    }
                }
            }
            #endif
        }
    }

    private func libraryRow(_ library: JellyfinLibrary, isVisible: Bool, onTap: @escaping () -> Void) -> some View {
        let isMoving = movingLibrary == libraryKey(library)
        #if os(tvOS)
        return TVHomeSettingRow(
            symbol: Self.libraryIcon(library), title: Text(verbatim: library.name),
            server: CustomizeLibraryList.serverLabel(for: library, in: libraries, sources: librarySources),
            isOn: isVisible, isMoving: isMoving, move: isVisible ? onTap : nil
        ) { toggleLibrary(library) }
        #else
        return HStack(spacing: 16) {
            FocusableTile(isHighlighted: isMoving, action: onTap) { isFocused in
                tileShell(isFocused: isFocused, isMoving: isMoving, isEnabled: isVisible) {
                    Image(systemName: Self.libraryIcon(library))
                        .font(.title3)
                        .frame(width: 44)
                        .foregroundStyle(isVisible ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                    Text(library.name)
                        .font(.body)
                        .foregroundStyle(isVisible ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        #if os(iOS)
                        .fixedSize(horizontal: false, vertical: true)
                        #else
                        .lineLimit(1)
                        #endif
                    if let label = CustomizeLibraryList.serverLabel(for: library, in: libraries, sources: librarySources) {
                        Text(label)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.Theme.restFill))
                    }
                }
            }
            RowToggleButton(isOn: isVisible, label: Text(verbatim: library.name)) { toggleLibrary(library) }
        }
        #if os(iOS)
        .mobileSettingsRow()
        .accessibilityIdentifier("settings.myMedia.\(library.originKey)")
        #else
        .padding(.horizontal, hInset)
        #endif
        #endif
    }

    private static func libraryIcon(_ library: JellyfinLibrary) -> String {
        if MyMediaLibraries.isFavorites(library) { return HomeRowType.favorites.systemImage }
        if MyMediaLibraries.isAnime(library) { return "sparkles.tv" }
        if let type = MyMediaLibraries.aggregateType(library) {
            return type == .movie ? HomeRowType.allMovies.systemImage : HomeRowType.allSeries.systemImage
        }
        return libraryIcon(library.collectionType)
    }

    private static func libraryIcon(_ collectionType: String?) -> String {
        switch collectionType {
        case "movies": "film"
        case "tvshows": "tv"
        case "boxsets": "rectangle.stack"
        case "playlists": "list.bullet"
        case "homevideos": "video"
        default: "folder"
        }
    }

    private func handleLibraryTap(_ library: JellyfinLibrary) {
        movingID = nil
        let key = libraryKey(library)
        if let moving = movingLibrary {
            let visible = layout.visible(libraries, fallbackServerID: activeServerID)
            if moving != key, let picked = visible.first(where: { libraryKey($0) == moving }),
               let index = visible.firstIndex(of: library) {
                withAnimation(.easeInOut(duration: 0.25)) {
                    layout = layout.moving(picked, toIndexAmongVisible: index, in: libraries, fallbackServerID: activeServerID)
                }
                saveLayout()
            }
            withAnimation(.easeInOut(duration: 0.2)) { movingLibrary = nil }
        } else {
            withAnimation(.easeInOut(duration: 0.2)) { movingLibrary = key }
        }
    }

    private func toggleLibrary(_ library: JellyfinLibrary) {
        movingID = nil
        movingLibrary = nil
        withAnimation(.easeInOut(duration: 0.25)) {
            layout = layout.toggling(library, in: libraries, fallbackServerID: activeServerID)
        }
        saveLayout()
    }

    // MARK: - Hidden shows

    /// The shows dropped from a card's menu, each a click away from coming back.
    @ViewBuilder
    private var droppedSeriesSection: some View {
        if !droppedSeries.isEmpty {
            #if os(iOS)
            Section {
                ForEach(droppedSeries) { series in
                    Toggle(isOn: Binding(get: { false }, set: { shown in
                        if shown { restore(series) }
                    })) {
                        Label(series.name, systemImage: "tv")
                    }
                    .mobileSettingsSwitch()
                    .mobileSettingsRow()
                }
            } header: {
                Text("home.customize.hiddenShows").textCase(nil)
            } footer: {
                Text("home.customize.hiddenShows.description")
            }
            #elseif os(tvOS)
            TVSettingsGroup("home.customize.hiddenShows", separatorLeading: 72) {
                ForEach(droppedSeries) { series in
                    TVHomeSettingRow(symbol: "tv", title: Text(verbatim: series.name), isOn: false) {
                        restore(series)
                    }
                }
            }
            Text("home.customize.hiddenShows.description")
                .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 22)
            #else
            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("home.customize.hiddenShows")
                        .font(.title3)
                        .fontWeight(.semibold)
                    Text("home.customize.hiddenShows.description")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, hInset)
                .padding(.top, 28)
                .padding(.bottom, 10)

                ForEach(droppedSeries) { series in
                    HStack(spacing: 16) {
                        FocusableTile(action: { restore(series) }) { isFocused in
                            tileShell(isFocused: isFocused, isMoving: false, isEnabled: false) {
                                Image(systemName: "tv")
                                    .font(.title3)
                                    .frame(width: 44)
                                    .foregroundStyle(.tertiary)
                                Text(series.name)
                                    .font(.body)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        RowToggleButton(isOn: false) { restore(series) }
                    }
                    .padding(.horizontal, hInset)
                }
            }
            #endif
        }
    }

    private func restore(_ series: DroppedSeries) {
        movingID = nil
        movingLibrary = nil
        DroppedSeriesStore.restore(series.id, scope: scope)
        withAnimation(.easeInOut(duration: 0.25)) {
            droppedSeries = DroppedSeriesStore.load(scope: scope)
        }
    }

    private func saveLayout() {
        layout.save(scope: scope)
        NotificationCenter.default.post(name: .homeConfigDidChange, object: nil)
    }
}

#if os(tvOS)
/// Visibility is the only action on a hidden section or a carousel source.
/// A movable section also offers a handle without giving its label a separate tile.
private struct TVHomeSettingRow: View {
    let symbol: String
    let title: Text
    var server: String? = nil
    let isOn: Bool
    var isMoving = false
    var move: (() -> Void)? = nil
    let toggle: () -> Void

    private enum Part { case move, visibility }
    @FocusState private var focused: Part?

    private var visibility: Binding<Bool> {
        Binding(get: { isOn }, set: { value in
            if value != isOn { toggle() }
        })
    }

    private var label: some View {
        HStack(spacing: 16) {
            Image(systemName: symbol)
                .font(.body.weight(.medium))
                .frame(width: 34)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                title
                if let server { Text(verbatim: server).font(.caption).foregroundStyle(.secondary) }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if move != nil {
                Image(systemName: isMoving ? "arrow.up.arrow.down" : "line.3.horizontal")
                    .foregroundStyle(focused == .move || isMoving ? .primary : .tertiary)
                    .accessibilityHidden(true)
            }
        }
        .multilineTextAlignment(.leading)
    }

    var body: some View {
        if let move {
            HStack(spacing: 0) {
                Button(action: move) {
                    label
                        .padding(.vertical, 14)
                        .padding(.horizontal, 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(BareButtonStyle())
                .focused($focused, equals: .move)
                .accessibilityValue(isMoving ? Text("home.customize.moving") : Text(""))
                .accessibilityIdentifier("tv.settings.home.move")

                Toggle(isOn: visibility) { title }
                    .toggleStyle(TVSettingsSwitchStyle(showsLabel: false, rowHandlesFocus: true))
                    .focused($focused, equals: .visibility)
                    .accessibilityLabel(title)
                    .accessibilityIdentifier("tv.settings.home.visibility")
                    .padding(.trailing, 14)
            }
            .background(.primary.opacity(isMoving ? 0.1 : 0), in: .rect(cornerRadius: 16))
            .tvSettingsRowFocus(.tile, isFocused: focused != nil)
            .focusSection()
        } else {
            Toggle(isOn: visibility) { label }
                .toggleStyle(TVSettingsSwitchStyle())
        }
    }
}
#endif

// MARK: - Focusable Tile (no default tvOS button chrome)

struct FocusableTile<Content: View>: View {
    var isHighlighted: Bool = false
    let action: () -> Void
    @ViewBuilder let content: (_ isFocused: Bool) -> Content

    @FocusState private var isFocused: Bool

    var body: some View {
        content(isFocused)
            .focusableSurface()
            .focused($isFocused)
            #if os(tvOS)
            .tvSettingsRowFocus(.inline, isFocused: isFocused)
            #else
            .focusResponse(.inline, isFocused: isFocused)
            #endif
            .stableTap(isFocused: isFocused) { action() }
    }
}

// MARK: - Row On/Off switch (show / hide a row on Home)

/// Trailing show/hide control. Own focus target, single clickpad gesture, so it never competes with the row body's reorder click; a directional toggle here would trap focus against the body beside it.
struct RowToggleButton: View {
    let isOn: Bool
    var label: Text = Text("common.on")
    let action: () -> Void

    @Environment(\.horizontalSizeClass) private var hSizeClass
    #if os(tvOS)
    @Environment(\.usesGroupedTVSettingsTiles) private var usesGroupedTVSettingsTiles
    #endif
    @FocusState private var focused: Bool

    private var isCompact: Bool { hSizeClass == .compact }

    var body: some View {
        #if os(iOS)
        Toggle(isOn: Binding(get: { isOn }, set: { newValue in
            if newValue != isOn { action() }
        })) {
            label
        }
        .labelsHidden()
        .accessibilityLabel(label)
        .fixedSize()
        .mobileSettingsSwitch()
        #elseif os(tvOS)
        if usesGroupedTVSettingsTiles {
            Toggle(isOn: Binding(get: { isOn }, set: { value in
                if value != isOn { action() }
            })) {
                label
            }
            .toggleStyle(TVSettingsSwitchStyle(showsLabel: false))
            .accessibilityLabel(label)
        } else {
            chip
        }
        #else
        chip
        #endif
    }

    private var chip: some View {
        HStack(spacing: 8) {
            Image(systemName: isOn ? "eye.fill" : "eye.slash")
                .font(.body)
            Text(isOn
                ? String(localized: "common.on", defaultValue: "On")
                : String(localized: "common.off", defaultValue: "Off"))
                .font(.body)
                .fontWeight(.semibold)
                .contentTransition(.opacity)
        }
        .foregroundStyle(foreground)
        .frame(minWidth: isCompact ? 64 : 104)
        .padding(.horizontal, isCompact ? 12 : 18)
        .padding(.vertical, 12)
        .background(
            Capsule().fill(background)
        )
        .focusStroke(Capsule(), isFocused: focused)
        .focusResponse(.chip, isFocused: focused)
        .animation(.easeInOut(duration: 0.15), value: isOn)
        .focusableSurface()
        .focused($focused)
        .stableTap(isFocused: focused) { action() }
    }

    private var foreground: AnyShapeStyle {
        if isOn { return focused ? AnyShapeStyle(.white) : AnyShapeStyle(.tint) }
        return focused ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary)
    }

    private var background: AnyShapeStyle {
        if isOn { return AnyShapeStyle(TintShapeStyle.tint.opacity(focused ? 0.4 : 0.2)) }
        return AnyShapeStyle(Color.white.opacity(focused ? 0.18 : 0.06))
    }
}

/// Opens the rename panel for its row. Icon only: it sits between the row and its On switch.
struct RowRenameButton: View {
    let action: () -> Void

    @Environment(\.horizontalSizeClass) private var hSizeClass
    @FocusState private var focused: Bool

    private var isCompact: Bool { hSizeClass == .compact }

    var body: some View {
        #if os(iOS)
        Button(action: action) {
            Image(systemName: "pencil")
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text("home.customize.rename"))
        #else
        Image(systemName: "pencil")
            .font(.body.weight(.semibold))
            .frame(minWidth: isCompact ? 24 : 40)
            .padding(.horizontal, isCompact ? 10 : 14)
            .padding(.vertical, 12)
            #if os(tvOS)
            .tvIconButtonFace(color: .secondary, fill: Color.Theme.restFill, isFocused: focused, response: .chip)
            .focusEffectDisabled()
            #else
            .foregroundStyle(focused ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
            .background(Capsule().fill(focused ? Color.Theme.focusFill : Color.Theme.restFill))
            .focusStroke(Capsule(), isFocused: focused)
            .focusResponse(.chip, isFocused: focused)
            #endif
            .accessibilityLabel(Text("home.customize.rename"))
            .focusableSurface()
            .focused($focused)
            .stableTap(isFocused: focused) { action() }
        #endif
    }
}

// MARK: - Storage

extension HomeRowConfig {
    private static let legacyKey = "homeRowConfigs"
    private static func storageKey(scope: String) -> String {
        "homeRowConfigs.\(scope)"
    }

    /// False until the scope's rows are first saved, which the first reconcile with the server's
    /// libraries does. Mirrors the legacy fallback in `loadFromStorage`.
    static func hasStoredConfig(scope: String) -> Bool {
        UserDefaults.standard.data(forKey: storageKey(scope: scope)) != nil
            || UserDefaults.standard.data(forKey: legacyKey) != nil
    }

    static func loadFromStorage(scope: String) -> [HomeRowConfig] {
        let key = storageKey(scope: scope)
        // Migrate a pre-multi-server install: adopt the legacy global config if this server has no scoped one yet.
        let data = UserDefaults.standard.data(forKey: key)
            ?? UserDefaults.standard.data(forKey: legacyKey)
        guard let data else {
            return HomeRowConfig.defaultConfig()
        }
        // Lossy decode via JSONSerialization: stored configs may reference retired row types, and a plain decode fails the whole array on the first unknown raw value, silently resetting every customization.
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return HomeRowConfig.defaultConfig()
        }
        var result: [HomeRowConfig] = []
        for item in raw {
            guard let typeRaw = item["type"] as? String,
                  let type = HomeRowType(rawValue: typeRaw),
                  let isEnabled = item["isEnabled"] as? Bool,
                  let sortOrder = item["sortOrder"] as? Int
            else { continue }
            // libraryLatest rows require a libraryID; skip malformed ones.
            let libraryID = item["libraryID"] as? String
            if type == .libraryLatest, libraryID == nil { continue }
            result.append(
                HomeRowConfig(
                    type: type,
                    isEnabled: isEnabled,
                    sortOrder: sortOrder,
                    libraryID: libraryID,
                    libraryName: item["libraryName"] as? String,
                    collectionType: item["collectionType"] as? String,
                    customTitle: (item["customTitle"] as? String).flatMap(sanitizedTitle)
                )
            )
        }
        // Backfill newly-added static row types (never libraryLatest).
        var nextOrder = (result.map(\.sortOrder).max() ?? -1) + 1
        for type in HomeRowType.allCases where type != .libraryLatest
            && !result.contains(where: { $0.type == type }) {
            result.append(HomeRowConfig(type: type, isEnabled: type.defaultEnabled, sortOrder: nextOrder))
            nextOrder += 1
        }
        return result
    }

    static func saveToStorage(_ configs: [HomeRowConfig], scope: String) {
        guard let data = try? JSONEncoder().encode(configs) else { return }
        UserDefaults.standard.set(data, forKey: storageKey(scope: scope))
    }

    /// Raw stored JSON for cloud sync; kept opaque so the lossy-decode
    /// forward compatibility in loadFromStorage is preserved end to end.
    static func rawConfigData(scope: String) -> Data? {
        UserDefaults.standard.data(forKey: storageKey(scope: scope))
    }

    static func setRawConfigData(_ data: Data, scope: String) {
        UserDefaults.standard.set(data, forKey: storageKey(scope: scope))
    }

    // MARK: Watchlist

    private static func autoRemoveWatchedMoviesKey(scope: String) -> String {
        "homeAutoRemoveWatchedMovies.\(scope)"
    }

    static func autoRemoveWatchedMovies(scope: String) -> Bool {
        UserDefaults.standard.object(forKey: autoRemoveWatchedMoviesKey(scope: scope)) as? Bool ?? true
    }

    static func setAutoRemoveWatchedMovies(_ enabled: Bool, scope: String) {
        UserDefaults.standard.set(enabled, forKey: autoRemoveWatchedMoviesKey(scope: scope))
    }

    // MARK: Merge Continue Watching + Up Next

    private static func mergeKey(scope: String) -> String {
        "homeMergeCWNextUp.\(scope)"
    }

    /// Combined row (upstream #15): when on, Continue Watching carries Next Up (resume first) and the separate Up Next row drops. Per profile scope (serverID:userID; a bare serverID addresses the rows from before per-profile settings), default off.
    static func mergeContinueWatchingNextUp(scope: String) -> Bool {
        UserDefaults.standard.bool(forKey: mergeKey(scope: scope))
    }

    static func setMergeContinueWatchingNextUp(_ value: Bool, scope: String) {
        UserDefaults.standard.set(value, forKey: mergeKey(scope: scope))
    }

    // MARK: Enable Rewatching in Next Up

    private static func rewatchingKey(scope: String) -> String {
        "homeRewatchNextUp.\(scope)"
    }

    /// EnableRewatching for /Shows/NextUp (upstream #19): keeps surfacing the next episode after a series is fully watched. Home Next Up row (standalone + merged path). Per profile scope (serverID:userID; a bare serverID addresses the rows from before per-profile settings), default off.
    static func enableRewatchingNextUp(scope: String) -> Bool {
        UserDefaults.standard.bool(forKey: rewatchingKey(scope: scope))
    }

    static func setEnableRewatchingNextUp(_ value: Bool, scope: String) {
        UserDefaults.standard.set(value, forKey: rewatchingKey(scope: scope))
    }

    // MARK: Collection grouping in the library grids

    private static func collectionGroupingKey(scope: String) -> String {
        "libraryCollectionGrouping.\(scope)"
    }

    /// Whether the My Media grids fold a BoxSet's movies into one collection tile (upstream #44). Per profile scope, mirroring the server-wide Jellyfin option it defers to; default `.system` (follow the server).
    static func collectionGrouping(scope: String) -> CollectionGrouping {
        CollectionGrouping(
            storedValue: UserDefaults.standard.string(forKey: collectionGroupingKey(scope: scope))
        )
    }

    static func setCollectionGrouping(_ value: CollectionGrouping, scope: String) {
        UserDefaults.standard.set(value.rawValue, forKey: collectionGroupingKey(scope: scope))
    }
}
