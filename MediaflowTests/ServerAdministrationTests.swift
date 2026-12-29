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

    #if !os(tvOS)
    @Test func optimizerIsOptionalAndBoundToTheCurrentAdministrator() async throws {
        AdminFixtureProtocol.reset { $0.rejection = 404 }
        let api = service()
        await #expect(throws: AdminFailure.unavailable) { try await api.load(.optimizer) }
        #expect(api.active)
        #expect(AdminFixtureProtocol.snapshot.paths == ["/prefix/Users/Me", "/prefix/MediaflowOptimizer/v1/status"])
        AdminFixtureProtocol.reset { $0.mismatch = "role" }
        await #expect(throws: AdminFailure.denied) { try await api.load(.optimizerFindings(offset: 0, dismissed: false)) }
        #expect(api.revoked)
        #expect(AdminFixtureProtocol.snapshot.paths == ["/prefix/Users/Me"])
    }

    @Test func optimizerChecksRunIdentityAndPreservesLanguagePolicy() async throws {
        var status = try AdminResource.optimizer.validated(.object([
            "apiVersion": .number(1), "readOnly": .flag(true), "running": .flag(false), "runId": .text("a"),
            "libraries": .array([.object(["id": .text("library"), "enabled": .flag(true)])]),
            "keepLanguages": .array([.text("rus"), .text("eng")])
        ]))
        let api = service()
        let save = AdminAction.optimizerLibraries(status, ids: [])
        let prepared = try await save.prepare(status, api)
        #expect(prepared.request.path == "MediaflowOptimizer/v1/libraries")
        #expect(prepared.request.body?.fields["folders"] == nil)
        #expect(prepared.request.body?.fields["limit"] == nil)
        #expect(prepared.request.body?.fields["startAt"] == nil)
        #expect(prepared.request.body?["keepLanguages"] == status["keepLanguages"])
        #expect(prepared.request.body?["ids"] == .array([]))
        var saved = status
        saved["keepLanguages"] = .array([.text("eng"), .text("rus")])
        saved["libraries"] = .array([.object(["id": .text("library"), "enabled": .flag(false)])])
        #expect(prepared.observed(saved, .null))
        let start = AdminAction.optimizerScan(status, start: true)
        let scan = try await start.prepare(status, api)
        #expect(scan.request.path == "MediaflowOptimizer/v1/scan")
        #expect(scan.request.method == "POST")
        #expect(!scan.observed(status, nil))
        status["runId"] = .text("b")
        #expect(scan.observed(status, nil))
        await #expect(throws: AdminFailure.conflict) { try await start.prepare(status, api) }
        status["running"] = .flag(true)
        let cancel = try await AdminAction.optimizerScan(status, start: false).prepare(status, api)
        #expect(cancel.request.path == "MediaflowOptimizer/v1/cancel")
        #expect(!cancel.observed(status, .null))
        status["running"] = .flag(false)
        #expect(cancel.observed(status, .null))
        status["keepLanguages"] = .array([.text("fra")])
        await #expect(throws: AdminFailure.conflict) { try await save.prepare(status, api) }
        status["readOnly"] = .flag(false)
        #expect(throws: AdminFailure.invalid) { try AdminResource.optimizer.validated(status) }
    }

    private var pausedScan: AdminJSON {
        .object([
            "apiVersion": .number(1), "readOnly": .flag(true), "running": .flag(true), "busy": .flag(true),
            "paused": .flag(true), "canResume": .flag(true), "reducedLoad": .flag(false),
            "runId": .text(String(repeating: "a1", count: 16)), "libraries": .array([]), "keepLanguages": .array([])
        ])
    }

    @Test func optimizerResumesOnlyAnEligiblePausedRun() async throws {
        let status = try AdminResource.optimizer.validated(pausedScan)
        let api = service()
        let action = AdminAction.optimizerResume(status)
        #expect(status.optimizerCanResume)
        let change = try await action.prepare(status, api)
        #expect(change.request.path == "MediaflowOptimizer/v1/resume")
        #expect(change.request.method == "POST")
        #expect(change.request.query == ["runId": status.optimizerRunID])
        #expect(change.request.body == nil)
        #expect(!change.observed(status, .null))
        var old = status.fields
        old.removeValue(forKey: "canResume")
        old.removeValue(forKey: "reducedLoad")
        #expect(!AdminJSON.object(old).optimizerCanResume)
        let fields: [(String, AdminJSON)] = [
            ("running", .flag(false)), ("paused", .flag(false)), ("canResume", .flag(false)),
            ("reducedLoad", .flag(true)), ("runId", .text("")), ("runId", .text("../resume")),
            ("runId", .text(String(repeating: "g", count: 32))), ("runId", .text(String(repeating: "1", count: 31)))
        ]
        for (key, value) in fields {
            var stale = status
            stale[key] = value
            #expect(!stale.optimizerCanResume)
            await #expect(throws: AdminFailure.conflict) { try await action.prepare(stale, api) }
        }
        var updated = status
        updated["paused"] = .flag(false)
        updated["canResume"] = .flag(false)
        #expect(!change.observed(updated, .null))
        updated["reducedLoad"] = .flag(true)
        #expect(change.observed(updated, nil))
        updated["running"] = .flag(false)
        updated["reducedLoad"] = .flag(false)
        #expect(change.observed(updated, .null))
    }

    @Test func optimizerResumeRejectsReplacedRunsAndNeverReplaysTheRequest() async throws {
        let original = pausedScan
        let action = AdminAction.optimizerResume(original)
        var next = original
        next["runId"] = .text(String(repeating: "b2", count: 16))
        let api = service()
        AdminFixtureProtocol.reset { $0.optimizerBefore = next }
        await #expect(throws: AdminFailure.conflict) { try await api.apply(action) }
        #expect(AdminFixtureProtocol.snapshot.writes == 0)
        for code in [204, 0, 409] {
            AdminFixtureProtocol.reset {
                $0.optimizerBefore = original
                $0.optimizerAfter = next
                $0.resumeCode = code
            }
            let failure: AdminFailure = code == 409 ? .rejected(409) : .conflict
            await #expect(throws: failure) { try await api.apply(action) }
            #expect(AdminFixtureProtocol.snapshot.writes == 1)
            #expect(api.pending == nil)
        }
        var resumed = original
        resumed["paused"] = .flag(false)
        resumed["canResume"] = .flag(false)
        resumed["reducedLoad"] = .flag(true)
        for code in [204, 0] {
            AdminFixtureProtocol.reset {
                $0.optimizerBefore = original
                $0.optimizerAfter = resumed
                $0.resumeCode = code
            }
            let result = try await api.apply(action)
            #expect(result == resumed)
            #expect(AdminFixtureProtocol.snapshot.writes == 1)
            #expect(api.pending == nil)
        }
    }

    @Test func optimizerBrowseRequiresImmediateChildrenOfTheRequestedRoot() async throws {
        let parent = OptimizerFolder(library: "a", root: String(repeating: "1", count: 64), relative: "Я+")
        let page = AdminResource.optimizerFolders(parent: parent, offset: 50)
        #expect(page.request.path == "MediaflowOptimizer/v1/folders")
        #expect(page.request.query == ["libraryId": "a", "rootId": parent.root, "relative": "Я+", "limit": "50", "offset": "50"])
        func response(_ name: String, _ path: String) -> AdminJSON {
            .object(["hasMore": .flag(false), "rows": .array([.object(["name": .text(name), "relative": .text(path)])])])
        }
        let ok = response("Фильм #1", "Я+/Фильм #1")
        #expect(try page.validated(ok) == ok)
        for path in ["Я+/..", "/a", "Я+/a/b", "Я+/C:\\b", "Я+/a/./b", "Я+/a\\b"] {
            let name = String(path.dropFirst(3))
            #expect(throws: AdminFailure.invalid) { try page.validated(response(name, path)) }
        }
        #expect(throws: AdminFailure.invalid) { try page.validated(response("a", "Б/a")) }
        AdminFixtureProtocol.reset { $0.mismatch = "server" }
        let api = service()
        await #expect(throws: AdminFailure.denied) { try await api.load(page) }
        #expect(AdminFixtureProtocol.snapshot.paths == ["/prefix/Users/Me"])
    }

    @Test func optimizerChoosingParentCollapsesDescendantsWithinOneRoot() throws {
        let root = OptimizerFolder(library: "a", root: "1")
        let a = try #require(root.child(named: "A"))
        let ab = try #require(root.child(named: "AB"))
        let sub = try #require(a.child(named: "2026"))
        let second = OptimizerFolder(library: "a", root: "2", relative: "A/2026")
        let chosen = try #require(a.toggled(in: [sub, ab, second]))
        #expect(Set(chosen) == Set([a, ab, second]))
        #expect(sub.toggled(in: chosen) == nil)
        #expect(root.toggled(in: chosen) == [second, root])
        #expect(a.toggled(in: [a]) == [])
        let full = (1...64).compactMap { root.child(named: String($0)) }
        #expect(a.toggled(in: full) == nil)
        #expect(root.toggled(in: full) == [root])
        #expect(root.child(named: String(repeating: "🚀", count: 513)) == nil)
    }

    @Test func optimizerFolderAndRangeChangesRequireFreshStatusAndVerifiedSave() async throws {
        let api = service()
        let folder = OptimizerFolder(library: "a", root: String(repeating: "2", count: 64), relative: "К")
        let root = AdminJSON.object(["id": .text(folder.root), "name": .text("Movies")])
        let library = AdminJSON.object(["id": .text("a"), "enabled": .flag(true), "roots": .array([root])])
        let original = try AdminResource.optimizer.validated(.object([
            "apiVersion": .number(1), "readOnly": .flag(true), "running": .flag(false), "runId": .text(""),
            "libraries": .array([library]), "keepLanguages": .array([.text("rus")]), "revision": .text("revision"),
            "folders": .array([folder.json]), "startAt": .number(8), "limit": .number(20)
        ]))
        let preserved = try await AdminAction.optimizerLibraries(original, ids: ["a"]).prepare(original, api)
        #expect(preserved.request.body?["folders"] == original["folders"])
        #expect(preserved.request.body?["startAt"] == .number(8))
        #expect(preserved.request.body?["limit"] == .number(20))
        let scan = AdminAction.optimizerScan(original, start: true)
        let prepared = try await scan.prepare(original, api)
        #expect(prepared.request.query["revision"] == "revision")
        var draft = original
        draft["folders"] = .array([])
        draft["startAt"] = .number(1)
        draft["limit"] = .number(0)
        let action = AdminAction.optimizerLibraries(original, ids: ["a"], draft: draft)
        let change = try await action.prepare(original, api)
        #expect(change.request.body?["folders"] == .array([]))
        #expect(!change.observed(original, nil))
        #expect(change.observed(draft, .null))
        await #expect(throws: AdminFailure.conflict) { try await scan.prepare(draft, api) }
        var stale = original
        stale["revision"] = .text("changed")
        await #expect(throws: AdminFailure.conflict) { try await action.prepare(stale, api) }
        await #expect(throws: AdminFailure.conflict) { try await scan.prepare(stale, api) }
        for (field, invalid) in [("startAt", 0), ("startAt", 10_000_001), ("limit", -1), ("limit", 100_001)] {
            var invalidDraft = original
            invalidDraft[field] = .number(Decimal(invalid))
            let invalidAction = AdminAction.optimizerLibraries(original, ids: ["a"], draft: invalidDraft)
            await #expect(throws: AdminFailure.invalid) { try await invalidAction.prepare(original, api) }
        }
    }

    @Test func optimizerUsesStableReportIDsAndSeparatesInventory() async throws {
        let page = AdminResource.optimizerFindings(offset: 50, dismissed: true)
        #expect(page.request.query == ["limit": "50", "offset": "50", "dismissed": "true", "inventory": "false"])
        let inventory = AdminResource.optimizerFindings(offset: 0, dismissed: false, inventory: true)
        #expect(inventory.request.query["inventory"] == "true")
        let id = String(repeating: "af42", count: 16)
        var item = AdminJSON.object(["id": .text(id), "dismissed": .flag(false), "category": .text("video")])
        let results = AdminJSON.object(["total": .number(1), "rows": .array([item])])
        #expect(throws: AdminFailure.invalid) { try inventory.validated(results) }
        #expect(throws: AdminFailure.invalid) { try page.validated(results) }
        #expect(throws: AdminFailure.conflict) { try AdminResource.optimizerFinding(id: "0").validated(results) }
        let hide = AdminAction.optimizerFinding(id: id, dismiss: true)
        #expect(try hide.resource.validated(results) == item)
        let prepared = try await hide.prepare(item, service())
        #expect(prepared.request.path == "MediaflowOptimizer/v1/findings/\(id)/dismiss")
        #expect(!prepared.observed(item, .null))
        item["dismissed"] = .flag(true)
        #expect(prepared.observed(item, nil))
        let show = try await AdminAction.optimizerFinding(id: id, dismiss: false).prepare(item, service())
        #expect(show.request.path == "MediaflowOptimizer/v1/findings/\(id)/restore")
        item["id"] = .text("../scan")
        await #expect(throws: AdminFailure.conflict) {
            try await AdminAction.optimizerFinding(id: "../scan", dismiss: false).prepare(item, service())
        }
    }
    #endif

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
        #if !os(tvOS)
        var optimizerBefore: AdminJSON?
        var optimizerAfter: AdminJSON?
        var resumeCode = 204
        #endif

        mutating func response(_ path: String, write: Bool) -> (Int, AdminJSON) {
            paths.append(path)
            if path == "/prefix/Users/Me" {
                let admin = mismatch != "role" && !(revokeAtSecondCheck && paths.count > 1)
                return (200, .object(["Id": .text(mismatch == "viewer" ? "other" : "viewer"),
                                      "ServerId": .text(mismatch == "server" ? "other" : "host"),
                                      "Policy": .object(["IsAdministrator": .flag(admin)])]))
            }
            if let rejection { return (rejection, .null) }
            #if !os(tvOS)
            if path == "/prefix/MediaflowOptimizer/v1/status", let before = optimizerBefore {
                return (200, writes == 0 ? before : optimizerAfter ?? before)
            }
            if write, path == "/prefix/MediaflowOptimizer/v1/resume" {
                writes += 1
                return (resumeCode, .null)
            }
            #endif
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
        if code != 204 { client?.urlProtocol(self, didLoad: try! JSONEncoder().encode(body)) }
        client?.urlProtocolDidFinishLoading(self)
    }
}
