#if !os(tvOS)
import SwiftUI

struct AdminOptimizerView: View {
    let service: JellyfinAdministration
    @Environment(\.scenePhase) private var scene

    var body: some View {
        AdminPage(service, .optimizer, .optimizer, route: "plugins") { model in
            let status = model.original
            let running = status["running"].bool
            let busy = status["busy"].bool
            let selected = status.optimizerSelection.count
            Section {
                Label(adminText("Analysis only"), systemImage: "lock.shield")
                Text(adminText("The scan reads files in selected libraries. Your media stays unchanged."))
                    .font(.footnote).foregroundStyle(.secondary)
                NavigationLink {
                    OptimizerLibraries(service: service)
                } label: {
                    LabeledContent(adminText("Libraries"), value: "\(selected) / \(status["libraries"].rows.count)")
                }
                .disabled(busy || model.blocked)
                if !status["probeAvailable"].bool {
                    Label(adminText("ffprobe is unavailable. Some checks are limited."), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                if selected == 0 {
                    Text(adminText("Select libraries before the first scan.")).foregroundStyle(.secondary)
                }
                if !status["error"].string.isEmpty {
                    Label(status["error"].string, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                if status.optimizerExtended {
                    let folders = status.optimizerFolders
                    LabeledContent(adminText("Folders"), value: folders.isEmpty ? adminText("All folders") : folders.count.formatted())
                    LabeledContent(adminText("Starting title"), value: status["startAt"].string)
                    LabeledContent(adminText("Title limit"), value: status["limit"].int == 0 ? adminText("Unlimited") : status["limit"].string)
                }
                OptimizerProgress(status: status)
                if status.optimizerCanResume {
                    Text(adminText("Continue during playback at reduced load until this scan ends. Future scans will still pause."))
                        .font(.footnote).foregroundStyle(.secondary)
                    Button(adminText("Resume now"), systemImage: "play.circle") {
                        model.perform(.optimizerResume(status), message: adminText("Task status updated."))
                    }
                    .accessibilityIdentifier("admin.optimizer.resume")
                    .disabled(model.blocked)
                }
                let title = adminText(running ? "Stop scan" : "Start scan")
                Button(title) {
                    let effect = running ? adminText("Jellyfin will request cancellation of the current run.")
                        : adminText("The scan reads files in selected libraries. Your media stays unchanged.")
                    model.confirm(title, object: AdminSection.optimizer.rawValue, effect: effect) {
                        model.perform(.optimizerScan(status, start: !running), message: adminText("Task status updated."))
                    }
                }
                .accessibilityIdentifier("admin.optimizer.scan")
                .disabled(model.blocked || status["phase"].string == "stopping" || (!running && (busy || selected == 0)))
            }
            .task(id: busy && scene == .active) {
                guard busy, scene == .active else { return }
                while model.service.active && !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    await model.reload(poll: true)
                }
            }
            Section {
                NavigationLink(adminText("File inventory")) {
                    OptimizerFindings(service: service, dismissed: false, inventory: true)
                }
                NavigationLink(adminText("Recommendations")) {
                    OptimizerFindings(service: service, dismissed: false)
                }
                NavigationLink(adminText("Hidden recommendations")) {
                    OptimizerFindings(service: service, dismissed: true)
                }
                NavigationLink(adminText("Scan history")) { OptimizerHistory(service: service) }
            } footer: {
                Text(verbatim: "Mediaflow Optimizer \(status["version"].string)")
            }
        }
    }
}

private struct OptimizerLibraries: View {
    let service: JellyfinAdministration
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AdminPage(service, .optimizer, .optimizer, title: adminText("Libraries"), route: "plugins") { model in
            Section {
                let libraries = model.draft["libraries"].rows
                if libraries.isEmpty { Text(adminText("No libraries")) }
                ForEach(libraries, id: \.optimizerID) { library in
                    Toggle(library["name"].string, isOn: Binding(
                        get: { library["enabled"].bool },
                        set: { enabled in
                            var rows = model.draft["libraries"].rows
                            guard let i = rows.firstIndex(where: { $0.optimizerID == library.optimizerID }) else { return }
                            rows[i]["enabled"] = .flag(enabled)
                            model.draft["libraries"] = .array(rows)
                        }
                    ))
                    if model.draft.optimizerExtended && library["enabled"].bool {
                        let count = model.draft.optimizerFolders.filter { $0.library == library.optimizerID }.count
                        NavigationLink {
                            OptimizerFolderSelection(model: model, library: library)
                        } label: {
                            LabeledContent(adminText("Folders"), value: count == 0 ? adminText("Entire library") : count.formatted())
                        }
                    }
                }
            }
            .disabled(model.blocked || model.original["busy"].bool)
            if model.draft.optimizerExtended { OptimizerRange(model: model).id(model.original["revision"].string) }
            Section {
                let languages = model.original["keepLanguages"].rows.map(\.string)
                if !languages.isEmpty {
                    LabeledContent(adminText("Preferred languages"), value: languages.joined(separator: ", "))
                }
                Button(adminText("Save")) {
                    let draft = model.draft
                    model.perform(.optimizerLibraries(model.original, ids: Set(draft.optimizerSelection), draft: draft)) { dismiss() }
                }
                .disabled(!model.dirty || model.blocked || model.original["busy"].bool
                          || (model.draft.optimizerExtended && !model.draft.optimizerRangeValid))
            } footer: {
                Text(adminText("The selection applies to this server. Saving it does not start a scan."))
            }
        }
    }
}

private struct OptimizerHistory: View {
    let service: JellyfinAdministration

    var body: some View {
        AdminPage(service, .optimizerHistory, .optimizer, title: adminText("Scan history"), route: "plugins") { model in
            let runs = model.original["rows"].rows
            if runs.isEmpty { Text(adminText("No previous result")) }
            ForEach(runs, id: \.optimizerRunID) { run in
                Section(adminDate(run["updatedUtc"])) {
                    if run["processedTitles"] != .null {
                        LabeledContent(adminText("Titles checked"), value: run["processedTitles"].int.formatted())
                    }
                    LabeledContent(adminText("Files checked"), value: run["scanned"].int.formatted())
                    LabeledContent(adminText("Reused results"), value: run["reused"].int.formatted())
                    LabeledContent(adminText("Skipped"), value: run["skipped"].int.formatted())
                    LabeledContent(adminText("Total findings"), value: run["issueCount"].int.formatted())
                }
            }
        }
    }
}

private struct OptimizerFindings: View {
    let service: JellyfinAdministration
    let dismissed: Bool
    var inventory = false
    @State private var offset = 0

    var body: some View {
        let title = adminText(inventory ? "File inventory" : dismissed ? "Hidden recommendations" : "Recommendations")
        let page = AdminResource.optimizerFindings(offset: offset, dismissed: dismissed, inventory: inventory)
        AdminPage(service, page, .optimizer, title: title, route: "plugins") { model in
            let rows = model.original["rows"].rows
            let total = model.original["total"].int
            Section {
                if rows.isEmpty { Text(adminText("No results on this page.")).foregroundStyle(.secondary) }
                ForEach(rows, id: \.optimizerID) { row in
                    NavigationLink {
                        OptimizerDetail(service: service, id: row.optimizerID, inventory: inventory)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: row["title"].string).font(.headline)
                            Text(verbatim: row["message"].string)
                            Text(verbatim: row["library"].string + " · " + row["fileName"].string)
                                .font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                        }.padding(.vertical, 4)
                    }
                }
            } header: {
                if !rows.isEmpty { Text("\(offset + 1)–\(offset + rows.count) / \(total)") }
            }
            Section {
                if offset > 0 {
                    Button(adminText("Previous page")) { offset = max(0, offset - AdminResource.optimizerPageSize) }
                }
                // The server can omit newly inaccessible items from a page.
                if offset + AdminResource.optimizerPageSize < total {
                    Button(adminText("Next page")) { offset += AdminResource.optimizerPageSize }
                }
            }.disabled(model.busy)
        }
        .id(offset)
    }
}

private struct OptimizerDetail: View {
    let service: JellyfinAdministration
    let id: String
    let inventory: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AdminPage(service, .optimizerFinding(id: id, inventory: inventory), .optimizer,
                  title: adminText(inventory ? "File details" : "Recommendation"), route: "plugins") { model in
            let row = model.original
            Section {
                Text(verbatim: row["title"].string).font(.headline)
                Text(verbatim: row["message"].string)
                if !row["detail"].string.isEmpty {
                    Text(verbatim: row["detail"].string).foregroundStyle(.secondary)
                }
                if !inventory, let confidence = ["high": "High confidence", "medium": "Medium confidence",
                                                "low": "Low confidence"][row["confidence"].string] {
                    Text(adminText(confidence)).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section {
                LabeledContent(adminText("Library"), value: row["library"].string)
                LabeledContent(adminText("File"), value: row["fileName"].string)
                if let bytes = Int64(row["sizeBytes"].string), bytes >= 0 {
                    LabeledContent(adminText("File size"), value: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                }
                videoFormat(row)
            }
            if !inventory {
                Section {
                    let hidden = row["dismissed"].bool
                    Button(adminText(hidden ? "Show recommendation" : "Hide recommendation")) {
                        model.perform(.optimizerFinding(id: id, dismiss: !hidden)) { dismiss() }
                    }
                    .disabled(model.blocked)
                } footer: {
                    Text(adminText("Hidden recommendations can be restored. Your media stays unchanged."))
                }
            }
        }
    }

    @ViewBuilder private func videoFormat(_ row: AdminJSON) -> some View {
        let parts = [row["container"].string, row["videoCodec"].string,
                     row["width"].int > 0 && row["height"].int > 0 ? "\(row["width"].int) × \(row["height"].int)" : ""]
        let video = parts.filter { !$0.isEmpty }.joined(separator: " · ")
        if !video.isEmpty { LabeledContent(adminText("Video"), value: video) }
    }
}

private struct OptimizerProgress: View {
    let status: AdminJSON

    private var phase: String {
        switch status["phase"].string {
        case "preparing": adminText("Preparing scan")
        case "counting": adminText("Counting titles")
        case "paused": adminText("Paused during playback")
        case "stopping": adminText("Stopping scan")
        case "completed": adminText("Scan completed")
        case "cancelled": adminText("Scan cancelled")
        case "failed": adminText("Scan failed")
        default: status["paused"].bool ? adminText("Paused during playback") : adminText("Scanning")
        }
    }

    var body: some View {
        let running = status["running"].bool
        if status["busy"].bool && !running {
            Label(adminText("Another administrator is scanning."), systemImage: "hourglass")
        } else if running {
            let processed = max(0, status["processedTitles"].int)
            let total = status["totalTitles"].int
            if status["reducedLoad"].bool {
                Label(adminText("Reduced load until this scan ends"), systemImage: "leaf")
            }
            if total > 0 {
                let fraction = Double(min(processed, total)) / Double(total)
                ProgressView(value: fraction) {
                    LabeledContent(phase, value: fraction.formatted(.percent.precision(.fractionLength(0)))).monospacedDigit()
                }
                LabeledContent(adminText("Titles checked"), value: "\(processed) / \(total)").monospacedDigit()
            } else if status["paused"].bool {
                Label(phase, systemImage: "pause.circle")
            } else {
                ProgressView(phase)
            }
            if !status["currentLibrary"].string.isEmpty {
                LabeledContent(adminText("Library"), value: status["currentLibrary"].string)
            }
            if !status["currentTitle"].string.isEmpty {
                Text(verbatim: status["currentTitle"].string).lineLimit(3).foregroundStyle(.secondary)
            }
            if status["startedUtc"] != .null {
                LabeledContent(adminText("Started"), value: adminDate(status["startedUtc"]))
            }
            if total == 0 && status["processedTitles"] != .null {
                LabeledContent(adminText("Titles checked"), value: processed.formatted())
            }
            counts
        } else {
            if ["completed", "cancelled", "failed"].contains(status["phase"].string) {
                Text(phase).font(.headline)
            }
            if status["updatedUtc"] != .null {
                LabeledContent(adminText("Last scan"), value: adminDate(status["updatedUtc"]))
                if status["processedTitles"] != .null {
                    LabeledContent(adminText("Titles checked"), value: status["processedTitles"].int.formatted())
                }
                counts
            }
        }
    }

    @ViewBuilder private var counts: some View {
        LabeledContent(adminText("Files checked"), value: status["scanned"].int.formatted())
        if !status["running"].bool || status.optimizerExtended {
            LabeledContent(adminText("Total findings"), value: status["issueCount"].int.formatted())
        }
        if status["reused"].int > 0 {
            LabeledContent(adminText("Reused results"), value: status["reused"].int.formatted())
        }
        if status["skipped"].int > 0 {
            LabeledContent(adminText("Skipped"), value: status["skipped"].int.formatted())
        }
    }
}

private struct OptimizerRange: View {
    let model: AdminPageModel
    @State private var editingRange = false

    private enum Mode { case all, firstTen, range }

    private var mode: Mode {
        guard !editingRange, model.draft["startAt"] == .number(1) else { return .range }
        switch model.draft["limit"] {
        case .number(0): return .all
        case .number(10): return .firstTen
        default: return .range
        }
    }

    var body: some View {
        Section {
            Picker(adminText("Title range"), selection: Binding(get: { mode }, set: { choice in
                editingRange = choice == .range
                if choice != .range {
                    model.draft["startAt"] = .number(1)
                    model.draft["limit"] = .number(choice == .firstTen ? 10 : 0)
                }
            })) {
                Text(adminText("All titles")).tag(Mode.all)
                Text(adminText("First 10")).tag(Mode.firstTen)
                Text(adminText("Range")).tag(Mode.range)
            }
            .pickerStyle(.segmented)
            if mode == .range {
                field("startAt", "Starting title")
                field("limit", "Title limit")
            }
            if !model.draft.optimizerRangeValid {
                Text(adminText("Start from 1 to 10,000,000 and set a limit from 0 to 100,000."))
                    .font(.footnote).foregroundStyle(.orange)
            }
        } header: {
            Text(adminText("Title range"))
        } footer: {
            if mode == .range {
                Text(adminText("Start at 1 for the first title. Set 0 for no limit."))
            }
            Text(adminText("Titles follow the Jellyfin index. Episodes count separately. Versions and trailers add files."))
        }
        .disabled(model.blocked || model.original["busy"].bool)
    }

    private func field(_ key: String, _ label: String) -> some View {
        LabeledContent(adminText(label)) {
            TextField(adminText(label), text: Binding(get: { model.draft[key].string }, set: { input in
                if let number = Int(input), input.allSatisfy({ $0.isASCII && $0.isNumber }) {
                    model.draft[key] = .number(Decimal(number))
                } else { model.draft[key] = .text(input) }
            }))
            #if os(iOS)
            .keyboardType(.numberPad)
            #endif
            .multilineTextAlignment(.trailing).monospacedDigit().frame(maxWidth: 130)
            .accessibilityIdentifier("admin.optimizer." + key)
        }
    }
}

private struct OptimizerFolderSelection: View {
    let model: AdminPageModel
    let library: AdminJSON

    var body: some View {
        let roots = library["roots"].rows
        let folders = model.draft.optimizerFolders.filter { $0.library == library.optimizerID }
        AdminForm(service: model.service, title: library["name"].string) {
            Section {
                if folders.isEmpty {
                    Label(adminText("Entire library"), systemImage: "books.vertical")
                }
                ForEach(folders, id: \.self) { folder in
                    let root = roots.first { $0.optimizerID == folder.root }?["name"].string ?? adminText("Unavailable folder")
                    FolderToggle(model: model, folder: folder,
                                 title: folder.relative.isEmpty ? root : root + " / " + folder.relative)
                }
            } header: {
                Text(adminText("Selected folders"))
            } footer: {
                Text(adminText("Without a folder selection the whole library is scanned. Selecting a parent includes its subfolders. Save changes on the previous screen."))
            }
            Section(adminText("Library roots")) {
                ForEach(roots, id: \.optimizerID) { root in
                    let folder = OptimizerFolder(library: library.optimizerID, root: root.optimizerID)
                    NavigationLink(root["name"].string) {
                        OptimizerFolderBrowser(model: model, parent: folder, title: root["name"].string)
                    }
                }
            }
        }
    }
}

private struct FolderToggle: View {
    let model: AdminPageModel
    let folder: OptimizerFolder
    let title: String

    var body: some View {
        let selected = model.draft.optimizerFolders
        let included = selected.contains { $0.contains(folder) }
        let toggled = folder.toggled(in: selected)
        Button {
            guard let next = folder.toggled(in: model.draft.optimizerFolders) else { return }
            model.draft["folders"] = .array(next.map(\.json))
        } label: {
            Label(title, systemImage: included ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(.primary)
        }
        .accessibilityValue(adminText(included ? "Included" : "Not included"))
        .disabled(model.blocked || toggled == nil)
    }
}

private struct OptimizerFolderBrowser: View {
    let model: AdminPageModel
    let parent: OptimizerFolder
    let title: String
    @State private var offset = 0

    var body: some View {
        AdminPage(model.service, .optimizerFolders(parent: parent, offset: offset), .optimizer,
                  title: title, route: "plugins") { page in
            Section {
                FolderToggle(model: model, folder: parent, title: adminText("Include this folder"))
                if model.draft.optimizerFolders.count == OptimizerFolder.maxCount {
                    Text(adminText("Up to 64 folders can be selected across libraries.")).foregroundStyle(.secondary)
                }
                if !parent.relative.isEmpty {
                    Text(verbatim: parent.relative).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section(adminText("Folders")) {
                let rows = page.original["rows"].rows
                if rows.isEmpty { Text(adminText("No subfolders")).foregroundStyle(.secondary) }
                ForEach(rows, id: \.optimizerRelative) { row in
                    if let child = parent.child(named: row["name"].string) {
                        NavigationLink {
                            OptimizerFolderBrowser(model: model, parent: child, title: row["name"].string)
                        } label: {
                            Label(row["name"].string, systemImage: model.draft.optimizerFolders.contains { $0.contains(child) }
                                  ? "checkmark.circle.fill" : "folder")
                        }
                    }
                }
            }
            Section {
                if offset > 0 {
                    Button(adminText("Previous page")) { offset = max(0, offset - AdminResource.optimizerPageSize) }
                }
                if page.original["hasMore"].bool && offset < 10_000_000 {
                    Button(adminText("Next page")) { offset += AdminResource.optimizerPageSize }
                }
            }
        }
        .id(offset)
    }
}
#endif
