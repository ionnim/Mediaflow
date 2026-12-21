import Foundation
import Testing
#if os(iOS)
import UIKit
#endif
@testable import Mediaflow

@Suite("Jellyfin device family")
struct ClientDeviceTests {
    @Test(arguments: [
        ("iPhone17,1", false, "iPhone"), ("iPad16,3", false, "iPad"),
        ("iPad16,3", true, "Mac"), ("RealityDevice14,1", false, "Apple Vision Pro"),
        ("", false, "iPhone")
    ])
    func mapping(model: String, onMac: Bool, expected: String) {
        #expect(ClientDevice.iOSName(modelIdentifier: model, isiOSAppOnMac: onMac) == expected)
    }

    @Test @MainActor func mediaBrowserHeader() {
        #if os(tvOS)
        let expected = "Apple TV"
        #elseif os(macOS)
        let expected = "Mac"
        #elseif os(iOS) && targetEnvironment(simulator)
        let expected = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #else
        let expected = ClientDevice.iOSName(modelIdentifier: ClientDevice.modelIdentifier,
                                            isiOSAppOnMac: ProcessInfo.processInfo.isiOSAppOnMac)
        #endif
        let client = JellyfinClient()
        for header in [client.buildAuthHeader(), client.verifiedAuthHeader] {
            #expect(header.contains("Device=\"\(expected)\""))
            #expect(header.contains("Client=\"Mediaflow\""))
            #expect(header.contains("DeviceId=\""))
        }
    }
}
