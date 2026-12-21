import Foundation

/// What the banner at the top of Home pages through, per profile scope like the rows below it.
enum HomeHeroMode: String, CaseIterable, Sendable {
    case off
    /// The newest titles the viewer has not watched yet (upstream #246).
    case recentlyAdded
    /// A shuffled selection of unwatched titles.
    case discover
    case favorites
    case recommendations
    case topUnwatched
    case randomMovie

    static let `default`: HomeHeroMode = .recentlyAdded

    /// Only the touch layout requires a carousel. The settings picker must present
    /// the same mode as the Home page when a TV profile has turned it off.
    static let availableModes: [HomeHeroMode] = {
        #if os(iOS)
        allCases.filter { $0 != .off }
        #else
        allCases
        #endif
    }()

    static func storedForHome(scope: String) -> HomeHeroMode {
        stored(scope: scope, mobile: !availableModes.contains(.off))
    }

    private static func key(scope: String) -> String { "homeHeroMode.\(scope)" }

    static func stored(scope: String, mobile: Bool = false) -> HomeHeroMode {
        let mode = rawStored(scope: scope).flatMap(HomeHeroMode.init(rawValue:)) ?? .default
        return mobile && mode == .off ? .default : mode
    }

    static func setStored(_ mode: HomeHeroMode, scope: String) {
        UserDefaults.standard.set(mode.rawValue, forKey: key(scope: scope))
    }

    /// The raw value for cloud sync: nil while the profile never chose, so the default stays a default.
    static func rawStored(scope: String) -> String? {
        UserDefaults.standard.string(forKey: key(scope: scope))
    }

    var localizedLabel: String {
        switch self {
        case .off: String(localized: "common.off", defaultValue: "Off")
        case .recentlyAdded: String(localized: "home.recentlyAdded", defaultValue: "Recently Added")
        case .discover: String(localized: "catalog.tab.discover", defaultValue: "Discover")
        case .favorites: String(localized: "home.favorites", defaultValue: "Favorites")
        case .recommendations: String(localized: "home.customize.carousel.recommendations", defaultValue: "Recommendations")
        case .topUnwatched: String(localized: "home.customize.carousel.topUnwatched", defaultValue: "Top Unwatched")
        case .randomMovie: String(localized: "home.customize.carousel.randomMovie", defaultValue: "Random Movie")
        }
    }
}
