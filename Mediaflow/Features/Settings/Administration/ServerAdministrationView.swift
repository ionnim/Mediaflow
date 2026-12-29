import SwiftUI

nonisolated func adminText(_ source: String) -> String {
    String(localized: String.LocalizationValue(source == "none" ? "Disabled" : source), table: "Administration")
}

extension EnvironmentValues {
    @Entry var serverAdministration: JellyfinAdministration?
}

extension JellyfinAdministration {
    convenience init?(identity: StatisticsIdentity, appState: AppState, dependencies: DependencyContainer) {
        let client = dependencies.jellyfinClient
        guard let token = client.accessToken, !token.isEmpty, let server = appState.activeServer,
              identity.isCurrent(appState: appState, dependencies: dependencies) else { return nil }
        let profile = identity.profile
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config,
                                 delegate: ProvisioningSessionDelegate(trustSavedCertificate: true), delegateQueue: nil)
        let current = {
            client.accessToken == token && identity.isCurrent(appState: appState, dependencies: dependencies)
        }
        self.init(serverID: profile.serverID, userID: profile.userID, name: server.name,
                  version: server.version ?? "", session: session, isCurrent: current) {
            let base = try await client.admittedBaseURL()
            guard current() else { throw AdminFailure.denied }
            return (base, client.buildAuthHeader())
        }
    }

    func dashboard(_ route: String) -> URL? {
        guard active, let webBase else { return nil }
        var components = URLComponents(url: webBase.appendingPathComponent("web/index.html"), resolvingAgainstBaseURL: false)
        components?.fragment = "/dashboard/" + route
        return components?.url
    }
}

enum AdminSection: String, CaseIterable {
    case general = "General", libraries = "Libraries"
    #if !os(tvOS)
    case optimizer = "Mediaflow Optimizer"
    #endif
    case playback = "Playback", live = "Live TV"
    case keys = "API keys", backups = "Backups", logs = "Server logs", tasks = "Scheduled tasks"

    var style: (String, Color, String) {
        switch self {
        case .general: ("gearshape.fill", .gray, "settings")
        case .libraries: ("books.vertical.fill", .orange, "libraries")
        #if !os(tvOS)
        case .optimizer: ("magnifyingglass.circle.fill", .teal, "optimizer")
        #endif
        case .playback: ("play.rectangle.fill", .blue, "playback/transcoding")
        case .live: ("dot.radiowaves.left.and.right", .indigo, "livetv")
        case .keys: ("key.fill", .yellow, "keys")
        case .backups: ("externaldrive.fill", .teal, "backups")
        case .logs: ("doc.text.fill", .purple, "logs")
        case .tasks: ("calendar.badge.clock", .red, "tasks")
        }
    }

    @ViewBuilder func destination(_ service: JellyfinAdministration) -> some View {
        switch self {
        case .general: AdminConfigurationView(service: service, tab: .general)
        case .libraries: AdminLibrariesView(service: service)
        #if !os(tvOS)
        case .optimizer: AdminOptimizerView(service: service)
        #endif
        case .playback: AdminPlaybackView(service: service)
        case .live: AdminLiveTVView(service: service)
        case .keys: AdminKeysView(service: service)
        case .backups: AdminBackupsView(service: service)
        case .logs: AdminLogsView(service: service)
        case .tasks: AdminTasksView(service: service)
        }
    }
}

struct ServerAdministrationView: View {
    @Environment(\.serverAdministration) private var candidate
    @State private var bound: JellyfinAdministration?
    @State private var failed = false

    var body: some View {
        Group {
            if let bound, bound === candidate, bound.active {
                AdminForm(service: bound, title: String(localized: "settings.mobile.administration")) {
                    Section {
                        Label(bound.serverLabel, systemImage: "server.rack").font(.headline)
                        Text("Jellyfin \(bound.version)").foregroundStyle(.secondary)
                    }
                    Section {
                        ForEach(AdminSection.allCases, id: \.self) { section in
                            NavigationLink {
                                section.destination(bound)
                            } label: {
                                HStack(spacing: 14) {
                                    let (symbol, tint, _) = section.style
                                    #if os(macOS)
                                    Image(systemName: symbol).frame(width: 26, height: 26).foregroundStyle(.white)
                                        .background(tint.gradient, in: .rect(cornerRadius: 6))
                                    #else
                                    SettingsDirectoryIcon(symbol: symbol, tint: tint)
                                    #endif
                                    Text(adminText(section.rawValue))
                                }
                                .padding(.vertical, 4)
                            }
                            .accessibilityIdentifier("admin." + section.style.2)
                        }
                    }
                }
            } else if bound != nil || candidate == nil || failed {
                AdminDenied()
            } else {
                ProgressView()
            }
        }
        .task {
            guard bound == nil, let candidate else { return }
            do {
                try await candidate.identify()
                if candidate.active { bound = candidate }
            } catch { failed = true }
        }
    }
}

private struct AdminDenied: View {
    var body: some View {
        ContentUnavailableView(adminText("Administrator access unavailable"), systemImage: "lock.shield",
            description: Text(adminText("Check the active server, profile and permissions. Reopen Settings to reconnect.")))
    }
}

struct AdminForm<Content: View>: View {
    let service: JellyfinAdministration
    let title: String
    @ViewBuilder let content: () -> Content
    @Environment(\.dismiss) private var dismiss
    @Environment(\.pageBackground) private var pageBackground

    var body: some View {
        if service.active {
            #if os(tvOS)
            VStack(spacing: 18) {
                HStack {
                    TVSettingsGlassButton(symbol: "chevron.backward", title: "common.back") { dismiss() }
                    Text(title).font(.title2.bold()).frame(maxWidth: .infinity)
                    Color.clear.frame(width: 76, height: 1)
                }
                List { content() }
            }
            .frame(maxWidth: 1160)
            .hidesNavigationBarChrome()
            .background { pageBackground.ignoresSafeArea() }
            #else
            Form { content() }
                #if os(iOS)
                .mobileSettingsForm()
                .navigationBarTitleDisplayMode(.inline)
                #else
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
                .background { pageBackground.ignoresSafeArea() }
                .frame(minWidth: 480, minHeight: 420)
                #endif
                .navigationTitle(title)
            #endif
        } else {
            AdminDenied()
        }
    }
}

struct AdminWebLink: View {
    let service: JellyfinAdministration
    let route: String
    var body: some View {
        if let url = service.dashboard(route) {
            #if os(tvOS)
            Text(url.absoluteString).font(.caption).foregroundStyle(.secondary).focusable()
            #else
            Link(destination: url) { Label(adminText("Open in Jellyfin Web"), systemImage: "arrow.up.forward.app") }
            #endif
        }
    }
}

extension AdminFailure {
    var message: String {
        switch self {
        case .denied: adminText("Administrator access unavailable")
        case .conflict: adminText("The server data changed. Reload and review your changes before saving.")
        case .invalid: adminText("Invalid value or unexpected server response.")
        case .rejected(let status): adminText("The server rejected the request.") + " HTTP \(status)"
        case .unavailable: adminText("The resource or operation is unavailable on this server.")
        case .connection: adminText("Could not reach Jellyfin. Check the connection.")
        case .uncertain: adminText("Result unconfirmed. Refresh the original section to verify. No request was repeated.")
        case .busy: adminText("Waiting for the previous operation.")
        case .storage: adminText("Jellyfin requires at least 5 GiB free in the backup location. Check server storage.")
        case .archive: adminText("Cannot verify this archive. Check the file and server version.")
        }
    }
}

@Observable @MainActor
final class AdminPageModel {
    let service: JellyfinAdministration
    let resource: AdminResource
    var original = AdminJSON.null
    var draft = AdminJSON.null
    var loading = false
    var failure: AdminFailure?
    var notice: String?
    var confirmation: Confirmation?

    struct Confirmation {
        let title: String
        let message: String
        let perform: () -> Void
    }

    init(_ service: JellyfinAdministration, _ resource: AdminResource) {
        self.service = service
        self.resource = resource
    }

    var busy: Bool { service.writing || loading }
    var blocked: Bool { busy || service.pending != nil || !service.active }
    var loaded: Bool { original != .null }
    var dirty: Bool { draft != original }

    func reset(_ value: AdminJSON) {
        original = value
        draft = value
        failure = nil
    }

    func reload(poll: Bool = false) async {
        guard !busy, service.active else { return }
        if !poll { loading = true; notice = nil }
        defer { if !poll { loading = false } }
        let before = original
        do {
            let latest = try await service.load(resource)
            guard !Task.isCancelled, service.active, !poll || (!busy && before == original) else { return }
            #if !os(tvOS)
            let keepWarning = poll && optimizerConflict
            #endif
            reset(latest)
            #if !os(tvOS)
            if keepWarning { failure = .conflict }
            #endif
            if service.pending != nil { failure = .uncertain }
        } catch {
            if !Task.isCancelled, service.active, !poll || (!busy && before == original) {
                #if !os(tvOS)
                switch resource {
                case .optimizerFinding, .optimizerFindings, .optimizerHistory, .optimizerFolders: reset(.null)
                case .optimizer where !dirty: reset(.null)
                default: break
                }
                #endif
                failure = error as? AdminFailure ?? .connection
            }
        }
    }

    #if !os(tvOS)
    var optimizerConflict: Bool {
        resource == .optimizer && (failure == .conflict || failure == .rejected(409))
    }
    #endif

    func perform(_ action: AdminAction, message: String = adminText("Saved"), then: (() -> Void)? = nil) {
        guard !blocked, resource == action.resource else { return }
        loading = true
        failure = nil
        notice = nil
        Task {
            defer { loading = false }
            do {
                let latest = try await service.apply(action)
                guard service.active else { return }
                reset(latest)
                notice = message
                then?()
            } catch {
                failure = error as? AdminFailure ?? .connection
            }
        }
    }

    func confirm(_ title: String, object: String, effect: String, perform: @escaping () -> Void) {
        confirmation = Confirmation(title: title, message: "\(service.serverLabel)\n\(object)\n\n\(effect)", perform: perform)
    }
}

struct AdminPage<Content: View>: View {
    @State private var model: AdminPageModel
    let title: String
    let route: String
    let polling: Bool
    @ViewBuilder let content: (AdminPageModel) -> Content
    @Environment(\.scenePhase) private var scene

    init(_ service: JellyfinAdministration, _ resource: AdminResource, _ section: AdminSection,
         title: String? = nil, route: String? = nil, polling: Bool = false,
         @ViewBuilder content: @escaping (AdminPageModel) -> Content) {
        _model = State(initialValue: AdminPageModel(service, resource))
        self.title = title ?? adminText(section.rawValue)
        self.route = route ?? section.style.2
        self.polling = polling
        self.content = content
    }

    var body: some View {
        AdminForm(service: model.service, title: title) {
            Section {
                HStack {
                    Text(model.service.serverLabel).foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        if model.dirty {
                            model.confirm(adminText("Reload"), object: title,
                                          effect: adminText("Unsaved changes on this page will be discarded.")) {
                                Task { await model.reload() }
                            }
                        } else { Task { await model.reload() } }
                    } label: {
                        Label(adminText("Reload"), systemImage: "arrow.clockwise")
                    }.disabled(model.busy)
                }
                AdminStatus(model: model)
            }
            if model.loaded { content(model).disabled(model.busy && !polling) }
            Section { AdminWebLink(service: model.service, route: route) }
        }
        .adminConfirmation(model)
        .task(id: scene) {
            guard scene == .active else { return }
            if !model.loaded || (!model.dirty && !polling) { await model.reload() }
            while polling && model.service.active && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled { await model.reload(poll: true) }
            }
        }
        .onChange(of: model.service.revoked) { _, revoked in
            if revoked { model.reset(.null); model.confirmation = nil }
        }
    }
}

struct AdminStatus: View {
    let model: AdminPageModel
    var body: some View {
        if model.busy {
            ProgressView(adminText("Waiting for Jellyfin…"))
        } else if let error = model.failure {
            #if !os(tvOS)
            if model.resource == .optimizer && error == .unavailable {
                Label(adminText("Mediaflow Optimizer is unavailable. Check that the plugin is installed and restart Jellyfin after installation."),
                      systemImage: "puzzlepiece.extension")
                    .foregroundStyle(.secondary)
            } else if model.optimizerConflict {
                Label(adminText("The scan or its settings changed. Refresh and check the current scan before trying again."),
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            } else {
                Label(error.message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            #else
            Label(error.message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            #endif
        } else if let notice = model.notice {
            Label(notice, systemImage: "checkmark.circle").foregroundStyle(.secondary)
        }
    }
}

extension View {
    func adminConfirmation(_ model: AdminPageModel) -> some View {
        alert(model.confirmation?.title ?? "", isPresented: Binding(
            get: { model.confirmation != nil && model.service.active },
            set: { if !$0 { model.confirmation = nil } }
        ), presenting: model.confirmation) { prompt in
            Button(prompt.title, role: .destructive) { prompt.perform() }
            Button("common.cancel", role: .cancel) {}
        } message: { prompt in
            Text(verbatim: prompt.message)
        }
    }
}
