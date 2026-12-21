import SwiftUI

@MainActor
struct CollectionPickerTarget: Identifiable {
    let item: JellyfinItem
    let knownMemberships: Set<String>
    let service: JellyfinCollectionService
    private let session: ServerSession
    private let serverID: String
    var id: String { item.originKey }

    init?(item: JellyfinItem, collections: [JellyfinItem], session: ServerSession,
          appState: AppState, registry: ServerSessionRegistry) {
        guard item.type == .movie || item.type == .series, let serverID = session.server?.id,
              let current = session.managementGuard(for: item, appState: appState, registry: registry) else { return nil }
        self.item = item
        self.session = session
        self.serverID = serverID
        knownMemberships = Set(collections.map { JellyfinUserDataMessage.normalized($0.id) })
        service = JellyfinCollectionService(client: session.client, userID: session.userID, sessionIsCurrent: current)
    }

    func didSave(_ collection: JellyfinItem) -> JellyfinItem {
        session.itemService.invalidateCollectionIndex()
        FilterCache.shared.evict(serverID: serverID)
        NotificationCenter.default.post(name: .itemMetadataDidChange, object: serverID)
        return collection.stamped(serverID: serverID)
    }
}

struct CollectionPickerSheet: View {
    let target: CollectionPickerTarget
    let onAdded: (JellyfinItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var choices: [JellyfinItem] = []
    @State private var name = ""
    @State private var loading = true
    @State private var saving = false
    @State private var loadFailed = false
    @State private var saveFailed = false

    private var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var matches: [JellyfinItem] {
        title.isEmpty ? choices : choices.filter { $0.name.localizedCaseInsensitiveContains(title) }
    }

    var body: some View {
        VStack(spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("detail.collection.add").font(.title3.bold())
                    Text(verbatim: target.item.name).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if saving {
                    ProgressView()
                } else {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark").frame(minWidth: 24, minHeight: 28)
                    }
                    .buttonStyle(.glass)
                    .accessibilityLabel(Text("common.close"))
                }
            }
            if loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if loadFailed {
                Text("detail.collection.loadFailed").foregroundStyle(.secondary)
                Button("common.retry") { Task { await load() } }.buttonStyle(.glass)
                Spacer()
            } else {
                picker.disabled(saving)
            }
        }
        .padding(sizeClass == .compact ? 20 : 32)
        #if os(tvOS)
        .frame(width: 940, height: 800)
        .background(.regularMaterial, in: .rect(cornerRadius: 36))
        #elseif os(macOS)
        .frame(width: 540, height: 520)
        .presentationBackground(Material.detailSheet)
        #else
        .presentationDetents([.medium, .large])
        .presentationBackground(Material.detailSheet)
        #endif
        .interactiveDismissDisabled(saving)
        .task { await load() }
    }

    private var picker: some View {
        VStack(spacing: 14) {
            TextField("detail.collection.searchOrCreate", text: $name)
                #if !os(tvOS)
                .textFieldStyle(.roundedBorder)
                #endif
                .accessibilityIdentifier("collection.name")
            if saveFailed {
                Text("detail.collection.saveFailed").font(.callout).foregroundStyle(Color.Theme.destructive)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if !title.isEmpty && !matches.contains(where: { $0.name.localizedCaseInsensitiveCompare(title) == .orderedSame }) {
                        Button { save(nil) } label: {
                            Label("detail.collection.create", systemImage: "plus.circle")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.glass)
                        .accessibilityIdentifier("collection.create")
                    } else if choices.isEmpty {
                        Text("detail.collection.empty").foregroundStyle(.secondary)
                    }
                    ForEach(matches) { choice in
                        let selected = target.knownMemberships.contains(JellyfinUserDataMessage.normalized(choice.id))
                        Button { save(choice) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "rectangle.stack.fill")
                                Text(verbatim: choice.name).lineLimit(2).multilineTextAlignment(.leading)
                                Spacer()
                                Image(systemName: selected ? "checkmark" : "plus")
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 8)
                        }
                        .buttonStyle(.glass)
                        .disabled(selected)
                    }
                }
                .padding(.vertical, 6)
            }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            choices = try await target.service.collections()
            loadFailed = false
        } catch is CancellationError {
            if !Task.isCancelled { dismiss() }
        } catch {
            loadFailed = true
        }
    }

    private func save(_ choice: JellyfinItem?) {
        guard !saving else { return }
        saving = true
        saveFailed = false
        let newName = title
        Task {
            defer { saving = false }
            do {
                let added: JellyfinItem
                if let choice {
                    try await target.service.add(itemID: target.item.id, to: choice)
                    added = choice
                } else {
                    added = try await target.service.create(name: newName, including: target.item.id)
                }
                onAdded(target.didSave(added))
                dismiss()
            } catch is CancellationError {
                dismiss()
            } catch {
                saveFailed = true
            }
        }
    }
}
