import SwiftUI

/// The editable subset of a server document. Hidden fields are never projected
/// into a new DTO. Every binding changes only the selected leaf in the draft.
struct AdminField: Identifiable {
    enum Kind {
        case flag, text, directory, secret, choice([String]), list, widths
        case number(ClosedRange<Double>, fractional: Bool = false)
    }

    let id: String
    let label: String
    let kind: Kind

    init(_ key: String, _ label: String, _ kind: Kind = .flag) {
        id = key
        self.label = label
        self.kind = kind
    }

    func valid(_ value: AdminJSON) -> Bool {
        guard value != .null else { return true }
        switch kind {
        case .number(let range, let fractional):
            guard case .number = value, let number = Double(value.string), range.contains(number) else { return false }
            return fractional || number.rounded() == number
        case .widths:
            return !value.rows.isEmpty && value.rows.allSatisfy { (1...16384).contains($0.int) }
        default: return true
        }
    }
}

struct AdminFields: View {
    let service: JellyfinAdministration
    @Binding var draft: AdminJSON
    let fields: [AdminField]

    var body: some View {
        ForEach(fields) { field in
            let key = field.id
            let label = adminText(field.label)
            let string = Binding(get: { draft[key].string }, set: { draft[key] = .text($0) })
            switch field.kind {
            case .flag:
                Toggle(label, isOn: Binding(get: { draft[key].bool }, set: { draft[key] = .flag($0) }))
                    #if os(iOS) || os(macOS)
                    .toggleStyle(.switch).tint(.green)
                    #endif
            case .choice(let options):
                Picker(label, selection: string) {
                    if !options.contains(string.wrappedValue) {
                        Text(string.wrappedValue.isEmpty ? adminText("Default") : string.wrappedValue).tag(string.wrappedValue)
                    }
                    ForEach(options, id: \.self) { Text(adminText($0)).tag($0) }
                }
            case .directory:
                VStack(alignment: .leading, spacing: 6) {
                    Text(label).font(.subheadline)
                    TextField(adminText("Server path"), text: string).adminPlainInput()
                }
                NavigationLink {
                    AdminDirectoryBrowser(service: service) { string.wrappedValue = $0 }
                } label: { Label(adminText("Choose server folder"), systemImage: "folder") }
            case .text, .secret:
                VStack(alignment: .leading, spacing: 6) {
                    Text(label).font(.subheadline)
                    if case .secret = field.kind {
                        SecureField(label, text: string).adminPlainInput().privacySensitive()
                    } else { TextField(label, text: string).adminPlainInput() }
                }
            case .number(let range, _):
                let numeric = Binding(get: { draft[key].string }, set: { value in
                    let normalized = value.replacingOccurrences(of: ",", with: ".")
                    if let n = Decimal(string: normalized, locale: Locale(identifier: "en_US_POSIX")),
                       let d = Double(normalized), d.isFinite, !normalized.hasSuffix("."),
                       !normalized.lowercased().contains("e") {
                        draft[key] = .number(n)
                    } else { draft[key] = .text(value) }
                })
                VStack(alignment: .leading) {
                    HStack {
                        Text(label).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        TextField(adminText("Default"), text: numeric)
                            .multilineTextAlignment(.trailing).frame(maxWidth: 150)
                    }
                    if !field.valid(draft[key]) {
                        Text("\(range.lowerBound.formatted()) – \(range.upperBound.formatted())").foregroundStyle(.orange)
                    }
                }
            case .list, .widths:
                VStack(alignment: .leading, spacing: 6) {
                    Text(label).font(.subheadline)
                    TextField(adminText("Comma-separated values"), text: Binding(get: {
                        draft[key].rows.map(\.string).joined(separator: ",")
                    }, set: { raw in
                        draft[key] = .array(raw.components(separatedBy: ",").map { part in
                            if case .widths = field.kind, let n = Int(part.trimmingCharacters(in: .whitespaces)) {
                                return .number(Decimal(n))
                            }
                            return .text(part)
                        })
                    })).adminPlainInput()
                    if !field.valid(draft[key]) { Text(AdminFailure.invalid.message).foregroundStyle(.orange) }
                }
            }
        }
    }
}

extension View {
    func adminPlainInput() -> some View {
        #if os(iOS) || os(tvOS)
        textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        autocorrectionDisabled()
        #endif
    }
}

struct AdminDirectoryBrowser: View {
    let service: JellyfinAdministration
    let choose: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var stack: [String] = []
    @State private var folders: [AdminJSON]?
    @State private var error: AdminFailure?

    var body: some View {
        AdminForm(service: service, title: adminText("Choose server folder")) {
            Section(service.serverLabel) {
                if let path = stack.last {
                    Text(path).font(.caption).foregroundStyle(.secondary)
                    Button(adminText("Use this folder")) { choose(path); dismiss() }.disabled(folders == nil)
                    Button(adminText("Up one level")) { folders = nil; stack.removeLast() }
                }
            }
            if let error { Text(error.message).foregroundStyle(.orange) }
            else if let folders {
                if folders.isEmpty { Text(adminText("No subfolders")) }
                ForEach(folders, id: \.directoryPath) { folder in
                    Button {
                        self.folders = nil
                        stack.append(folder.directoryPath)
                    } label: {
                        Label(folder.name.isEmpty ? folder.directoryPath : folder.name, systemImage: "folder")
                    }
                }
            } else { ProgressView() }
        }
        .task(id: stack) {
            error = nil
            let request: AdminRequest = if let path = stack.last {
                .init(path: "Environment/DirectoryContents", query: ["path": path, "includeDirectories": "true"])
            } else { .init(path: "Environment/Drives") }
            do {
                let response = try await service.read(request)
                if !Task.isCancelled { folders = response.rows.filter { !$0.directoryPath.isEmpty } }
            } catch {
                if !Task.isCancelled { self.error = error as? AdminFailure ?? .connection }
            }
        }
    }
}

private extension AdminJSON {
    var directoryPath: String { self["Path"].string }
}
