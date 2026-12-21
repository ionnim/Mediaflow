import SwiftUI

struct AdminLibrariesView: View {
    let service: JellyfinAdministration

    var body: some View {
        AdminPage(service, .libraries, .libraries) { model in
            Section {
                NavigationLink {
                    AdminLibraryEditor(service: service, library: nil)
                } label: { Label(adminText("Add library"), systemImage: "plus") }
            }
            Section(adminText("Libraries")) {
                if model.original.rows.isEmpty { Text(adminText("No libraries")) }
                ForEach(model.original.rows, id: \.name) { library in
                    NavigationLink {
                        AdminLibraryEditor(service: service, library: library)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(library.name).font(.headline)
                            Text(adminText(library.collectionType)).foregroundStyle(.secondary)
                            Text(library.folders.joined(separator: "\n")).font(.caption).foregroundStyle(.secondary)
                            if library["RefreshStatus"].string == "Refreshing" {
                                ProgressView(value: Double(library["RefreshProgress"].string), total: 100)
                            }
                        }
                    }.disabled(library["ItemId"].string.isEmpty)
                }
            }
            Section(adminText("All libraries")) {
                ForEach([AdminConfigTab.display, .dateAdded, .metadata, .nfo], id: \.self) { tab in
                    NavigationLink(adminText(tab.rawValue)) { AdminConfigurationView(service: service, tab: tab) }
                }
            }
        }
    }
}

private extension AdminJSON {
    var collectionType: String { self["CollectionType"].string.isEmpty ? "mixed" : self["CollectionType"].string }
    var folders: [String] { self["Locations"].rows.map(\.string) }
}

private struct AdminLibraryEditor: View {
    let library: AdminJSON?
    @State private var model: AdminPageModel
    @State private var name: String
    @State private var kind: String
    @State private var folders: [String]
    @State private var options: AdminJSON
    @State private var path = ""
    @Environment(\.dismiss) private var dismiss

    init(service: JellyfinAdministration, library: AdminJSON?) {
        self.library = library
        _model = State(initialValue: AdminPageModel(service, .libraries))
        _name = State(initialValue: library?.name ?? "")
        _kind = State(initialValue: library?.collectionType ?? "movies")
        _folders = State(initialValue: library?.folders ?? [])
        _options = State(initialValue: library?["LibraryOptions"] ?? .object([
            "EnableInternetProviders": .flag(true), "EnableRealtimeMonitor": .flag(true),
            "AutomaticRefreshIntervalDays": .number(0), "EnablePhotos": .flag(true),
            "EnableAutomaticSeriesGrouping": .flag(true), "SaveSubtitlesWithMedia": .flag(true)
        ]))
    }

    private var fields: [AdminField] {
        var rows: [AdminField] = [
            .init("EnableRealtimeMonitor", "Monitor files in real time"),
            .init("EnableInternetProviders", "Online metadata providers"),
            .init("PreferredMetadataLanguage", "Metadata language code", .text),
            .init("MetadataCountryCode", "Metadata country code", .text),
            .init("AutomaticRefreshIntervalDays", "Metadata refresh interval in days (0 for never)", .number(0...2147483647)),
            .init("EnableEmbeddedTitles", "Use embedded titles"),
            .init("SaveLocalMetadata", "Save artwork alongside media")
        ]
        if ["tvshows", "mixed"].contains(kind) {
            rows += [.init("EnableAutomaticSeriesGrouping", "Group series across folders"),
                     .init("EnableEmbeddedEpisodeInfos", "Use embedded episode details"),
                     .init("SeasonZeroDisplayName", "Specials season title", .text)]
        }
        if kind == "movies" { rows.append(.init("AutomaticallyAddToCollection", "Group movies into collections")) }
        if kind == "homevideos" { rows.append(.init("EnablePhotos", "Include photos")) }
        if kind == "music" {
            rows += [.init("EnableLUFSScan", "Analyze audio loudness"), .init("SaveLyricsWithMedia", "Save lyrics alongside media")]
        }
        if ["movies", "tvshows", "musicvideos", "homevideos", "mixed"].contains(kind) {
            rows += [
                .init("EnableChapterImageExtraction", "Extract chapter images"),
                .init("ExtractChapterImagesDuringLibraryScan", "Extract chapter images during scans"),
                .init("EnableTrickplayImageExtraction", "Generate Trickplay previews"),
                .init("ExtractTrickplayImagesDuringLibraryScan", "Generate previews during scans"),
                .init("SaveTrickplayWithMedia", "Save previews alongside media"),
                .init("AllowEmbeddedSubtitles", "Embedded subtitles", .choice(["AllowAll", "AllowText", "AllowImage", "AllowNone"])),
                .init("SaveSubtitlesWithMedia", "Save subtitles alongside media")
            ]
        }
        return rows
    }

    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var changed: Bool { library.map { $0["LibraryOptions"] != options || cleanName != $0.name } ?? false }

    var body: some View {
        AdminForm(service: model.service, title: library?.name ?? adminText("Add library")) {
            Section(model.service.serverLabel) {
                AdminStatus(model: model)
                TextField(adminText("Library name"), text: $name)
                    .disabled(library.map { $0["LibraryOptions"] != options } ?? false)
                if let library {
                    LabeledContent(adminText("Content type"), value: adminText(kind))
                    Text(adminText("Jellyfin sets the content type at creation. To change it, create a new library."))
                        .font(.footnote).foregroundStyle(.secondary)
                    if cleanName != library.name {
                        Button(adminText("Save new name")) {
                            perform(.library(library, .rename(cleanName)))
                        }.disabled(cleanName.isEmpty || model.blocked)
                    }
                } else {
                    Picker(adminText("Content type"), selection: $kind) {
                        ForEach(["movies","tvshows","music","musicvideos","homevideos","books","mixed"], id: \.self) {
                            Text(adminText($0)).tag($0)
                        }
                    }
                    .disabled(options["TypeOptions"] != .null)
                }
            }
            folderSection.disabled(changed || model.blocked)
            Section(adminText("Metadata and scanning")) {
                AdminFields(service: model.service, draft: $options, fields: fields)
                NavigationLink(adminText("Metadata providers and priority")) {
                    AdminLibraryProviders(service: model.service, kind: kind, isNew: library == nil, options: $options)
                }
            }.disabled(model.blocked || library.map { $0.name != cleanName } == true)
            Section {
                Button(adminText("Save")) {
                    if let library { perform(.library(library, .options(options))) }
                    else { perform(.newLibrary(name: cleanName, kind: kind, paths: folders, options: options)) }
                }
                .disabled(model.blocked || cleanName.isEmpty || folders.isEmpty ||
                          !fields.allSatisfy { $0.valid(options[$0.id]) } ||
                          library.map { $0.name != cleanName || $0["LibraryOptions"] == options } == true)
                if let library {
                    Button(adminText("Scan library")) {
                        model.perform(.library(library, .scan), message: adminText("Scan queued on the server."))
                    }.disabled(changed || model.blocked)
                    Button(adminText("Delete library"), role: .destructive) {
                        model.confirm(adminText("Delete library"), object: ([library.name] + library.folders).joined(separator: "\n"),
                                      effect: adminText("Removes the library definition and its index from Jellyfin. Files in the source folders remain on disk.")) {
                            perform(.library(library, .delete))
                        }
                    }.disabled(changed || model.blocked)
                }
            }
            Section { AdminWebLink(service: model.service, route: "libraries") }
        }
        .adminConfirmation(model)
    }

    private var folderSection: some View {
        Section(adminText("Server folders")) {
            ForEach(folders, id: \.self) { folder in
                Text(folder)
                if library == nil || folders.count > 1 {
                    Button(adminText("Remove folder"), role: .destructive) {
                        if let library {
                            model.confirm(adminText("Remove folder"), object: library.name + "\n" + folder,
                                          effect: adminText("Jellyfin will stop indexing this folder. Its files remain on disk.")) {
                                perform(.library(library, .remove(folder)))
                            }
                        } else { folders.removeAll { $0 == folder } }
                    }
                }
            }
            TextField(adminText("Server path"), text: $path).adminPlainInput()
            NavigationLink {
                AdminDirectoryBrowser(service: model.service) { path = $0 }
            } label: { Label(adminText("Choose server folder"), systemImage: "folder") }
            Button(adminText("Add folder")) {
                if let library { perform(.library(library, .add(path))) }
                else { folders.append(path); path = "" }
            }.disabled(path.isEmpty || folders.contains(path))
        }
    }

    private func perform(_ action: AdminAction) {
        model.perform(action) { dismiss() }
    }
}

private struct AdminLibraryProviders: View {
    let service: JellyfinAdministration
    let kind: String
    let isNew: Bool
    @Binding var options: AdminJSON
    @State private var available = AdminJSON.null
    @State private var failure: AdminFailure?

    var body: some View {
        AdminForm(service: service, title: adminText("Metadata providers and priority")) {
            Section(service.serverLabel) {
                Text(adminText("Save changes in the library editor. Providers higher in the list are tried first."))
                    .font(.footnote).foregroundStyle(.secondary)
                if let failure { Text(failure.message).foregroundStyle(.orange) }
                else if available == .null { ProgressView() }
            }
            ForEach(AdminProvider.allCases.filter { !AdminProvider.perType.contains($0) }, id: \.self) { provider in
                providerSection(provider, document: $options, available: available)
            }
            ForEach(available["TypeOptions"].rows, id: \.providerType) { entry in
                ForEach(AdminProvider.perType, id: \.self) { provider in
                    providerSection(provider, document: typeBinding(entry), available: entry)
                }
            }
            Section { AdminWebLink(service: service, route: "libraries") }
        }
        .task {
            var query = ["isNewLibrary": String(isNew)]
            if kind != "mixed" { query["libraryContentType"] = kind }
            do {
                available = try await service.read(.init(path: "Libraries/AvailableOptions", query: query))
                if available.fields.isEmpty { failure = .unavailable }
            } catch { failure = error as? AdminFailure ?? .connection }
        }
    }

    private func typeBinding(_ entry: AdminJSON) -> Binding<AdminJSON> {
        Binding(get: {
            options["TypeOptions"].rows.first { $0.providerType == entry.providerType } ?? AdminProvider.typeDefaults(entry)
        }, set: { edited in
            var rows = options["TypeOptions"].rows
            if let index = rows.firstIndex(where: { $0.providerType == entry.providerType }) { rows[index] = edited }
            else { rows.append(edited) }
            options["TypeOptions"] = .array(rows)
        })
    }

    @ViewBuilder private func providerSection(_ provider: AdminProvider, document: Binding<AdminJSON>,
                                               available: AdminJSON) -> some View {
        let names = provider.sortedNames(in: document.wrappedValue, available: available)
        if !names.isEmpty {
            let title = [adminText(available.providerType), adminText(provider.rawValue)].filter { !$0.isEmpty }
            Section(title.joined(separator: " · ")) {
                ForEach(names, id: \.self) { name in
                    Toggle(name, isOn: Binding(get: {
                        provider.enabled(name, in: document.wrappedValue, available: available)
                    }, set: { enabled in
                        provider.set(name, enabled: enabled, in: &document.wrappedValue, available: available)
                    }))
                    if name != names.first && provider != .savers {
                        Button {
                            provider.promote(name, in: &document.wrappedValue, available: available)
                        } label: { Label(adminText("Move up") + " · " + name, systemImage: "arrow.up") }
                    }
                }
            }
        }
    }
}

private extension AdminJSON {
    var providerType: String { self["Type"].string }
}
