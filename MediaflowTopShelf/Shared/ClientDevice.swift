import Foundation

/// Stable device family for Jellyfin and Top Shelf, without the user's device name.
nonisolated enum ClientDevice {
    static let name: String = {
        #if os(tvOS)
        "Apple TV"
        #elseif os(macOS)
        "Mac"
        #else
        iOSName(modelIdentifier: modelIdentifier, isiOSAppOnMac: ProcessInfo.processInfo.isiOSAppOnMac)
        #endif
    }()

    static func iOSName(modelIdentifier: String, isiOSAppOnMac: Bool) -> String {
        if isiOSAppOnMac { return "Mac" }
        if modelIdentifier.hasPrefix("iPad") { return "iPad" }
        if modelIdentifier.hasPrefix("RealityDevice") { return "Apple Vision Pro" }
        return "iPhone"
    }

    // Top Shelf may be running off the main actor. uname reports the host CPU in Simulator.
    static let modelIdentifier: String = {
        #if targetEnvironment(simulator)
        if let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
            return model
        }
        #endif
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }()
}
