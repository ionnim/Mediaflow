import SwiftUI
#if !os(tvOS)
import UniformTypeIdentifiers
#endif

struct KinopoiskSettingsIcon: View {
    var body: some View {
        #if os(tvOS)
        let size: CGFloat = 44
        #else
        let size: CGFloat = 32
        #endif
        Image("Kinopoisk").resizable().scaledToFit().padding(size / 7)
            .foregroundStyle(.white).frame(width: size, height: size)
            .background(Color(red: 1, green: 0.33, blue: 0), in: .rect(cornerRadius: size / 4))
            .accessibilityHidden(true)
    }
}

struct KinopoiskImportView: View {
    @Environment(\.appState) private var appState
    var handoff: KinopoiskHandoff? = nil

    var body: some View {
        if let handoff, !handoff.matches(appState.profileKey) {
            Text("settings.kinopoisk.otherProfile")
                .padding().navigationTitle("settings.kinopoisk.title")
        } else {
            KinopoiskForm(profile: appState.profileKey, handoff: handoff)
                .id(appState.profileKey)
        }
    }
}

private struct KinopoiskForm: View {
    let profile: ProfileKey?
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @State private var profileID = ""
    @State private var mode = KinopoiskImportRequest.Mode.watched
    @State private var csv: Data?
    @State private var pickingFile = false
    @State private var work: Task<Void, Never>?
    @State private var message: LocalizedStringResource?
    @State private var result: KinopoiskImportResult?
    @State private var preview: KinopoiskPreview?
    @State private var previewToDiscard: UUID?
    @State private var skippedTitles: [KinopoiskPreview.Title] = []
    @State private var undoResult: KinopoiskUndoResult?
    @State private var confirmsUndo = false
    @State private var readingPage: KinopoiskReadingProgress?
    @State private var selectedItem: JellyfinItem?
    @AppStorage private var savedHistory: Data
    @AppStorage private var savedUndo: Data
    #if os(tvOS)
    @State private var lastSourceID: String?
    @State private var phoneCode: KinopoiskHandoff?
    private enum Control: Hashable { case profileID, mode, sync, phone }
    @FocusState private var focusedControl: Control?
    #elseif os(iOS)
    @FocusState private var profileFieldFocused: Bool
    #endif

    init(profile: ProfileKey?, handoff: KinopoiskHandoff?) {
        self.profile = profile
        _profileID = State(initialValue: handoff?.sourceID ?? "")
        _mode = State(initialValue: handoff?.mode ?? .watched)
        _savedHistory = AppStorage(wrappedValue: Data(),
                                   profile.map(KinopoiskImportHistory.key(for:)) ?? "kinopoiskImportHistory.noProfile")
        _savedUndo = AppStorage(wrappedValue: Data(),
                                profile.map(KinopoiskImportHistory.undoKey(for:)) ?? "kinopoiskImportUndo.noProfile")
    }

    var body: some View {
        form
            .detailCover(item: $selectedItem) { DetailRouterView(item: $0) }
            .sheet(item: $preview, onDismiss: discardPreview) { ready in
                KinopoiskImportReview(preview: ready, destination: destinationName, loadItems: loadHistory,
                                      loadCatalogMatches: { key, reference in
                                          try await loadCatalogMatches(previewID: ready.id, key: key, reference: reference)
                                      },
                                      confirm: { selection in try await apply(selection, preview: ready) },
                                      close: { preview = nil })
            }
            .alert("settings.kinopoisk.undo", isPresented: $confirmsUndo) {
                Button("common.cancel", role: .cancel) { }
                Button("settings.kinopoisk.undoConfirm", role: .destructive, action: undo)
            } message: {
                Text("settings.kinopoisk.undoConfirmation")
            }
    }

    private var historyIDs: [UUID] { KinopoiskImportHistory.itemIDs(in: savedHistory) }
    private var sourceID: String? { KinopoiskImportRequest.sourceID(from: profileID) }
    private var destinationName: String {
        [appState.activeUser?.name, appState.activeServer?.name].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder private var form: some View {
        #if os(tvOS)
        TVSettingsPage(title: Text("settings.kinopoisk.title")) {
            TVSettingsGroup { destination.padding(22) }
            TVSettingsGroup { source.padding(22) }.focusSection()
            TVSettingsGroup { options.padding(22) }.focusSection()
            action.focusSection()
            feedback
            if !savedUndo.isEmpty { undoAction.focusSection() }
            history
            if let profile, let handoff = KinopoiskHandoff(sourceID: sourceID ?? (profileID.isEmpty ? lastSourceID ?? "" : ""),
                                                          mode: mode, profile: profile), work == nil {
                Button { phoneCode = handoff } label: { Label("settings.kinopoisk.onPhone", systemImage: "qrcode") }
                    .buttonStyle(TVSettingsActionStyle())
                    .focused($focusedControl, equals: .phone)
                    .accessibilityIdentifier("kinopoisk.onPhone")
            }
        }
        .defaultFocus($focusedControl, .profileID)
        .onAppear { focusedControl = .profileID }
        .onDisappear(perform: clear)
        .sheet(item: $phoneCode) { handoff in
            KinopoiskQRCode(url: handoff.url, title: "settings.kinopoisk.scanImport")
        }
        #else
        Form {
            Section { destination }
            Section { source }
            Section { options }
            Section {
                action.listRowBackground(Color.clear).listRowSeparator(.hidden)
            }
            feedback
            if !savedUndo.isEmpty { Section { undoAction } }
            history
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
        }
        #if os(iOS)
        .mobileSettingsForm().mobileSettingsTitle("settings.kinopoisk.title")
        .scrollDismissesKeyboard(.interactively)
        #else
        .formStyle(.grouped).navigationTitle("settings.kinopoisk.title")
        #endif
        .fileImporter(isPresented: $pickingFile, allowedContentTypes: [.commaSeparatedText, .plainText]) { selection in
            guard case .success(let url) = selection, let profile, appState.profileKey == profile, work == nil else { return }
            work = Task {
                defer { work = nil }
                do {
                    let bytes = try await Self.readFile(url)
                    guard !Task.isCancelled, appState.profileKey == profile else { return }
                    csv = bytes
                    profileID = ""
                    result = nil
                    message = nil
                } catch {
                    if !Task.isCancelled { csv = nil; message = "settings.kinopoisk.fileError" }
                }
            }
        }
        .onDisappear(perform: clear)
        #endif
    }

    @ViewBuilder private var destination: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("settings.kinopoisk.destination").font(.caption).foregroundStyle(.secondary)
            Text(verbatim: destinationName).font(.headline)
        }
    }

    @ViewBuilder private var source: some View {
        VStack(alignment: .leading, spacing: 10) {
            if csv == nil {
                HStack {
                    TextField("settings.kinopoisk.profileInput", text: $profileID)
                        #if os(iOS) || os(tvOS)
                        .keyboardType(.URL)
                        #endif
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .focused($profileFieldFocused)
                        .submitLabel(.done)
                        .onSubmit { profileFieldFocused = false }
                        #elseif os(tvOS)
                        .focused($focusedControl, equals: .profileID)
                        .onSubmit { focusedControl = .mode }
                        #endif
                        .autocorrectionDisabled().accessibilityIdentifier("kinopoisk.id")
                    #if os(iOS)
                    if profileFieldFocused {
                        Button("common.done") { profileFieldFocused = false }
                            .buttonStyle(.glass).foregroundStyle(.primary)
                            .accessibilityIdentifier("kinopoisk.keyboard.done")
                    }
                    #endif
                }
                KinopoiskProfileLink()
                Text("settings.kinopoisk.hint").font(.footnote).foregroundStyle(.secondary)
            }
            #if !os(tvOS)
            if csv != nil {
                Label("settings.kinopoisk.csvReady", systemImage: "doc.text")
                Button("settings.kinopoisk.useID") { csv = nil }
            } else {
                Button("settings.kinopoisk.file") {
                    #if os(iOS)
                    profileFieldFocused = false
                    #endif
                    pickingFile = true
                }
                    .accessibilityIdentifier("kinopoisk.file")
            }
            #else
            Text("settings.kinopoisk.tvFile").font(.footnote).foregroundStyle(.secondary)
            #endif
        }
        .disabled(work != nil)
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("settings.kinopoisk.mode", selection: $mode) {
                Text("settings.kinopoisk.watched").tag(KinopoiskImportRequest.Mode.watched)
                Text("settings.kinopoisk.ratings").tag(KinopoiskImportRequest.Mode.watchedAndRatings)
                Text("settings.kinopoisk.ratingsOnly").tag(KinopoiskImportRequest.Mode.ratings)
            }
            #if os(tvOS)
            .focused($focusedControl, equals: .mode)
            #endif
            .disabled(work != nil)
            .accessibilityIdentifier("kinopoisk.mode")
            Text("settings.kinopoisk.scope").font(.footnote).foregroundStyle(.secondary)
            Text("settings.kinopoisk.privacy").font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var action: some View {
        KinopoiskGlassAction(title: actionTitle, isWorking: work != nil, perform: submit)
        #if os(tvOS)
        .focused($focusedControl, equals: .sync)
        #endif
        .frame(maxWidth: .infinity)
        .disabled(work != nil || profile == nil || (csv == nil && sourceID == nil))
        .accessibilityIdentifier("kinopoisk.sync")
    }

    private var actionTitle: LocalizedStringKey {
        guard let readingPage else { return work == nil ? "settings.kinopoisk.preview" : "settings.kinopoisk.working" }
        if let total = readingPage.totalPages { return "settings.kinopoisk.reading \(readingPage.page) of \(total)" }
        return "settings.kinopoisk.reading \(readingPage.page)"
    }

    private var undoAction: some View {
        Button(role: .destructive) { confirmsUndo = true } label: {
            Label("settings.kinopoisk.undo", systemImage: "arrow.uturn.backward")
        }
        #if os(tvOS)
        .buttonStyle(GhostTileButtonStyle())
        #endif
        .disabled(work != nil)
        .accessibilityIdentifier("kinopoisk.undo")
    }

    @ViewBuilder private var feedback: some View {
        if let message { Text(message).foregroundStyle(.primary).accessibilityIdentifier("kinopoisk.error") }
        if let result {
            VStack(alignment: .leading, spacing: 8) {
                Text(resultTitle(result)).font(.headline)
                if result.rows > 0 {
                    line("settings.kinopoisk.sourceRows", result.rows)
                    line("settings.kinopoisk.marked", result.marked)
                    line("settings.kinopoisk.added", result.ratingsAdded)
                    line("settings.kinopoisk.kept", result.ratingsPreserved)
                    if result.alreadyPlayed > 0 { line("settings.kinopoisk.already", result.alreadyPlayed) }
                    if result.seriesSkipped > 0 { line("settings.kinopoisk.series", result.seriesSkipped) }
                    if result.progressPreserved > 0 { line("settings.kinopoisk.progress", result.progressPreserved) }
                    if let matches = result.catalogMatched, matches > 0 { line("settings.kinopoisk.catalogMatched", matches) }
                    line("settings.kinopoisk.skipped", result.skipped)
                    if result.unmatched > 0 {
                        issuesLine("settings.kinopoisk.unmatched", result.unmatched, titles: skippedTitles.filter { $0.matchNote == .unmatched })
                    }
                    if result.ambiguous > 0 {
                        issuesLine("settings.kinopoisk.ambiguous", result.ambiguous, titles: skippedTitles.filter { $0.matchNote != .unmatched })
                    }
                    if result.invalid > 0 { line("settings.kinopoisk.invalid", result.invalid) }
                    if result.duplicates > 0 { line("settings.kinopoisk.duplicates", result.duplicates) }
                    if let excluded = result.excluded, excluded > 0 { line("settings.kinopoisk.excluded", excluded) }
                    if let changed = result.previewChanged, changed > 0 { line("settings.kinopoisk.previewChanged", changed) }
                    line("settings.kinopoisk.errors", result.errors)
                    if result.skipped > 0 || result.seriesSkipped > 0 || result.progressPreserved > 0
                        || result.ratingsPreserved > 0 {
                        Text("settings.kinopoisk.skipExplanation")
                            .font(.footnote).foregroundStyle(.secondary)
                            .padding(.top, 4)
                    }
                    if result.appliedItemIds == nil, result.marked > 0 || result.ratingsAdded > 0 {
                        Text("settings.kinopoisk.historyNeedsPlugin").font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityIdentifier("kinopoisk.result")
        }
        if let undoResult {
            VStack(alignment: .leading, spacing: 8) {
                Text(undoResult.errors == 0 ? "settings.kinopoisk.undoDone" : "settings.kinopoisk.undoPartial").font(.headline)
                line("settings.kinopoisk.unmarked", undoResult.unmarked)
                line("settings.kinopoisk.ratingsRemoved", undoResult.ratingsRemoved)
                if undoResult.preserved > 0 { line("settings.kinopoisk.undoPreserved", undoResult.preserved) }
                if undoResult.errors > 0 { line("settings.kinopoisk.errors", undoResult.errors) }
            }
            .accessibilityIdentifier("kinopoisk.undo.result")
        }
    }

    @ViewBuilder private var history: some View {
        let ids = historyIDs
        if !ids.isEmpty {
            let grid = KinopoiskImportedTitles(ids: ids, presentation: .grid, loadPage: loadHistory)
            KinopoiskImportedTitles(ids: ids, presentation: .shelf(destination: AnyView(grid), select: { selectedItem = $0 }),
                                    loadPage: loadHistory)
                .disabled(work != nil)
        }
    }

    private func resultTitle(_ value: KinopoiskImportResult) -> LocalizedStringKey {
        if value.rows == 0 { return "settings.kinopoisk.empty" }
        if value.interrupted || value.errors > 0 { return "settings.kinopoisk.partial" }
        if value.skipped + value.seriesSkipped + value.progressPreserved + (value.previewChanged ?? 0) > 0 {
            return "settings.kinopoisk.withSkips"
        }
        return "settings.kinopoisk.finished"
    }

    @ViewBuilder private func issuesLine(_ title: LocalizedStringKey, _ count: Int, titles: [KinopoiskPreview.Title]) -> some View {
        if titles.isEmpty {
            line(title, count)
        } else {
            NavigationLink {
                KinopoiskReviewTitles(title: title, entries: titles)
            } label: {
                line(title, count)
            }
        }
    }

    private func line(_ title: LocalizedStringKey, _ count: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(count, format: .number).monospacedDigit().foregroundStyle(.secondary).fixedSize()
        }
        .accessibilityElement(children: .combine)
    }

    private func clear() {
        work?.cancel()
        csv = nil
        profileID = ""
        readingPage = nil
        #if os(tvOS)
        lastSourceID = nil
        #endif
    }

    private func submit() {
        guard work == nil, csv != nil || sourceID != nil,
              let (profile, client, token, current) = importSession() else { return }
        #if os(iOS)
        profileFieldFocused = false
        #endif
        let input = KinopoiskImportRequest(mode: mode, profileId: csv == nil ? sourceID : nil, csv: csv)
        result = nil
        message = nil
        undoResult = nil
        skippedTitles = []
        #if os(tvOS)
        lastSourceID = nil
        #endif
        work = Task {
            defer { work = nil; readingPage = nil }
            do {
                let ready = try await client.previewKinopoisk(input, viewerID: profile.userID, token: token, isCurrent: current) {
                    readingPage = $0
                }
                guard current() else { return }
                previewToDiscard = ready.id
                preview = ready
            } catch {
                guard current() else { return }
                message = Self.failure(error)
                #if os(tvOS)
                if case let APIError.httpError(status, data) = error, status == 422,
                   let reason = APIError.extractErrorMessage(from: data), ["sourceUnavailable", "sourceChanged"].contains(reason) {
                    lastSourceID = input.profileId
                    focusedControl = .phone
                }
                #endif
            }
        }
    }

    private func apply(_ selection: KinopoiskSelection, preview: KinopoiskPreview) async throws {
        guard let (_, client, _, current) = importSession() else { throw CancellationError() }
        let report = try await client.applyKinopoisk(selection, isCurrent: current)
        guard current() else { throw CancellationError() }
        if let ids = report.appliedItemIds, !ids.isEmpty {
            let existing = Set(historyIDs)
            if let receipt = report.undo {
                let inserted = KinopoiskImportHistory.merging(ids.filter { !existing.contains($0) }, into: Data())
                savedUndo = (try? PropertyListEncoder().encode(KinopoiskSavedUndo(receipt: receipt, insertedHistory: inserted))) ?? Data()
            } else {
                savedUndo = Data()
            }
            savedHistory = KinopoiskImportHistory.merging(ids, into: savedHistory)
            NotificationCenter.default.post(name: .homePlayedDidChange, object: nil)
        }
        skippedTitles = preview.titles.compactMap { title in report.issues?[title.key].map { title.skipped(for: $0) } }
        result = report
        profileID = ""
        csv = nil
        previewToDiscard = nil
        self.preview = nil
    }

    private func discardPreview() {
        guard let id = previewToDiscard else { return }
        previewToDiscard = nil
        guard let (_, client, _, current) = importSession() else { return }
        Task { await client.discardKinopoiskPreview(id, isCurrent: current) }
    }

    private func undo() {
        guard work == nil, let (_, client, _, current) = importSession() else { return }
        guard let saved = try? PropertyListDecoder().decode(KinopoiskSavedUndo.self, from: savedUndo) else {
            savedUndo = Data()
            message = "settings.kinopoisk.undoExpired"
            return
        }
        message = nil
        work = Task {
            defer { work = nil }
            do {
                let restored = try await client.undoKinopoisk(saved.receipt.id, isCurrent: current)
                guard current() else { return }
                let insertion = Set(KinopoiskImportHistory.itemIDs(in: saved.insertedHistory))
                let remove = insertion.intersection(restored.restoredItemIds)
                savedHistory = KinopoiskImportHistory.merging(historyIDs.filter { !remove.contains($0) }, into: Data())
                if restored.errors == 0 { savedUndo = Data() }
                result = nil
                skippedTitles = []
                undoResult = restored
                if restored.unmarked + restored.ratingsRemoved > 0 {
                    NotificationCenter.default.post(name: .homePlayedDidChange, object: nil)
                }
            } catch {
                guard current() else { return }
                if case let APIError.httpError(status, _) = error, status == 410 {
                    savedUndo = Data()
                    message = "settings.kinopoisk.undoExpired"
                } else {
                    if case let APIError.httpError(status, _) = error, status == 429 {
                        message = "settings.kinopoisk.busy"
                    } else {
                        message = "settings.kinopoisk.undoFailed"
                    }
                }
            }
        }
    }

    private func importSession() -> (ProfileKey, JellyfinClient, String, () -> Bool)? {
        let session = dependencies.sessionRegistry.active
        let client = session.client
        guard let profile, profile == appState.profileKey, session.server?.id == profile.serverID,
              session.userID == profile.userID, let token = client.accessToken,
              let address = client.baseURL else { return nil }
        let current = { appState.profileKey == profile && dependencies.sessionRegistry.active === session
            && session.server?.id == profile.serverID && session.userID == profile.userID
            && client.accessToken == token && client.baseURL == address && !Task.isCancelled }
        return (profile, client, token, current)
    }

    private func loadHistory(_ ids: [UUID]) async throws -> [JellyfinItem] {
        guard let (profile, client, _, current) = importSession() else { throw CancellationError() }
        return try await client.kinopoiskImportedItems(ids, profile: profile, isCurrent: current)
    }

    private func loadCatalogMatches(previewID: UUID, key: String, reference: KinopoiskCatalogReference) async throws -> [KinopoiskPreview.Candidate] {
        guard let (_, client, _, current) = importSession() else { throw CancellationError() }
        return try await client.kinopoiskCatalogMatches(previewID: previewID, key: key, reference: reference, isCurrent: current)
    }

    private static func failure(_ error: Error) -> LocalizedStringResource {
        if let sourceError = error as? KinopoiskImportError { return sourceError.message }
        guard let api = error as? APIError else { return "settings.kinopoisk.uncertain" }
        if api.isUnauthorized { return "settings.kinopoisk.denied" }
        guard case let .httpError(status, data) = api else { return "settings.kinopoisk.uncertain" }
        if status == 404 { return "settings.kinopoisk.plugin" }
        if status == 429 { return "settings.kinopoisk.busy" }
        if status == 413 { return "settings.kinopoisk.limit" }
        switch APIError.extractErrorMessage(from: data) {
        case "invalidCsv": return "settings.kinopoisk.fileError"
        case "tooLarge": return "settings.kinopoisk.limit"
        case "sourceUnavailable", "sourceChanged":
            #if os(tvOS)
            return "settings.kinopoisk.unavailable"
            #else
            return "settings.kinopoisk.guestUnavailable"
            #endif
        default: return "settings.kinopoisk.uncertain"
        }
    }

    #if !os(tvOS)
    @concurrent nonisolated private static func readFile(_ url: URL) async throws -> Data {
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var result = Data()
        let limit = 2 * 1024 * 1024
        while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
            try Task.checkCancellation()
            guard chunk.count <= limit - result.count else { throw CocoaError(.fileReadTooLarge) }
            result.append(chunk)
        }
        return result
    }
    #endif
}

private struct KinopoiskProfileLink: View {
    private static let url = URL(string: "https://www.kinopoisk.ru/mykp/edit_main/")!

    #if os(tvOS)
    @State private var showsCode = false

    var body: some View {
        Button {
            showsCode = true
        } label: {
            Label("settings.kinopoisk.openProfile", systemImage: "qrcode")
        }
        .accessibilityIdentifier("kinopoisk.openProfile")
        .sheet(isPresented: $showsCode) {
            KinopoiskQRCode(url: Self.url, title: "settings.kinopoisk.scanProfile", showsURL: true)
        }
    }
    #else
    var body: some View {
        Link(destination: Self.url) {
            Label("settings.kinopoisk.openProfile", systemImage: "arrow.up.right.square")
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("kinopoisk.openProfile")
    }
    #endif
}

#if os(tvOS)
private struct KinopoiskQRCode: View {
    let url: URL
    let title: LocalizedStringKey
    var showsURL = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 24) {
            Text(title)
                .font(.title2)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let code = PlatformImage.qrCode(for: url) {
                Image(platformImage: code)
                    .interpolation(.none).resizable().scaledToFit()
                    .frame(width: 280, height: 280)
                    .padding(24).background(.white, in: .rect(cornerRadius: 16))
                    .accessibilityHidden(true)
            }
            if showsURL {
                Text(verbatim: url.absoluteString)
                    .font(.callout.monospaced())
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            Button("common.done") { dismiss() }.buttonStyle(.glass).foregroundStyle(.primary)
        }
        .padding(.horizontal, 64)
        .padding(.vertical, 48)
        .frame(maxWidth: 1120)
    }
}
#endif
