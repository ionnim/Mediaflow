import Foundation
import Testing
import UIKit
@testable import Mediaflow

@MainActor
@Suite("Application icon")
struct AppIconTests {
    @Test func installedIcons() throws {
        let icons = try #require(Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any])
        let expected = Set(AppIconChoice.allCases.compactMap(\.alternateName))
        #if os(tvOS)
        let names = (icons["CFBundleAlternateIcons"] as? [String])
            ?? Array((icons["CFBundleAlternateIcons"] as? [String: Any] ?? [:]).keys)
        #expect(Set(names) == expected)
        #expect(icons["CFBundlePrimaryIcon"] as? String == "App Icon")
        for icon in AppIconChoice.allCases {
            #expect(UIImage(named: icon.alternateName ?? "App Icon") != nil)
        }
        #else
        // Bundle resolves device-specific keys at runtime. Inspect the built plist directly
        // as well, so an iPhone run can also catch a missing iPad registration and vice versa.
        let data = try Data(contentsOf: Bundle.main.bundleURL.appendingPathComponent("Info.plist"))
        let info = try PropertyListSerialization.propertyList(from: data, format: nil)
        let raw = try #require(info as? [String: Any])
        let phone = try #require(raw["CFBundleIcons"] as? [String: Any])
        let tablet = try #require(raw["CFBundleIcons~ipad"] as? [String: Any])
        for family in [icons, phone, tablet] {
            let primary = try #require(family["CFBundlePrimaryIcon"] as? [String: Any])
            #expect(primary["CFBundleIconName"] as? String == "MediaflowAppIcon")
            let alternates = try #require(family["CFBundleAlternateIcons"] as? [String: [String: Any]])
            #expect(Set(alternates.keys) == expected)
            for name in expected {
                #expect(alternates[name]?["CFBundleIconName"] as? String == name)
            }
        }
        for icon in AppIconChoice.allCases {
            #expect(UIImage(named: (icon.alternateName ?? "MediaflowAppIcon") + "Preview") != nil)
        }
        #endif
    }
}

@MainActor
private final class IconSystemStub: AppIconSystem {
    var supportsChanges = true
    var current: AppIconChoice? {
        reads += 1
        return installed
    }
    private var installed: AppIconChoice? = .standard
    private(set) var reads = 0
    var requests: [AppIconChoice] = []
    var rejects = false
    var ignoresRequest = false
    var duringRequest: (() async -> Void)?

    func apply(_ icon: AppIconChoice) async throws {
        requests.append(icon)
        await duringRequest?()
        if rejects { throw CocoaError(.userCancelled) }
        if !ignoresRequest { installed = icon }
    }
}

extension AppIconTests {
    @Test func localSelectionSurvivesRelaunchAndNeverRepeatsARequest() async {
        let suite = "AppIconTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let system = IconSystemStub()
        let icons = AppIconPreferences(defaults: defaults, system: system)
        let choices: [AppIconChoice] = [.firstSnow, .aurora, .peppermint, .standard]
        #expect(AppIconChoice.standard.alternateName == nil)
        #expect(AppIconChoice.allCases.map(\.id) == ["standard", "first-snow", "aurora", "peppermint"])
        await icons.choose(.standard)
        #expect(icons.preferredID == nil)
        for choice in choices {
            await icons.choose(choice)
            await icons.choose(choice)
            let restored = AppIconPreferences(defaults: defaults, system: system)
            restored.refresh()
            #expect(restored.applied == choice)
            #expect(restored.preferred == choice)
        }
        #expect(system.requests == choices)
    }

    @Test func failuresAndUnavailableSystemsDoNotCommitASelection() async {
        let suite = "AppIconTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let system = IconSystemStub()
        let icons = AppIconPreferences(defaults: defaults, system: system)
        var edits = 0
        icons.onLocalEdit = { edits += 1 }
        icons.receive("aurora")
        system.supportsChanges = false
        await icons.choose(.aurora)
        #expect(system.requests.isEmpty)
        system.supportsChanges = true
        system.rejects = true
        await icons.choose(.peppermint)
        #expect(icons.failed && icons.applied == .standard)
        system.rejects = false
        system.ignoresRequest = true
        await icons.choose(.firstSnow)
        #expect(icons.failed && icons.applied == .standard)
        #expect(icons.preferred == .aurora && edits == 0)
        system.ignoresRequest = false
        await icons.choose(.aurora)
        #expect(icons.applied == .aurora && !icons.failed && edits == 0)
        icons.receive("peppermint")
        await icons.choose(.aurora)
        #expect(icons.preferred == .aurora && edits == 1)
        #expect(system.requests == [.peppermint, .firstSnow, .aurora])
    }

    @Test func overlappingRequestsAndAccountChangeDuringAlert() async {
        let suite = "AppIconTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let system = IconSystemStub()
        let icons = AppIconPreferences(defaults: defaults, system: system)
        system.duringRequest = {
            let before = system.reads
            icons.refresh()
            await icons.choose(.firstSnow)
            #expect(system.reads == before)
            icons.receive(nil)
        }
        await icons.choose(.peppermint)
        system.duringRequest = nil
        #expect(system.requests == [.peppermint])
        #expect(icons.applied == .peppermint)
        #expect(icons.preferredID == nil && icons.pendingEdit == nil)
    }
}

#if os(tvOS)
import CloudKit

@MainActor
@Suite("App icon in the private settings zone", .serialized)
struct AppIconSyncTests {
    @MainActor
    private struct Device {
        let system = IconSystemStub()
        let dependencies: DependencyContainer
        let preferences: CloudSyncPreferences
        let service: CloudSyncService
        let suite = "AppIconSyncTests.\(UUID())"
        var icons: AppIconPreferences { dependencies.appIconPreferences }

        init() {
            let defaults = UserDefaults(suiteName: suite)!
            dependencies = DependencyContainer(keychainService: InMemoryKeychain(), defaults: defaults, appIconSystem: system)
            preferences = CloudSyncPreferences(store: defaults)
            service = CloudSyncService(dependencies: dependencies, preferences: preferences)
        }

        func cleanUp() {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }

        func record() throws -> CKRecord {
            let name = CloudSyncRecordName.appIcon
            let stamp = try #require(preferences.localStamp(for: name))
            let data = try #require(service.encodeLocalPayload(recordName: name, stamp: stamp))
            return try AppIconSyncTests.record(data)
        }
    }

    private static func record(_ data: Data) throws -> CKRecord {
        let name = CloudSyncRecordName.appIcon
        let record = CKRecord(recordType: CloudSyncRecordName.recordType(forRecordName: name),
                              recordID: CKRecord.ID(recordName: name, zoneID: CloudSyncService.zoneID))
        record.encryptedValues["payload"] = data
        return record
    }

    @Test func secondDeviceAppliesOnlyOnRequestAndNeverEchoes() async throws {
        let source = Device(), target = Device()
        defer { source.cleanUp(); target.cleanUp() }
        target.service.completeAdoption()
        #expect(!target.preferences.drainPendingChanges().saves.contains(CloudSyncRecordName.appIcon))
        for choice in [AppIconChoice.firstSnow, .aurora, .peppermint, .standard] {
            await source.icons.choose(choice)
            #expect(source.preferences.drainPendingChanges().saves == [CloudSyncRecordName.appIcon])
            let record = try source.record()
            #expect(record.recordType == CloudSyncRecordType.settings)
            target.service.applyRemoteRecord(record)
            target.service.applyRemoteRecord(record)
            target.icons.refresh()
            #expect(target.icons.preferred == choice)
            #expect(target.icons.applied != choice)
            let profile = ProfileKey(serverID: "test", userID: choice.id)
            target.dependencies.profileSettings.activeKey = { profile }
            _ = target.dependencies.appearancePreferences
            #expect(target.icons.preferred == choice)
            await target.icons.choose(choice)
            #expect(target.icons.applied == choice)
            #expect(target.preferences.drainPendingChanges().saves.isEmpty)
        }
        #expect(target.system.requests == [.firstSnow, .aurora, .peppermint, .standard])
    }

    @Test func offlineEditsAndConflictsUseTheOriginalStamp() async throws {
        let device = Device()
        defer { device.cleanUp() }
        let name = CloudSyncRecordName.appIcon
        device.preferences.adoptionCompleted = true
        device.service.setEnabled(false)
        await device.icons.choose(.aurora)
        let stamp = try #require(device.preferences.localStamp(for: name))
        let reloaded = CloudSyncPreferences(store: UserDefaults(suiteName: device.suite)!)
        #expect(reloaded.localStamp(for: name) == stamp)
        #expect(reloaded.drainPendingChanges().saves == [name])
        func remote(_ offset: Double, _ icon: String) throws -> CKRecord {
            try Self.record(JSONEncoder().encode(AppIconSyncPayload(updatedAt: stamp.addingTimeInterval(offset), iconID: icon)))
        }
        device.service.applyRemoteRecord(try remote(-10, "standard"))
        #expect(device.icons.preferred == .aurora)
        #expect(device.preferences.drainPendingChanges().saves == [name])
        device.service.applyRemoteRecord(try remote(0, "first-snow"))
        #expect(device.icons.preferred == .firstSnow)
        await device.icons.choose(.standard)
        device.service.applyRemoteRecord(try remote(100, "peppermint"))
        #expect(device.icons.preferred == .peppermint)
        #expect(device.icons.applied == .standard)
        #expect(device.preferences.drainPendingChanges().saves.isEmpty)
        await device.icons.choose(.aurora)
        let next = try #require(device.preferences.localStamp(for: name))
        #expect(next > stamp.addingTimeInterval(100))
    }

    @Test func upgradeRecoversSkippedRecordsAndAnUnattachedLocalEdit() async throws {
        let suite = "AppIconSyncTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let name = CloudSyncRecordName.appIcon
        let system = IconSystemStub()
        let local = AppIconPreferences(defaults: defaults, system: system)
        await local.choose(.firstSnow)
        let edited = try #require(local.pendingEdit)
        let preferences = CloudSyncPreferences(store: defaults)
        preferences.adoptionCompleted = true
        // The older client advanced past the record but never decoded or stamped it.
        preferences.setSystemFields(Data([1, 2]), for: name)
        let container = DependencyContainer(keychainService: InMemoryKeychain(), defaults: defaults, appIconSystem: system)
        let service = CloudSyncService(dependencies: container, preferences: preferences)
        #expect(preferences.skippedRecords.contains(name))
        #expect(preferences.systemFields(for: name) == nil)
        #expect(preferences.drainPendingChanges().saves == [name])
        let stamp = try #require(preferences.localStamp(for: name))
        #expect(stamp.timeIntervalSince1970 == edited.timeIntervalSince1970)
        let data = try JSONEncoder().encode(AppIconSyncPayload(updatedAt: stamp.addingTimeInterval(5), iconID: "aurora"))
        service.applyRemoteRecord(try Self.record(data))
        #expect(!preferences.skippedRecords.contains(name))
        #expect(container.appIconPreferences.preferred == .aurora)
        #expect(system.requests == [.firstSnow])
        #expect(preferences.drainPendingChanges().saves.isEmpty)
    }

    @Test func futureValuesSurviveOlderClientsAndAccountSwitchClearsTheOutbox() async throws {
        let device = Device()
        defer { device.cleanUp() }
        let name = CloudSyncRecordName.appIcon
        #expect(CloudSyncRecordName.storeKey(fromRecordName: name) == nil)
        #expect(CloudSyncRecordName.profileRecord(fromRecordName: name) == nil)
        #expect(CloudSyncRecordName.serverID(fromRecordName: name) == nil)
        #expect(name != CloudSyncRecordName.securitySingleton)
        let data = Data(#"{"schemaVersion":2,"updatedAt":1234,"iconID":"future","variant":7}"#.utf8)
        device.service.applyRemoteRecord(try Self.record(data))
        device.service.completeAdoption()
        #expect(device.icons.preferredID == "future" && device.icons.preferred == nil)
        #expect(device.system.requests.isEmpty)
        #expect(!device.preferences.drainPendingChanges().saves.contains(name))
        let forwarded = try #require(device.service.encodeLocalPayload(recordName: name, stamp: .now))
        let merged = CloudSyncForwardCompat.merged(local: forwarded, carrying: device.preferences.carriedFields(for: name))
        let object = try #require(JSONSerialization.jsonObject(with: merged) as? [String: Any])
        #expect(object["iconID"] as? String == "future")
        #expect(object["variant"] as? Int == 7)
        device.preferences.accountID = "previous"
        device.service.applyAccountChange(.signOut(previousUser: CKRecord.ID(recordName: "previous")))
        await device.icons.choose(.aurora)
        #expect(device.preferences.localStamp(for: name) != nil)
        device.service.applyAccountChange(.switchAccounts(previousUser: CKRecord.ID(recordName: "previous"),
                                                         currentUser: CKRecord.ID(recordName: "next")))
        #expect(device.service.status == .accountChanged)
        #expect(device.icons.applied == .aurora && device.icons.preferredID == nil)
        #expect(device.preferences.localStamp(for: name) == nil)
        #expect(device.preferences.drainPendingChanges().saves.isEmpty)
        #expect(device.service.encodeLocalPayload(recordName: name, stamp: .now) == nil)
    }
}
#endif
