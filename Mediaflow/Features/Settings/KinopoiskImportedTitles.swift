import SwiftUI

struct KinopoiskImportedTitles: View {
    enum Presentation {
        case shelf(destination: AnyView, select: (JellyfinItem) -> Void)
        case grid
    }

    let ids: [UUID]
    let presentation: Presentation
    let loadPage: ([UUID]) async throws -> [JellyfinItem]

    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.pageBackground) private var pageBackground
    @State private var items: [JellyfinItem] = []
    @State private var isLoading = true
    @State private var error: LocalizedStringKey?
    @State private var retry = 0
    @State private var selection: JellyfinItem?

    private struct Load: Equatable {
        let ids: [UUID]
        let attempt: Int
    }

    private let title: LocalizedStringKey = "settings.kinopoisk.history"

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch presentation {
            case .shelf(let destination, let select):
                shelf(destination: destination, select: select)
            case .grid:
                grid.detailCover(item: $selection) { DetailRouterView(item: $0) }
            }
        }
        .task(id: Load(ids: ids, attempt: retry)) { await load() }
    }

    @ViewBuilder private func shelf(destination: AnyView, select: @escaping (JellyfinItem) -> Void) -> some View {
        if items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                MediaRowHeading(title: Text(title))
                status
            }
            .padding(.horizontal, LayoutMetrics.current(sizeClass).rowInset)
            .padding(.vertical, 8)
        } else {
            HorizontalMediaRow(title: title, items: items, imageURLProvider: poster, onItemSelected: select,
                               presentation: .artworkOnly, sectionDestination: destination)
                .accessibilityIdentifier("kinopoisk.history")
            if error != nil { status.padding(.horizontal, LayoutMetrics.current(sizeClass).rowInset) }
        }
    }

    @ViewBuilder private var grid: some View {
        #if os(iOS) || os(tvOS)
        MobileHomeArtworkGrid(title: Text(title), style: .poster, columnCount: 3,
                              emptyContent: items.isEmpty && !isLoading ? AnyView(status) : nil,
                              footer: items.isEmpty ? nil : AnyView(status),
                              isLoading: items.isEmpty && isLoading) { size in
            cards(size: size)
        }
        #else
        GeometryReader { geometry in
            let metrics = LayoutMetrics.current(sizeClass)
            let spacing = metrics.gridSpacing
            let width = max(1, (geometry.size.width - 2 * metrics.rowInset - 2 * spacing) / 3)
            let size = CGSize(width: width, height: width * metrics.posterSize.height / metrics.posterSize.width)
            let columns = Array(repeating: GridItem(.fixed(width), spacing: spacing), count: 3)
            ScrollView {
                LazyVGrid(columns: columns, spacing: spacing) { cards(size: size) }
                status
            }
            .padding(.horizontal, metrics.rowInset)
        }
        .background { pageBackground.ignoresSafeArea() }
        .navigationTitle(title)
        #endif
    }

    private func cards(size: CGSize) -> some View {
        ForEach(items, id: \.originKey) { item in
            FocusableCard(action: { selection = item }, exposesButtonSemantics: true) { isFocused in
                MediaCard(item: item, imageURL: poster(item), isFocused: isFocused,
                          presentation: .artworkOnly, artworkSize: size)
            }
            .accessibilityIdentifier("kinopoisk.history.poster")
        }
    }

    @ViewBuilder private var status: some View {
        if let error {
            VStack(alignment: .leading, spacing: 7) {
                Text(error).font(.footnote).foregroundStyle(.secondary)
                Button("home.retry") { retry &+= 1 }
                    .buttonStyle(GhostTileButtonStyle())
            }
        } else if isLoading {
            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 10)
        } else if items.isEmpty {
            Text("settings.kinopoisk.historyUnavailable").font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func poster(_ item: JellyfinItem) -> URL? {
        dependencies.jellyfinImageService.posterURL(for: item)
    }

    private func load() async {
        items = []
        isLoading = true
        error = nil
        let limit: Int? = if case .shelf = presentation { MobileBrowse.posterPreviewLimit } else { nil }
        let batchSize = 50
        defer { if !Task.isCancelled { isLoading = false } }
        do {
            for start in stride(from: 0, to: ids.count, by: batchSize) {
                let batch = Array(ids[start..<min(start + batchSize, ids.count)])
                let page = try await loadPage(batch)
                try Task.checkCancellation()
                items.append(contentsOf: page)
                if let limit, items.count >= limit {
                    items = Array(items.prefix(limit))
                    return
                }
            }
        } catch let failure {
            guard !Task.isCancelled else { return }
            error = (failure as? APIError)?.isNotFound == true
                ? "settings.kinopoisk.historyNeedsPlugin" : "settings.kinopoisk.historyFailed"
        }
    }
}
