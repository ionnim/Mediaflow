import Foundation

/// The app's accent colour, mirrored into the shared container so the extension can draw the
/// resume bar in it. The extension reads the resolved RGB value without importing SwiftUI.
///
/// `nonisolated` for the same reason as `TopShelfProgress`: the app targets default to MainActor
/// isolation, the extension defaults to nonisolated, and both compile this file.
enum TopShelfAccent {
    nonisolated static let defaultsKey = "topshelf.accentHex"

    /// Matches the dark appearance used on Apple TV before the app has written a value.
    nonisolated static let fallback: UInt32 = 0xFFFFFF

    nonisolated static func read() -> UInt32 {
        guard let defaults = UserDefaults(suiteName: TopShelfCachePolicy.appGroup),
              let stored = defaults.object(forKey: defaultsKey) as? NSNumber
        else { return fallback }
        return stored.uint32Value
    }

    nonisolated static func write(_ hex: UInt32) {
        guard let defaults = UserDefaults(suiteName: TopShelfCachePolicy.appGroup) else { return }
        defaults.set(NSNumber(value: hex), forKey: defaultsKey)
    }
}
