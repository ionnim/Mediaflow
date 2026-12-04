import Foundation

enum AppBrand {
    nonisolated static let name = "Mediaflow"
    nonisolated static let urlScheme = "mediaflow"
    nonisolated static let loggingSubsystem = "com.ionnim.mediaflow"

    nonisolated static var displayName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? name
    }

    static var welcomeTitle: String {
        String(localized: "auth.welcome.title")
    }
}
