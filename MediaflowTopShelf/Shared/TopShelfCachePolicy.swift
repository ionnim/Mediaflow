import Foundation

/// The release feed and the host share this cache directory.
enum TopShelfCachePolicy {
    #if os(macOS) || MEDIAFLOW_IOS_LOCAL
    nonisolated static let appGroup = "group.\(AppBrand.bundleIdentifier)"
    #else
    nonisolated static let appGroup = "group.\(SharedSessionKeys.hostBundleIdentifier)"
    #endif
    // Remove the previous shelf cache on logout as well.
    nonisolated private static let fileName = "topshelf-cache.json"

    /// tvOS only lets an app write under `Library/Caches` and `Library/Preferences`; the root of
    /// the group container is read-only, and the refusal arrives as a thrown error that every
    /// call site here swallowed. A device listing of the container showed those two directories
    /// and nothing else, so this cache never once landed. Anything written here is expendable by
    /// definition, which is what Caches is for.
    nonisolated static func directory() -> URL? {
        guard let base = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroup)
        else { return nil }
        return base.appendingPathComponent("Library/Caches", isDirectory: true)
    }

    nonisolated private static func fileURL() -> URL? {
        directory()?.appendingPathComponent(fileName)
    }

    nonisolated static func delete() {
        #if os(tvOS)
        TopShelfFeed.clear()
        #endif
        guard let url = fileURL() else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
