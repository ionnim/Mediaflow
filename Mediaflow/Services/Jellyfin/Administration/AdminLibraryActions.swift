import Foundation

/// The server describes installed providers per library and item type. Local
/// readers use a deny list, remote fetchers use an allow list. Preserve entries
/// of plugins temporarily missing from the installed set.
nonisolated enum AdminProvider: String, CaseIterable {
    case readers = "MetadataReaders", savers = "MetadataSavers", subtitles = "SubtitleFetchers"
    case lyrics = "LyricFetchers", segments = "MediaSegmentProviders"
    case metadata = "MetadataFetchers", images = "ImageFetchers", similar = "SimilarItemProviders"

    static let perType: [Self] = [.metadata, .images, .similar]
    private var inverted: Bool { [.readers, .subtitles, .lyrics, .segments].contains(self) }
    private var field: String {
        if self == .readers { return "DisabledLocalMetadataReaders" }
        return inverted ? "Disabled" + rawValue : rawValue
    }
    private var order: String {
        self == .readers ? "LocalMetadataReaderOrder" : String(rawValue.dropLast()) + "Order"
    }

    func sortedNames(in options: AdminJSON, available: AdminJSON) -> [String] {
        let names = available[rawValue].rows.map(\.name).filter { !$0.isEmpty }
        let saved = options[order].rows.map(\.string).filter { names.contains($0) }
        return saved + names.filter { !saved.contains($0) }
    }

    private func selection(in options: AdminJSON, available: AdminJSON) -> [AdminJSON] {
        if case .array(let names) = options[field] { return names }
        return available[rawValue].rows.filter { $0["DefaultEnabled"].bool != inverted }.map { $0["Name"] }
    }

    func enabled(_ name: String, in options: AdminJSON, available: AdminJSON) -> Bool {
        selection(in: options, available: available).contains(.text(name)) != inverted
    }

    func set(_ name: String, enabled: Bool, in options: inout AdminJSON, available: AdminJSON) {
        var names = selection(in: options, available: available).filter { $0 != .text(name) }
        if enabled != inverted { names.append(.text(name)) }
        options[field] = .array(names)
    }

    func promote(_ name: String, in options: inout AdminJSON, available: AdminJSON) {
        var names = options[order].rows.map(\.string)
        let current = sortedNames(in: options, available: available)
        names += current.filter { !names.contains($0) }
        guard let index = current.firstIndex(of: name), index > 0,
              let first = names.firstIndex(of: current[index - 1]), let second = names.firstIndex(of: name) else { return }
        names.swapAt(first, second)
        options[order] = .array(names.map(AdminJSON.text))
    }

    static func typeDefaults(_ available: AdminJSON) -> AdminJSON {
        var value = AdminJSON.object(["Type": available["Type"], "ImageOptions": .array([])])
        for kind in perType where available.fields[kind.rawValue] != nil {
            value[kind.field] = .array(kind.selection(in: value, available: available))
            value[kind.order] = .array(available[kind.rawValue].rows.map { $0["Name"] })
        }
        return value
    }
}

extension AdminAction {
    enum LibraryEdit {
        case rename(String), options(AdminJSON), add(String), remove(String), scan, delete
    }

    static func newLibrary(name: String, kind: String, paths: [String], options: AdminJSON) -> Self {
        Self(resource: .libraries) { current, service in
            guard !name.isEmpty, !paths.isEmpty, !current.rows.contains(where: {
                $0.name.caseInsensitiveCompare(name) == .orderedSame
            }) else { throw AdminFailure.conflict }
            for path in paths { try await service.validateDirectory(path) }
            var library = options
            library["PathInfos"] = .array(paths.map { .object(["Path": .text($0)]) })
            var query = ["name": name, "refreshLibrary": "true"]
            if kind != "mixed" { query["collectionType"] = kind }
            return Change(request: .init(path: "Library/VirtualFolders", method: "POST", query: query,
                                         body: .object(["LibraryOptions": library]))) { result, _ in
                result.rows.contains { $0.name == name && Set($0["Locations"].rows.map(\.string)) == Set(paths) }
            }
        }
    }

    static func library(_ original: AdminJSON, _ edit: LibraryEdit) -> Self {
        Self(resource: .libraries) { current, service in
            let root = "Library/VirtualFolders"
            let id = try segment(original["ItemId"].string)
            guard let item = current.rows.first(where: { $0["ItemId"].string == id }),
                  !item.name.isEmpty, item.name == original.name else { throw AdminFailure.conflict }
            let name = item.name
            let query = ["name": name, "refreshLibrary": "true"]
            switch edit {
            case .rename(let newName):
                guard !newName.isEmpty, newName != name, !current.rows.contains(where: { $0.name == newName }) else {
                    throw AdminFailure.conflict
                }
                return Change(request: .init(path: root + "/Name", method: "POST",
                                             query: ["name": name, "newName": newName, "refreshLibrary": "true"])) { list, _ in
                    list.rows.contains { $0.name == newName && $0["Locations"] == item["Locations"] }
                }
            case .options(let draft):
                let before = original["LibraryOptions"]
                guard !before.fields.isEmpty else { throw AdminFailure.invalid }
                let options = try before.merging(draft, over: item["LibraryOptions"])
                return Change(request: .init(path: root + "/LibraryOptions", method: "POST",
                                             body: .object(["Id": .text(id), "LibraryOptions": options]))) { list, _ in
                    list.rows.first { $0["ItemId"].string == id }?["LibraryOptions"]
                        .includesChanges(from: before, to: draft) == true
                }
            case .scan:
                return Change(request: .init(path: "Items/\(id)/Refresh", method: "POST",
                                             query: ["metadataRefreshMode": "Default", "imageRefreshMode": "Default"])) { list, ack in
                    let status = list.rows.first { $0["ItemId"].string == id }?["RefreshStatus"].string
                    return ack != nil || status == "Refreshing"
                }
            case .delete:
                guard item["Locations"] == original["Locations"], item["LibraryOptions"] == original["LibraryOptions"]
                else { throw AdminFailure.conflict }
                return Change(request: .init(path: root, method: "DELETE", query: query)) { list, _ in
                    !list.rows.contains { $0.name == name || $0["ItemId"].string == id }
                }
            case .add(let path), .remove(let path):
                let add: Bool
                if case .add = edit { add = true } else { add = false }
                let locations = item["Locations"].rows
                guard locations.contains(.text(path)) != add, add || locations.count > 1 else { throw AdminFailure.conflict }
                let request: AdminRequest
                if add {
                    try await service.validateDirectory(path)
                    request = .init(path: root + "/Paths", method: "POST", query: ["refreshLibrary": "true"],
                                    body: .object(["Name": .text(name), "PathInfo": .object(["Path": .text(path)])]))
                } else {
                    request = .init(path: root + "/Paths", method: "DELETE",
                                    query: ["name": name, "refreshLibrary": "true", "path": path])
                }
                return Change(request: request) { list, _ in
                    list.rows.first { $0["ItemId"].string == id }?["Locations"].rows.contains(.text(path)) == add
                }
            }
        }
    }
}

nonisolated enum AdminSource: String {
    case tuner = "TunerHosts", guide = "ListingProviders"
    var location: String { self == .tuner ? "Url" : "Path" }
}

extension AdminAction {
    static func source(_ source: AdminSource, original: AdminJSON?, draft: AdminJSON?) -> Self {
        Self(resource: .liveTV) { current, _ in
            let key = source.rawValue
            let endpoint = "LiveTv/" + key
            let entries = current[key].rows
            let latest = entries.first { $0.id == original?.id }
            if let original {
                guard !original.id.isEmpty, latest != nil else { throw AdminFailure.conflict }
            }
            guard let draft else {
                guard let original, original == latest else { throw AdminFailure.conflict }
                return Change(request: .init(path: endpoint, method: "DELETE", query: ["id": original.id])) { value, _ in
                    !value[key].rows.contains { $0.id == original.id }
                }
            }
            let body: AdminJSON
            if let original, let latest {
                body = try original.merging(draft, over: latest)
            } else {
                guard !entries.contains(where: { $0[source.location] == draft[source.location] }) else {
                    throw AdminFailure.conflict
                }
                body = draft
            }
            guard !body[source.location].string.isEmpty else { throw AdminFailure.invalid }
            let query = source == .guide ? ["validateListings": "true"] : [:]
            return Change(request: .init(path: endpoint, method: "POST", query: query, body: body)) { value, response in
                value[key].rows.contains { found in
                    if let original {
                        return found.id == original.id && found.includesChanges(from: original, to: draft)
                    }
                    if let response { return found.id == response.id && !found.id.isEmpty }
                    return found[source.location] == body[source.location] && found["Type"] == body["Type"]
                }
            }
        }
    }

    static func mapping(provider: String, original: AdminJSON, channel: String, target: String) -> Self {
        Self(resource: .mapping(provider)) { current, _ in
            func mapped(_ doc: AdminJSON) -> String? {
                doc["Mappings"].rows.first { $0.name == channel }?["Value"].string
            }
            // Reposting an identical explicit mapping toggles it off in Jellyfin.
            // To reset, post the tuner ID itself. Never replay a mapping blindly.
            guard mapped(original) == mapped(current),
                  current["TunerChannels"].rows.contains(where: { $0.id == channel }),
                  target == channel || current["ProviderChannels"].rows.contains(where: { $0.id == target }),
                  mapped(current) != target else { throw AdminFailure.conflict }
            let body = AdminJSON.object(["ProviderId": .text(provider), "TunerChannelId": .text(channel),
                                         "ProviderChannelId": .text(target)])
            return Change(request: .init(path: "LiveTv/ChannelMappings", method: "POST", body: body)) { result, _ in
                mapped(result) == (channel == target ? nil : target)
            }
        }
    }
}
