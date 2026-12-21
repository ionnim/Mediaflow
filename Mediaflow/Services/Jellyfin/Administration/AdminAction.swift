import Foundation

/// Prepare against a fresh server document, then verify the effect independently
/// of the status code. nil acknowledgement means the reply may have been lost.
@MainActor
struct AdminAction {
    struct Change {
        let request: AdminRequest
        var restartsServer = false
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
