import Foundation

/// The `mediaflow://` links the Top Shelf emits. `item` is the cell's displayAction (Select),
/// `play` its playAction (the remote's Play button). `?server=` names the server of a combined
/// shelf's item that is not on the active one (upstream #218).
struct DeepLinkRoute: Equatable {
    let itemID: String
    let autoPlay: Bool
    var serverID: String? = nil

    static func parse(_ url: URL) -> DeepLinkRoute? {
        // Previously issued Top Shelf links may still use the original scheme.
        guard let scheme = url.scheme?.lowercased(),
              scheme == AppBrand.urlScheme || scheme == AppBrand.previousURLScheme else { return nil }
        let autoPlay: Bool
        switch url.host {
        case "item": autoPlay = false
        case "play": autoPlay = true
        default: return nil
        }
        let id = url.pathComponents.dropFirst().first ?? ""
        guard isItemID(id) else { return nil }
        let server = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "server" }?.value
        // A server id is the same 32-digit GUID shape, and is checked as strictly: it picks the
        // session the request goes out on.
        if let server, !isItemID(server) { return nil }
        return DeepLinkRoute(itemID: id, autoPlay: autoPlay, serverID: server)
    }

    /// A Jellyfin item id is a GUID: 32 hex digits, dashed or not. Checked here rather than left to
    /// the fetch, because the id is interpolated into a request path and `pathComponents` hands back
    /// a percent-DECODED component: `mediaflow://item/%2E%2E%2F%2E%2E%2FSystem%2FInfo` arrives as
    /// `../../System/Info` and survives unescaped into `URLRequest.url`, where the server resolves it
    /// into a different endpoint carrying the session token. The Top Shelf is the only producer of
    /// these links and only ever emits a GUID, so anything else is not one of ours.
    static func isItemID(_ id: String) -> Bool {
        var digits = 0
        for character in id.unicodeScalars {
            if character == "-" { continue }
            guard hexDigits.contains(character) else { return false }
            digits += 1
        }
        return digits == 32
    }

    /// ASCII only, deliberately: `Character.isHexDigit` also accepts fullwidth and other Unicode
    /// forms, which are not what a GUID is made of.
    private static let hexDigits = Set("0123456789abcdefABCDEF".unicodeScalars)
}

struct DeepLinkRequest: Identifiable {
    enum Destination: Equatable {
        case item(DeepLinkRoute)
        case sharedTitle(SharedTitleLink)
        /// App Intent only. External URLs must still carry a valid widget owner.
        case continueWatching
        #if !os(tvOS)
        case spotlight(SpotlightRoute)
        case spotlightSearch(String)
        case widget(ShelfLink)
        #endif
        #if os(iOS)
        case libraryDownloads
        #endif

        var isProfileBoundTitle: Bool {
            if case .sharedTitle = self { return true }
            #if !os(tvOS)
            if case .spotlight = self { return true }
            #endif
            return isWidgetOrCommand
        }

        var isWidgetOrCommand: Bool {
            if case .continueWatching = self { return true }
            #if !os(tvOS)
            if case .widget = self { return true }
            if case .spotlightSearch = self { return true }
            #endif
            return false
        }

        var startsPlayback: Bool {
            if case .continueWatching = self { return true }
            #if !os(tvOS)
            if case .widget(let link) = self { return link.startsPlayback }
            #endif
            return false
        }

        static func parse(_ url: URL) -> Self? {
            #if os(iOS)
            if url == DownloadActivityAttributes.downloadsURL { return .libraryDownloads }
            #endif
            #if !os(tvOS)
            if let link = ShelfLink(url) { return .widget(link) }
            #endif
            if let title = SharedTitleLink.parse(url) { return .sharedTitle(title) }
            return DeepLinkRoute.parse(url).map(Self.item)
        }
    }

    let id = UUID()
    let destination: Destination
    let masksPreviousPage: Bool
    var profile: ProfileRef?
}

/// Keep the destination and playback intent together. Catalog links never start playback.
enum DeepLinkPresentation: Identifiable {
    case library(JellyfinItem, autoPlay: Bool, isCurrent: (() -> Bool)? = nil)
    case shared(SharedTitleResolver.Match, seconds: Int?)
    case catalog(SeerrMedia, isCurrent: () -> Bool)
    #if !os(tvOS)
    case widget(WidgetDestination, isCurrent: () -> Bool)
    #endif

    var id: String {
        switch self {
        case .shared(let match, let seconds): "shared-\(match.item.originKey)-\(seconds ?? -1)"
        case .library(let item, let autoPlay, _): "\(item.originKey)-\(autoPlay)"
        #if !os(tvOS)
        case .widget: "widget-page"
        #endif
        case .catalog(let media, _): "catalog-\(media.stableKey)"
        }
    }

    var isAvailable: Bool {
        switch self {
        case .shared(let match, _): match.isCurrent()
        case .library(_, _, let isCurrent): isCurrent?() ?? true
        case .catalog(_, let isCurrent): isCurrent()
        #if !os(tvOS)
        case .widget(_, let isCurrent): isCurrent()
        #endif
        }
    }
}
