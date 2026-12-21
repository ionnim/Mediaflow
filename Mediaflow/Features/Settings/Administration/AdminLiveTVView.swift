import SwiftUI

struct AdminLiveTVView: View {
    let service: JellyfinAdministration
    @State private var tunerTypes: [AdminJSON] = []
    @State private var discovered: [AdminJSON]?
    @State private var searching = false

    var body: some View {
        AdminPage(service, .liveTV, .live) { model in
            Section(adminText("Server tuners")) {
                let tuners = model.original["TunerHosts"].rows
                if tuners.isEmpty { Text(adminText("No tuners configured")) }
                ForEach(tuners, id: \.id) { item in
                    NavigationLink(item.sourceName) {
                        AdminSourceEditor(service: service, source: .tuner, initial: item, existing: true)
                    }
                }
                ForEach(tunerTypes.filter { ["m3u", "hdhomerun"].contains($0.id) }, id: \.id) { type in
                    NavigationLink {
                        AdminSourceEditor(service: service, source: .tuner, initial: .object([
                            "Type": .text(type.id), "TunerCount": .number(0), "FallbackMaxStreamingBitrate": .number(30000000)
                        ]))
                    } label: { Label(type.name, systemImage: "plus") }
                }
                Button(adminText("Discover new tuners")) {
                    searching = true
                    Task {
                        defer { searching = false }
                        do {
                            discovered = try await service.read(.init(path: "LiveTv/Tuners/Discover",
                                                                      query: ["newDevicesOnly": "true"])).rows
                        } catch { model.failure = error as? AdminFailure ?? .connection }
                    }
                }.disabled(searching)
                if searching { ProgressView() }
                if let discovered {
                    if discovered.isEmpty { Text(adminText("No new tuners found")) }
                    ForEach(Array(discovered.enumerated()), id: \.offset) { _, item in
                        NavigationLink(item.sourceName) {
                            AdminSourceEditor(service: service, source: .tuner, initial: item)
                        }
                    }
                }
            }
            .task {
                do { tunerTypes = try await service.read(.init(path: "LiveTv/TunerHosts/Types")).rows }
                catch { if !Task.isCancelled { model.failure = error as? AdminFailure ?? .connection } }
            }
            Section(adminText("Guide providers")) {
                let providers = model.original["ListingProviders"].rows
                if providers.isEmpty { Text(adminText("No guide data sources")) }
                ForEach(providers, id: \.id) { guide in
                    NavigationLink(guide.sourceName) {
                        AdminSourceEditor(service: service, source: .guide, initial: guide, existing: true)
                    }
                    NavigationLink {
                        AdminMappingView(service: service, provider: guide.id)
                    } label: {
                        Label(adminText("Map channels") + " · " + guide.sourceName, systemImage: "arrow.left.arrow.right")
                    }
                    .disabled(model.original["TunerHosts"].rows.isEmpty)
                }
                NavigationLink {
                    AdminSourceEditor(service: service, source: .guide, initial: .object(["Type": .text("xmltv")]))
                } label: { Label("XMLTV", systemImage: "plus") }
                Text(adminText("Use Jellyfin Web for Schedules Direct sign-in and lineup selection."))
                    .font(.footnote).foregroundStyle(.secondary)
                AdminWebLink(service: service, route: "livetv/guide?type=schedulesdirect")
            }
            Section {
                NavigationLink(adminText("Recording settings")) {
                    AdminConfigurationView(service: service, tab: .recordings)
                }
            }
        }
    }
}

private extension AdminJSON {
    var sourceName: String {
        if !self["FriendlyName"].string.isEmpty { return self["FriendlyName"].string }
        let location = self["Path"].string
        let label = location.contains("://") ? URL(string: location)?.host : location.split(separator: "/").last.map(String.init)
        return [self["Type"].string.uppercased(), label ?? "", String(id.prefix(8))].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

private struct AdminSourceEditor: View {
    let source: AdminSource
    let original: AdminJSON?
    @State private var model: AdminPageModel
    @State private var draft: AdminJSON
    @State private var ready: Bool
    @Environment(\.dismiss) private var dismiss

    init(service: JellyfinAdministration, source: AdminSource, initial: AdminJSON, existing: Bool = false) {
        self.source = source
        original = existing ? initial : nil
        _draft = State(initialValue: initial)
        _ready = State(initialValue: existing || source == .tuner)
        _model = State(initialValue: AdminPageModel(service, .liveTV))
    }

    private var fields: [AdminField] {
        var list = [AdminField(source.location, "Server file path or URL", .secret),
                    AdminField("UserAgent", "User agent", .text)]
        if source == .tuner {
            list += [.init("FriendlyName", "Tuner name", .text), .init("TunerCount", "Simultaneous streams", .number(0...10000)),
                     .init("FallbackMaxStreamingBitrate", "Fallback bitrate in bit/s", .number(0...2147483647)),
                     .init("AllowStreamSharing", "Share streams"), .init("AllowHWTranscoding", "Hardware transcoding"),
                     .init("AllowFmp4TranscodingContainer", "Allow fMP4"), .init("IgnoreDts", "Ignore DTS"),
                     .init("ReadAtNativeFramerate", "Read at native frame rate")]
            if draft["Type"].string == "m3u" { list.append(.init("EnableStreamLooping", "Loop stream")) }
            else { list.append(.init("ImportFavoritesOnly", "Import favorites only")) }
        } else {
            list += [.init("PreferredLanguage", "Preferred language", .text),
                     .init("MovieCategories", "Movie categories", .list), .init("KidsCategories", "Kids categories", .list),
                     .init("NewsCategories", "News categories", .list), .init("SportsCategories", "Sports categories", .list)]
        }
        return list
    }

    var body: some View {
        AdminForm(service: model.service, title: original?.sourceName ?? draft["Type"].string.uppercased()) {
            Section(model.service.serverLabel) {
                AdminStatus(model: model)
                if ready && ["xmltv", "m3u", "hdhomerun"].contains(draft["Type"].string) {
                    AdminFields(service: model.service, draft: $draft, fields: fields)
                    Button(adminText("Save")) {
                        model.perform(.source(source, original: original, draft: draft)) { dismiss() }
                    }.disabled(model.blocked || draft == original || draft[source.location].string.isEmpty ||
                               !fields.allSatisfy { $0.valid(draft[$0.id]) })
                } else if ready {
                    AdminWebLink(service: model.service, route: "livetv")
                } else if model.failure == nil { ProgressView() }
            }
            if let original {
                Section {
                    Button(adminText("Remove source"), role: .destructive) {
                        model.confirm(adminText("Remove source"), object: original.sourceName + " · " + original.id,
                            effect: adminText("This source will no longer supply channels or guide data. Recordings may be affected.")) {
                            model.perform(.source(source, original: original, draft: nil)) { dismiss() }
                        }
                    }.disabled(model.blocked)
                }
            }
        }
        .adminConfirmation(model)
        .task {
            guard !ready else { return }
            do {
                let defaults = try await model.service.read(.init(path: "LiveTv/ListingProviders/Default"))
                guard !defaults.fields.isEmpty else { throw AdminFailure.invalid }
                draft = defaults
                draft["Type"] = .text("xmltv")
                ready = true
            } catch { model.failure = error as? AdminFailure ?? .connection }
        }
    }
}

private struct AdminMappingView: View {
    let service: JellyfinAdministration
    let provider: String
    @State private var channel = ""
    @State private var target = ""

    var body: some View {
        AdminPage(service, .mapping(provider), .live, title: adminText("Map channels")) { model in
            let tuners = model.original["TunerChannels"].rows
            let guides = model.original["ProviderChannels"].rows
            if tuners.isEmpty || guides.isEmpty {
                Text(adminText("No channels available. Check the tuner and guide, then refresh."))
            } else {
                Section {
                    Picker(adminText("Tuner channel"), selection: $channel) {
                        Text(adminText("Choose a channel")).tag("")
                        ForEach(tuners, id: \.id) { Text($0.name).tag($0.id) }
                    }.onChange(of: channel) { target = "" }
                    if let selected = tuners.first(where: { $0.id == channel }) {
                        LabeledContent(adminText("Current match"), value: selected["ProviderChannelName"].string)
                        Picker(adminText("Guide channel"), selection: $target) {
                            Text(adminText("Choose a channel")).tag("")
                            ForEach(guides, id: \.id) { Text($0.name).tag($0.id) }
                        }
                        Button(adminText("Save")) {
                            model.perform(.mapping(provider: provider, original: model.original, channel: channel, target: target))
                        }.disabled(target.isEmpty || target == selected["ProviderChannelId"].string || model.blocked)
                        if model.original["Mappings"].rows.contains(where: { $0.name == channel }) {
                            Button(adminText("Reset mapping"), role: .destructive) {
                                model.confirm(adminText("Reset mapping"), object: selected.name,
                                              effect: adminText("Jellyfin will match this channel automatically.")) {
                                    model.perform(.mapping(provider: provider, original: model.original, channel: channel, target: channel))
                                }
                            }.disabled(model.blocked)
                        }
                    }
                }
            }
        }
    }
}
