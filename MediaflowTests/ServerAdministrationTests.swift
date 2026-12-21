import Foundation
import Synchronization
import Testing
@testable import Mediaflow

@Suite(.serialized) @MainActor
struct ServerAdministrationTests {
    private func service(current: @escaping () -> Bool = { true }) -> JellyfinAdministration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AdminFixtureProtocol.self]
        config.urlCache = nil
        return JellyfinAdministration(serverID: "host", userID: "viewer", name: "Example", version: "12.4.0",
            session: URLSession(configuration: config), isCurrent: current,
            admit: { (URL(string: "https://example.invalid/prefix")!, UUID().uuidString) })
    }

    @Test func sectionAndSearchUseJellyfinRole() {
        let title = String(localized: "settings.mobile.administration")
        for allowed in [true, false] {
            let pages = MobileSettingsPage.sections(canAdministerServer: allowed).flatMap(\.pages)
            let search = MobileSettingsPage.matches(title, accountName: "Example", canAdministerServer: allowed)
            #if os(tvOS)
            #expect(MobileSettingsPage(rawValue: "administration") == nil)
            #expect(!pages.contains { $0.rawValue == "administration" })
            #expect(!search.contains { $0.rawValue == "administration" })
            #else
            #expect(pages.contains(.administration) == allowed)
            #expect(search.contains(.administration) == allowed)
            #endif
            #expect(pages.contains(.seerr))
        }
    }

    @Test func mergePreservesUnknownValuesAndRejectsRacingEdits() throws {
        let json = Data(#"{"TrickplayOptions":{"Interval":10,"New":null},"Unknown":[9223372036854775807]}"#.utf8)
        let before = try JSONDecoder().decode(AdminJSON.self, from: json)
        var draft = before
        draft["TrickplayOptions"]["Interval"] = .number(15)
        var web = before
        web["TrickplayOptions"]["New"] = .text("web")
        let updated = try before.merging(draft, over: web)
        #expect(updated["TrickplayOptions"]["New"] == .text("web"))
        #expect(updated["Unknown"].rows[0].string == "9223372036854775807")
        #expect(updated["TrickplayOptions"]["Interval"] == .number(15))
        web["TrickplayOptions"]["Interval"] = .number(20)
        #expect(throws: AdminFailure.conflict) { try before.merging(draft, over: web) }
    }

    @Test func providerSelectionPreservesUnavailablePluginsAndOtherTypes() {
        let names = AdminJSON.array([
            .object(["Name": .text("A"), "DefaultEnabled": .flag(true)]),
            .object(["Name": .text("B"), "DefaultEnabled": .flag(false)])
        ])
        var available = AdminJSON.object(["Type": .text("Movie"), "MetadataFetchers": names, "ImageFetchers": names])
        var options = AdminProvider.typeDefaults(available)
        #expect(options["SimilarItemProviders"] == .null)
        #expect(options["MetadataFetchers"] == .array([.text("A")]))
        options["MetadataFetcherOrder"] = .array([.text("A"), .text("offline"), .text("B")])
        options["MetadataFetchers"] = .array([.text("A"), .text("offline")])
        AdminProvider.metadata.set("B", enabled: true, in: &options, available: available)
        AdminProvider.metadata.promote("B", in: &options, available: available)
        #expect(options["MetadataFetchers"].rows.contains(.text("offline")))
        #expect(options["MetadataFetcherOrder"] == .array([.text("B"), .text("offline"), .text("A")]))
        #expect(options["ImageFetchers"] == .array([.text("A")]))
        available["SimilarItemProviders"] = names
        #expect(AdminProvider.typeDefaults(available)["SimilarItemProviders"] == .array([.text("A")]))
        var reader = AdminJSON.object(["DisabledLocalMetadataReaders": .array([.text("offline")])])
        AdminProvider.readers.set("A", enabled: false, in: &reader, available: .object(["MetadataReaders": names]))
        #expect(reader["DisabledLocalMetadataReaders"] == .array([.text("offline"), .text("A")]))
    }

    @Test func roleIsVerifiedBeforeReadingAndBeforeWriting() async throws {
        for mismatch in ["viewer", "server", "role"] {
            AdminFixtureProtocol.reset { fixture in fixture.mismatch = mismatch }
            let api = service()
            await #expect(throws: AdminFailure.denied) { try await api.load(.backups) }
            #expect(api.revoked)
            #expect(AdminFixtureProtocol.snapshot.paths == ["/prefix/Users/Me"])
        }
        for status in [401, 403] {
            AdminFixtureProtocol.reset { $0.rejection = status }
            let api = service()
            await #expect(throws: AdminFailure.denied) { try await api.load(.configuration) }
            #expect(api.revoked)
        }
        AdminFixtureProtocol.reset { $0.revokeAtSecondCheck = true }
        let api = service()
        await #expect(throws: AdminFailure.denied) {
            try await api.apply(.configuration(.configuration, original: .object(["ServerName": .text("before")]),
                                               draft: .object(["ServerName": .text("after")])))
        }
        #expect(AdminFixtureProtocol.snapshot.writes == 0)
    }

    @Test func switchingDuringAdmissionDoesNotSendRequest() async {
        final class Context { var generation = 1 }
        let context = Context()
        AdminFixtureProtocol.reset()
        let api = JellyfinAdministration(serverID: "host", userID: "viewer", name: "Test", version: "10.11.11",
            session: .shared, isCurrent: { context.generation == 1 }, admit: {
                context.generation += 1
                return (URL(string: "https://example.invalid/")!, UUID().uuidString)
            })
        await #expect(throws: AdminFailure.denied) { try await api.verify() }
        #expect(api.revoked)
    }

    @Test func droppedResponseRequiresReadBackAndNeverReplaysTheMutation() async throws {
        for applied in [true, false] {
            AdminFixtureProtocol.reset { $0.persist = applied }
            let api = service()
            let action = AdminAction.configuration(.configuration, original: .object(["ServerName": .text("before")]),
                                                    draft: .object(["ServerName": .text("after")]))
            if applied {
                let latest = try await api.apply(action)
                #expect(latest["ServerName"].string == "after")
                #expect(api.pending == nil)
            } else {
                await #expect(throws: AdminFailure.uncertain) { try await api.apply(action) }
                await #expect(throws: AdminFailure.busy) { try await api.apply(action) }
            }
            #expect(AdminFixtureProtocol.snapshot.paths.last == "/prefix/System/Configuration")
            #expect(AdminFixtureProtocol.snapshot.writes == 1)
        }
    }

    @Test func triggerReplacementKeepsUneditedPropertiesAndServerClock() async throws {
        let unknown = AdminJSON.object(["Type": .text("FutureTrigger"), "New": .number(55)])
        let triggers: [AdminJSON] = [unknown, .object(["Type": .text("DailyTrigger"), "TimeOfDayTicks": .number(0),
                                                     "MaxRuntimeTicks": .number(18000000000)])]
        let task = AdminJSON.object(["Id": .text("sample"), "Triggers": .array(triggers)])
        var edited = triggers
        edited[1]["TimeOfDayTicks"] = .number(54000000000)
        let change = try await AdminAction.schedule(task, triggers: edited).prepare(.array([task]), service())
        #expect(change.request.body?.rows.first == unknown)
        #expect(change.request.body?.rows[1]["MaxRuntimeTicks"].int == 18000000000)
        #expect(change.request.body?.rows[1]["TimeOfDayTicks"].int == 54000000000)
        var web = task
        web["Triggers"] = .array([])
        let current = AdminJSON.array([web])
        let action = AdminAction.schedule(task, triggers: edited)
        await #expect(throws: AdminFailure.conflict) { try await action.prepare(current, service()) }
    }

    #if os(tvOS)
    @Test func downloadedServerLogIsReadInBoundedPages() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let first = String(repeating: "Строка\n", count: 15_123)
        let last = "Конец журнала"
        try Data((first + last).utf8).write(to: url)
        let page = try await AdminLogPage.read(url, from: 0)
        let next = try #require(page.next)
        #expect(next <= 192 * 1024)
        #expect(page.text.hasSuffix("\n"))
        let tail = try await AdminLogPage.read(url, from: next)
        #expect(tail.next == nil)
        #expect(page.text + tail.text == first + last)
    }
    #endif

    @Test func versionAndBackupCompatibility() {
        let api = service()
        let options = AdminJSON.object(["HardwareAccelerationType": .text("none")])
        #expect(!AdminConfigTab.transcoding.fields(options).contains { $0.id == "HlsAudioSeekStrategy" })
        var newer = options
        newer["HlsAudioSeekStrategy"] = .text("TrimCopiedAudio")
        #expect(AdminConfigTab.transcoding.fields(newer).contains { $0.id == "HlsAudioSeekStrategy" })
        var archive = AdminJSON.object(["BackupEngineVersion": .text("0.2.0"), "ServerVersion": .text("12.4.0.0")])
        #expect(api.supportsRestore(archive))
        archive["ServerVersion"] = .text("12.5.0.0")
        #expect(!api.supportsRestore(archive))
        archive["ServerVersion"] = .text("10.11.11.0")
        archive["BackupEngineVersion"] = .text("0.9.0")
        #expect(!api.supportsRestore(archive))
    }
}

private nonisolated final class AdminFixtureProtocol: URLProtocol, @unchecked Sendable {
    struct State: Sendable {
        var mismatch = ""
        var rejection: Int?
        var revokeAtSecondCheck = false
        var persist = false
        var paths: [String] = []
        var writes = 0

        mutating func response(_ path: String, write: Bool) -> (Int, AdminJSON) {
            paths.append(path)
            if path == "/prefix/Users/Me" {
                let admin = mismatch != "role" && !(revokeAtSecondCheck && paths.count > 1)
                return (200, .object(["Id": .text(mismatch == "viewer" ? "other" : "viewer"),
                                      "ServerId": .text(mismatch == "server" ? "other" : "host"),
                                      "Policy": .object(["IsAdministrator": .flag(admin)])]))
            }
            if let rejection { return (rejection, .null) }
            if write { writes += 1; return (0, .null) }
            return (200, .object(["ServerName": .text(persist && writes > 0 ? "after" : "before")]))
        }
    }

    private static let state = Mutex(State())
    static var snapshot: State { state.withLock { $0 } }
    static func reset(_ configure: (inout State) -> Void = { _ in }) {
        state.withLock { $0 = State(); configure(&$0) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        let (code, body) = Self.state.withLock { $0.response(url.path, write: request.httpMethod != "GET") }
        guard code > 0 else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONEncoder().encode(body))
        client?.urlProtocolDidFinishLoading(self)
    }
}
