import Foundation

/// Prepare against a fresh server document, then verify the effect independently
/// of the status code. nil acknowledgement means the reply may have been lost.
@MainActor
struct AdminAction {
    struct Change {
        let request: AdminRequest
        var restartsServer = false
        var superseded: (AdminJSON) -> Bool = { _ in false }
        let observed: (AdminJSON, AdminJSON?) -> Bool
    }

    let resource: AdminResource
    let prepare: (AdminJSON, JellyfinAdministration) async throws -> Change

    static func configuration(_ resource: AdminResource, original: AdminJSON, draft: AdminJSON) -> Self {
        Self(resource: resource) { current, service in
            guard [.configuration, .encoding, .liveTV, .dateAdded, .nfo].contains(resource), !original.fields.isEmpty else {
                throw AdminFailure.invalid
            }
            var fresh = current
            for field in ["CachePath", "MetadataPath", "TranscodingTempPath", "FallbackFontPath",
                          "RecordingPath", "MovieRecordingPath", "SeriesRecordingPath"]
            where original[field] != draft[field] && !draft[field].string.isEmpty {
                try await service.validateDirectory(draft[field].string, writable: field != "FallbackFontPath")
                fresh = try await service.load(resource)
            }
            let merged = try original.merging(draft, over: fresh)
            return Change(request: .init(path: resource.request.path, method: "POST", body: merged)) { value, _ in
                value.includesChanges(from: original, to: draft)
            }
        }
    }

    static func backup(metadata: Bool, subtitles: Bool, trickplay: Bool) -> Self {
        Self(resource: .backups) { current, service in
            let options = AdminJSON.object(["Database": .flag(true), "Metadata": .flag(metadata),
                                            "Subtitles": .flag(subtitles), "Trickplay": .flag(trickplay)])
            let storage = try? await service.read(.init(path: "System/Info/Storage"))
            if let free = storage?["ProgramDataFolder"]["FreeSpace"], free != .null, free.int < 5_368_709_115 {
                throw AdminFailure.storage
            }
            let paths = Set(current.rows.map { $0["Path"].string })
            return Change(request: .init(path: "Backup/Create", method: "POST", body: options)) { latest, response in
                let matches = latest.rows.filter { !paths.contains($0["Path"].string) && $0["Options"] == options }
                if let response { return matches.contains(response) }
                return matches.count == 1
            }
        }
    }

    static func restore(_ archive: AdminJSON) -> Self {
        Self(resource: .backups) { current, service in
            guard current.rows.contains(archive), service.supportsRestore(archive) else { throw AdminFailure.archive }
            let checked = try await service.manifest(for: archive)
            let body = AdminJSON.object(["ArchiveFileName": checked["Path"]])
            return Change(request: .init(path: "Backup/Restore", method: "POST", body: body),
                          restartsServer: true) { _, _ in false }
        }
    }

    static func task(_ task: AdminJSON, start: Bool) -> Self {
        Self(resource: .tasks) { current, _ in
            let id = try segment(task.id)
            guard let before = current.rows.first(where: { $0.id == id }),
                  before["State"].string == (start ? "Idle" : "Running"),
                  before["LastExecutionResult"] == task["LastExecutionResult"] else { throw AdminFailure.conflict }
            let request = AdminRequest(path: "ScheduledTasks/Running/" + id, method: start ? "POST" : "DELETE")
            return Change(request: request) { latest, _ in
                guard let after = latest.rows.first(where: { $0.id == id }) else { return false }
                return after["State"] != before["State"] || after["LastExecutionResult"] != before["LastExecutionResult"]
            }
        }
    }

    static func schedule(_ task: AdminJSON, triggers: [AdminJSON]) -> Self {
        Self(resource: .tasks) { current, _ in
            let id = try segment(task.id)
            guard let before = current.rows.first(where: { $0.id == id }),
                  before["Triggers"] == task["Triggers"] else { throw AdminFailure.conflict }
            let body = AdminJSON.array(triggers)
            return Change(request: .init(path: "ScheduledTasks/\(id)/Triggers", method: "POST", body: body)) { value, _ in
                value.rows.first { $0.id == id }?["Triggers"] == body
            }
        }
    }

    #if !os(tvOS)
    static func optimizerResume(_ status: AdminJSON) -> Self {
        Self(resource: .optimizer) { current, _ in
            let id = status.optimizerRunID
            guard status.optimizerCanResume, current.optimizerCanResume, current.optimizerRunID == id else {
                throw AdminFailure.conflict
            }
            let request = AdminRequest(path: AdminResource.optimizerBase + "resume", method: "POST", query: ["runId": id])
            return Change(request: request, superseded: { $0.optimizerRunID != id }) { latest, _ in
                // A short scan can finish before the first status refresh.
                latest.optimizerRunID == id && (latest["running"] == .flag(false)
                    || (latest["reducedLoad"].bool && latest["paused"] == .flag(false)))
            }
        }
    }

    static func optimizerScan(_ status: AdminJSON, start: Bool) -> Self {
        Self(resource: .optimizer) { current, _ in
            guard current["runId"] == status["runId"], current["running"] == .flag(!start),
                  !start || (!current["busy"].bool && !current.optimizerSelection.isEmpty
                             && current.sameOptimizerScope(as: status)) else { throw AdminFailure.conflict }
            let path = AdminResource.optimizerBase + (start ? "scan" : "cancel")
            let revision = current["revision"].string
            let query = start && !revision.isEmpty ? ["revision": revision] : [:]
            return Change(request: .init(path: path, method: "POST", query: query)) { latest, _ in
                // A tiny library can finish between acknowledgement and read-back.
                start ? latest["runId"] != current["runId"] : !latest["running"].bool
            }
        }
    }

    static func optimizerLibraries(_ original: AdminJSON, ids: Set<String>, draft: AdminJSON? = nil) -> Self {
        Self(resource: .optimizer) { current, _ in
            guard !current["busy"].bool, !current["running"].bool, current.sameOptimizerScope(as: original),
                  ids.isSubset(of: current["libraries"].rows.map(\.optimizerID)) else { throw AdminFailure.conflict }
            var body = AdminJSON.object(["ids": .array(ids.sorted().map(AdminJSON.text)),
                                        "keepLanguages": current["keepLanguages"]])
            let proposed = draft ?? original
            let folders = proposed.optimizerFolders.filter { ids.contains($0.library) }
            if current.optimizerExtended {
                // Never turn a missing or malformed selection into an unrestricted scan.
                guard proposed.optimizerRangeValid, case .array(let rows) = proposed["folders"],
                      rows.count == proposed.optimizerFolders.count, folders.count <= OptimizerFolder.maxCount,
                      folders.allSatisfy({ current.optimizerRoots.contains(.init(library: $0.library, root: $0.root)) })
                else { throw AdminFailure.invalid }
                body["folders"] = .array(folders.map(\.json))
                body["startAt"] = proposed["startAt"]
                body["limit"] = proposed["limit"]
            }
            return Change(request: .init(path: AdminResource.optimizerBase + "libraries", method: "POST", body: body)) { latest, _ in
                latest.optimizerSelection == ids.sorted() && latest.optimizerLanguages == current.optimizerLanguages
                    && latest["startAt"] == proposed["startAt"] && latest["limit"] == proposed["limit"]
                    && Set(latest.optimizerFolders) == Set(folders)
            }
        }
    }

    static func optimizerFinding(id: String, dismiss: Bool) -> Self {
        Self(resource: .optimizerFinding(id: id)) { current, _ in
            guard current.hasFindingID, current.optimizerID == id, current["category"].string != "inventory",
                  current["dismissed"] == .flag(!dismiss) else { throw AdminFailure.conflict }
            let path = AdminResource.optimizerBase + "findings/" + id + (dismiss ? "/dismiss" : "/restore")
            return Change(request: .init(path: path, method: "POST")) { latest, _ in
                latest.optimizerID == id && latest["dismissed"] == .flag(dismiss)
            }
        }
    }
    #endif

    static func createKey(_ name: String) -> Self {
        Self(resource: .keys) { current, _ in
            guard !name.isEmpty, !current.rows.contains(where: { $0["AppName"].string == name }) else {
                throw AdminFailure.conflict
            }
            return Change(request: .init(path: "Auth/Keys", method: "POST", query: ["app": name])) { latest, _ in
                latest.rows.contains { $0["AppName"].string == name && !$0["AccessToken"].string.isEmpty }
            }
        }
    }

    static func revokeKey(_ key: AdminJSON) -> Self {
        Self(resource: .keys) { current, _ in
            let token = try segment(key["AccessToken"].string)
            guard current.rows.contains(where: { $0["AccessToken"].string == token && $0["AppName"] == key["AppName"] })
            else { throw AdminFailure.conflict }
            return Change(request: .init(path: "Auth/Keys/" + token, method: "DELETE")) { latest, _ in
                !latest.rows.contains { $0["AccessToken"].string == token }
            }
        }
    }

    static func segment(_ value: String) throws -> String {
        guard !value.isEmpty, value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) })
        else { throw AdminFailure.invalid }
        return value
    }
}

extension JellyfinAdministration {
    func validateDirectory(_ path: String, writable: Bool = false) async throws {
        guard !path.isEmpty else { throw AdminFailure.invalid }
        _ = try await read(.init(path: "Environment/ValidatePath", method: "POST",
                                 body: .object(["Path": .text(path), "IsFile": .flag(false),
                                                "ValidateWritable": .flag(writable)])))
    }
}
