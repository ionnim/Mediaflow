import Foundation
import Observation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Only these IDs travel between devices. The bundle names differ on Apple TV.
enum AppIconChoice: String, CaseIterable, Identifiable, Sendable {
    case standard
    case firstSnow = "first-snow"
    case aurora
    case peppermint

    var id: String { rawValue }

    var alternateName: String? {
        let name: String
        switch self {
        case .standard: return nil
        case .firstSnow: name = "MFFirstSnow"
        case .aurora: name = "MFAurora"
        case .peppermint: name = "MFPeppermint"
        }
        #if os(tvOS)
        return name + "TV"
        #else
        return name
        #endif
    }
}

@MainActor
protocol AppIconSystem {
    var supportsChanges: Bool { get }
    var current: AppIconChoice? { get }
    func apply(_ icon: AppIconChoice) async throws
}

@MainActor
final class SystemAppIcon: AppIconSystem {
    #if os(macOS)
    let supportsChanges = true
    private(set) var current: AppIconChoice? = .standard

    static func image(for icon: AppIconChoice) -> NSImage? {
        guard let name = icon.alternateName else {
            return NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        }
        guard let url = Bundle.main.url(forResource: name, withExtension: "icns"),
              let image = NSImage(contentsOf: url), image.isValid else { return nil }
        return image
    }

    func apply(_ icon: AppIconChoice) async throws {
        if icon == .standard {
            NSApplication.shared.applicationIconImage = nil
        } else {
            guard let image = Self.image(for: icon) else { throw CocoaError(.fileReadCorruptFile) }
            NSApplication.shared.applicationIconImage = image
        }
        current = icon
    }
    #else
    var supportsChanges: Bool { UIApplication.shared.supportsAlternateIcons }
    var current: AppIconChoice? {
        let name = UIApplication.shared.alternateIconName
        return AppIconChoice.allCases.first { $0.alternateName == name }
    }

    func apply(_ icon: AppIconChoice) async throws {
        try await UIApplication.shared.setAlternateIconName(icon.alternateName)
    }
    #endif
}

/// One per installation, independent of the active Jellyfin profile. A saved preference may
/// refer to a newer build's artwork. Never infer the actual Home Screen icon from that value.
@MainActor
@Observable
final class AppIconPreferences {
    private static let key = "appIcon.preferredID"
    private static let pendingKey = "appIcon.pendingEdit"
    private let defaults: UserDefaults
    private let system: any AppIconSystem
    @ObservationIgnored var onLocalEdit: (() -> Void)?
    @ObservationIgnored private var revision = 0

    private(set) var preferredID: String?
    // Local builds can run without attaching CloudSyncService at all. Retain the edit's
    // original time until a service can put it in the account's persistent outbox.
    var pendingEdit: Date? {
        get { defaults.object(forKey: Self.pendingKey) as? Date }
        set { defaults.set(newValue, forKey: Self.pendingKey) }
    }
    var preferred: AppIconChoice? { preferredID.flatMap(AppIconChoice.init(rawValue:)) }
    private(set) var applied: AppIconChoice?
    private(set) var supportsChanges = true
    private(set) var changing: AppIconChoice?
    private(set) var failed = false

    init(defaults: UserDefaults, system: any AppIconSystem = SystemAppIcon()) {
        self.defaults = defaults
        self.system = system
        preferredID = defaults.string(forKey: Self.key)
    }

    func refresh() {
        // On tvOS, alternateIconName synchronously waits for the pending request. Reading
        // it during a scene transition can block the main thread until the alert closes.
        guard changing == nil else { return }
        supportsChanges = system.supportsChanges
        applied = system.current
    }

    /// The only path to a UIKit request. Applying a suggestion is not a new edit. Choosing
    /// the already active icon over a different suggestion only updates the preference.
    func choose(_ icon: AppIconChoice) async {
        guard changing == nil else { return }
        refresh()
        failed = false
        let start = revision
        if applied != icon {
            guard supportsChanges, await change(to: icon) else { return }
        } else if preferredID == nil && icon == .standard {
            return
        }
        // A cloud update, reset or account switch can arrive while the system alert is open.
        guard start == revision, preferred != icon else { return }
        receive(icon.rawValue)
        pendingEdit = .now
        onLocalEdit?()
    }

    /// Silent on UIKit, including on launch and after a sync. A reset also invalidates any
    /// outstanding local request, even if the previous preference was already empty.
    func receive(_ id: String?) {
        revision += 1
        failed = false
        pendingEdit = nil
        preferredID = id
        defaults.set(id, forKey: Self.key)
    }

    #if os(macOS)
    /// AppKit only changes the running application's Dock tile. Restore it for each process.
    func restoreDockIcon() async {
        refresh()
        guard changing == nil, let icon = preferredID == nil ? .standard : preferred,
              applied != icon else { return }
        _ = await change(to: icon)
    }
    #endif

    private func change(to icon: AppIconChoice) async -> Bool {
        failed = false
        changing = icon
        do {
            try await system.apply(icon)
        } catch {
            failed = true
        }
        changing = nil
        refresh()
        if applied != icon { failed = true }
        return !failed
    }
}
