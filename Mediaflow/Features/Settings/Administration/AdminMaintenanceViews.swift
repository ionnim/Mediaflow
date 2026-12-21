import SwiftUI

func adminDate(_ value: AdminJSON) -> String {
    let source = value.string
    if let date = try? Date(source, strategy: .iso8601.time(includingFractionalSeconds: true)) {
        return date.formatted(date: .abbreviated, time: .standard)
    }
    if let date = try? Date(source, strategy: .iso8601) {
        return date.formatted(date: .abbreviated, time: .standard)
    }
    return source
}

struct AdminBackupsView: View {
    let service: JellyfinAdministration
    @State private var metadata = false
    @State private var subtitles = false
    @State private var trickplay = false

    var body: some View {
        AdminPage(service, .backups, .backups) { model in
            Section(adminText("Backup contents")) {
                Label(adminText("Jellyfin database and server settings"), systemImage: "checkmark.lock")
                Toggle(adminText("Metadata"), isOn: $metadata)
                Toggle(adminText("Subtitles"), isOn: $subtitles)
                Toggle(adminText("Trickplay previews"), isOn: $trickplay)
                Text(adminText("Media files and the Mediaflow plugin database are excluded. Back up the plugin separately. Avoid running a scan during backup."))
                    .font(.footnote).foregroundStyle(.secondary)
                Button {
                    model.perform(.backup(metadata: metadata, subtitles: subtitles, trickplay: trickplay),
                                  message: adminText("Archive created on the server."))
                } label: {
                    Label(adminText("Create backup"), systemImage: "externaldrive.badge.plus")
                }
                .accessibilityIdentifier("admin.backup.create")
                .disabled(model.blocked)
            }
            Section(adminText("Archives on server")) {
                if model.original.rows.isEmpty { Text(adminText("No backups yet")) }
                ForEach(model.original.rows.sorted { $0["DateCreated"].string > $1["DateCreated"].string },
                        id: \.archivePath) { archive in
                    NavigationLink {
                        AdminArchiveView(service: service, archive: archive)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(adminDate(archive["DateCreated"])).font(.headline)
                            Text(archive.archivePath).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Text(adminText("The Backup API does not offer archive download or deletion."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

private extension AdminJSON {
    var archivePath: String { self["Path"].string }
}

private struct AdminArchiveView: View {
    let service: JellyfinAdministration
    let archive: AdminJSON
    @State private var checked = false
    @State private var checking = false
    @State private var prompt = false
    @State private var failure: AdminFailure?

    var body: some View {
        AdminForm(service: service, title: adminText("Backup contents")) {
            Section(service.serverLabel) {
                Text(archive.archivePath)
                LabeledContent("Jellyfin", value: archive["ServerVersion"].string)
                LabeledContent(adminText("Created"), value: adminDate(archive["DateCreated"]))
                ForEach(["Database", "Metadata", "Subtitles", "Trickplay"], id: \.self) { key in
                    Label(adminText(key), systemImage: archive["Options"][key].bool ? "checkmark.circle" : "minus.circle")
                }
            }
            Section {
                if let failure { Text(failure.message).foregroundStyle(.orange) }
                if checking || service.writing { ProgressView() }
                Button(adminText("Verify archive manifest")) {
                    checking = true
                    checked = false
                    failure = nil
                    Task {
                        defer { checking = false }
                        do {
                            let file = try await service.manifest(for: archive)
                            guard service.supportsRestore(file) else { throw AdminFailure.archive }
                            checked = true
                        } catch { failure = error as? AdminFailure ?? .archive }
                    }
                }.disabled(checking || service.writing)
                if checked {
                    Text(adminText("Jellyfin read the manifest. This does not verify every file in the archive."))
                    Button(adminText("Restore and restart"), role: .destructive) { prompt = true }
                        .disabled(service.pending != nil || checking || service.writing)
                }
            }
        }
        .alert(adminText("Restore and restart"), isPresented: $prompt) {
            Button(adminText("Restore and restart"), role: .destructive) {
                checked = false
                Task {
                    do { _ = try await service.apply(.restore(archive)) }
                    catch { failure = error as? AdminFailure ?? .connection }
                }
            }
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text(verbatim: "\(service.serverLabel)\n\(archive.archivePath)\n\n" +
                adminText("Jellyfin will restart and overwrite its database and settings. Changes made after this backup may be lost. Reconnect after restart."))
        }
    }
}

struct AdminKeysView: View {
    let service: JellyfinAdministration
    @State private var name = ""
    @State private var showing: Int?
    @Environment(\.scenePhase) private var scene

    var body: some View {
        AdminPage(service, .keys, .keys) { model in
            Section(adminText("Create API key")) {
                TextField(adminText("Application name"), text: $name)
                Button(adminText("Create API key")) {
                    showing = nil
                    model.perform(.createKey(name.trimmingCharacters(in: .whitespacesAndNewlines))) { name = "" }
                }
                .disabled(model.blocked || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Text(adminText("Keys grant extensive server access. Reveal them only in private."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if model.original.rows.isEmpty { Text(adminText("No API keys")) }
            ForEach(Array(model.original.rows.enumerated()), id: \.offset) { index, key in
                Section(key["AppName"].string) {
                    let token = key["AccessToken"].string
                    Text(adminDate(key["DateCreated"])).font(.caption).foregroundStyle(.secondary)
                    if showing == index {
                        Text(verbatim: token).font(.body.monospaced()).privacySensitive()
                            #if !os(tvOS)
                            .textSelection(.enabled)
                            #endif
                            .task {
                                try? await Task.sleep(for: .seconds(30))
                                if !Task.isCancelled { showing = nil }
                            }
                        Button(adminText("Hide key")) { showing = nil }
                    } else {
                        Button {
                            Task {
                                do {
                                    try await service.verify()
                                    if model.original.rows.indices.contains(index), model.original.rows[index] == key,
                                       service.active, scene == .active { showing = index }
                                } catch { model.failure = error as? AdminFailure ?? .connection }
                            }
                        } label: {
                            Label(adminText("Show key") + "  ••••••••", systemImage: "eye")
                        }.disabled(token.isEmpty)
                    }
                    Button(adminText("Revoke key"), role: .destructive) {
                        showing = nil
                        model.confirm(adminText("Revoke key"), object: key["AppName"].string,
                                      effect: adminText("Clients using this key will lose access immediately.")) {
                            model.perform(.revokeKey(key), message: adminText("Key revoked."))
                        }
                    }.disabled(token.isEmpty || model.blocked)
                }
            }
            .onChange(of: model.original) { showing = nil }
        }
        .privacySensitive()
        .onChange(of: scene) { showing = nil }
        .onDisappear { showing = nil }
    }
}

struct AdminLogsView: View {
    let service: JellyfinAdministration
    var body: some View {
        AdminPage(service, .logs, .logs) { model in
            Section(adminText("Jellyfin server logs")) {
                if model.original.rows.isEmpty { Text(adminText("No server logs")) }
                ForEach(model.original.rows, id: \.name) { log in
                    NavigationLink {
                        AdminLogView(service: service, name: log.name)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(log.name)
                            let bytes = Int64(log["Size"].int)
                            Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                                 + " · " + adminDate(log["DateModified"]))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }
}

#if os(tvOS)
/// Keep only a page of text and byte offsets. Finish a page at a line break
/// when possible, so a field and its value reach the redactor together.
nonisolated struct AdminLogPage: Sendable {
    let text: String
    let next: UInt64?

    @concurrent static func read(_ file: URL, from offset: UInt64) async throws -> Self {
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        try reader.seek(toOffset: offset)
        let limit = 192 * 1024
        let bytes = try reader.read(upToCount: limit + 1) ?? Data()
        var count = min(limit, bytes.count)
        if bytes.count > limit {
            if let newline = bytes.prefix(limit).lastIndex(of: 10) {
                count = newline + 1
            } else {
                while count > 0 && bytes[count] & 0xC0 == 0x80 { count -= 1 }
                if count == 0 { count = limit }
            }
        }
        let text = LogRedaction.redact(String(decoding: bytes.prefix(count), as: UTF8.self))
        return Self(text: text, next: count < bytes.count ? offset + UInt64(count) : nil)
    }
}
#endif

private struct AdminLogView: View {
    let service: JellyfinAdministration
    let name: String
    @State private var preview: String?
    @State private var truncated = false
    @State private var export: URL?
    @State private var preparing = false
    @State private var failure: AdminFailure?
    @State private var download: Task<Void, Never>?
    #if os(tvOS)
    @State private var offsets: [UInt64] = [0]
    @State private var next: UInt64?
    #endif

    var body: some View {
        AdminForm(service: service, title: name) {
            Section {
                if let failure { Text(failure.message).foregroundStyle(.orange) }
                if truncated { Text(adminText("Preview limited to the first 192 KiB.")) }
                #if !os(tvOS)
                Text(adminText("The original log may contain personal data and credentials. Review it before sharing."))
                    .font(.footnote).foregroundStyle(.secondary)
                #endif
                if let export {
                    #if os(tvOS)
                    Text(adminText("Page") + " " + String(offsets.count))
                    if offsets.count > 1 {
                        Button(adminText("Previous page")) { offsets.removeLast() }
                    }
                    if let next {
                        Button(adminText("Next page")) { self.next = nil; offsets.append(next) }
                    }
                    Text(adminText("The downloaded file is removed when you leave this log."))
                        .font(.footnote).foregroundStyle(.secondary)
                        .task(id: offsets.count) {
                            do {
                                let page = try await AdminLogPage.read(export, from: offsets.last ?? 0)
                                guard !Task.isCancelled, service.active, export == self.export else { return }
                                truncated = false
                                next = page.next
                                preview = page.text
                                failure = nil
                            } catch { if !Task.isCancelled { failure = .connection } }
                        }
                    #else
                    ShareLink(item: export) { Label(adminText("Export original"), systemImage: "square.and.arrow.up") }
                    #endif
                } else if preparing {
                    ProgressView()
                } else {
                    Button(adminText("Download full log")) {
                        preparing = true
                        download = Task {
                            defer { preparing = false }
                            do {
                                let file = try await service.export(log: name)
                                if Task.isCancelled || !service.active { service.removeExport(file) }
                                else { export = file }
                            } catch { failure = error as? AdminFailure ?? .connection }
                        }
                    }
                }
            }
            if let preview {
                #if os(tvOS)
                ForEach(Array(preview.split(separator: "\n").enumerated()), id: \.offset) { _, line in
                    Text(verbatim: String(line)).font(.caption.monospaced()).focusable()
                }
                #else
                Text(verbatim: preview).font(.caption.monospaced()).textSelection(.enabled)
                #endif
            } else if failure == nil { ProgressView() }
        }
        .privacySensitive()
        .task {
            do {
                let (text, limited) = try await service.preview(log: name)
                guard service.active, !Task.isCancelled else { return }
                #if os(tvOS)
                guard export == nil else { return }
                #endif
                preview = LogRedaction.redact(text)
                truncated = limited
            } catch { failure = error as? AdminFailure ?? .connection }
        }
        .onDisappear { clear() }
        .onChange(of: service.revoked) { clear() }
    }

    private func clear() {
        download?.cancel()
        if let export { service.removeExport(export) }
        #if os(tvOS)
        next = nil
        offsets = [0]
        #endif
        export = nil
        preview = nil
    }
}
