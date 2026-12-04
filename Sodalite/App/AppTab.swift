import SwiftUI

enum AppTab: String, CaseIterable, Sendable {
    case home
    case mediaLibrary
    case liveTV
    case music
    case catalog
    case search
    /// Sodalite#81, iOS only, and only while the profile has downloads.
    case downloads
    case settings
    /// tvOS only, and only while the server has more than one remembered profile: the profile
    /// picker as a tab after Settings, so switching does not go through Settings.
    case profiles

    /// Home is the landing tab and Settings the only route back to the settings screen on tvOS,
    /// so hiding either would strand the user. Everything else is the user's choice (Sodalite#62).
    var isHideable: Bool {
        switch self {
        case .home, .mediaLibrary, .settings, .profiles: false
        case .liveTV, .catalog, .search, .music, .downloads: true
        }
    }

    /// The switchable tabs, in the order the settings screen lists them.
    static var hideableCases: [AppTab] {
        #if os(iOS)
        allCases.filter(\.isHideable)
        #else
        allCases.filter { $0.isHideable && $0 != .downloads }
        #endif
    }

    var labelKey: LocalizedStringKey {
        switch self {
        case .home: "tab.home"
        case .mediaLibrary: "tab.mediaLibrary"
        case .liveTV: "tab.liveTV"
        case .catalog: "tab.catalog"
        case .search: "tab.search"
        case .music: "tab.music"
        case .downloads: "tab.downloads"
        case .settings: "tab.settings"
        case .profiles: "settings.profile.switchTo"
        }
    }

    var systemImage: String {
        switch self {
        case .home: "house"
        case .mediaLibrary: "rectangle.stack"
        case .liveTV: "tv"
        case .catalog: "film.stack"
        case .search: "magnifyingglass"
        case .music: "music.note"
        case .downloads: "arrow.down.circle"
        case .settings: "gearshape"
        case .profiles: "person.crop.circle"
        }
    }
}

// MARK: - Optional tabs

/// Personal channels are available on every server. Music still depends on the library probe.
extension AppTab {
    /// The tabs every server has. The probed set is built by inserting into this.
    static var baseTabs: [AppTab] {
        #if os(tvOS)
        [.home, .mediaLibrary, .catalog, .liveTV, .search, .settings]
        #else
        allCases.filter { $0 != .mediaLibrary && $0 != .music && $0 != .downloads && $0 != .profiles }
        #endif
    }

    /// Music sits with the other Jellyfin media tabs when the server offers it.
    static func probedTabs(hasMusic: Bool, hasDownloads: Bool = false) -> [AppTab] {
        var tabs = baseTabs
        #if os(tvOS)
        let nextTab: AppTab = .search
        #else
        let nextTab: AppTab = .catalog
        #endif
        if hasMusic, let index = tabs.firstIndex(of: nextTab) {
            tabs.insert(.music, at: index)
        }
        return withDownloads(tabs, hasDownloads: hasDownloads)
    }

    /// Sodalite#81. Inserted at display time rather than by the probe sites: a download finishing
    /// must not re-run a server probe, and on tvOS nothing downloads, so this never touches its bar.
    static func withDownloads(_ tabs: [AppTab], hasDownloads: Bool) -> [AppTab] {
        #if os(iOS)
        guard hasDownloads, !tabs.contains(.downloads) else { return tabs }
        var tabs = tabs
        tabs.insert(.downloads, at: tabs.firstIndex(of: .settings) ?? tabs.endIndex)
        return tabs
        #else
        return tabs
        #endif
    }

    /// Appended at display time like Downloads: the remembered-profile count is not a server
    /// property, so the probe sites never see it.
    static func withProfiles(_ tabs: [AppTab], hasProfiles: Bool) -> [AppTab] {
        #if os(tvOS)
        guard hasProfiles, !tabs.contains(.profiles) else { return tabs }
        return tabs + [.profiles]
        #else
        return tabs
        #endif
    }
}
