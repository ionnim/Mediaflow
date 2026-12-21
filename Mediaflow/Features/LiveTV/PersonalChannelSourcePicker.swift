import SwiftUI

struct PersonalChannelSourcePicker: View {
    let store: LibraryChannelStore
    let selection: LibraryChannelSource
    let select: (LibraryChannelOption) -> Void

    @State private var search = ""
    #if os(iOS) || os(tvOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var artworkByGenre: [String: [JellyfinItem]] = [:]
    #endif

    var body: some View {
        let options = store.sources
        let visible = search.isEmpty ? options : options.filter { $0.name.localizedCaseInsensitiveContains(search) }
        let groups = Dictionary(grouping: visible) { GroupName(source: $0.source) }
        List {
            ForEach(GroupName.allCases, id: \.self) { group in
                if let matches = groups[group] {
                    Section(group.rawValue) {
                        #if os(iOS) || os(tvOS)
                        if group == .genres {
                            genreGrid(matches)
                        } else {
                            sourceRows(matches)
                        }
                        #else
                        sourceRows(matches)
                        #endif
                    }
                }
            }
        }
        .overlay {
            if visible.isEmpty && !search.isEmpty {
                ContentUnavailableView("Нет подходящих источников", systemImage: "magnifyingglass")
            }
        }
        .mobileDarkPageBackground()
        .searchable(text: $search, prompt: "Название, жанр или медиатека")
        .navigationTitle("Источник канала")
        #if os(iOS) || os(tvOS)
        .task(id: store.pickerCatalogDate) {
            let facets = PersonalChannelFacets(items: store.pickerTitles, ideas: [.genres])
            artworkByGenre = Dictionary(uniqueKeysWithValues: (facets.options[.genres] ?? []).compactMap { option in
                guard case .genre(let samples) = option.artwork else { return nil }
                return (option.id, samples)
            })
        }
        #endif
    }

    private func sourceRows(_ options: [LibraryChannelOption]) -> some View {
        ForEach(options) { option in
            Button {
                select(option)
            } label: {
                HStack {
                    Label(option.name, systemImage: option.symbol)
                    Spacer()
                    if option.source == selection {
                        Image(systemName: "checkmark")
                    }
                }
                .foregroundStyle(.primary)
            }
            .accessibilityAddTraits(option.source == selection ? .isSelected : [])
        }
    }

    #if os(iOS) || os(tvOS)
    @ViewBuilder
    private func genreGrid(_ options: [LibraryChannelOption]) -> some View {
        #if os(tvOS)
        // A single List row containing the entire grid is taller than the viewport.
        // Each group of four is a separately scrollable and focusable row on TV.
        let count = 4
        ForEach(Array(stride(from: 0, to: options.count, by: count)), id: \.self) { start in
            HStack(spacing: 22) {
                ForEach(start..<(start + count), id: \.self) { index in
                    if options.indices.contains(index) {
                        genreTile(options[index], index: index)
                    } else {
                        Color.clear.aspectRatio(1.75, contentMode: .fit)
                    }
                }
            }
            .padding(.vertical, 8)
            .focusSection()
            .listRowBackground(Color.clear)
        }
        #else
        let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: 10),
                            count: sizeClass == .compact ? 2 : 4)
        LazyVGrid(columns: columns, spacing: 10) {
            ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                genreTile(option, index: index)
            }
        }
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        #endif
    }

    private func genreTile(_ option: LibraryChannelOption, index: Int) -> some View {
        PersonalChannelGenreTile(
            title: option.name, index: index, samples: artworkByGenre[option.name, default: []],
            serverID: store.profile.serverID, isSelected: option.source == selection
        ) {
            select(option)
        }
    }
    #endif

    private enum GroupName: String, CaseIterable {
        case libraries = "Медиатеки"
        case genres = "Жанры"

        init(source: LibraryChannelSource) {
            if case .genres = source { self = .genres } else { self = .libraries }
        }
    }
}

#if os(iOS) || os(tvOS)
struct PersonalChannelGenreTile: View {
    let title: String
    let index: Int
    let samples: [JellyfinItem]
    let serverID: String
    let isSelected: Bool
    let action: () -> Void

    @Environment(\.dependencies) private var dependencies

    var body: some View {
        let images = dependencies.jellyfinImageService
        let posters = samples.compactMap { sample in
            let item = sample.stamped(serverID: serverID)
            return images.posterURL(for: item, maxWidth: ImageWidth.card)
                ?? images.backdropURL(for: item, maxWidth: ImageWidth.card)
        }
        MobileGenreTile(title: title, color: Color(hue: Double(index % 11) / 11, saturation: 0.45, brightness: 0.41),
                        posters: posters.map { .init(url: $0) }, onSelect: action)
            .overlay(alignment: .topTrailing) {
                if isSelected { MediaCardSelectionMark(isNeutral: true) }
            }
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
#endif

/// Holds the edit until Apply. The original sequence may contain intentional repeats from the EPG.
struct PersonalChannelVideoPicker: View {
    let store: LibraryChannelStore
    let original: [String]
    let suggestions: Set<String>
    let apply: ([String]) -> Void

    @State private var choices: [VideoChoice] = []
    @State private var selected: Set<String>
    @State private var additions: [String] = []
    @State private var search = ""
    @State private var selectedOnly = false
    @State private var pageSize = 100
    @State private var loading = true

    init(store: LibraryChannelStore, initial: [String], suggestions: Set<String>, apply: @escaping ([String]) -> Void) {
        self.store = store
        original = initial
        self.suggestions = suggestions
        self.apply = apply
        _selected = State(initialValue: Set(initial))
    }

    var body: some View {
        let matches = choices.filter { choice in
            (!selectedOnly || selected.contains(choice.id))
                && (search.isEmpty || choice.title.localizedCaseInsensitiveContains(search))
        }
        List {
            Section {
                Toggle("Только выбранные", isOn: $selectedOnly)
                Button("Снять все отметки") {
                    selected.removeAll()
                    additions.removeAll()
                }
                .disabled(selected.isEmpty)
            }
            Section("Выбрано: \(selected.count)") {
                if loading {
                    ProgressView()
                } else if matches.isEmpty {
                    Text("Нет подходящих видео").foregroundStyle(.secondary)
                }
                ForEach(matches.prefix(pageSize)) { video in
                    Button {
                        if selected.remove(video.id) == nil {
                            selected.insert(video.id)
                            if !original.contains(video.id) { additions.append(video.id) }
                        } else {
                            additions.removeAll { $0 == video.id }
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: selected.contains(video.id) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected.contains(video.id) ? Color.primary : .secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(video.title).font(.headline)
                                let detail = [video.detail, suggestions.contains(video.id) ? "Автоподбор" : ""]
                                    .filter { !$0.isEmpty }.joined(separator: " · ")
                                if !detail.isEmpty {
                                    Text(detail).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                        }
                    }
                    .accessibilityAddTraits(selected.contains(video.id) ? .isSelected : [])
                    .accessibilityIdentifier("personalChannels.video.\(video.id)")
                }
                if matches.count > pageSize {
                    Button("Показать ещё") { pageSize += 100 }
                }
            }
            #if os(tvOS)
            // From the last selected film, Down can reach Apply without crossing the search keyboard.
            Section { applyButton }
            #endif
        }
        .mobileDarkPageBackground()
        .searchable(text: $search, prompt: "Название фильма, сериала или серии")
        .onChange(of: search) { _, _ in pageSize = 100 }
        .navigationTitle("Состав канала")
        #if !os(tvOS)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                applyButton
            }
        }
        #endif
        .task(id: store.isLoading) {
            let items = store.libraryItems
            let rows = await Task.detached {
                items.map(VideoChoice.init).sorted { lhs, rhs in
                    let comparison = lhs.title.localizedStandardCompare(rhs.title)
                    return comparison == .orderedSame ? lhs.id < rhs.id : comparison == .orderedAscending
                }
            }.value
            guard !Task.isCancelled else { return }
            choices = rows
            loading = store.isLoading
        }
    }

    private var applyButton: some View {
        Button("Применить") {
            apply(original.filter(selected.contains) + additions.filter(selected.contains))
        }
        .accessibilityIdentifier("personalChannels.applySelection")
    }

    private nonisolated struct VideoChoice: Identifiable, Sendable {
        let id: String
        let title: String
        let detail: String

        init(_ item: JellyfinItem) {
            id = item.id
            if item.type == .episode {
                title = EpisodeMetadataFormatter.label(seriesName: item.seriesName, season: item.parentIndexNumber,
                                                      episode: item.indexNumber, title: item.name)
            } else {
                title = item.name
            }
            detail = [item.productionYear.map(String.init), item.officialRating,
                      item.communityRating.map { "★ " + $0.formatted(.number.precision(.fractionLength(1))) }]
                .compactMap { $0 }.joined(separator: " · ")
        }
    }
}
