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

nonisolated struct KinopoiskImportRequest: Encodable, Sendable {
    enum Mode: String, Encodable { case watched, watchedAndRatings }
    let mode: Mode
    let profileId: String?
    let csv: Data?

    static func validID(_ value: String) -> Bool {
        (1...16).contains(value.utf8.count) && value.first != "0" && value.utf8.allSatisfy { (48...57).contains($0) }
    }
}

private nonisolated struct KinopoiskEndpoint: APIEndpoint {
    let input: KinopoiskImportRequest
    let path = "/Mediaflow/v1/imports/kinopoisk"
    let method = HTTPMethod.post
    let bypassesResponseCache = true
    let timeoutInterval: TimeInterval? = 225
    var body: (any Encodable & Sendable)? { input }
}

nonisolated struct KinopoiskImportResult: Decodable, Sendable {
    let rows, marked, ratingsAdded, ratingsPreserved, alreadyPlayed: Int
    let seriesSkipped, progressPreserved, unmatched, ambiguous, invalid, duplicates, errors: Int
    let interrupted: Bool
    var skipped: Int { unmatched + ambiguous + invalid + duplicates }
}

struct KinopoiskImportView: View {
    @Environment(\.appState) private var appState

    var body: some View {
        KinopoiskForm(profile: appState.profileKey)
            .id(appState.profileKey)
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
    @State private var message: LocalizedStringKey?
    @State private var result: KinopoiskImportResult?
    #if os(tvOS)
    private enum Control: Hashable { case profileID, mode, sync }
    @FocusState private var focusedControl: Control?
    #endif

    var body: some View {
        #if os(tvOS)
        TVSettingsPage(title: Text("settings.kinopoisk.title")) {
            TVSettingsGroup { destination.padding(22) }
            TVSettingsGroup { source.padding(22) }.focusSection()
            TVSettingsGroup { options.padding(22) }.focusSection()
            action.focusSection()
            feedback
        }
        .defaultFocus($focusedControl, .profileID)
        .onAppear { focusedControl = .profileID }
        .onDisappear(perform: clear)
        #else
        Form {
            Section { destination }
            Section { source }
            Section { options }
            Section { action }
            feedback
        }
        #if os(iOS)
        .mobileSettingsForm().mobileSettingsTitle("settings.kinopoisk.title")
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
            Text(verbatim: [appState.activeUser?.name, appState.activeServer?.name].compactMap { $0 }.joined(separator: " · "))
                .font(.headline)
        }
    }

    @ViewBuilder private var source: some View {
        VStack(alignment: .leading, spacing: 10) {
            if csv == nil {
                TextField("settings.kinopoisk.id", text: $profileID)
                    #if os(iOS) || os(tvOS)
                    .keyboardType(.numberPad)
                    #endif
                    #if os(tvOS)
                    .focused($focusedControl, equals: .profileID)
                    .onSubmit { focusedControl = .mode }
                    #endif
                    .autocorrectionDisabled().accessibilityIdentifier("kinopoisk.id")
                Text("settings.kinopoisk.hint").font(.footnote).foregroundStyle(.secondary)
            }
            #if !os(tvOS)
            if csv != nil {
                Label("settings.kinopoisk.csvReady", systemImage: "doc.text")
                Button("settings.kinopoisk.useID") { csv = nil }
            } else {
                Button("settings.kinopoisk.file") { pickingFile = true }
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
            }
            #if os(tvOS)
            .focused($focusedControl, equals: .mode)
            #endif
            .disabled(work != nil)
            Text("settings.kinopoisk.scope").font(.footnote).foregroundStyle(.secondary)
            Text("settings.kinopoisk.privacy").font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var action: some View {
        Button(action: submit) {
            HStack {
                if work != nil { ProgressView() }
                Text(work == nil ? "settings.kinopoisk.sync" : "settings.kinopoisk.working")
            }
        }
        .buttonStyle(.glass).foregroundStyle(.primary)
        #if os(tvOS)
        .focused($focusedControl, equals: .sync)
        #endif
        .disabled(work != nil || profile == nil || (csv == nil && !KinopoiskImportRequest.validID(profileID)))
        .accessibilityIdentifier("kinopoisk.sync")
    }

    @ViewBuilder private var feedback: some View {
        if let message { Text(message).foregroundStyle(.primary).accessibilityIdentifier("kinopoisk.error") }
        if let result {
            VStack(alignment: .leading, spacing: 8) {
                Text(resultTitle(result)).font(.headline)
                if result.rows > 0 {
                    line("settings.kinopoisk.marked", result.marked)
                    line("settings.kinopoisk.added", result.ratingsAdded)
                    line("settings.kinopoisk.kept", result.ratingsPreserved)
                    if result.alreadyPlayed > 0 { line("settings.kinopoisk.already", result.alreadyPlayed) }
                    if result.seriesSkipped > 0 { line("settings.kinopoisk.series", result.seriesSkipped) }
                    if result.progressPreserved > 0 { line("settings.kinopoisk.progress", result.progressPreserved) }
                    line("settings.kinopoisk.skipped", result.skipped)
                    if result.unmatched > 0 { line("settings.kinopoisk.unmatched", result.unmatched) }
                    if result.ambiguous > 0 { line("settings.kinopoisk.ambiguous", result.ambiguous) }
                    if result.invalid > 0 { line("settings.kinopoisk.invalid", result.invalid) }
                    if result.duplicates > 0 { line("settings.kinopoisk.duplicates", result.duplicates) }
                    line("settings.kinopoisk.errors", result.errors)
                }
            }
            .accessibilityIdentifier("kinopoisk.result")
        }
    }

    private func resultTitle(_ value: KinopoiskImportResult) -> LocalizedStringKey {
        if value.rows == 0 { return "settings.kinopoisk.empty" }
        if value.interrupted || value.errors > 0 { return "settings.kinopoisk.partial" }
        if value.skipped + value.seriesSkipped + value.progressPreserved > 0 { return "settings.kinopoisk.withSkips" }
        return "settings.kinopoisk.finished"
    }

    private func line(_ title: LocalizedStringKey, _ count: Int) -> some View {
        LabeledContent { Text(count, format: .number).monospacedDigit() } label: { Text(title) }
    }

    private func clear() {
        work?.cancel()
        work = nil
        csv = nil
        profileID = ""
    }

    private func submit() {
        let session = dependencies.sessionRegistry.active
        let client = session.client
        guard work == nil, let profile, profile == appState.profileKey, session.server?.id == profile.serverID,
              session.userID == profile.userID, let token = client.accessToken,
              let address = client.baseURL, csv != nil || KinopoiskImportRequest.validID(profileID) else { return }
        let current = { appState.profileKey == profile && session.server?.id == profile.serverID && session.userID == profile.userID
            && client.accessToken == token && client.baseURL == address && !Task.isCancelled }
        let input = KinopoiskImportRequest(mode: mode, profileId: csv == nil ? profileID : nil, csv: csv)
        profileID = ""
        csv = nil
        result = nil
        message = nil
        work = Task {
            defer { work = nil }
            do {
                guard try await client.mediaflowFeatures(viewerID: profile.userID, token: token, isCurrent: current).contains("kinopoiskImport") else {
                    if current() { message = "settings.kinopoisk.plugin" }; return
                }
                let report = try await client.request(endpoint: KinopoiskEndpoint(input: input), responseType: KinopoiskImportResult.self,
                                                      sessionIsCurrent: current)
                guard current() else { return }
                result = report
                if report.marked > 0 || report.ratingsAdded > 0 {
                    NotificationCenter.default.post(name: .homePlayedDidChange, object: nil)
                }
            } catch {
                if current() { message = Self.failure(error) }
            }
        }
    }

    private static func failure(_ error: Error) -> LocalizedStringKey {
        guard let api = error as? APIError else { return "settings.kinopoisk.uncertain" }
        if api.isUnauthorized { return "settings.kinopoisk.denied" }
        guard case let .httpError(status, data) = api else { return "settings.kinopoisk.uncertain" }
        if status == 404 { return "settings.kinopoisk.plugin" }
        if status == 429 { return "settings.kinopoisk.busy" }
        if status == 413 { return "settings.kinopoisk.limit" }
        switch APIError.extractErrorMessage(from: data) {
        case "invalidCsv": return "settings.kinopoisk.fileError"
        case "tooLarge": return "settings.kinopoisk.limit"
        case "sourceUnavailable", "sourceChanged": return "settings.kinopoisk.unavailable"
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
