import Foundation

/// A profile's preferences sync separately; the watchlist merges changes by title.
enum ProfileRecordKind: String, CaseIterable, Codable, Sendable {
    case playback
    case appearance
    case home
    case watchlist

    nonisolated static var preferenceKinds: [Self] { [.playback, .appearance, .home] }

    /// The pre-change record that still mirrors this kind for older builds. Home rows are mirrored
    /// by the server record instead, which the home change notifications already republish.
    var legacyStoreKey: CloudSyncStoreKey? {
        switch self {
        case .playback: .playback
        case .appearance: .appearance
        case .home, .watchlist: nil
        }
    }
}

extension CloudSyncStoreKey {
    /// Legacy records whose personal half now comes from a profile and whose device half from
    /// DevicePreferences. They are uploaded from write hooks, not from observation.
    var isProfileBacked: Bool { self == .playback || self == .appearance }
}

/// One profile's playback settings. New fields added later must be Optional, like every late field
/// on the legacy payloads, or an older build drops the whole record.
struct ProfilePlaybackPayload: Codable, Equatable {
    var schemaVersion: Int = 1
    var updatedAt: Date
    var autoplayNextEpisode: Bool
    var autoplayCountdown: Bool
    var autoSkipIntro: Bool
    var autoSkipRecap: Bool
    var autoSkipOutro: Bool
    var nextEpisodeCountdownSeconds: Int
    var nextEpisodeCountdownAnchor: String
    var skipForwardSeconds: Int
    var skipBackwardSeconds: Int
    var preferredAudioLanguage: String?
    var preferredSubtitleLanguage: String?
    var autoSubtitleForForeignAudio: Bool
    var autoForcedSubtitles: Bool
    var styledASSSubtitles: Bool
    var subtitleFontSize: String
    var subtitleColor: String
    var subtitleBackground: String
    var subtitleDelaySeconds: Double
    var subtitleVerticalPosition: String
    var subtitleFont: String
    var subtitleWeight: String
    var pictureMode: String
    var showScrubPreview: Bool
    var preferServerTrickplay: Bool
    var rememberTrackSelections: Bool
    var subtitlesOnSkipBack: Bool
    /// Optional because it arrived hours after this payload shipped (e1ef97bc after aca3e7a7), and a
    /// record written in between has no such key. Non-optional, that record failed to decode on every
    /// later build and the profile's playback settings never reached another device. nil keeps the
    /// local value.
    var touchpadScrubbing: Bool?
    /// Optional for the same reason. nil keeps the local value.
    var showNextEpisodeCard: Bool?
    /// Optional for the same reason. nil keeps the local value.
    var askForRatingAfterMovie: Bool?
    /// upstream #194, the encoded `PlayerControlsLayout`. Optional for the same reason; nil keeps the
    /// local layout.
    var playerControls: String?
    /// Raw value of `VersionOrder`. Optional for the same reason; nil keeps the local value.
    var versionOrder: String?
    /// upstream #219. Optional for the same reason; nil keeps the local value.
    var playThemeSongs: Bool?
    /// upstream #224. Optional for the same reason; nil keeps the local value.
    var autoSkipCommercials: Bool?
    /// upstream #242, raw value of `MusicNormalization`. Optional for the same reason; nil keeps the
    /// local value.
    var musicNormalization: String?
    /// upstream #244. Optional for the same reason; nil keeps the local value.
    var playPrerolls: Bool?
    /// upstream #251. Optional for the same reason; nil keeps the local value.
    var showPlayerClock: Bool?
}

extension ProfilePlaybackPayload {
    @MainActor
    init(collecting p: PlaybackPreferences, stamp: Date) {
        self.init(
            updatedAt: stamp,
            autoplayNextEpisode: p.autoplayNextEpisode,
            autoplayCountdown: p.autoplayCountdown,
            autoSkipIntro: p.autoSkipIntro,
            autoSkipRecap: p.autoSkipRecap,
            autoSkipOutro: p.autoSkipOutro,
            nextEpisodeCountdownSeconds: p.nextEpisodeCountdownSeconds,
            nextEpisodeCountdownAnchor: p.nextEpisodeCountdownAnchor.rawValue,
            skipForwardSeconds: p.skipForwardSeconds,
            skipBackwardSeconds: p.skipBackwardSeconds,
            preferredAudioLanguage: p.preferredAudioLanguage,
            preferredSubtitleLanguage: p.preferredSubtitleLanguage,
            autoSubtitleForForeignAudio: p.autoSubtitleForForeignAudio,
            autoForcedSubtitles: p.autoForcedSubtitles,
            styledASSSubtitles: p.styledASSSubtitles,
            subtitleFontSize: p.subtitleFontSize.rawValue,
            subtitleColor: p.subtitleColor.rawValue,
            subtitleBackground: p.subtitleBackground.rawValue,
            subtitleDelaySeconds: p.subtitleDelaySeconds,
            subtitleVerticalPosition: p.subtitleVerticalPosition.rawValue,
            subtitleFont: p.subtitleFont.rawValue,
            subtitleWeight: p.subtitleWeight.rawValue,
            pictureMode: p.pictureMode.rawValue,
            showScrubPreview: p.showScrubPreview,
            preferServerTrickplay: p.preferServerTrickplay,
            rememberTrackSelections: p.rememberTrackSelections,
            subtitlesOnSkipBack: p.subtitlesOnSkipBack,
            touchpadScrubbing: p.touchpadScrubbing,
            showNextEpisodeCard: p.showNextEpisodeCard,
            askForRatingAfterMovie: p.askForRatingAfterMovie,
            playerControls: p.playerControls.encoded(),
            versionOrder: p.versionOrder.rawValue,
            playThemeSongs: p.playThemeSongs,
            autoSkipCommercials: p.autoSkipCommercials,
            musicNormalization: p.musicNormalization.rawValue,
            playPrerolls: p.playPrerolls,
            showPlayerClock: p.showPlayerClock
        )
    }

    /// Unknown raw values keep the current value, so a newer build's case never resets a setting here.
    @MainActor
    func apply(to p: PlaybackPreferences) {
        p.autoplayNextEpisode = autoplayNextEpisode
        p.autoplayCountdown = autoplayCountdown
        p.autoSkipIntro = autoSkipIntro
        p.autoSkipRecap = autoSkipRecap
        p.autoSkipOutro = autoSkipOutro
        p.nextEpisodeCountdownSeconds = nextEpisodeCountdownSeconds
        p.nextEpisodeCountdownAnchor = NextEpisodePolicy.CountdownAnchor(rawValue: nextEpisodeCountdownAnchor) ?? p.nextEpisodeCountdownAnchor
        p.skipForwardSeconds = skipForwardSeconds
        p.skipBackwardSeconds = skipBackwardSeconds
        p.preferredAudioLanguage = preferredAudioLanguage
        p.preferredSubtitleLanguage = preferredSubtitleLanguage
        p.autoSubtitleForForeignAudio = autoSubtitleForForeignAudio
        p.autoForcedSubtitles = autoForcedSubtitles
        p.styledASSSubtitles = styledASSSubtitles
        p.subtitleFontSize = PlaybackPreferences.SubtitleFontSize(rawValue: subtitleFontSize) ?? p.subtitleFontSize
        p.subtitleColor = PlaybackPreferences.SubtitleColor(rawValue: subtitleColor) ?? p.subtitleColor
        p.subtitleBackground = PlaybackPreferences.SubtitleBackground(rawValue: subtitleBackground) ?? p.subtitleBackground
        p.subtitleDelaySeconds = subtitleDelaySeconds
        p.subtitleVerticalPosition = PlaybackPreferences.SubtitleVerticalPosition(rawValue: subtitleVerticalPosition) ?? p.subtitleVerticalPosition
        p.subtitleFont = PlaybackPreferences.SubtitleFont(rawValue: subtitleFont) ?? p.subtitleFont
        p.subtitleWeight = PlaybackPreferences.SubtitleWeight(rawValue: subtitleWeight) ?? p.subtitleWeight
        p.pictureMode = PlaybackPreferences.PictureMode(rawValue: pictureMode) ?? p.pictureMode
        p.showScrubPreview = showScrubPreview
        p.preferServerTrickplay = preferServerTrickplay
        p.rememberTrackSelections = rememberTrackSelections
        p.subtitlesOnSkipBack = subtitlesOnSkipBack
        if let touchpadScrubbing { p.touchpadScrubbing = touchpadScrubbing }
        if let showNextEpisodeCard { p.showNextEpisodeCard = showNextEpisodeCard }
        if let askForRatingAfterMovie { p.askForRatingAfterMovie = askForRatingAfterMovie }
        if let playerControls {
            p.playerControls = PlayerControlsLayout.decoded(playerControls, showsStats: p.showStatsForNerds)
        }
        if let order = versionOrder.flatMap(VersionOrder.init(rawValue:)) { p.versionOrder = order }
        if let playThemeSongs { p.playThemeSongs = playThemeSongs }
        if let autoSkipCommercials { p.autoSkipCommercials = autoSkipCommercials }
        if let mode = musicNormalization.flatMap(MusicNormalization.init(rawValue:)) { p.musicNormalization = mode }
        if let playPrerolls { p.playPrerolls = playPrerolls }
        if let showPlayerClock { p.showPlayerClock = showPlayerClock }
    }
}

extension ProfilePlaybackPayload {
    /// A legacy `settings-playback` record in profile form, so the one apply below serves both
    /// (audit SYNC-R202). Fields the legacy payload does not carry are nil (keep the local value) or
    /// take `base`'s current value where this payload has no optional slot. Device fields stay out.
    @MainActor
    init(legacy p: PlaybackSettingsPayload, base: PlaybackPreferences) {
        self.init(
            updatedAt: p.updatedAt,
            autoplayNextEpisode: p.autoplayNextEpisode,
            autoplayCountdown: p.autoplayCountdown ?? base.autoplayCountdown,
            autoSkipIntro: p.autoSkipIntro,
            autoSkipRecap: p.autoSkipRecap ?? base.autoSkipRecap,
            autoSkipOutro: p.autoSkipOutro,
            nextEpisodeCountdownSeconds: p.nextEpisodeCountdownSeconds,
            nextEpisodeCountdownAnchor: p.nextEpisodeCountdownAnchor ?? base.nextEpisodeCountdownAnchor.rawValue,
            skipForwardSeconds: p.skipForwardSeconds ?? p.skipIntervalSeconds,
            skipBackwardSeconds: p.skipBackwardSeconds ?? p.skipIntervalSeconds,
            preferredAudioLanguage: p.preferredAudioLanguage,
            preferredSubtitleLanguage: p.preferredSubtitleLanguage,
            autoSubtitleForForeignAudio: p.autoSubtitleForForeignAudio,
            autoForcedSubtitles: p.autoForcedSubtitles ?? base.autoForcedSubtitles,
            styledASSSubtitles: p.styledASSSubtitles,
            subtitleFontSize: p.subtitleFontSize,
            subtitleColor: p.subtitleColor,
            subtitleBackground: p.subtitleBackground,
            subtitleDelaySeconds: p.subtitleDelaySeconds,
            subtitleVerticalPosition: p.subtitleVerticalPosition,
            subtitleFont: p.subtitleFont,
            subtitleWeight: p.subtitleWeight,
            pictureMode: p.pictureMode,
            showScrubPreview: p.showScrubPreview,
            preferServerTrickplay: p.preferServerTrickplay,
            rememberTrackSelections: p.rememberTrackSelections ?? base.rememberTrackSelections,
            subtitlesOnSkipBack: p.subtitlesOnSkipBack ?? base.subtitlesOnSkipBack,
            touchpadScrubbing: p.touchpadScrubbing,
            showNextEpisodeCard: p.showNextEpisodeCard,
            askForRatingAfterMovie: p.askForRatingAfterMovie
        )
    }
}

extension ProfileAppearancePayload {
    /// The appearance counterpart of `init(legacy:base:)` above.
    @MainActor
    init(legacy a: AppearanceSettingsPayload, base: AppearancePreferences) {
        self.init(
            updatedAt: a.updatedAt,
            accentChoice: a.accentChoice,
            backgroundStyle: a.backgroundStyle,
            showContentLogos: a.showContentLogos,
            continueWatchingImage: a.continueWatchingImage,
            largeCards: a.largeCards,
            nowPlayingUsesSeriesPoster: a.nowPlayingUsesSeriesPoster,
            spoilerProtectionEnabled: a.spoilerProtectionEnabled,
            spoilerHideEpisodes: a.spoilerHideEpisodes,
            spoilerHideMovies: a.spoilerHideMovies,
            // Absent means the sender has no opinion (upstream #62, #140): the current values go back in.
            hiddenTabs: a.hiddenTabs ?? base.syncedHiddenTabs,
            navigationStyle: a.navigationStyle ?? base.navigationStyle.rawValue,
            showPosterBadges: a.showPosterBadges,
            showDetailBadges: a.showDetailBadges,
            showLibraryNames: a.showLibraryNames,
            showPosterProgress: a.showPosterProgress,
            showCommunityRating: a.showCommunityRating,
            showCriticRating: a.showCriticRating,
            showTagline: a.showTagline,
            spoilerHideEpisodeTitles: a.spoilerHideEpisodeTitles
        )
    }
}

/// One profile's appearance settings. Same Optional rule for later fields.
struct ProfileAppearancePayload: Codable, Equatable {
    var schemaVersion: Int = 1
    var updatedAt: Date
    var accentChoice: String
    var backgroundStyle: String
    var showContentLogos: Bool
    var continueWatchingImage: String
    var largeCards: Bool
    var nowPlayingUsesSeriesPoster: Bool
    var spoilerProtectionEnabled: Bool
    var spoilerHideEpisodes: Bool
    var spoilerHideMovies: Bool
    var hiddenTabs: [String]
    var navigationStyle: String
    var showPosterBadges: Bool
    var showDetailBadges: Bool
    var showLibraryNames: Bool
    var showPosterProgress: Bool
    var showCommunityRating: Bool
    var showCriticRating: Bool
    /// nil from a build without the tagline switch (upstream #146 round 4). Optional and unapplied
    /// when absent, the rule this file states at the top: a sender that has no opinion must not
    /// hand one over.
    var showTagline: Bool?
    /// nil from a build without the episode-title veil, unapplied for the same reason.
    var spoilerHideEpisodeTitles: Bool? = nil
    var spoilerHideReviews: Bool? = nil
    /// nil from a build without library tabs, unapplied for the same reason.
    var pinnedLibraryTabs: [PinnedLibraryTab]? = nil
    /// nil from a build without the upright artwork choice, unapplied for the same reason.
    var uprightArtwork: String? = nil
    /// nil from a build without the poster rating pill, unapplied for the same reason.
    var showPosterRating: Bool? = nil
    /// nil from a build without tab reordering (upstream #235), unapplied for the same reason.
    var tabOrder: [String]? = nil
    /// nil from a profile that has not set an explicit interface appearance.
    var interfaceAppearanceRawValue: String? = nil
}

extension ProfileAppearancePayload {
    /// Known retired choices are mapped to their defaults. Values from newer builds round-trip.
    @MainActor
    init(collecting a: AppearancePreferences, stamp: Date) {
        self.init(
            updatedAt: stamp,
            accentChoice: a.storedAccentRawValue,
            backgroundStyle: a.storedBackgroundRawValue,
            showContentLogos: a.showContentLogos,
            continueWatchingImage: a.continueWatchingImage.rawValue,
            largeCards: a.largeCards,
            nowPlayingUsesSeriesPoster: a.nowPlayingUsesSeriesPoster,
            spoilerProtectionEnabled: a.spoilerProtectionForLegacySync,
            spoilerHideEpisodes: a.spoilerHideEpisodes,
            spoilerHideMovies: a.spoilerHideMovies,
            hiddenTabs: a.syncedHiddenTabs,
            navigationStyle: a.navigationStyle.rawValue,
            showPosterBadges: a.showPosterBadges,
            showDetailBadges: a.showDetailBadges,
            showLibraryNames: a.showLibraryNames,
            showPosterProgress: a.showPosterProgress,
            showCommunityRating: a.showCommunityRating,
            showCriticRating: a.showCriticRating,
            showTagline: a.showTagline,
            spoilerHideEpisodeTitles: a.spoilerHideEpisodeTitles,
            spoilerHideReviews: a.spoilerHideReviews,
            pinnedLibraryTabs: a.pinnedLibraryTabs,
            uprightArtwork: a.uprightArtwork.rawValue,
            showPosterRating: a.showPosterRating,
            tabOrder: a.tabOrder,
            interfaceAppearanceRawValue: a.interfaceAppearanceRawValue
        )
    }

    @MainActor
    func apply(to a: AppearancePreferences) {
        if let accent = AccentPreset.fromStoredRawValue(accentChoice) { a.accentChoice = accent }
        if let background = BackgroundStyle.fromStoredRawValue(backgroundStyle) { a.backgroundStyle = background }
        a.showContentLogos = showContentLogos
        a.continueWatchingImage = AppearancePreferences.ContinueWatchingImage(rawValue: continueWatchingImage) ?? a.continueWatchingImage
        a.largeCards = largeCards
        a.nowPlayingUsesSeriesPoster = nowPlayingUsesSeriesPoster
        // Older senders could save enabled sub-switches with the master switch off.
        a.spoilerHideEpisodes = spoilerProtectionEnabled && spoilerHideEpisodes
        a.spoilerHideMovies = spoilerProtectionEnabled && spoilerHideMovies
        a.applySyncedHiddenTabs(hiddenTabs)
        a.navigationStyle = AppearancePreferences.NavigationStyle(rawValue: navigationStyle) ?? a.navigationStyle
        a.showPosterBadges = showPosterBadges
        a.showDetailBadges = showDetailBadges
        a.showLibraryNames = showLibraryNames
        a.showPosterProgress = showPosterProgress
        a.showCommunityRating = showCommunityRating
        a.showCriticRating = showCriticRating
        if let showTagline { a.showTagline = showTagline }
        if let spoilerHideEpisodeTitles { a.spoilerHideEpisodeTitles = spoilerHideEpisodeTitles }
        if let spoilerHideReviews { a.spoilerHideReviews = spoilerProtectionEnabled && spoilerHideReviews }
        if let pinnedLibraryTabs { a.setPinnedLibraryTabs(pinnedLibraryTabs) }
        if let artwork = uprightArtwork.flatMap(AppearancePreferences.UprightArtwork.init(rawValue:)) {
            a.uprightArtwork = artwork
        }
        if let showPosterRating { a.showPosterRating = showPosterRating }
        if let tabOrder { a.setTabOrder(tabOrder) }
        if let interfaceAppearanceRawValue { a.interfaceAppearanceRawValue = interfaceAppearanceRawValue }
    }
}

/// One profile's home rows, collection grouping and library sorts. `configsJSON` stays the opaque
/// stored JSON for the same reason `HomeRowsSyncState` keeps it opaque: the lossy decode in
/// `HomeRowConfig.loadFromStorage` is the forward compatibility.
struct ProfileHomePayload: Codable, Equatable {
    var schemaVersion: Int = 1
    var updatedAt: Date
    var configsJSON: Data?
    var mergeCWNextUp: Bool
    var rewatchNextUp: Bool
    var collectionGrouping: String
    var librarySorts: [String: String]
    /// Combine servers (upstream #85). No longer written or applied (audit SYNC-201): who contributes
    /// on a second server is per device. Kept so a record from a build that sent them still decodes.
    var combineServers: Bool?
    var combineServersExcluded: [String]?
    /// My Media order and hiding (upstream #85). Optional so a record from an older build decodes.
    var libraryLayoutJSON: Data?
    /// The Home banner's HomeHeroMode. Optional so a record from an older build decodes, and nil
    /// while the profile never chose, so the default stays a default on every device.
    var heroMode: String?
    /// The libraries left out of the banner (upstream #238). Optional so a record from an older
    /// build decodes; nil while the profile never chose.
    var heroExcludedLibraries: [String]?
    /// DroppedSeriesStore's list. Optional so a record from an older build decodes.
    var droppedSeriesJSON: Data?
    /// The iPhone/iPad Home layout, separate from the classic rows in `configsJSON`.
    var mobileLayoutJSON: Data?
    /// Missing from older builds. Preserve the local choice in that case.
    var autoRemoveWatchedMovies: Bool?
}

struct ProfileWatchlistPayload: Codable, Equatable {
    let updatedAt: Date
    let state: WatchlistState
}

/// Type-erased profile payload, the per-profile counterpart of `SettingsSyncPayload`.
enum ProfileSyncPayload: Equatable {
    case playback(ProfilePlaybackPayload)
    case appearance(ProfileAppearancePayload)
    case home(ProfileHomePayload)
    case watchlist(ProfileWatchlistPayload)

    var kind: ProfileRecordKind {
        switch self {
        case .playback: .playback
        case .appearance: .appearance
        case .home: .home
        case .watchlist: .watchlist
        }
    }

    var updatedAt: Date {
        switch self {
        case .playback(let p): p.updatedAt
        case .appearance(let p): p.updatedAt
        case .home(let p): p.updatedAt
        case .watchlist(let p): p.updatedAt
        }
    }

    var knownFields: Set<String> {
        switch self {
        case .playback(let p): CloudSyncForwardCompat.storedPropertyNames(of: p)
        case .appearance(let p): CloudSyncForwardCompat.storedPropertyNames(of: p)
        case .home(let p): CloudSyncForwardCompat.storedPropertyNames(of: p)
        case .watchlist(let p): CloudSyncForwardCompat.storedPropertyNames(of: p)
        }
    }

    func encoded() throws -> Data {
        switch self {
        case .playback(let p): try JSONEncoder().encode(p)
        case .appearance(let p): try JSONEncoder().encode(p)
        case .home(let p): try JSONEncoder().encode(p)
        case .watchlist(let p): try JSONEncoder().encode(p)
        }
    }

    static func decode(_ data: Data, kind: ProfileRecordKind) throws -> ProfileSyncPayload {
        switch kind {
        case .playback: .playback(try JSONDecoder().decode(ProfilePlaybackPayload.self, from: data))
        case .appearance: .appearance(try JSONDecoder().decode(ProfileAppearancePayload.self, from: data))
        case .home: .home(try JSONDecoder().decode(ProfileHomePayload.self, from: data))
        case .watchlist: .watchlist(try JSONDecoder().decode(ProfileWatchlistPayload.self, from: data))
        }
    }
}
