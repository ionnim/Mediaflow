import SwiftUI

struct PersonalChannelRefinementsView: View {
    let store: LibraryChannelStore
    let ideas: Set<PersonalChannelIdea>
    @Binding var refinements: PersonalChannelRefinements
    let onContinue: ([JellyfinItem]) -> Void

    @Environment(\.dependencies) private var dependencies
    @State private var catalog = PersonalChannelRefinementCatalog()
    @State private var loadedOptions: LoadKey?
    @State private var peoplePreviewDate: Date?
    @State private var studioDetails: (date: Date, items: [JellyfinItem])?
    @State private var creditMatches: (people: Set<String>, titles: Set<String>)?
    @State private var expanded: PersonalChannelRefinementSearch.Scope?
    @State private var didOpenSearch = false
    @State private var detailsFailed = false
    @State private var peoplePreviewFailed = false
    @State private var creditsFailed = false
    @State private var retry = 0

    var body: some View {
        let people = selectedPeople
        let waitingForCredits = !people.isEmpty && creditMatches?.people != people && !creditsFailed
        let matches = people.isEmpty || creditMatches?.people == people
            ? catalog.facets?.matching(store.pickerTitles, ideas: activeIdeas, refinements: refinements,
                               titlesCreditedToPeople: creditMatches?.titles) ?? []
            : []
        let key = LoadKey(date: store.pickerCatalogDate, ideas: activeIdeas, includesSearch: didOpenSearch, retry: retry)
        GeometryReader { area in
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    #if os(tvOS)
                    lookupButton
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .focusSection()
                    #endif
                    if catalog.facets != nil {
                        ForEach(PersonalChannelIdea.allCases.filter { activeIdeas.contains($0) }) { idea in
                            section(idea, options: catalog.options(for: idea), width: contentWidth(area.size.width))
                        }
                    } else if let error = store.errorMessage {
                        Text(error).foregroundStyle(.secondary)
                    } else {
                        ProgressView("Загрузка медиатеки…")
                    }
                    if detailsFailed || peoplePreviewFailed || creditsFailed {
                        Button("Повторить загрузку сведений", systemImage: "arrow.clockwise") { retry += 1 }
                    }
                }
                .frame(width: contentWidth(area.size.width), alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
            }
        }
        .safeAreaInset(edge: .bottom) { footer(matches, waitingForCredits: waitingForCredits) }
        .navigationTitle("Уточнить подборку")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        #if !os(tvOS)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                lookupButton
            }
        }
        #endif
        .task(id: key) { await loadOptions(key) }
        .task(id: key) { await loadPeoplePreview(key) }
        .task(id: CreditsKey(people: people, retry: retry)) { await loadCreditMatches(people) }
        .menuPresentation(item: $expanded, panel: .plain) { scope in
            if case .idea(let idea) = scope, let type = idea.titleType {
                PersonalChannelLibraryPicker(idea: idea, type: type, titles: store.pickerTitles.filter { $0.type == type },
                                             refinements: $refinements)
            } else {
                PersonalChannelRefinementSearch(scope: scope, catalog: catalog, ideas: ideas,
                                                profile: store.profile, refinements: $refinements)
            }
        }
    }

    private struct LoadKey: Equatable {
        let date: Date?
        let ideas: Set<PersonalChannelIdea>
        let includesSearch: Bool
        let retry: Int
    }

    private struct CreditsKey: Equatable {
        let people: Set<String>
        let retry: Int
    }

    private var activeIdeas: Set<PersonalChannelIdea> { refinements.activeIdeas(startingWith: ideas) }
    private var selectedPeople: Set<String> { activeIdeas.contains(.people) ? refinements.choices[.people, default: []] : [] }

    private func previewOptions(_ options: [PersonalChannelFacets.Option], for idea: PersonalChannelIdea,
                                limit: Int) -> [PersonalChannelFacets.Option] {
        let selected = refinements.choices[idea, default: []]
        let prefix = Array(options.prefix(limit))
        guard !selected.isEmpty, options.count > limit else { return prefix }
        let selectedBeyondPreview = options.dropFirst(limit).filter { selected.contains($0.id) }
        return Array((selectedBeyondPreview + prefix).prefix(limit))
    }

    private var lookupButton: some View {
        Button("Поиск по подборке", systemImage: "magnifyingglass") {
            didOpenSearch = true
            expanded = .all
        }
        .accessibilityIdentifier("personalChannels.refinements.search.all")
    }

    private func contentWidth(_ width: CGFloat) -> CGFloat {
        #if os(tvOS)
        max(1, min(width - 80, 1440))
        #else
        max(1, min(width - 32, 900))
        #endif
    }

    private func section(_ idea: PersonalChannelIdea, options: [PersonalChannelFacets.Option], width: CGFloat) -> some View {
        let limit = previewLimit(idea)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(idea == .years ? "Десятилетия" : idea.title).font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if idea == .people {
                    Button { expanded = .idea(idea) } label: {
                        Label("Поиск", systemImage: "magnifyingglass")
                            .labelStyle(.iconOnly)
                            #if os(tvOS)
                            .tvIconButtonFace(diameter: 56)
                            #endif
                    }
                    #if os(tvOS)
                    .tvIconButtonStyle()
                    #endif
                    .accessibilityLabel("Поиск актёров и режиссёров")
                    .accessibilityIdentifier("personalChannels.refinements.search.people")
                } else if idea.titleType != nil || options.count > limit {
                    Button("Смотреть все") { expanded = .idea(idea) }
                        .font(.subheadline)
                        .accessibilityIdentifier("personalChannels.refinements.search.\(idea.id)")
                }
            }
            .focusSectionCompat()

            if idea == .ratings {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 5), spacing: 8) {
                    ForEach(5...9, id: \.self) { rating in
                        PersonalChannelRefinementChip(title: "\(rating)+", selected: refinements.minimumRating == rating) {
                            refinements.minimumRating = rating
                        }
                        .accessibilityIdentifier("personalChannels.refinement.ratings.\(rating)")
                    }
                }
                .focusSectionCompat()
            } else if options.isEmpty {
                if (idea == .people && peoplePreviewDate == nil && !peoplePreviewFailed)
                    || (catalog.loadingCompanies && [.services, .studios].contains(idea)) {
                    ProgressView("Загрузка сведений…")
                } else {
                    Text("В медиатеке нет вариантов для этого фильтра.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else {
                PersonalChannelRefinementGrid(idea: idea, options: previewOptions(options, for: idea, limit: limit), width: width,
                                              serverID: store.profile.serverID, refinements: $refinements)
            }
        }
    }

    private func previewLimit(_ idea: PersonalChannelIdea) -> Int {
        switch idea {
        case .years, .ratings: .max
        case .studios, .genres: 4
        #if os(tvOS)
        case .people, .services, .movies, .shows: 6
        #else
        case .people: activeIdeas.count > 1 ? 3 : 6
        case .services: activeIdeas.count > 1 ? 3 : 6
        case .movies, .shows: 3
        #endif
        }
    }

    private func footer(_ matches: [JellyfinItem], waitingForCredits: Bool) -> some View {
        HStack(spacing: 12) {
            if waitingForCredits {
                ProgressView("Поиск названий…").font(.subheadline)
            } else if creditsFailed && !selectedPeople.isEmpty {
                Text("Не удалось загрузить фильмографию").font(.subheadline).foregroundStyle(.secondary)
            } else if refinements.hasSelection(in: activeIdeas), catalog.facets != nil {
                let movies = matches.lazy.filter { $0.type == .movie }.count
                let shows = matches.count - movies
                Text(matches.isEmpty ? "Нет совпадений" : "Фильмы \(movies) · Сериалы \(shows)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("personalChannels.refinements.count")
            }
            Spacer()
            PersonalChannelContinueButton { onContinue(matches) }
                .disabled(matches.isEmpty)
                .accessibilityIdentifier("personalChannels.refinements.next")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(.regularMaterial)
        .focusSectionCompat()
    }

    private func loadOptions(_ key: LoadKey) async {
        guard let date = key.date, loadedOptions != key else { return }
        let items = store.pickerTitles
        let favorites = store.pickerFavorites
        let catalogIdeas = key.ideas.subtracting([.people]).union(key.includesSearch ? [.movies, .shows, .studios, .services] : [])
        let needsDetails = !catalogIdeas.isDisjoint(with: [.studios, .services])
        let savedDetails = studioDetails.flatMap { $0.date == date ? $0.items : nil }
        catalog.loadingCompanies = needsDetails && savedDetails == nil
        detailsFailed = false
        catalog.facets = PersonalChannelFacets(items: items, details: savedDetails ?? [], ideas: catalogIdeas, favorites: favorites)
        guard catalog.loadingCompanies else { loadedOptions = key; return }
        defer { if !Task.isCancelled { catalog.loadingCompanies = false } }
        do {
            let details = try await store.loadPickerStudios(using: dependencies.jellyfinLibraryService)
            guard !Task.isCancelled else { return }
            studioDetails = (date, details)
            catalog.facets = PersonalChannelFacets(items: items, details: details, ideas: catalogIdeas, favorites: favorites)
            loadedOptions = key
        } catch {
            if !Task.isCancelled { detailsFailed = true }
        }
    }

    private func loadPeoplePreview(_ key: LoadKey) async {
        guard key.ideas.contains(.people) || key.includesSearch,
              let date = key.date, peoplePreviewDate != date else { return }
        peoplePreviewFailed = false
        do {
            let sample = try await store.loadPickerPeoplePreview(using: dependencies.jellyfinLibraryService)
            guard !Task.isCancelled else { return }
            let visible = Set(store.pickerTitles.map(\.id))
            let options = PersonalChannelFacets(items: sample.filter { visible.contains($0.id) }, ideas: [.people])
            catalog.peoplePreview = options.options[.people] ?? []
            peoplePreviewDate = date
        } catch {
            if !Task.isCancelled { peoplePreviewFailed = true }
        }
    }

    private func loadCreditMatches(_ people: Set<String>) async {
        creditsFailed = false
        guard !people.isEmpty, creditMatches?.people != people else { return }
        do {
            let titles = try await store.loadPickerTitles(creditedTo: people, using: dependencies.jellyfinLibraryService)
            guard !Task.isCancelled else { return }
            creditMatches = (people, titles)
        } catch {
            if !Task.isCancelled { creditsFailed = true }
        }
    }
}

@Observable private final class PersonalChannelRefinementCatalog {
    var facets: PersonalChannelFacets?
    var peoplePreview: [PersonalChannelFacets.Option] = []
    var peopleFoundBySearch: [PersonalChannelFacets.Option] = []
    var loadingCompanies = false

    func options(for idea: PersonalChannelIdea) -> [PersonalChannelFacets.Option] {
        guard idea == .people else { return facets?.options[idea] ?? [] }
        let previewIDs = Set(peoplePreview.map(\.id))
        return peopleFoundBySearch.filter { !previewIDs.contains($0.id) } + peoplePreview
    }
}

private struct PersonalChannelRefinementSearch: View {
    enum Scope: Identifiable {
        case all
        case idea(PersonalChannelIdea)

        var id: String {
            switch self {
            case .all: "all"
            case .idea(let idea): idea.id
            }
        }

        var searchesPeople: Bool { id == "all" || id == PersonalChannelIdea.people.id }
    }

    let scope: Scope
    let catalog: PersonalChannelRefinementCatalog
    let ideas: Set<PersonalChannelIdea>
    let profile: ProfileKey
    @Binding var refinements: PersonalChannelRefinements

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dependencies) private var dependencies
    @State private var search = ""
    @State private var remotePeople: [PersonalChannelFacets.Option] = []
    @State private var remoteTerm = ""
    @State private var searchingPeople = false

    var body: some View {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        NavigationStack {
            Group {
                switch scope {
                case .all: lookup(term)
                case .idea(let idea): category(idea, term: term).mobileDarkPageBackground()
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button { dismiss() } label: { Text("Готово").foregroundOnAccent() }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("personalChannels.refinements.search.done")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(.regularMaterial)
                    .focusSectionCompat()
            }
            .searchable(text: $search, prompt: scope.id == PersonalChannelIdea.people.id ? "Имя актёра или режиссёра" : "Имя или название")
            .navigationTitle(title)
        }
        .task(id: term) { await searchLibraryPeople(term) }
    }

    private var title: String {
        switch scope {
        case .all: "Поиск по подборке"
        case .idea(let idea): idea.title
        }
    }

    private func lookup(_ term: String) -> some View {
        let groups: [PersonalChannelIdea] = [.movies, .shows, .people, .studios, .services]
        let results = term.isEmpty ? [] : groups.map { ($0, visibleOptions(for: $0, term: term)) }.filter { !$0.1.isEmpty }
        return List {
            ForEach(results, id: \.0) { idea, options in
                Section(lookupLabel(idea)) {
                    ForEach(options) { option in
                        let picked = refinements.choices[idea, default: []].contains(option.id)
                        Button {
                            refinements.toggleSearchResult(option.id, for: idea, startingWith: ideas)
                            if !picked { remember(option, for: idea) }
                        } label: {
                            HStack {
                                Label(option.title, systemImage: idea.symbol)
                                Spacer()
                                if picked { Image(systemName: "checkmark").foregroundStyle(.primary) }
                            }
                        }
                        .accessibilityAddTraits(picked ? .isSelected : [])
                        .accessibilityIdentifier("personalChannels.lookup.\(idea.id).\(option.id)")
                    }
                }
            }
            if !term.isEmpty && !results.isEmpty && catalog.loadingCompanies {
                ProgressView("Загрузка студий и сервисов…")
            }
        }
        .mobileDarkPageBackground()
        .overlay {
            if term.isEmpty {
                ContentUnavailableView("Введите имя или название", systemImage: "magnifyingglass")
            } else if results.isEmpty {
                if searchingPeople || catalog.loadingCompanies { ProgressView() }
                else { ContentUnavailableView("Нет совпадений", systemImage: "magnifyingglass") }
            }
        }
    }

    private func lookupLabel(_ idea: PersonalChannelIdea) -> String {
        switch idea {
        case .movies: "Фильмы"
        case .shows: "Сериалы"
        case .people: "Актёры и режиссёры"
        case .studios: "Киностудии"
        default: idea.title
        }
    }

    private func category(_ idea: PersonalChannelIdea, term: String) -> some View {
        let visible = visibleOptions(for: idea, term: term)
        return GeometryReader { area in
            ScrollView {
                PersonalChannelRefinementGrid(idea: idea, options: visible, width: gridWidth(area.size.width),
                                              serverID: profile.serverID, refinements: $refinements) {
                    remember($0, for: idea)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
            }
            .overlay {
                if visible.isEmpty {
                    if searchingPeople { ProgressView() }
                    else { ContentUnavailableView("Нет совпадений", systemImage: "magnifyingglass") }
                }
            }
        }
    }

    private func gridWidth(_ width: CGFloat) -> CGFloat {
        #if os(tvOS)
        max(1, min(width - 80, 1440))
        #else
        max(1, min(width - 32, 960))
        #endif
    }

    private func remember(_ option: PersonalChannelFacets.Option, for idea: PersonalChannelIdea) {
        if idea == .people && !catalog.options(for: .people).contains(where: { $0.id == option.id }) {
            catalog.peopleFoundBySearch.append(option)
        }
    }

    private func visibleOptions(for idea: PersonalChannelIdea, term: String) -> [PersonalChannelFacets.Option] {
        let options = catalog.options(for: idea)
        guard !term.isEmpty else { return options }
        let local = options.filter { $0.matches(term) }
        guard idea == .people, remoteTerm == term else { return local }
        var known = Set(local.map(\.id))
        return local + remotePeople.filter { known.insert($0.id).inserted }
    }

    private func searchLibraryPeople(_ term: String) async {
        searchingPeople = false
        guard scope.searchesPeople, term.count >= 2 else { return }
        searchingPeople = true
        defer { if !Task.isCancelled { searchingPeople = false } }
        do {
            try await Task.sleep(for: .milliseconds(260))
            let results = try await dependencies.jellyfinItemService.searchPersons(userID: profile.userID, name: term, limit: 48)
            guard !Task.isCancelled else { return }
            remotePeople = results.map { item in
                let person = PersonInfo(id: item.id, name: item.name, role: nil, type: nil, primaryImageTag: item.imageTags?.primary)
                return .init(id: person.id, title: person.name, artwork: .person(person))
            }
            remoteTerm = term
        } catch {
            // The currently loaded cast remains searchable when the server is temporarily unreachable.
        }
    }
}

private struct PersonalChannelLibraryPicker: View {
    let idea: PersonalChannelIdea
    let type: ItemType
    let titles: [JellyfinItem]
    @Binding var refinements: PersonalChannelRefinements

    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var searchTerm: String?

    var body: some View {
        let picked = Binding(get: { refinements.choices[idea, default: []] }, set: { refinements.choices[idea] = $0 })
        VStack(spacing: 0) {
            TextField("Поиск по названию", text: $search)
                #if !os(tvOS)
                .textFieldStyle(.roundedBorder)
                #endif
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .accessibilityIdentifier("personalChannels.library.search")
            FilteredGridView(title: idea.title,
                             query: ItemQuery(includeItemTypes: [type], searchTerm: searchTerm, fields: JellyfinEndpoint.homeRowFields),
                             titleSelection: .init(eligibleItems: titles, selectedIDs: picked))
        }
        .mobileDarkPageBackground()
        .safeAreaInset(edge: .bottom) {
            HStack {
                Text("Выбрано \(picked.wrappedValue.count)").font(.subheadline.monospacedDigit())
                Spacer()
                Button { dismiss() } label: { Text("Готово").foregroundOnAccent() }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("personalChannels.refinements.search.done")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(.regularMaterial)
            .focusSectionCompat()
        }
        .task(id: search) {
            let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
            if !term.isEmpty {
                do { try await Task.sleep(for: .milliseconds(250)) }
                catch { return }
            }
            searchTerm = term.isEmpty ? nil : term
        }
    }
}

private struct PersonalChannelRefinementGrid: View {
    let idea: PersonalChannelIdea
    let options: [PersonalChannelFacets.Option]
    let width: CGFloat
    let serverID: String
    @Binding var refinements: PersonalChannelRefinements
    var onPick: ((PersonalChannelFacets.Option) -> Void)?

    @Environment(\.dependencies) private var dependencies

    var body: some View {
        #if os(tvOS)
        let spacing: CGFloat = 24
        #else
        let spacing: CGFloat = 10
        #endif
        let count = columnCount
        let cardWidth = max(1, (width - CGFloat(count - 1) * spacing) / CGFloat(count))
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: spacing, alignment: .top), count: count),
                  spacing: max(13, spacing)) {
            ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                let picked = refinements.choices[idea, default: []].contains(option.id)
                card(option, index: index, width: cardWidth, picked: picked) {
                    refinements.toggle(option.id, for: idea)
                    if !picked { onPick?(option) }
                }
                .accessibilityIdentifier("personalChannels.refinement.\(idea.id).\(option.id)")
            }
        }
        .frame(width: width)
        .focusSectionCompat()
    }

    private var columnCount: Int {
        switch idea {
        case .genres, .studios: width > 680 ? 4 : 2
        case .years: width > 500 ? 6 : 4
        default: width > 700 ? 6 : 3
        }
    }

    @ViewBuilder private func card(_ option: PersonalChannelFacets.Option, index: Int, width: CGFloat,
                                   picked: Bool, action: @escaping () -> Void) -> some View {
        let images = dependencies.jellyfinImageService
        switch option.artwork {
        case .none:
            PersonalChannelRefinementChip(title: option.title, selected: picked, action: action)
        case .title(let title):
            PersonalChannelPoster(item: title, serverID: serverID, width: width, isSelected: picked, action: action)
        case .person(let person):
            let image = images.personImageURL(personID: person.id, tag: person.primaryImageTag,
                                              maxWidth: ImageWidth.avatar, serverID: serverID)
            let cast = CastMember(id: person.id, name: option.title, role: nil, imageURL: image,
                                  personID: nil, jellyfinPersonID: person.id)
            MediaCastCard(member: cast, portrait: min(width * 0.88, 125), labelWidth: width, onSelect: { _ in action() })
                .contentShape(Rectangle())
                .overlay(alignment: .topTrailing) { if picked { MediaCardSelectionMark(isNeutral: true) } }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: option.title))
                .accessibilityAddTraits([.isButton, picked ? .isSelected : []])
                .accessibilityAction { action() }
        case .company(let provider, let studioID, let sample):
            let backdrop = sample.flatMap { images.backdropURL(for: $0, maxWidth: ImageWidth.wideCard)
                ?? images.posterURL(for: $0, maxWidth: ImageWidth.card) }
            let logo = dependencies.seerrImageURLs.duotoneLogo(path: provider?.logoPath)
                ?? studioID.flatMap { images.imageURL(itemID: $0, serverID: serverID, maxWidth: ImageWidth.card) }
            let isPortrait = idea == .services
            ProviderTile(title: option.title, backdropURL: backdrop, logoURL: logo, usesPortraitArtwork: isPortrait,
                         artworkSize: CGSize(width: width, height: width * (isPortrait ? 1.5 : 0.58)), action: action)
                .overlay(alignment: .topTrailing) { if picked { MediaCardSelectionMark(isNeutral: true) } }
                .accessibilityAddTraits(picked ? .isSelected : [])
        case .genre(let samples):
            #if os(iOS) || os(tvOS)
            PersonalChannelGenreTile(title: option.title, index: index, samples: samples, serverID: serverID,
                                     isSelected: picked, action: action)
            #else
            let color = Color(hue: Double(index % 11) / 11, saturation: 0.45, brightness: 0.41)
            let backdrop = samples.first.flatMap { images.backdropURL(for: $0, maxWidth: ImageWidth.wideCard)
                ?? images.posterURL(for: $0, maxWidth: ImageWidth.card) }
            ArtworkTile(title: option.title, artworkURL: backdrop, size: .init(width: width, height: width / 1.75), action: action) {
                LinearGradient(colors: [color, .black.opacity(0.7)], startPoint: .topLeading, endPoint: .bottomTrailing)
            }
            .overlay(alignment: .topTrailing) { if picked { MediaCardSelectionMark(isNeutral: true) } }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: option.title))
            .accessibilityAddTraits([.isButton, picked ? .isSelected : []])
            .accessibilityAction { action() }
            #endif
        }
    }
}

private struct PersonalChannelRefinementChip: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 4)
                #if os(tvOS)
                .frame(maxWidth: .infinity)
                .modifier(LibraryGlassPill(isSelected: selected))
                #else
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(.primary)
                .background(selected ? Color.primary.opacity(0.2) : Color.secondary.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 12))
                #endif
        }
        #if os(tvOS)
        .libraryToolbarButtonStyle(showsFocusOutline: false)
        #else
        .buttonStyle(.plain)
        #endif
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
