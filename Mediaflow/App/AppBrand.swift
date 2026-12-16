import Foundation

enum AppBrand {
    nonisolated static let name = "Mediaflow"
    nonisolated static let urlScheme = "mediaflow"
    nonisolated static let loggingSubsystem = "com.ionnim.mediaflow"
    nonisolated static let bundleIdentifier = Bundle.main.bundleIdentifier ?? loggingSubsystem

    // Persistent identifiers used by previous installations. Changing these would orphan
    // background sessions, CloudKit records, live tuners, library tiles or device history.
    nonisolated static let signedBundleIdentifier = "de.superuser404.Sodalite"
    nonisolated static let cloudZoneName = "SodaliteSync"
    nonisolated static let deviceIDKey = "Sodalite_DeviceID"
    nonisolated static let aggregateLibraryServerID = "sodalite.all"
    nonisolated static let openStreamsKey = "sodalite.openLiveStreams"
    nonisolated static let previousURLScheme = "sodalite"
    nonisolated static let previousDownloadTag = "sodalite-dl"

    nonisolated static var displayName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? name
    }

    static var welcomeTitle: String {
        String(localized: "auth.welcome.title")
    }
}
