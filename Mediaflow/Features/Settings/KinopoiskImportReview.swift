import SwiftUI

struct KinopoiskImportReview: View {
    let preview: KinopoiskPreview
    let destination: String
    let loadItems: ([UUID]) async throws -> [JellyfinItem]
    let loadCatalogMatches: (String, KinopoiskCatalogReference) async throws -> [KinopoiskPreview.Candidate]
    let confirm: (KinopoiskSelection) async throws -> Void
    let close: () -> Void

    @State private var choices: [String: UUID] = [:]
    @State private var catalogChoices: [String: KinopoiskPreview.Candidate] = [:]
    @State private var excluded: Set<String> = []
    @State private var isApplying = false
    @State private var error: LocalizedStringKey?

    private var matched: [KinopoiskPreview.Title] {
        preview.titles.filter { $0.matchNote == nil || choices[$0.key] != nil || catalogChoices[$0.key] != nil }
    }

    private var selected: [KinopoiskPreview.Candidate] {
        matched.compactMap { title in
            guard !excluded.contains(title.key) else { return nil }
            return catalogChoices[title.key] ?? title.candidate(chosen: choices[title.key])
        }
    }

    var body: some View {
        NavigationStack {
            KinopoiskReviewPage(title: "settings.kinopoisk.preview", close: isApplying ? nil : close) {
                Section {
                    LabeledContent("settings.kinopoisk.destination", value: destination)
                    LabeledContent("settings.kinopoisk.sourceRows", value: String(preview.rows))
                    LabeledContent("settings.kinopoisk.previewWatched", value: String(selected.count(where: \.mark)))
                    LabeledContent("settings.kinopoisk.previewRatings", value: String(selected.count(where: \.rate)))
                    if selected.contains(where: { $0.ratingNote == .existing }) {
                        LabeledContent("settings.kinopoisk.previewKept", value: String(selected.count(where: { $0.ratingNote == .existing })))
                    }
                }
                Section {
                    titlesLink("settings.kinopoisk.reviewMatches", titles: matched)
                    titlesLink("settings.kinopoisk.unmatched", titles: preview.titles.filter {
                        $0.matchNote == .unmatched && catalogChoices[$0.key] == nil
                    })
                    titlesLink("settings.kinopoisk.ambiguous", titles: preview.titles.filter {
                        $0.matchNote == .conflictingRatings || ($0.matchNote == .ambiguous && choices[$0.key] == nil)
                    })
                    if preview.invalid > 0 { LabeledContent("settings.kinopoisk.invalid", value: String(preview.invalid)) }
                    if preview.duplicates > 0 { LabeledContent("settings.kinopoisk.duplicates", value: String(preview.duplicates)) }
                    if !excluded.isEmpty { LabeledContent("settings.kinopoisk.excluded", value: String(excluded.count)) }
                }
                Section {
                    if let error {
                        Text(error).font(.footnote).foregroundStyle(.secondary)
                            .accessibilityIdentifier("kinopoisk.preview.error")
                    }
                    KinopoiskGlassAction(title: isApplying ? "settings.kinopoisk.working" : "settings.kinopoisk.sync",
                                         isWorking: isApplying, perform: apply)
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    #if !os(tvOS)
                    .listRowSeparator(.hidden)
                    #endif
                    .disabled(isApplying || !selected.contains(where: \.changesData))
                    .accessibilityIdentifier("kinopoisk.preview.apply")
                }
            }
        }
        .interactiveDismissDisabled(isApplying)
    }

    @ViewBuilder private func titlesLink(_ label: LocalizedStringKey, titles: [KinopoiskPreview.Title]) -> some View {
        if !titles.isEmpty {
            NavigationLink {
                KinopoiskReviewTitles(title: label, entries: titles, edit: .init(
                    choices: $choices, catalogChoices: $catalogChoices, excluded: $excluded, loadItems: loadItems,
                    loadCatalogMatches: preview.catalogMatching == true ? loadCatalogMatches : nil))
            } label: {
                LabeledContent(label, value: String(titles.count))
            }
            .disabled(isApplying)
        }
    }

    private func apply() {
        guard !isApplying, selected.contains(where: \.changesData) else { return }
        isApplying = true
        error = nil
        let selectedItems = choices.merging(catalogChoices.mapValues(\.itemId)) { _, catalog in catalog }
        let selection = KinopoiskSelection(previewId: preview.id, excluded: excluded.sorted(), choices: selectedItems)
        Task {
            defer { isApplying = false }
            do { try await confirm(selection) }
            catch is CancellationError { }
            catch {
                if case let APIError.httpError(status, _) = error, status == 410 {
                    self.error = "settings.kinopoisk.previewExpired"
                } else if case let APIError.httpError(status, _) = error, status == 429 {
                    self.error = "settings.kinopoisk.busy"
                } else {
                    self.error = "settings.kinopoisk.applyFailed"
                }
            }
        }
    }
}

struct KinopoiskGlassAction: View {
    let title: LocalizedStringKey
    let isWorking: Bool
    let perform: () -> Void

    var body: some View {
        Button(action: perform) {
            HStack(spacing: 8) {
                if isWorking { ProgressView().controlSize(.small).accessibilityHidden(true) }
                Text(title).monospacedDigit().multilineTextAlignment(.center)
            }
            .font(.headline)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .foregroundStyle(.primary)
    }
}

struct KinopoiskReviewTitles: View {
    struct Edit {
        let choices: Binding<[String: UUID]>
        let catalogChoices: Binding<[String: KinopoiskPreview.Candidate]>
        let excluded: Binding<Set<String>>
        let loadItems: ([UUID]) async throws -> [JellyfinItem]
        let loadCatalogMatches: ((String, KinopoiskCatalogReference) async throws -> [KinopoiskPreview.Candidate])?

        func itemsChosenElsewhere(for key: String) -> Set<UUID> {
            let excluded = excluded.wrappedValue
            let copies = choices.wrappedValue.filter { $0.key != key && !excluded.contains($0.key) }.values
            let catalog = catalogChoices.wrappedValue.filter { $0.key != key && !excluded.contains($0.key) }.values.map(\.itemId)
            return Set(copies).union(catalog)
        }
    }

    let title: LocalizedStringKey
    let entries: [KinopoiskPreview.Title]
    var edit: Edit? = nil
    @Environment(\.appState) private var appState

    var body: some View {
        KinopoiskReviewPage(title: title) {
            Section {
                ForEach(entries) { entry in row(entry) }
            } footer: {
                if entries.contains(where: { $0.matchNote != nil }) && !appState.isSeerrConnected {
                    Text("settings.kinopoisk.connectCatalog")
                } else if edit == nil && entries.contains(where: { $0.matchNote == .unmatched }) && appState.isSeerrConnected {
                    Text("settings.kinopoisk.catalogNextPreview")
                }
            }
        }
    }

    @ViewBuilder private func row(_ entry: KinopoiskPreview.Title) -> some View {
        let candidate = edit?.catalogChoices.wrappedValue[entry.key] ?? entry.candidate(chosen: edit?.choices.wrappedValue[entry.key])
        if entry.matchNote == .ambiguous, let edit {
            NavigationLink {
                KinopoiskCandidatePicker(entry: entry, selectedID: edit.choices.wrappedValue[entry.key],
                                         usedItems: edit.itemsChosenElsewhere(for: entry.key), loadCandidates: { entry.candidates },
                                         loadItems: edit.loadItems, select: { edit.choices.wrappedValue[entry.key] = $0.itemId })
            } label: {
                KinopoiskReviewTitleLabel(entry: entry, candidate: candidate, prompt: "settings.kinopoisk.chooseCopy")
            }
            inclusionControl(entry, candidate: candidate, edit: edit)
        } else if entry.matchNote != nil, appState.isSeerrConnected {
            let catalogEdit = entry.matchNote == .unmatched ? edit : nil
            NavigationLink {
                KinopoiskSeerrLookup(entry: entry, edit: catalogEdit)
            } label: {
                KinopoiskReviewTitleLabel(entry: entry, candidate: candidate,
                                          prompt: candidate == nil ? "settings.kinopoisk.openCatalog" : "settings.kinopoisk.catalogConfirmed")
            }
            if let catalogEdit { inclusionControl(entry, candidate: candidate, edit: catalogEdit) }
        } else if let edit, let candidate, candidate.changesData {
            Toggle(isOn: included(entry, edit)) {
                KinopoiskReviewTitleLabel(entry: entry, candidate: candidate)
            }
            .tint(.green)
            .accessibilityIdentifier("kinopoisk.preview.include.\(entry.key)")
        } else {
            KinopoiskReviewTitleLabel(entry: entry, candidate: candidate)
        }
    }

    @ViewBuilder private func inclusionControl(_ entry: KinopoiskPreview.Title, candidate: KinopoiskPreview.Candidate?, edit: Edit) -> some View {
        if let candidate, candidate.changesData {
            Toggle(isOn: included(entry, edit)) {
                Text("settings.kinopoisk.include \(candidate.name ?? entry.title ?? entry.sourceID)")
            }
            .tint(.green)
            .disabled(edit.itemsChosenElsewhere(for: entry.key).contains(candidate.itemId) && edit.excluded.wrappedValue.contains(entry.key))
        }
    }

    private func included(_ entry: KinopoiskPreview.Title, _ edit: Edit) -> Binding<Bool> {
        Binding(get: { !edit.excluded.wrappedValue.contains(entry.key) }, set: { value in
            if value { edit.excluded.wrappedValue.remove(entry.key) }
            else { edit.excluded.wrappedValue.insert(entry.key) }
        })
    }
}

private struct KinopoiskReviewTitleLabel: View {
    let entry: KinopoiskPreview.Title
    let candidate: KinopoiskPreview.Candidate?
    var prompt: LocalizedStringKey? = nil
    @Environment(\.dependencies) private var dependencies

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            KinopoiskJellyfinPoster(url: libraryPosterURL, sourceURL: entry.sourcePosterURL)
            details
        }
    }

    private var libraryPosterURL: URL? {
        guard let itemID = candidate?.itemId else { return nil }
        return dependencies.jellyfinImageService.imageURL(itemID: itemID.uuidString,
                                                          maxWidth: Int(KinopoiskReviewPageMetrics.posterWidth * 3))
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let name = entry.title ?? entry.originalTitle ?? candidate?.name {
                Text(verbatim: name).font(.headline)
            } else {
                Text("settings.kinopoisk.sourceTitle \(entry.sourceID)").font(.headline)
            }
            if let year = entry.year ?? candidate?.year { Text(verbatim: String(year)).foregroundStyle(.secondary) }
            if let note = entry.matchNote, candidate == nil {
                Text(LocalizedStringKey("settings.kinopoisk.match." + note.rawValue))
                    .foregroundStyle(.secondary)
            }
            if let candidate {
                if candidate.mark {
                    Label("settings.kinopoisk.markAction", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                } else if let note = candidate.watchNote {
                    Text(LocalizedStringKey("settings.kinopoisk.watch." + note.rawValue)).foregroundStyle(.secondary)
                }
                if candidate.rate, let rating = entry.rating {
                    Label("settings.kinopoisk.rateAction \(rating)", systemImage: "star.fill").foregroundStyle(.yellow)
                } else if let note = candidate.ratingNote, note != .progress || candidate.watchNote != .progress {
                    Text(LocalizedStringKey("settings.kinopoisk.rating." + note.rawValue)).foregroundStyle(.secondary)
                }
            }
            if let prompt { Text(prompt).foregroundStyle(.secondary) }
        }
        .font(.subheadline)
    }
}

private struct KinopoiskCandidatePicker: View {
    let entry: KinopoiskPreview.Title
    let selectedID: UUID?
    let usedItems: Set<UUID>
    let loadCandidates: () async throws -> [KinopoiskPreview.Candidate]
    let loadItems: ([UUID]) async throws -> [JellyfinItem]
    let select: (KinopoiskPreview.Candidate) -> Void
    var close: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState
    @State private var candidates: [UUID: KinopoiskPreview.Candidate] = [:]
    @State private var items: [JellyfinItem] = []
    @State private var isLoading = true
    @State private var error: LocalizedStringKey?
    @State private var retry = 0

    var body: some View {
        KinopoiskReviewPage(title: "settings.kinopoisk.chooseCopy", close: close) {
            Section {
                ForEach(items, id: \.originKey) { item in
                    if let id = UUID(uuidString: item.id), let candidate = candidates[id] {
                        Button {
                            dismiss()
                            select(candidate)
                        } label: {
                            HStack(spacing: 12) {
                                KinopoiskJellyfinPoster(url: dependencies.jellyfinImageService.posterURL(for: item))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: item.name).font(.headline)
                                    if let year = item.productionYear ?? candidate.year {
                                        Text(verbatim: String(year)).foregroundStyle(.secondary)
                                    }
                                    if !candidate.libraries.isEmpty {
                                        Text(verbatim: candidate.libraries.joined(separator: " · ")).foregroundStyle(.secondary)
                                    }
                                    if usedItems.contains(id) {
                                        Text("settings.kinopoisk.catalogAlreadyChosen").foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 4)
                                if selectedID == id {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .kinopoiskRowButtonStyle()
                        .disabled(usedItems.contains(id))
                        .accessibilityIdentifier("kinopoisk.preview.choice")
                    }
                }
                if let error {
                    Text(error).foregroundStyle(.secondary)
                    Button("home.retry") { retry += 1 }
                } else if isLoading {
                    ProgressView()
                } else if items.isEmpty {
                    Text(entry.matchNote == .unmatched ? "settings.kinopoisk.catalogNoLibraryMatch" : "settings.kinopoisk.historyFailed")
                        .foregroundStyle(.secondary)
                }
            }
            if entry.matchNote == .ambiguous && appState.isSeerrConnected {
                Section {
                    NavigationLink("settings.kinopoisk.openCatalog") { KinopoiskSeerrLookup(entry: entry) }
                }
            }
        }
        .task(id: retry) { await load() }
    }

    private func load() async {
        error = nil
        isLoading = true
        items = []
        defer { if !Task.isCancelled { isLoading = false } }
        do {
            let available = try await loadCandidates()
            try Task.checkCancellation()
            candidates = Dictionary(available.map { ($0.itemId, $0) }, uniquingKeysWith: { first, _ in first })
            let ids = available.map(\.itemId)
            for index in stride(from: 0, to: ids.count, by: 50) {
                let batch = Array(ids[index..<min(index + 50, ids.count)])
                let cards = try await loadItems(batch)
                try Task.checkCancellation()
                items.append(contentsOf: cards)
            }
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            if case let APIError.httpError(status, _) = error, status == 410 {
                self.error = "settings.kinopoisk.previewExpired"
            } else {
                self.error = entry.matchNote == .unmatched ? "settings.kinopoisk.catalogLibraryFailed" : "settings.kinopoisk.historyFailed"
            }
        }
    }
}

private struct KinopoiskJellyfinPoster: View {
    let url: URL?
    var sourceURL: URL? = nil
    @State private var failedURL: URL?

    var body: some View {
        AsyncCachedImage(url: url, onLoadFailed: { failedURL = $0 ? url : nil }) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            if let sourceURL, url == nil || failedURL == url {
                KinopoiskSourcePoster(url: sourceURL)
            } else {
                KinopoiskPosterPlaceholder()
            }
        }
        .frame(width: KinopoiskReviewPageMetrics.posterWidth, height: KinopoiskReviewPageMetrics.posterWidth * 1.5)
        .clipShape(.rect(cornerRadius: 8))
        .accessibilityHidden(true)
    }
}

private struct KinopoiskSourcePoster: View {
    let url: URL
    @State private var loaded: (URL, PlatformImage)?

    private nonisolated static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.timeoutIntervalForResource = 15
        return URLSession(configuration: configuration)
    }()

    var body: some View {
        Group {
            if let loaded, loaded.0 == url {
                Image(platformImage: loaded.1).resizable().scaledToFill()
            } else {
                KinopoiskPosterPlaceholder()
            }
        }
        .task(id: url) {
            if let cached = ImageCache.shared.image(for: url) {
                loaded = (url, cached)
            } else if let data = try? await Self.download(url), !Task.isCancelled, let image = PlatformImage(data: data) {
                ImageCache.shared.store(image, for: url)
                loaded = (url, image)
            }
        }
    }

    private nonisolated static func download(_ url: URL) async throws -> Data? {
        let limit = 1_048_576
        let (bytes, response) = try await session.bytes(from: url)
        defer { bytes.task.cancel() }
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.mimeType?.hasPrefix("image/") == true, response.expectedContentLength <= Int64(limit) else { return nil }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { return nil }
            data.append(byte)
        }
        return data
    }
}

private struct KinopoiskPosterPlaceholder: View {
    var body: some View {
        ZStack {
            Color.Theme.surface
            Image(systemName: "film").foregroundStyle(.secondary)
        }
    }
}

private enum KinopoiskReviewPageMetrics {
    #if os(tvOS)
    static let posterWidth: CGFloat = 76
    #else
    static let posterWidth: CGFloat = 48
    #endif
}

private struct KinopoiskReviewPage<Content: View>: View {
    let title: LocalizedStringKey
    var close: (() -> Void)? = nil
    @ViewBuilder let content: () -> Content
    @Environment(\.pageBackground) private var pageBackground

    var body: some View {
        Form(content: content)
            #if os(iOS)
            .mobileSettingsForm().mobileSettingsTitle(title)
            #else
            .formStyle(.grouped).navigationTitle(title)
            #endif
            .toolbar {
                if let close {
                    ToolbarItem(placement: .cancellationAction) {
                        #if os(tvOS)
                        Button("common.close", systemImage: "xmark", action: close)
                            .buttonStyle(.glass).foregroundStyle(.primary)
                        #else
                        GlassCloseButton(action: close).accessibilityLabel(Text("common.close"))
                        #endif
                    }
                }
            }
            .background { pageBackground.ignoresSafeArea() }
    }
}

private extension View {
    func kinopoiskRowButtonStyle() -> some View {
        #if os(tvOS)
        buttonStyle(GhostTileButtonStyle())
        #else
        buttonStyle(.plain)
        #endif
    }
}

private extension KinopoiskPreview.Title {
    func candidate(chosen: UUID?) -> KinopoiskPreview.Candidate? {
        if let chosen { return candidates.first { $0.id == chosen } }
        return candidates.count == 1 ? candidates.first : nil
    }
}

// Name and year open a Seerr suggestion. The viewer confirms the Jellyfin item separately.
nonisolated enum KinopoiskCatalogMatching {
    static func nameKey(_ name: String) -> String {
        let folded = name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        return folded.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }

    @MainActor static func matches(_ title: KinopoiskPreview.Title, among results: [SeerrMedia]) -> [SeerrMedia] {
        guard let year = title.year else { return [] }
        let names = Set([title.title, title.originalTitle].compactMap { $0 }.map(nameKey).filter { !$0.isEmpty })
        let type: SeerrMediaType = title.isSeries ? .tv : .movie
        return results.filter { media in
            media.mediaType == type && media.displayYear == String(year) &&
                [media.title, media.name, media.originalTitle, media.originalName].compactMap { $0 }
                .contains { names.contains(nameKey($0)) }
        }
    }
}

private struct KinopoiskSeerrLookup: View {
    let entry: KinopoiskPreview.Title
    let edit: KinopoiskReviewTitles.Edit?
    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState
    @State private var query: String
    @State private var request: Search
    @State private var results: [SeerrMedia] = []
    @State private var selected: SeerrMedia?
    @State private var pagesByTerm: [String: Int] = [:]
    @State private var isLoading = false
    @State private var failed = false

    private struct Search: Equatable {
        let queries: [String]
        var page = 1
        var automatic = true
        var retry = 0
    }

    init(entry: KinopoiskPreview.Title, edit: KinopoiskReviewTitles.Edit? = nil) {
        self.entry = entry
        self.edit = edit
        var unique = Set<String>()
        let names = [entry.title, entry.originalTitle].compactMap { $0 }.filter {
            let key = KinopoiskCatalogMatching.nameKey($0)
            return !key.isEmpty && unique.insert(key).inserted
        }
        _query = State(initialValue: names.first ?? "")
        _request = State(initialValue: Search(queries: names))
    }

    private var type: SeerrMediaType { entry.isSeries ? .tv : .movie }

    var body: some View {
        Group {
            if !appState.isSeerrConnected {
                KinopoiskReviewPage(title: "settings.kinopoisk.openCatalog") {
                    Text("settings.kinopoisk.connectCatalog").foregroundStyle(.secondary)
                }
            } else if let tmdbID = entry.tmdbID {
                catalogDetail(.stub(tmdbID: tmdbID, mediaType: type, title: entry.title))
            } else if let selected {
                catalogDetail(selected)
            } else {
                searchPage
            }
        }
    }

    private var searchPage: some View {
        KinopoiskReviewPage(title: "settings.kinopoisk.openCatalog") {
            Section {
                TextField("settings.kinopoisk.catalogQuery", text: $query).onSubmit(submit)
                Button("tab.search", action: submit).disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Section {
                ForEach(results, id: \.stableKey) { media in
                    NavigationLink {
                        catalogDetail(media)
                    } label: {
                        HStack(spacing: 12) {
                            SeerrMediaCard(media: media, presentation: .artworkOnly,
                                           artworkWidth: KinopoiskReviewPageMetrics.posterWidth)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: media.displayTitle).font(.headline)
                                if let year = media.displayYear { Text(verbatim: year).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
                if isLoading { ProgressView() }
                else if failed {
                    Text("settings.kinopoisk.catalogFailed").foregroundStyle(.secondary)
                    Button("home.retry") { request.retry += 1 }
                }
                else if pagesByTerm.values.contains(where: { $0 > request.page }) {
                    Button("settings.kinopoisk.catalogMore") { request.page += 1 }
                }
                else if results.isEmpty { Text("settings.kinopoisk.catalogEmpty").foregroundStyle(.secondary) }
            } footer: {
                if !results.isEmpty { Text("settings.kinopoisk.catalogChoose") }
            }
        }
        .task(id: request) { await search(request) }
    }

    private func catalogDetail(_ media: SeerrMedia) -> some View {
        KinopoiskCatalogDetail(media: media, entry: entry, edit: edit)
    }

    private func submit() {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty { request = Search(queries: [value], automatic: false, retry: request.retry + 1) }
    }

    private func search(_ search: Search) async {
        if search.page == 1 { results = []; pagesByTerm = [:] }
        guard !search.queries.isEmpty, appState.isSeerrConnected else { return }
        let profile = appState.profileKey
        let client = dependencies.seerrClient
        let server = client.serverID
        let address = client.baseURL
        let session = client.sessionGeneration
        let isCurrent: @MainActor () -> Bool = {
            !Task.isCancelled && appState.profileKey == profile && client.serverID == server &&
                client.baseURL == address && client.sessionGeneration == session
        }
        isLoading = true
        failed = false
        defer { if !Task.isCancelled { isLoading = false } }
        do {
            var media: [SeerrMedia] = []
            var pages = pagesByTerm
            for term in search.queries where search.page == 1 || (pages[term] ?? 0) >= search.page {
                guard isCurrent() else { throw CancellationError() }
                let result = try await client.request(endpoint: SeerrEndpoint.search(query: term, page: search.page),
                                                      responseType: SeerrSearchResults.self, sessionIsCurrent: isCurrent)
                media.append(contentsOf: result.media.filter { $0.mediaType == type })
                pages[term] = result.totalPages
            }
            var seen = Set(results.map(\.stableKey))
            results.append(contentsOf: media.filter { seen.insert($0.stableKey).inserted })
            pagesByTerm = pages
            let matches = KinopoiskCatalogMatching.matches(entry, among: results)
            if search.automatic, !pages.values.contains(where: { $0 > search.page }), matches.count == 1 { selected = matches.first }
        } catch is CancellationError { }
        catch { if !Task.isCancelled { failed = true } }
    }
}

private struct KinopoiskCatalogDetail: View {
    let media: SeerrMedia
    let entry: KinopoiskPreview.Title
    let edit: KinopoiskReviewTitles.Edit?
    @State private var reference: KinopoiskCatalogReference?

    var body: some View {
        CatalogDetailView(media: media, onKinopoiskMatch: edit?.loadCatalogMatches == nil ? nil : { reference = $0 })
            .sheet(item: $reference) { providerIDs in
                if let edit, let load = edit.loadCatalogMatches {
                    NavigationStack {
                        KinopoiskCandidatePicker(entry: entry, selectedID: edit.catalogChoices.wrappedValue[entry.key]?.itemId,
                                                 usedItems: edit.itemsChosenElsewhere(for: entry.key),
                                                 loadCandidates: { try await load(entry.key, providerIDs) }, loadItems: edit.loadItems,
                                                 select: { edit.catalogChoices.wrappedValue[entry.key] = $0 },
                                                 close: { reference = nil })
                    }
                }
            }
    }
}
