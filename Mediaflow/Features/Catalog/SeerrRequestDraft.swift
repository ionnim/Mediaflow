import Foundation

/// The Radarr / Sonarr side of a request: which instance takes it, at which quality, into which folder,
/// with which tags. Shared by the single-title request sheet and the collection bulk request, which
/// used to keep the same four fields as separate view state each (upstream #132).
@MainActor
@Observable
final class SeerrRequestOptions {
    var details: SeerrServiceDetails?
    var profileID: Int?
    var rootFolder: String?
    var tagIDs: Set<Int> = []
    /// What Seerr would do with the field left out. Every routing field Seerr receives is an override: it
    /// beats the anime profile and folder, the Override Rules and the 4K/non-4K server choice
    /// (MediaRequestSubscriber, MediaRequest.request), so a value still equal to this is not sent.
    private(set) var implicit: SeerrRequestDefaults.Implicit?
    /// Distinguishes "still resolving" from "this server offers no options", which an empty section cannot.
    private(set) var isLoading = false
    private var requester: SeerrUser?

    var canChooseQualityAndFolder: Bool { requester?.isAdmin == true }

    /// Seeded from the page that pushed this one, where it already resolved them.
    init(
        details: SeerrServiceDetails? = nil,
        profileID: Int? = nil,
        rootFolder: String? = nil,
        implicit: SeerrRequestDefaults.Implicit? = nil
    ) {
        self.details = details
        self.profileID = profileID
        self.rootFolder = rootFolder
        self.implicit = implicit
        self.tagIDs = implicit?.tagIDs ?? []
    }

    /// The instance rides along with the resolved server, it is never picked by hand.
    var serverID: Int? { details?.server.id }

    /// Without a resolved baseline everything set counts as chosen.
    var serverIDPayload: Int? {
        implicit?.serverIsSeerrDefault == true ? nil : serverID
    }

    var profileIDPayload: Int? {
        guard canChooseQualityAndFolder else { return nil }
        guard let implicit else { return profileID }
        return profileID == implicit.profileID ? nil : profileID
    }

    var rootFolderPayload: String? {
        guard canChooseQualityAndFolder else { return nil }
        guard let implicit else { return rootFolder }
        return rootFolder == implicit.rootFolder ? nil : rootFolder
    }

    /// Send nil, not [], for "no tags": older Jellyseerr lacks the field entirely. The instance's own
    /// default tags stay out too, so Seerr's Override Rules can still add theirs.
    var tagsPayload: [Int]? {
        if tagIDs.isEmpty || tagIDs == implicit?.tagIDs { return nil }
        return tagIDs.sorted()
    }

    var availableTags: [SeerrTag] {
        details?.tags ?? []
    }

    var isRequesterTagMissing: Bool {
        requester != nil && details != nil && requesterTag == nil
    }

    private var requesterTag: SeerrTag? {
        requester.flatMap { SeerrRequestDefaults.requesterTag(for: $0, in: availableTags) }
    }

    private var defaultTagIDs: Set<Int> {
        var defaults = implicit?.tagIDs ?? []
        if let requesterTag { defaults.insert(requesterTag.id) }
        return defaults
    }

    func setRequester(_ user: SeerrUser?) {
        guard requester != user else { return }
        let keepSelection = requester?.id == user?.id && tagIDs != defaultTagIDs
        requester = user
        if !keepSelection { tagIDs = defaultTagIDs }
    }

    /// The detail page preloads options. Seerr can create the account tag later, when the
    /// first request reaches this particular Sonarr or Radarr instance.
    func refreshMissingTag(service: SeerrServiceConfigServiceProtocol, mediaType: SeerrMediaType) async {
        guard !isLoading, isRequesterTagMissing, let requesterID = requester?.id, let server = details?.server else { return }
        isLoading = true
        defer { isLoading = false }
        let fresh: SeerrServiceDetails?
        switch mediaType {
        case .movie: fresh = try? await service.radarrDetails(serverID: server.id)
        case .tv: fresh = try? await service.sonarrDetails(serverID: server.id)
        case .person, .unknown: return
        }
        guard !Task.isCancelled, let requester, requester.id == requesterID, details?.server == server,
              let fresh, fresh.server.id == server.id, fresh.server.is4k == server.is4k,
              let tags = fresh.tags, SeerrRequestDefaults.requesterTag(for: requester, in: tags) != nil,
              tagIDs.isSubset(of: tags.map(\.id)) else { return }
        let usingDefaults = tagIDs == defaultTagIDs
        details?.tags = tags
        if fresh.server.activeTags != nil || server.activeTags != nil {
            implicit?.tagIDs = SeerrRequestDefaults.defaultTags(chosen: server, details: fresh)
        }
        if usingDefaults { tagIDs = defaultTagIDs }
    }

    /// Best-effort: a Seerr with no Radarr/Sonarr configured, or a lookup that fails, leaves the fields
    /// empty and the request goes out on the server's own defaults.
    func load(service: SeerrServiceConfigServiceProtocol, mediaType: SeerrMediaType) async {
        guard details == nil, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            guard let resolved = try await SeerrRequestDefaults.resolve(
                service: service,
                mediaType: mediaType
            ) else { return }
            details = resolved.details
            profileID = resolved.profileID
            rootFolder = resolved.rootFolder
            implicit = resolved.implicit
            tagIDs = defaultTagIDs
        } catch {
            // Swallow: the option rows simply stay absent.
        }
    }
}

/// One request in the making: the seasons it covers, the options it carries, and the one call that
/// posts it. Lives outside the view so the rules that used to be spread over CatalogDetailView's
/// `@State` (what may be submitted, what goes in the payload, what opens preselected) are one place
/// and can be tested without a screen.
@MainActor
@Observable
final class SeerrRequestDraft: Identifiable {
    let mediaType: SeerrMediaType
    let tmdbID: Int
    var movieReleaseDate: Date?

    /// The seasons on offer, specials already filtered out by the page.
    private(set) var seasons: [SeerrSeason] = []
    private(set) var selectedSeasons: Set<Int> = []
    private(set) var preferredSeason: Int?
    private(set) var isCheckingSeasonReleases = false
    private(set) var seasonReleases: [Int: SeerrSeasonRelease] = [:]
    private(set) var seasonDetails: [Int: SeerrSeasonDetail] = [:]
    private var seasonLoads: [Int: Task<Void, Never>] = [:]
    let options: SeerrRequestOptions

    private(set) var isSubmitting = false
    private(set) var didSubmit = false
    var error: String?

    /// One-shot, so reopening the sheet does not wipe a selection the user has since adjusted.
    private var didSeed = false

    init(
        mediaType: SeerrMediaType,
        tmdbID: Int,
        movieReleaseDate: Date? = nil,
        options: SeerrRequestOptions = SeerrRequestOptions()
    ) {
        self.mediaType = mediaType
        self.tmdbID = tmdbID
        self.movieReleaseDate = movieReleaseDate
        self.options = options
    }

    // MARK: - Selection

    var movieReleaseWarning: String? {
        guard mediaType == .movie else { return nil }
        guard let date = movieReleaseDate else { return String(localized: "catalog.request.release.unconfirmed") }
        guard date > .now else { return nil }
        var format = Date.FormatStyle(date: .long, time: .omitted)
        format.timeZone = .gmt
        let day = date.formatted(format)
        return String(localized: "catalog.request.release.upcoming \(day)")
    }

    var canSubmit: Bool {
        !options.isLoading && isRequestable
    }

    private var isRequestable: Bool {
        switch mediaType {
        case .movie: true
        case .tv: !isCheckingSeasonReleases && !selectedSeasons.isEmpty && selectedSeasons.isSubset(of: requestableSeasons)
        case .person, .unknown: false
        }
    }

    var seasonsPayload: [Int]? {
        guard mediaType == .tv, !selectedSeasons.isEmpty else { return nil }
        return selectedSeasons.sorted()
    }

    private(set) var queuedSeasons: Set<Int> = []

    func updateQueuedSeasons(_ numbers: Set<Int>) {
        queuedSeasons = numbers
        selectedSeasons.subtract(numbers)
    }

    var hasRequestableSeasons: Bool { !requestableSeasons.isEmpty }

    private var requestableSeasons: Set<Int> {
        Set(seasons.compactMap { season in
            let number = season.seasonNumber
            guard number > 0, !queuedSeasons.contains(number) else { return nil }
            return number
        })
    }

    var allSeasonsSelected: Bool {
        hasRequestableSeasons && selectedSeasons == requestableSeasons
    }

    func isSelected(_ seasonNumber: Int) -> Bool {
        selectedSeasons.contains(seasonNumber)
    }

    func toggle(_ seasonNumber: Int) {
        guard !isCheckingSeasonReleases, requestableSeasons.contains(seasonNumber) else { return }
        if selectedSeasons.contains(seasonNumber) {
            selectedSeasons.remove(seasonNumber)
        } else {
            selectedSeasons.insert(seasonNumber)
        }
    }

    func selectAll() {
        guard !isCheckingSeasonReleases else { return }
        selectedSeasons = requestableSeasons
    }

    func clearSelection() {
        selectedSeasons.removeAll()
    }

    func prepareSeasons(_ seasons: [SeerrSeason], preferredSeason: Int?) {
        self.seasons = seasons
        self.preferredSeason = preferredSeason
        seasonReleases = [:]
        isCheckingSeasonReleases = true
    }

    func isLoadingSeasonDetail(_ number: Int) -> Bool {
        seasonLoads[number] != nil
    }

    /// Browsing the episode strip and checking dates share a single lookup per season.
    func loadSeasonDetail(_ number: Int, service: SeerrMediaServiceProtocol) async {
        guard seasonDetails[number] == nil, !Task.isCancelled else { return }
        let task = seasonLoads[number] ?? Task {
            let detail = try? await service.tvSeasonDetail(tmdbID: tmdbID, seasonNumber: number)
            if let detail, detail.seasonNumber == number {
                seasonDetails[number] = detail
            }
            seasonLoads[number] = nil
        }
        if seasonLoads[number] == nil { seasonLoads[number] = task }
        await task.value
    }

    func checkSeasonReleases(service: SeerrMediaServiceProtocol, status: (Int) -> SeerrMediaStatus?) async {
        guard isCheckingSeasonReleases else { return }
        await withTaskGroup(of: Void.self) { group in
            for season in seasons {
                group.addTask { await self.loadSeasonDetail(season.seasonNumber, service: service) }
            }
        }
        guard !Task.isCancelled else { return }
        let now = Date.now
        let releases = seasons.reduce(into: [Int: SeerrSeasonRelease]()) { releases, season in
            releases[season.seasonNumber] = .resolve(season: season, detail: seasonDetails[season.seasonNumber], now: now)
        }
        applySeasonReleases(releases, status: status)
    }

    func applySeasonReleases(_ releases: [Int: SeerrSeasonRelease], status: (Int) -> SeerrMediaStatus?) {
        seasonReleases = releases
        let requestable = requestableSeasons
        if let preferredSeason {
            selectedSeasons = requestable.contains(preferredSeason) ? [preferredSeason] : []
        } else if !didSeed {
            selectedSeasons = Set(requestable.filter { Self.isWorthRequesting(status($0)) })
        } else {
            selectedSeasons.formIntersection(requestable)
        }
        didSeed = didSeed || !requestable.isEmpty
        isCheckingSeasonReleases = false
    }

    /// Availability and pipeline states say "not this one": present, half present, approved and on its
    /// way, or waiting for an admin. A deleted season is explicitly worth asking for again, which is
    /// the whole point of the Jellyfin ground-truth reconcile that produces it. So is a failed one.
    static func isWorthRequesting(_ status: SeerrMediaStatus?) -> Bool {
        switch status {
        case .none, .unknown, .deleted, .failed: true
        case .available, .partiallyAvailable, .processing, .pending: false
        }
    }

    // MARK: - Submitting

    var selection: SeerrCreateRequestBody {
        SeerrCreateRequestBody(mediaType: mediaType, mediaId: tmdbID, seasons: seasonsPayload,
            serverId: options.serverIDPayload, profileId: options.profileIDPayload,
            rootFolder: options.rootFolderPayload, tags: options.tagsPayload)
    }

    enum Confirmation {
        case direct
        case queue(String?)
    }

    func didCancelRequest() {
        didSubmit = false
    }

    func confirm(queue: SeerrRequestQueue, service: SeerrRequestServiceProtocol, title: String) async -> Confirmation? {
        guard !isSubmitting, canSubmit, queue.ready, queue.sessionIsCurrent() else { return nil }
        if queue.isDirect {
            return await submit(service: service) ? .direct : nil
        }
        isSubmitting = true
        defer { isSubmitting = false }
        do {
            let message = try await queue.submit([selection]) { _ in title }
            selectedSeasons = []
            return .queue(message)
        } catch { return nil }
    }

    /// Posts the request. Returns whether it landed, so the caller can close the sheet on success and
    /// leave it standing (with its message) on failure.
    @discardableResult
    func submit(service: SeerrRequestServiceProtocol) async -> Bool {
        guard !isSubmitting, !options.isLoading else { return false }
        guard isRequestable else { return false }
        isSubmitting = true
        error = nil
        defer { isSubmitting = false }
        do {
            try await send(using: service)
            didSubmit = true
            return true
        } catch {
            self.error = ErrorText.user(for: error)
            return false
        }
    }

    /// Also used for each confirmed movie in a collection. The final gate belongs beside the POST.
    func send(using service: SeerrRequestServiceProtocol) async throws {
        try Task.checkCancellation()
        if mediaType == .tv, !isRequestable { throw SeerrRequestError.noSeasonSelected }
        let body = selection
        _ = try await service.createRequest(mediaType: body.mediaType, tmdbID: body.mediaId, seasons: body.seasons,
            serverID: body.serverId, profileID: body.profileId, rootFolder: body.rootFolder,
            languageProfileID: body.languageProfileId, tags: body.tags)
    }
}

/// Resolves the default Radarr/Sonarr server and its profile/root-folder defaults for a request.
/// Jellyseerr's `activeProfileId` can be nil, 0 or stale, so the configured default is validated against the
/// profiles the server actually returned before it is used; an unvalidated id shipped in the request and failed.
enum SeerrRequestDefaults {
    struct Resolved {
        let details: SeerrServiceDetails
        let profileID: Int?
        let rootFolder: String?
        let implicit: Implicit
    }

    /// What Seerr picks on its own for a request that leaves the field out: the `isDefault` server of the
    /// request's tier and that server's configured profile and folder (or their anime variants, which the
    /// client cannot see). A validated fallback that differs from the configured value still goes out.
    struct Implicit: Equatable, Sendable {
        let serverIsSeerrDefault: Bool
        let profileID: Int?
        let rootFolder: String?
        /// Seerr adds these to every request on its own, so the picker opens with them ticked rather
        /// than reading "None" for a request that will carry them (upstream #228).
        var tagIDs: Set<Int> = []
    }

    static func resolve(
        service: SeerrServiceConfigServiceProtocol,
        mediaType: SeerrMediaType
    ) async throws -> Resolved? {
        let servers: [SeerrServiceServer]
        switch mediaType {
        case .movie: servers = try await service.radarrServers()
        case .tv: servers = try await service.sonarrServers()
        case .person, .unknown: return nil
        }
        guard let chosen = chooseServer(from: servers) else { return nil }
        let details: SeerrServiceDetails
        switch mediaType {
        case .movie: details = try await service.radarrDetails(serverID: chosen.id)
        case .tv: details = try await service.sonarrDetails(serverID: chosen.id)
        case .person, .unknown: return nil
        }

        let configuredProfile = chosen.activeProfileId ?? details.server.activeProfileId
        let validProfileIDs = Set(details.profiles.map(\.id))
        let profileID = [chosen.activeProfileId, details.server.activeProfileId]
            .compactMap { $0 }
            .first(where: validProfileIDs.contains)
            ?? details.profiles.first?.id

        let configuredFolder = chosen.activeDirectory ?? details.server.activeDirectory
        let validRootFolders = Set(details.rootFolders.map(\.path))
        let rootFolder = [chosen.activeDirectory, details.server.activeDirectory]
            .compactMap { $0 }
            .first(where: validRootFolders.contains)
            ?? details.rootFolders.first?.path

        return Resolved(
            details: details,
            profileID: profileID,
            rootFolder: rootFolder,
            implicit: Implicit(
                serverIsSeerrDefault: isSeerrDefault(chosen),
                profileID: configuredProfile,
                rootFolder: configuredFolder,
                tagIDs: defaultTags(chosen: chosen, details: details)
            )
        )
    }

    /// Mediaflow never posts `is4k`, so its requests are standard quality and Seerr routes them to the
    /// non-4K default. Picking by `isDefault` alone chose whichever default came first, often the 4K one.
    static func chooseServer(from servers: [SeerrServiceServer]) -> SeerrServiceServer? {
        servers.first(where: isSeerrDefault)
            ?? servers.first(where: { $0.is4k != true })
            ?? servers.first
    }

    /// Only tags the instance still has: a deleted tag would tick nothing and keep the label wrong.
    static func defaultTags(chosen: SeerrServiceServer, details: SeerrServiceDetails) -> Set<Int> {
        let configured = details.server.activeTags ?? chosen.activeTags ?? []
        let known = Set((details.tags ?? []).map(\.id))
        return Set(configured).intersection(known)
    }

    static func requesterTag(for user: SeerrUser, in tags: [SeerrTag]) -> SeerrTag? {
        // Match Seerr's old and current account tag formats before checking manually named tags.
        if let tag = tags.first(where: { $0.label.hasPrefix("\(user.id) - ") })
            ?? tags.first(where: { $0.label.hasPrefix("\(user.id)-") }) {
            return tag
        }
        let names = [user.username, user.displayName, user.jellyfinUsername, user.plexUsername]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        for name in names where !name.isEmpty {
            if let tag = tags.first(where: { $0.label.caseInsensitiveCompare(name) == .orderedSame }) {
                return tag
            }
        }
        return nil
    }

    private static func isSeerrDefault(_ server: SeerrServiceServer) -> Bool {
        server.isDefault == true && server.is4k != true
    }
}
