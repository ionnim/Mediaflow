import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Person page: photo, biography, the person's own library titles, then the TMDB filmography.
/// A filmography tap routes to Jellyfin detail when the library owns the title, else to Seerr
/// detail to request it. Without Seerr the page keeps its Jellyfin half (upstream #57).
struct PersonDetailView: View {
    let route: PersonRoute

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.serverSession) private var serverSessionOverride
    /// The item's own server in a combined Home, the active one otherwise (upstream #85).
    private var session: ServerSession { .forDetail(serverSessionOverride, dependencies) }
    private var sessionUserID: String? { session.detailUserID(appState: appState) }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var hSizeClass

    @State private var viewModel: PersonDetailViewModel?

    @State private var navigateToJellyfinItem: JellyfinItem?
    @State private var navigateToCredit: PersonFilmographyEntry?

    #if os(iOS)
    @Environment(\.pageBackground) private var pageBackground
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.verticalSizeClass) private var vSizeClass
    @Environment(\.detailCoverStack) private var coverStack
    @State private var showsBiography = false
    #elseif os(tvOS)
    @State private var gridCredit: PersonFilmographyEntry?
    #endif
    #if os(iOS) || os(tvOS)
    @State private var selectedShelf: LibraryShelf?

    private enum LibraryShelf: String, Identifiable {
        case movies, series, episodes

        var id: Self { self }
        var title: LocalizedStringKey {
            switch self {
            case .movies: "search.mobile.movies"
            case .series: "person.library.series.short"
            case .episodes: "player.episodes"
            }
        }
        var subtitle: LocalizedStringKey {
            switch self {
            case .movies: "person.library.movies.subtitle"
            case .series: "person.library.series.subtitle"
            case .episodes: "person.library.episodes.subtitle"
            }
        }
        func items(in library: PersonLibraryResults) -> [JellyfinItem] {
            switch self {
            case .movies: library.movies
            case .series: library.series
            case .episodes: library.episodes
            }
        }
    }
    #endif

    private var metrics: LayoutMetrics { LayoutMetrics.current(hSizeClass) }
    // On TV wait for a stable focus target. Elsewhere the header, biography and local titles
    // can appear while the catalog is still resolving credits.
    private var canShowContent: Bool {
        guard let viewModel else { return false }
        #if os(tvOS)
        return !viewModel.isLoading || (viewModel.profile != nil && !viewModel.library.isEmpty)
        #else
        return !viewModel.isLoading || viewModel.profile != nil || viewModel.biography != nil || !viewModel.library.isEmpty
        #endif
    }

    private var contentInset: CGFloat {
        #if os(iOS) || os(tvOS)
        metrics.rowInset
        #else
        hSizeClass == .compact ? metrics.gridInset : 80
        #endif
    }

    #if os(macOS)
    private var columns: [GridItem] {
        [GridItem(
            .adaptive(minimum: metrics.gridColumnMinimum(
                cardScale: dependencies.appearancePreferences.cardScale)),
            spacing: metrics.gridSpacing
        )]
    }
    #endif

    var body: some View {
        page
        .navigationDestination(item: $navigateToJellyfinItem) { item in
            DetailRouterView(item: item)
                .detailCoverPush()
        }
        .navigationDestination(item: $navigateToCredit) { credit in
            creditDetail(credit)
                .detailCoverPush()
        }
        #if os(iOS) || os(tvOS)
        .navigationDestination(item: $selectedShelf) { shelf in
            if let viewModel {
                MobileJellyfinShelfPage(
                    title: Text(shelf.title),
                    items: shelf.items(in: viewModel.library),
                    imageURL: posterURL,
                    showsSeriesArtwork: shelf == .episodes
                )
                .detailCoverPush(hidesTabBar: false)
            }
        }
        #endif
        #if os(iOS)
        .sheet(isPresented: $showsBiography) {
            if let biography = viewModel?.biography {
                PersonBiographySheet(biography: biography)
            }
        }
        #endif
        .environment(\.serverSession, session)
        .task { await bootstrap() }
    }

    @ViewBuilder
    private var page: some View {
        #if os(iOS)
        mobilePage
        #else
        desktopPage
            .themedStaticBackground()
            .hidesShellTabBar()
        #endif
    }

    #if os(iOS)
    private var usesTabletLayout: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private var mobilePage: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if usesTabletLayout {
                        tabletHeader(width: geometry.size.width, topInset: geometry.safeAreaInsets.top)
                    } else {
                        mobileHeader(width: geometry.size.width, topInset: geometry.safeAreaInsets.top)
                    }

                    if let viewModel, canShowContent {
                        if let errorMessage = viewModel.errorMessage {
                            errorState(message: errorMessage)
                                .padding(.top, 24)
                        } else {
                            VStack(alignment: .leading, spacing: 24) {
                                if let biography = viewModel.biography {
                                    biographyPreview(biography)
                                }
                                librarySections(viewModel.library)
                                filmographyContent(viewModel)
                            }
                            .padding(.top, 16)
                        }
                    }
                }
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
            .scrollEdgeEffectHidden(true, for: .top)
            .ignoresSafeArea(.container, edges: .top)
            .overlay(alignment: .topLeading) {
                if !usesTabletLayout && coverStack?.isPushed != false {
                    mobileCircle("chevron.backward", font: .title3.weight(.medium)) { dismiss() }
                        .accessibilityLabel(Text("common.back"))
                        .padding(.leading, contentInset)
                        .padding(.top, 4)
                }
            }
        }
        .background { pageBackground.ignoresSafeArea() }
        .modifier(PersonNavigation(usesToolbar: usesTabletLayout))
        .accessibilityAction(.escape) { dismiss() }
    }

    private struct PersonNavigation: ViewModifier {
        let usesToolbar: Bool

        func body(content: Content) -> some View {
            if usesToolbar {
                content.titleDetailChrome(takesPriorityOverScrolling: true)
            } else {
                content.toolbar(.hidden, for: .navigationBar)
                    .restoresEdgeSwipeBack(takesPriorityOverScrolling: true)
            }
        }
    }

    private func tabletHeader(width: CGFloat, topInset: CGFloat) -> some View {
        let diameter = min(200, width * 0.38)
        return VStack(spacing: 16) {
            circularPortrait(diameter: diameter, imageWidth: ImageWidth.fullBleed)
                .accessibilityHidden(true)
            HStack(spacing: 14) {
                mobileName
                    .multilineTextAlignment(.center)
                mobileFavorite
            }
        }
        .padding(.horizontal, contentInset)
        .padding(.top, topInset + 16)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
    }

    private func mobileHeader(width: CGFloat, topInset: CGFloat) -> some View {
        let portrait = hSizeClass == .compact && vSizeClass != .compact
        let height = portrait ? width * 1.48 : min(450, width * 0.53)
        let heroBackground = colorScheme == .dark ? pageBackground : Color(white: 0.12)

        return HStack(alignment: .center, spacing: 14) {
            mobileName
                .foregroundStyle(.white)
            mobileFavorite
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, contentInset)
        .padding(.top, topInset + 54)
        .padding(.bottom, 16)
        .frame(minHeight: height, alignment: .bottomLeading)
        .background {
            GeometryReader { geometry in
                let artworkWidth = portrait ? width : min(width * 0.58, geometry.size.height)
                portraitArtwork(maxWidth: ImageWidth.fullBleed) { image in
                    image.resizable().scaledToFill()
                        .frame(width: artworkWidth, height: geometry.size.height, alignment: .top)
                        .clipped()
                } placeholder: {
                    (colorScheme == .dark ? pageBackground : Color.Theme.surface).overlay {
                        Image(systemName: "person.fill")
                            .font(.system(size: 72))
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(width: artworkWidth, height: geometry.size.height)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .background(heroBackground)
                .overlay {
                    if !portrait {
                        LinearGradient(colors: [heroBackground, .clear], startPoint: .center, endPoint: .trailing)
                    }
                }
                .overlay(alignment: .bottom) {
                    LinearGradient(colors: [.clear, .black.opacity(0.82)], startPoint: .top, endPoint: .bottom)
                        .frame(height: min(164, geometry.size.height * 0.5))
                }
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
    }

    private var mobileName: some View {
        headingLabel
            .font(.largeTitle.bold())
            .lineLimit(2)
            .minimumScaleFactor(0.75)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("person-detail.heading")
    }

    private var mobileFavorite: some View {
        mobileCircle(favoriteSymbol) {
            Task { await viewModel?.toggleFavorite() }
        }
        .frame(width: 44, height: 44)
        .disabled(!canToggleFavorite)
        .opacity(showsFavorite ? 1 : 0)
        .accessibilityHidden(!showsFavorite)
        .accessibilityLabel(Text(favoriteLabel))
        .accessibilityIdentifier("person-detail.favorite")
    }

    @ViewBuilder
    private func mobileCircle(_ symbol: String, font: Font = .body.weight(.semibold),
                              action: @escaping () -> Void) -> some View {
        if usesTabletLayout {
            Button(action: action) {
                TitleDetailCircle(symbol: symbol, diameter: 44, font: font, symbolColor: .primary)
                    .glassEffect(.regular.interactive(), in: .circle)
            }
            .buttonStyle(.plain)
        } else {
            Button(action: action) {
                TitleDetailCircle(symbol: symbol, diameter: 44, font: font)
            }
            .detailArtworkGlass()
        }
    }

    private func biographyPreview(_ biography: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("person.biography")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            HStack(alignment: .bottom, spacing: 10) {
                Text(verbatim: biography)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button { showsBiography = true } label: {
                    Text("detail.title.more")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .frame(minHeight: 34)
                        .glassEffect(.regular.interactive(), in: .capsule)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("person-detail.biography")
            }
        }
        .padding(.horizontal, contentInset)
    }
    #else
    private var desktopPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                header(viewModel?.profile)
                    .padding(.horizontal, contentInset)
                if let viewModel, canShowContent {
                    if let error = viewModel.errorMessage {
                        errorState(message: error)
                    } else {
                        desktopSections(viewModel)
                    }
                } else {
                    #if os(tvOS)
                    ProgressView()
                        .focusableSurface()
                        .onExitCommand { dismiss() }
                        .frame(maxWidth: .infinity)
                    #endif
                }
            }
            .padding(.vertical, hSizeClass == .compact ? 24 : 60)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func desktopSections(_ viewModel: PersonDetailViewModel) -> some View {
        if let bio = viewModel.biography {
            VStack(alignment: .leading, spacing: 8) {
                Text("person.biography")
                    .font(.title3)
                    .fontWeight(.semibold)
                #if os(tvOS)
                ExpandableTextBox(text: bio, showsMaterialBackground: false)
                    .accessibilityIdentifier("person-detail.biography")
                #else
                ExpandableTextBox(text: bio)
                #endif
            }
            .padding(.horizontal, contentInset)
        }
        librarySections(viewModel.library)
        filmographyContent(viewModel)
        #if os(tvOS)
        if viewModel.library.isEmpty, viewModel.filmography.isEmpty,
           viewModel.biography == nil, !showsFavorite {
            Button("common.back") { dismiss() }
                .buttonStyle(.glass)
                .tint(.primary)
                .frame(maxWidth: .infinity)
        }
        #endif
    }

    private func header(_ profile: PersonProfile?) -> some View {
        #if os(tvOS)
        VStack(spacing: 18) {
            circularPortrait(diameter: 220, imageWidth: ImageWidth.fullBleed)
                .accessibilityHidden(true)
            HStack(spacing: 22) {
                headingLabel
                    .font(.largeTitle.bold())
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("person-detail.heading")
                Button { Task { await viewModel?.toggleFavorite() } } label: {
                    TitleDetailCircle(symbol: favoriteSymbol)
                }
                .tvIconButtonStyle()
                .disabled(!canToggleFavorite)
                .opacity(showsFavorite ? 1 : 0)
                .accessibilityHidden(!showsFavorite)
                .accessibilityLabel(Text(favoriteLabel))
                .accessibilityAddTraits(viewModel?.isFavorite == true ? .isSelected : [])
                .accessibilityIdentifier("person-detail.favorite")
            }
            if let dept = profile?.knownForDepartment, !dept.isEmpty {
                Text(verbatim: dept).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .focusSection()
        #else
        let photoSide: CGFloat = hSizeClass == .compact ? 140 : 200
        let photo = circularPortrait(diameter: photoSide)

        let nameBlock = VStack(alignment: .leading, spacing: 8) {
            headingLabel
                .font(.largeTitle)
                .fontWeight(.bold)
            if let dept = profile?.knownForDepartment, !dept.isEmpty {
                Text(verbatim: "\(String(localized: "person.knownFor", defaultValue: "Known for")): \(dept)")
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }
        }

        return Group {
            if hSizeClass == .compact {
                VStack(alignment: .leading, spacing: 16) {
                    photo
                    nameBlock
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(alignment: .top, spacing: 32) {
                    photo
                    nameBlock
                    Spacer(minLength: 0)
                }
            }
        }
        #endif
    }
    #endif

    /// The person's own titles, above the filmography because a title already in the library beats
    /// one that would have to be requested. Each row appears only when it has something to show.
    @ViewBuilder
    private func librarySections(_ library: PersonLibraryResults) -> some View {
        #if os(iOS) || os(tvOS)
        ForEach([LibraryShelf.movies, .series, .episodes]) { shelf in
            let items = shelf.items(in: library)
            if !items.isEmpty { mobileLibraryRow(shelf, items: items) }
        }
        #else
        if !library.movies.isEmpty {
            HorizontalMediaRow(
                title: "person.library.movies",
                items: library.movies,
                imageURLProvider: posterURL,
                onItemSelected: { navigateToJellyfinItem = $0 },
                inset: contentInset,
                subtitle: "person.library.movies.subtitle"
            )
        }
        if !library.series.isEmpty {
            HorizontalMediaRow(
                title: "person.library.series",
                items: library.series,
                imageURLProvider: posterURL,
                onItemSelected: { navigateToJellyfinItem = $0 },
                inset: contentInset,
                subtitle: "person.library.series.subtitle"
            )
        }
        if !library.episodes.isEmpty {
            HorizontalMediaRow(
                title: "player.episodes",
                items: library.episodes,
                imageURLProvider: posterURL,
                onItemSelected: { navigateToJellyfinItem = $0 },
                showsSeriesArtwork: true,
                inset: contentInset,
                presentation: .artworkOnly,
                subtitle: "person.library.episodes.subtitle"
            )
        }
        #endif
    }

    #if os(iOS) || os(tvOS)
    private func mobileLibraryRow(_ shelf: LibraryShelf, items: [JellyfinItem]) -> some View {
        HorizontalMediaRow(
            title: shelf.title,
            items: items,
            imageURLProvider: posterURL,
            onItemSelected: { navigateToJellyfinItem = $0 },
            showsSeriesArtwork: shelf == .episodes,
            presentation: .artworkOnly,
            subtitle: shelf.subtitle,
            onOpenSection: { selectedShelf = shelf }
        )
    }
    #endif

    @ViewBuilder
    private func filmographyContent(_ viewModel: PersonDetailViewModel) -> some View {
        if viewModel.isLoading {
            ProgressView().frame(maxWidth: .infinity)
        } else {
            switch viewModel.filmographyState {
            case .loaded:
                filmographySection(viewModel.filmography)
            case .unavailable(let message):
                filmographyNotice(message)
                    .padding(.horizontal, contentInset)
            case .hidden:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private func filmographySection(_ filmography: [PersonFilmographyEntry]) -> some View {
        #if os(iOS) || os(tvOS)
        if filmography.isEmpty {
            filmographyNotice(String(localized: "person.noTitles"))
                .padding(.horizontal, contentInset)
        } else {
            let title = Text("person.filmography")
            VStack(alignment: .leading, spacing: 9) {
                NavigationLink {
                    MobileHomeArtworkGrid(title: title, style: .poster) { size in
                        ForEach(filmography) { credit in
                            #if os(tvOS)
                            FocusableCard(action: { gridCredit = credit }, exposesButtonSemantics: true) { focused in
                                creditCard(credit, isFocused: focused, presentation: .artworkOnly, size: size)
                            }
                            #else
                            NavigationLink {
                                creditDetail(credit).detailCoverPush()
                            } label: {
                                creditCard(credit, isFocused: false, presentation: .artworkOnly, size: size)
                            }
                            .buttonStyle(.plain)
                            #endif
                        }
                    }
                    #if os(tvOS)
                    .navigationDestination(item: $gridCredit) { credit in
                        creditDetail(credit).detailCoverPush()
                    }
                    #endif
                    .detailCoverPush(hidesTabBar: false)
                } label: {
                    MediaRowHeading(title: title, subtitle: "person.filmography.subtitle", showsChevron: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                #if os(tvOS)
                .buttonStyle(SectionHeadingButtonStyle())
                .accessibilityIdentifier("person-detail.filmography")
                #else
                .buttonStyle(.plain)
                #endif
                .padding(.horizontal, contentInset)

                #if os(tvOS)
                let rowInset = metrics.rowVerticalPadding
                #else
                let rowInset: CGFloat = 2
                #endif
                RowScrollView(leading: contentInset, trailing: contentInset, vertical: rowInset) {
                    LazyHStack(spacing: metrics.itemSpacing) {
                        ForEach(filmography.prefix(MobileBrowse.posterPreviewLimit)) { credit in
                            FocusableCard(action: { navigateToCredit = credit }, exposesButtonSemantics: true) { focused in
                                creditCard(credit, isFocused: focused, presentation: .artworkOnly)
                            }
                        }
                    }
                }
                .focusSectionCompat()
            }
        }
        #else
        VStack(alignment: .leading, spacing: 16) {
            MediaRowHeading(title: Text("person.filmography"), subtitle: "person.filmography.subtitle")

            if filmography.isEmpty {
                VStack(alignment: .leading, spacing: 16) {
                    Text("person.noTitles")
                        .foregroundStyle(.secondary)
                    Button {
                        dismiss()
                    } label: {
                        Text("common.back")
                            .padding(.horizontal, 24)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(SettingsTileButtonStyle())
                }
            } else {
                // .leading so a short last row keeps the left edge the rows above have.
                LazyVGrid(columns: columns, alignment: .leading, spacing: metrics.gridSpacing) {
                    ForEach(filmography) { credit in
                        FocusableCard {
                            navigateToCredit = credit
                        } content: { focused in
                            creditCard(credit, isFocused: focused, presentation: .standard)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, contentInset)
        #endif
    }

    @ViewBuilder
    private func creditCard(
        _ credit: PersonFilmographyEntry,
        isFocused: Bool,
        presentation: MediaCardPresentation,
        size: CGSize? = nil
    ) -> some View {
        switch credit {
        case .library(let item):
            let poster = posterURL(item)
            MediaCard(item: item, imageURL: poster, isFocused: isFocused,
                      presentation: presentation, artworkSize: size)
                .overlay(alignment: .bottom) {
                    if poster == nil, presentation == .artworkOnly {
                        posterPlaceholderTitle(item.name)
                    }
                }
        case .catalog(let media):
            SeerrMediaCard(media: media, isFocused: isFocused, presentation: presentation, artworkWidth: size?.width)
                .overlay(alignment: .bottom) {
                    if media.posterPath == nil, presentation == .artworkOnly {
                        posterPlaceholderTitle(media.displayTitle)
                    }
                }
        }
    }

    private func posterPlaceholderTitle(_ name: String) -> some View {
        Text(verbatim: name)
            .font(.caption.weight(.medium))
            .foregroundStyle(.white.opacity(0.9))
            .multilineTextAlignment(.center)
            .lineLimit(3)
            .padding(8)
            .accessibilityHidden(true)
    }

    /// Seerr is connected and still had nothing to give. Naming the reason keeps the page from
    /// reading like an app that cannot show a filmography at all (upstream #143).
    private func filmographyNotice(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            MediaRowHeading(title: Text("person.filmography"), subtitle: "person.filmography.subtitle")
            Text(message)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func errorState(message: String) -> some View {
        VStack(spacing: 20) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text(message)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 600)
            HStack(spacing: 16) {
                Button {
                    Task { await reload() }
                } label: {
                    Text("home.retry")
                        .padding(.horizontal, 24)
                        .padding(.vertical, 10)
                }
                .buttonStyle(SettingsTileButtonStyle())
                Button {
                    dismiss()
                } label: {
                    Text("common.back")
                        .padding(.horizontal, 24)
                        .padding(.vertical, 10)
                }
                .buttonStyle(SettingsTileButtonStyle())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, contentInset)
    }

    // MARK: - Derived

    private var headingName: String? {
        viewModel?.headingName ?? route.confirmedName ?? (PersonName.usesRussian ? nil : route.name)
    }

    private var headingLabel: some View {
        let name = headingName
        let placeholder = route.name.isEmpty ? " " : route.name
        return Text(verbatim: name ?? placeholder)
            .redacted(reason: name == nil ? .placeholder : [])
            .accessibilityHidden(name == nil)
    }

    private var showsFavorite: Bool {
        sessionUserID != nil && (viewModel?.canFavorite == true
            || (route.jellyfinPersonID != nil && viewModel?.isLoading != false))
    }

    private var canToggleFavorite: Bool {
        showsFavorite && viewModel?.canFavorite == true && viewModel?.isUpdatingFavorite == false
    }
    private var favoriteSymbol: String { viewModel?.isFavorite == true ? "heart.fill" : "heart" }
    private var favoriteLabel: LocalizedStringKey { viewModel?.isFavorite == true ? "detail.unfavorite" : "detail.favorite" }

    private func circularPortrait(diameter: CGFloat, imageWidth: Int = ImageWidth.avatar) -> some View {
        portraitArtwork(maxWidth: imageWidth) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            ZStack {
                Circle().fill(.ultraThinMaterial)
                Text(headingName?.profileInitials ?? "")
                    .font(.largeTitle.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: diameter, height: diameter)
        .clipShape(Circle())
    }

    private var displayedPortrait: PersonPortrait? {
        if case .jellyfin = route.portrait { return route.portrait }
        return viewModel?.portrait
    }

    private func portraitArtwork<Content: View, Placeholder: View>(
        maxWidth: Int, @ViewBuilder content: @escaping (Image) -> Content,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) -> some View {
        let portrait = displayedPortrait
        let previewURL = portrait.flatMap { $0 == route.portrait ? route.portraitPreviewURL : nil }
        let url = portrait?.imageURL(
            jellyfin: dependencies.jellyfinImageService, serverID: session.server?.id,
            maxWidth: maxWidth, seerr: dependencies.seerrImageURLs, profileSize: .h632
        )
        return AsyncCachedImage(url: url, fallbackURL: url == previewURL ? nil : previewURL) { image in
            content(image)
        } placeholder: {
            // The thumbnail can fill the first frame while the same portrait loads at full size.
            if let previewURL, let image = ImageCache.shared.image(for: previewURL) {
                content(Image(platformImage: image))
            } else {
                placeholder()
            }
        }
    }

    private func posterURL(_ item: JellyfinItem) -> URL? {
        let sourced = session.server.map { item.stamped(serverID: $0.id) } ?? item
        if sourced.type == .episode, let seriesID = sourced.seriesId {
            return dependencies.jellyfinImageService.imageURL(
                itemID: seriesID, serverID: sourced.serverID, tag: sourced.seriesPrimaryImageTag,
                maxWidth: ImageWidth.card
            )
        }
        return dependencies.jellyfinImageService.posterURL(for: sourced)
    }

    // MARK: - Actions

    private func bootstrap() async {
        // Pushing a library title can cancel the first task while the filmography
        // is loading. Let the page finish when it appears again.
        if let viewModel {
            if viewModel.isLoading || viewModel.isResolvingPortrait || viewModel.isResolvingBiography { await reload() }
            return
        }
        let vm = PersonDetailViewModel(
            itemService: session.itemService,
            mediaService: dependencies.seerrMediaService,
            searchService: dependencies.seerrSearchService,
            // Deliberately not tied to the Catalog tab: hiding it silently dropped the filmography, which read as a missing feature (upstream #143).
            isSeerrConnected: appState.isSeerrConnected,
            userID: sessionUserID,
            serverID: session.server?.id ?? ""
        )
        #if !os(tvOS)
        if let profile = session.detailProfile(appState: appState) {
            vm.spotlightName = { [spotlight = dependencies.spotlight] person in
                await spotlight.russianName(for: person, profile: profile)
            }
        }
        #endif
        viewModel = vm
        await reload()
    }

    private func reload() async {
        await viewModel?.load(
            tmdbID: route.tmdbID,
            jellyfinPersonID: route.jellyfinPersonID,
            name: route.name,
            confirmedName: route.confirmedName,
            sourceTMDBID: route.sourceTMDBID,
            sourcePortrait: route.portrait
        )
    }

    @ViewBuilder
    private func creditDetail(_ credit: PersonFilmographyEntry) -> some View {
        switch credit {
        case .library(let item):
            DetailRouterView(item: item)
        case .catalog(let media):
            let status = media.mediaInfo?.status
            CatalogDetailView(media: media, opensLibraryDetail: status == .available || status == .partiallyAvailable)
        }
    }
}

#if os(iOS)
private struct PersonBiographySheet: View {
    let biography: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var hSizeClass

    var body: some View {
        let inset = LayoutMetrics.current(hSizeClass).rowInset
        VStack(spacing: 0) {
            DetailSheetHeader(title: "person.biography", onClose: { dismiss() })

            ScrollView {
                Text(verbatim: biography)
                    .lineSpacing(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, inset)
                    .padding(.vertical, 16)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("person-detail.full-biography")
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Material.detailSheet)
    }
}
#endif
