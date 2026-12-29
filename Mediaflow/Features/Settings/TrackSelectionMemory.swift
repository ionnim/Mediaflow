import Foundation
import Observation

/// Per-title memory of manual audio and subtitle picks (upstream #46). Device-local
/// (UserDefaults), mirrored to CloudKit by a union merge over `entries`; read/write via
/// `DependencyContainer.trackSelectionMemory`.
@Observable
@MainActor
final class TrackSelectionMemory {

    /// Bounded so a long library cannot grow the blob without limit; eviction drops the
    /// least recently changed entries. nonisolated so `capped` and the cloud merge can read it.
    nonisolated static let maxEntries = 500

    private static let storageKey = "playback.trackSelectionMemory"

    /// Scope key to entry. The cloud sync layer observes this, so every mutation replaces
    /// the dictionary rather than mutating it in place.
    private(set) var entries: [String: TrackMemoryEntry]

    private let store: UserDefaults
    @ObservationIgnored private var uploads: [String: Task<Void, Never>] = [:]

    init(store: UserDefaults = .standard) {
        self.store = store
        if let data = store.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: TrackMemoryEntry].self, from: data) {
            self.entries = decoded
        } else {
            self.entries = [:]
        }
    }

    /// Episodes share their series' entry so a pick carries to the next episode. The user
    /// id keeps two profiles on one server apart. Plain strings, not a JellyfinItem: the
    /// store has no business knowing the Jellyfin model.
    static func scopeKey(userID: String, itemID: String, seriesID: String?) -> String {
        if let seriesID, !seriesID.isEmpty {
            return "\(userID)|series|\(seriesID)"
        }
        return "\(userID)|item|\(itemID)"
    }

    /// The per-file key: an episode's subtitle timing belongs to its release, not to its series.
    static func itemKey(userID: String, itemID: String) -> String {
        scopeKey(userID: userID, itemID: itemID, seriesID: nil)
    }

    func entry(for key: String) -> TrackMemoryEntry? { entries[key] }

    func recordSubtitle(_ value: RememberedSubtitle, for key: String, now: Date = Date()) {
        var entry = entries[key] ?? TrackMemoryEntry(subtitle: nil, audio: nil, updatedAt: now)
        entry.subtitle = value
        entry.updatedAt = now
        write(entry, for: key)
    }

    func recordAudio(_ signature: TrackSignature, for key: String, now: Date = Date()) {
        var entry = entries[key] ?? TrackMemoryEntry(subtitle: nil, audio: nil, updatedAt: now)
        entry.audio = signature
        entry.updatedAt = now
        write(entry, for: key)
    }

    func recordSubtitleOffset(_ seconds: Double, for key: String, now: Date = Date()) {
        var entry = entries[key] ?? TrackMemoryEntry(subtitle: nil, audio: nil, updatedAt: now)
        // A cleared offset is 0, not nil: the merge fills nil from the older entry (SYNC-205).
        entry.subtitleOffset = seconds == 0 && entry.subtitleOffset == nil ? nil : seconds
        entry.updatedAt = now
        write(entry, for: key)
    }

    /// Cloud apply path: the merged set replaces the local one wholesale.
    func replaceAll(_ incoming: [String: TrackMemoryEntry]) {
        entries = Self.capped(incoming)
        persist()
    }

    /// nonisolated: a pure function over its argument, and the cloud merge needs it.
    nonisolated static func capped(_ entries: [String: TrackMemoryEntry]) -> [String: TrackMemoryEntry] {
        guard entries.count > maxEntries else { return entries }
        let kept = entries
            .sorted { $0.value.updatedAt > $1.value.updatedAt }
            .prefix(maxEntries)
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }

    private func write(_ entry: TrackMemoryEntry, for key: String) {
        var updated = entries
        updated[key] = entry
        entries = Self.capped(updated)
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        store.set(data, forKey: Self.storageKey)
    }
}

/// A private Jellyfin client namespace per movie or series. DisplayPreferences
/// replaces all custom fields for (user, item, client), so never use the web
/// client's document or send offsets, playheads, file paths or account data.
struct JellyfinTrackPreferences: APIEndpoint {
    struct Document: nonisolated Codable, Sendable {
        let CustomPrefs: [String: String?]

        init(_ entry: TrackMemoryEntry) throws {
            var selection = entry
            selection.subtitleOffset = nil
            let data = try JSONEncoder().encode(selection)
            CustomPrefs = ["selection": String(decoding: data, as: UTF8.self)]
        }

        var selection: TrackMemoryEntry? {
            guard let value = CustomPrefs["selection"] ?? nil, value.utf8.count <= 8192,
                  var entry = try? JSONDecoder().decode(TrackMemoryEntry.self, from: Data(value.utf8)),
                  entry.audio != nil || entry.subtitle != nil else { return nil }
            entry.subtitleOffset = nil
            return entry
        }
    }

    let userID: String
    let title: String
    var document: Document?
    var path: String { "/DisplayPreferences/\(title)" }
    var queryItems: [URLQueryItem]? {
        [.init(name: "userId", value: userID), .init(name: "client", value: "Mediaflow.Tracks.v1")]
    }
    var body: (any Encodable & Sendable)? { document }
    var method: HTTPMethod { document == nil ? .get : .post }
    var bypassesResponseCache: Bool { true }
    var followsRedirects: Bool { false }
    var timeoutInterval: TimeInterval? { document == nil ? 2 : 5 }
}

extension TrackSelectionMemory {
    func accept(_ remote: TrackMemoryEntry, for key: String) {
        let local = entries[key]
        if let local, remote.updatedAt <= local.updatedAt { return }
        var result = remote
        result.audio = remote.audio ?? local?.audio
        result.subtitle = remote.subtitle ?? local?.subtitle
        result.subtitleOffset = local?.subtitleOffset
        write(result, for: key)
    }

    /// Serialize writes per title. A change while the upload is running only
    /// needs one more upload of the final pair, even after the player closes.
    func publish(_ key: String, using route: PlaybackUserRoute, title: String, preferences: PlaybackPreferences) {
        guard uploads[key] == nil else { return }
        uploads[key] = Task {
            defer { uploads[key] = nil }
            while let entry = entries[key], preferences.rememberTrackSelections, route.isCurrent {
                guard let payload = try? JellyfinTrackPreferences.Document(entry) else { return }
                let endpoint = JellyfinTrackPreferences(userID: route.profile.userID, title: title, document: payload)
                try? await route.session.client.request(endpoint: endpoint, sessionIsCurrent: { route.isCurrent })
                if entries[key] == entry { return }
            }
        }
    }
}

/// Captured at presentation. The active ServerSession can be reused by a new
/// profile while an old player or a pending network operation is still alive.
@MainActor
struct PlaybackUserRoute {
    let profile: ProfileKey
    let session: ServerSession
    let dependencies: DependencyContainer

    init?(_ profile: ProfileKey, dependencies: DependencyContainer) {
        guard let session = dependencies.sessionRegistry.resolve(serverID: profile.serverID),
              session.server?.id == profile.serverID, session.userID == profile.userID else { return nil }
        self.profile = profile
        self.session = session
        self.dependencies = dependencies
    }

    var isCurrent: Bool {
        dependencies.sessionRegistry.resolve(serverID: profile.serverID) === session &&
            session.server?.id == profile.serverID && session.userID == profile.userID
    }
}

extension PlayerViewModel {
    private var sharedTrackTitle: String? {
        guard !isLiveSession, !isLocalSession, libraryChannel == nil, !isPlayingPreroll,
              item.type == .movie || item.type == .episode else { return nil }
        let title = item.seriesId.flatMap { $0.isEmpty ? nil : $0 } ?? item.id
        guard !title.isEmpty, title.count <= 64,
              title.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return nil }
        return title
    }

    func restoreSharedTracks() async {
        guard let key = memoryScopeKey, let title = sharedTrackTitle, let route = playbackUserRoute,
              route.isCurrent, let trackMemory else { return }
        let generation = sessionGeneration
        let local = trackMemory.entry(for: key)
        let endpoint = JellyfinTrackPreferences(userID: userID, title: title)
        let result = await Deadline.race(.milliseconds(1200)) { @MainActor in
            try? await route.session.client.request(endpoint: endpoint, responseType: JellyfinTrackPreferences.Document.self,
                                                    sessionIsCurrent: { route.isCurrent })
        }
        guard !Task.isCancelled, !isTearingDown, route.isCurrent, memoryScopeKey == key,
              generation == sessionGeneration, trackMemory.entry(for: key) == local, let selection = (result ?? nil)?.selection else { return }
        trackMemory.accept(selection, for: key)
    }

    func publishTrackChoice() {
        guard let key = memoryScopeKey, let title = sharedTrackTitle, let route = playbackUserRoute else { return }
        trackMemory?.publish(key, using: route, title: title, preferences: preferences)
    }
}
