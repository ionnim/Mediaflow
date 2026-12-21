import SwiftUI

struct PersonalChannelTitlePicker: View {
    let store: LibraryChannelStore
    let matchingIDs: Set<String>?
    @Binding var selected: Set<String>
    let onContinue: ([String]) -> Void

    @State private var kind = Kind.movies
    @State private var search = ""

    private enum Kind: String, CaseIterable, Hashable {
        case movies = "Фильмы", shows = "Сериалы"
        var type: ItemType { self == .movies ? .movie : .series }
    }

    var body: some View {
        let available = store.pickerTitles.filter { matchingIDs?.contains($0.id) ?? true }
        let visible = available.filter { title in
            title.type == kind.type && (search.isEmpty || title.name.localizedCaseInsensitiveContains(search))
        }
        let picked = available.filter { selected.contains($0.id) }
        let pickedHere = picked.filter { $0.type == kind.type }
        let hasShows = available.contains { $0.type == .series }
        let reviewsShowsNext = kind == .movies && hasShows
        VStack(spacing: 0) {
            Picker("Медиатека", selection: $kind) {
                ForEach(Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .accessibilityIdentifier("personalChannels.titleKind")

            HStack(spacing: 12) {
                Button("Выбрать все") { selected.formUnion(visible.map(\.id)) }
                    .disabled(visible.isEmpty)
                    .accessibilityIdentifier("personalChannels.titles.selectAll")
                Button("Отменить выбор") { selected.subtract(pickedHere.map(\.id)) }
                    .disabled(pickedHere.isEmpty)
                    .accessibilityIdentifier("personalChannels.titles.clear")
                Spacer(minLength: 0)
            }
            .font(.subheadline)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .focusSectionCompat()

            if visible.isEmpty {
                if !store.hasLoadedCatalog && store.isLoading {
                    ProgressView("Загрузка подборки…").frame(maxHeight: .infinity)
                } else {
                    ContentUnavailableView("Нет подходящих названий", systemImage: "film")
                }
            } else {
                posters(visible).id(kind)
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Text(kind == .shows && pickedHere.isEmpty ? "Сериалы не выбраны" : "Выбрано \(pickedHere.count)")
                    .font(.subheadline.monospacedDigit())
                    .accessibilityIdentifier("personalChannels.titles.count")
                Spacer()
                PersonalChannelContinueButton {
                    if reviewsShowsNext {
                        search = ""
                        kind = .shows
                    } else {
                        onContinue(picked.map(\.id))
                    }
                }
                .disabled(picked.isEmpty && !reviewsShowsNext)
                .accessibilityIdentifier("personalChannels.titles.next")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(.regularMaterial)
            .focusSectionCompat()
        }
        .searchable(text: $search, prompt: "Поиск по названию")
        .navigationTitle("Что попадёт в эфир")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear {
            if hasShows && !available.contains(where: { $0.type == .movie }) { kind = .shows }
        }
    }

    private func posters(_ items: [JellyfinItem]) -> some View {
        GeometryReader { area in
            #if os(tvOS)
            let width = min(area.size.width, 1440)
            let count = 6
            let spacing: CGFloat = 24
            #else
            let widthForThreeRows = max(398, (area.size.height - 108) / 1.5 + 56)
            let width = min(area.size.width, widthForThreeRows, 700)
            let count = 3
            let spacing: CGFloat = 12
            #endif
            let posterWidth = max(1, (width - 32 - CGFloat(count - 1) * spacing) / CGFloat(count))
            let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: spacing, alignment: .top), count: count)
            ScrollView {
                LazyVGrid(columns: columns, spacing: max(16, spacing)) {
                    ForEach(items) { item in
                        PersonalChannelPoster(item: item, serverID: store.profile.serverID,
                                              width: posterWidth, isSelected: selected.contains(item.id)) {
                            if selected.remove(item.id) == nil { selected.insert(item.id) }
                        }
                        .accessibilityIdentifier("personalChannels.title.\(item.id)")
                    }
                }
                .padding(.horizontal, 16)
                #if os(tvOS)
                .padding(.vertical, 18)
                #else
                .padding(.bottom, 10)
                #endif
                .frame(width: width)
                .frame(maxWidth: .infinity)
                .focusSectionCompat()
            }
            .accessibilityIdentifier("personalChannels.titles.scroll")
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
        }
    }
}

struct PersonalChannelPoster: View {
    let item: JellyfinItem
    let serverID: String
    let width: CGFloat
    let isSelected: Bool
    let action: () -> Void

    @Environment(\.dependencies) private var dependencies

    var body: some View {
        // A tap recognizer leaves swipes to the enclosing grid, including a swipe that starts on the art.
        FocusableCard(action: action) { isFocused in
            content(isFocused: isFocused)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: item.name))
        .accessibilityAddTraits([.isButton, isSelected ? .isSelected : []])
        .accessibilityAction { action() }
    }

    private func content(isFocused: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            MediaCard(item: item, imageURL: dependencies.jellyfinImageService.imageURL(
                itemID: item.id, serverID: serverID, tag: item.imageTags?.primary, maxWidth: ImageWidth.card),
                isFocused: isFocused, showsSeriesArtwork: item.type == .series, presentation: .imageOnly,
                artworkSize: CGSize(width: width, height: width * 1.5))
                .overlay(alignment: .topTrailing) {
                    if isSelected { MediaCardSelectionMark(isNeutral: true) }
                }
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: ArtworkCorner.radius)
                            .strokeBorder(Color.primary, lineWidth: 3)
                            .allowsHitTesting(false)
                    }
                }
            Text(item.name).font(.footnote.weight(.medium)).lineLimit(2)
                .frame(width: width, alignment: .leading)
        }
        .contentShape(Rectangle())
    }
}
