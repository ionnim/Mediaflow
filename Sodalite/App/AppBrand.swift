import Foundation

/// Mobile artwork has its own catalog; the Mac and TV keep their existing assets.
enum AppBrand {
    nonisolated static var displayName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Mediaflow"
    }

    static var welcomeTitle: String {
        String(localized: "auth.welcome.title")
            .replacingOccurrences(of: "Sodalite", with: displayName)
    }

    static var logoName: String {
        #if os(iOS)
        "MediaflowLogo"
        #else
        "Logo"
        #endif
    }
}
