import SwiftUI

struct CatalogSearchButton: View {
    let action: () -> Void

    private var diameter: CGFloat {
        #if os(iOS)
        MobileTabProfileControls.diameter
        #elseif os(tvOS)
        TVProfileButton.diameter
        #else
        ActiveUserBadge.height
        #endif
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: diameter * 0.39, weight: .semibold))
                #if os(tvOS)
                .tvIconButtonFace(diameter: diameter)
                #else
                .foregroundStyle(.primary)
                .frame(width: diameter, height: diameter)
                .glassEffect(.regular.interactive(), in: .circle)
                #endif
        }
        #if os(tvOS)
        .tvIconButtonStyle()
        #else
        .buttonStyle(.plain)
        #endif
        .contentShape([.interaction, .accessibility], Circle())
        .accessibilityLabel(Text("catalog.search.title"))
        .accessibilityIdentifier("catalog.search")
    }
}

struct CatalogSearchView: View {
    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState
    @Environment(\.dismiss) private var dismissSearch
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.pageBackground) private var pageBackground

    @State private var query = ""
    @State private var request: PageRequest?
    @State private var results: SeerrSearchResults?
    @State private var errorMessage: String?
    @State private var destination: Destination?
    #if os(iOS)
    @State private var isEditing = false
    #endif

    private struct PageRequest: Equatable {
        let query: String
        let page: Int
    }

    private enum Destination: Hashable, Identifiable {
        case media(SeerrMedia)
        case person(PersonRoute)

        var id: String {
            switch self {
            case .media(let media): media.stableKey
            case .person(let person): "person-\(person.id)"
            }
        }
    }

    private var metrics: LayoutMetrics { LayoutMetrics.current(sizeClass) }
    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasMore: Bool {
        guard let results else { return false }
        return results.page < results.totalPages
    }

    private var input: Binding<String> {
        Binding(get: { query }, set: { value in
            if value.contains("://") {
                request = nil
                results = nil
                if let link = SharedTitleLink.pasted(value) {
                    query = ""
                    dismissSearch()
                    appState.openExternalDestination(.sharedTitle(link))
                } else {
                    query = value
                    errorMessage = String(localized: "share.title.invalid")
                }
                return
            }
            let previous = term
            query = value
            guard term != previous else { return }
            results = nil
            errorMessage = nil
            request = term.count >= 2 ? PageRequest(query: term, page: 1) : nil
        })
    }

    var body: some View {
        VStack(spacing: 12) {
            #if os(iOS)
            if !MobileBrowseHeader.usesToolbar {
                MobileBrowseHeader(title: Text("catalog.search.title"))
                    .padding(.horizontal, metrics.rowInset)
            }
            MobileGlassSearchField(text: input, isEditing: $isEditing,
                                   placeholder: String(localized: "search.placeholder"),
                                   accessibilityID: "catalog.search.query")
                .padding(.horizontal, metrics.rowInset)
                .onAppear { if query.isEmpty { isEditing = true } }
            resultsScroll
                .scrollDismissesKeyboard(.interactively)
            #elseif os(tvOS)
            resultsScroll
                .searchable(text: input, prompt: Text("search.placeholder"))
                .autocorrectionDisabled()
                .focusSection()
            #else
            heading
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                SearchTextField(text: input, placeholder: String(localized: "search.placeholder"))
                    .accessibilityIdentifier("catalog.search.query")
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
            .glassEffect(.regular, in: .capsule)
            .padding(.horizontal, metrics.rowInset)
            resultsScroll
            #endif
        }
        .padding(.top, 8)
        .background { pageBackground.ignoresSafeArea() }
        #if os(iOS)
        .mobileBrowseNavigation(title: Text("catalog.search.title"))
        #endif
        .task(id: request) { [request] in
            if let request { await load(request) }
        }
        .detailDestination(item: $destination) { entry in
            switch entry {
            case .media(let media):
                #if os(tvOS)
                CatalogDetailView(media: media, opensLibraryDetail: true)
                #else
                CatalogDetailView(media: media)
                #endif
            case .person(let route):
                PersonDetailView(route: route)
            }
        }
    }

    private var heading: some View {
        Text("catalog.search.title")
            .font(.largeTitle.bold())
            .accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, metrics.rowInset)
    }

    private var resultsScroll: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 20) {
                    #if os(tvOS)
                    heading
                        .accessibilityIdentifier("catalog.search.heading")
                    #endif
                    if let results, !results.media.isEmpty {
                        posters(results.media, viewportWidth: geometry.size.width)
                    }
                    if let results, !results.people.isEmpty {
                        MediaCastRow(title: "search.section.people", members: results.people.map(castMember)) {
                            open(.person(PersonRoute(member: $0)))
                        }
                    }
                    status
                }
                .frame(maxWidth: .infinity)
                .padding(.bottom, 24)
            }
            #if os(tvOS)
            .scrollDismissesKeyboard(.immediately)
            #endif
        }
    }

    private func posters(_ items: [SeerrMedia], viewportWidth: CGFloat) -> some View {
        let spacing = metrics.itemSpacing
        let available = max(1, viewportWidth - 2 * metrics.rowInset)
        let count = max(1, Int((available + spacing) / (metrics.gridMinimum + spacing)))
        let width = (available - CGFloat(count - 1) * spacing) / CGFloat(count)
        let columns = Array(repeating: GridItem(.fixed(width), spacing: spacing), count: count)
        return LazyVGrid(columns: columns, spacing: spacing) {
            ForEach(items, id: \.stableKey) { media in
                poster(media, width: width)
                    .accessibilityIdentifier("catalog.search.result.\(media.stableKey)")
            }
        }
        .padding(.horizontal, metrics.rowInset)
        .focusSectionCompat()
    }

    @ViewBuilder
    private func poster(_ media: SeerrMedia, width: CGFloat) -> some View {
        #if os(iOS)
        Button {
            open(.media(media))
        } label: {
            SeerrMediaCard(media: media, artworkWidth: width)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #else
        FocusableCard(action: { open(.media(media)) }, exposesButtonSemantics: true) { focused in
            SeerrMediaCard(media: media, isFocused: focused, artworkWidth: width)
        }
        #endif
    }

    private func castMember(_ person: SeerrPersonSearchResult) -> CastMember {
        let portrait = PersonPortrait(tmdbPath: person.profilePath)
        let url = portrait?.imageURL(jellyfin: dependencies.jellyfinImageService, maxWidth: metrics.castImageWidth,
                                     seerr: dependencies.seerrImageURLs)
        return CastMember(id: String(person.id), name: person.name, role: person.knownForSummary, imageURL: url,
                          personID: person.id, jellyfinPersonID: nil,
                          confirmedName: PersonName.usesRussian ? PersonName.russianSpelling(in: [person.name]) : nil,
                          portrait: portrait)
    }

    @ViewBuilder
    private var status: some View {
        if request != nil {
            ProgressView().padding(24)
        } else if let errorMessage {
            ContentUnavailableView {
                Label("catalog.browse.unavailable", systemImage: "wifi.exclamationmark")
            } description: {
                Text(errorMessage)
            } actions: {
                pageButton("home.retry")
            }
        } else if term.count == 1 {
            ContentUnavailableView("search.mobile.enterMore", systemImage: "magnifyingglass")
        } else {
            if let results, results.media.isEmpty, results.people.isEmpty {
                ContentUnavailableView.search(text: term)
            }
            if hasMore { pageButton("catalog.browse.loadMore") }
        }
    }

    private func pageButton(_ title: LocalizedStringKey) -> some View {
        Button(title) {
            errorMessage = nil
            request = PageRequest(query: term, page: (results?.page ?? 0) + 1)
        }
        .buttonStyle(.glass)
        .tint(.primary)
    }

    private func open(_ destination: Destination) {
        #if os(iOS)
        isEditing = false
        #endif
        self.destination = destination
    }

    private func load(_ request: PageRequest) async {
        defer { if !Task.isCancelled, self.request == request { self.request = nil } }
        do {
            if request.page == 1 { try await Task.sleep(for: .milliseconds(400)) }
            try Task.checkCancellation()
            let response = try await dependencies.seerrSearchService.search(query: request.query, page: request.page)
            try Task.checkCancellation()
            guard self.request == request else { return }

            var media = results?.media ?? []
            var people = results?.people ?? []
            var mediaIDs = Set(media.map(\.stableKey))
            var peopleIDs = Set(people.map(\.id))
            media += response.media.filter { mediaIDs.insert($0.stableKey).inserted }
            people += response.people.filter { peopleIDs.insert($0.id).inserted }
            results = SeerrSearchResults(page: request.page, totalPages: response.totalPages,
                                         totalResults: response.totalResults, media: media, people: people)
        } catch {
            guard !Task.isCancelled, self.request == request else { return }
            errorMessage = ErrorText.user(for: error)
        }
    }
}
