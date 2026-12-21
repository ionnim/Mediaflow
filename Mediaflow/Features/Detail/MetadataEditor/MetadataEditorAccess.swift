import Foundation

extension JellyfinUser {
    var canEditMetadata: Bool {
        policy?.isAdministrator == true && policy?.isDisabled != true
    }
}

extension ServerSession {
    /// Use the policy already loaded for the item's own server. Never start an admin probe here.
    func offersMetadataEditor(for item: JellyfinItem, activeUser: JellyfinUser?) -> Bool {
        guard [.movie, .series, .episode, .video].contains(item.type),
              let serverID = server?.id, item.serverID == nil || item.serverID == serverID,
              let account = isActive ? activeUser : user else { return false }
        return account.id == userID && account.serverID == serverID && account.canEditMetadata
    }

    /// Check again after request admission, not only when the menu opened. A combined
    /// Home can show a title from a different server with a different administrator.
    func managementGuard(for item: JellyfinItem, appState: AppState,
                         registry: ServerSessionRegistry) -> (() -> Bool)? {
        guard let profile = appState.profileKey, let serverID = self.server?.id,
              let token = self.client.accessToken, !token.isEmpty else { return nil }
        let current = {
            appState.profileKey == profile && registry.resolve(serverID: serverID) === self
                && self.server?.id == serverID && self.client.accessToken == token
                && self.offersMetadataEditor(for: item, activeUser: appState.activeUser)
        }
        guard current() else { return nil }
        return current
    }
}

/// Keep the editor tied to the session that opened it, including in a combined Home.
@MainActor
struct MetadataEditorTarget: Identifiable {
    let id: String
    let model: MetadataEditorModel
    private let session: ServerSession
    private let serverID: String
    private let sessionIsCurrent: () -> Bool

    init?(item: JellyfinItem, session: ServerSession, appState: AppState, registry: ServerSessionRegistry) {
        guard let serverID = session.server?.id,
              let current = session.managementGuard(for: item, appState: appState, registry: registry) else { return nil }
        self.id = item.id
        self.session = session
        self.serverID = serverID
        self.sessionIsCurrent = current
        model = MetadataEditorModel(
            itemID: item.id, kind: item.type, displayTitle: item.name,
            backend: JellyfinMetadataService(client: session.client, sessionIsCurrent: current), userID: session.userID
        )
    }

    /// The server queues Refresh. Give it time to update before reading the detail and library rows.
    func reload(after outcome: MetadataEditOutcome) async -> JellyfinItem? {
        if outcome == .refreshQueued { try? await Task.sleep(for: .seconds(4)) }
        guard sessionIsCurrent() else { return nil }
        FilterCache.shared.evict(serverID: serverID)
        NotificationCenter.default.post(name: .itemMetadataDidChange, object: serverID)
        guard var detail = try? await session.client.request(
            endpoint: JellyfinMetadataEndpoint.item(userID: session.userID, itemID: id),
            responseType: JellyfinItem.self, sessionIsCurrent: sessionIsCurrent
        ), detail.id == id, sessionIsCurrent() else { return nil }
        detail.serverID = serverID
        return detail
    }
}
