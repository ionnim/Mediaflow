#if os(iOS) || os(tvOS)
import MediaflowAI
import SwiftUI

struct AssistantModelSettingsView: View {
    @State private var models = AssistantModelStore.shared

    var body: some View {
        @Bindable var models = models
        #if os(tvOS)
        TVSettingsPage(title: Text("settings.assistant.title")) {
            TVSettingsGroup("settings.tv.assistant.selection") {
                if let selected = models.selected, models.isSelected(selected) {
                    LabeledContent("settings.assistant.current", value: selected.asset.name)
                        .assistantModelRow()
                }
                choice("settings.assistant.index.jellyfin", icon: "film",
                       selected: models.selected.map(models.isSelected) != true,
                       identifier: "assistant.models.automatic") { models.select(nil) }
                Toggle("home.mobile.assistant.diagnostics.title", isOn: $models.showsSearchDiagnostics)
                    .toggleStyle(TVSettingsSwitchStyle())
                    .accessibilityIdentifier("assistant.search.diagnostics")
            }
            TVSettingsGroup("settings.assistant.index.title") {
                choice("settings.assistant.index.jellyfin", icon: "square.stack.3d.up",
                       selected: !models.isSelected(.harrier), identifier: "assistant.index.jellyfin") { models.selectIndex(nil) }
                modelLink(.harrier)
            }
            TVSettingsGroup("settings.assistant.models") {
                ForEach(AssistantModel.allCases.filter { $0 != .harrier }) { modelLink($0) }
            }
            Text("settings.tv.assistant.storage")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 22)
        }
        .tint(.primary)
        #else
        MobileSettingsForm(title: "settings.assistant.title") {
            Section {
                if let selected = models.selected {
                    LabeledContent("settings.assistant.current") {
                        VStack(alignment: .trailing, spacing: 3) {
                            Text(verbatim: selected.asset.name)
                            Text(verbatim: selected.asset.format)
                                .font(.footnote)
                        }
                        .foregroundStyle(.secondary)
                    }
                    .mobileSettingsRow()
                }
                Button {
                    models.select(nil)
                } label: {
                    HStack {
                        Label("settings.assistant.automatic", systemImage: "sparkles")
                        Spacer()
                        if models.selected == nil {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.green)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .accessibilityAddTraits(models.selected == nil ? .isSelected : [])
                .accessibilityIdentifier("assistant.models.automatic")
                .mobileSettingsRow()
            } footer: {
                Text("settings.assistant.automatic.description")
            }

            Section {
                Toggle("home.mobile.assistant.diagnostics.title", isOn: $models.showsSearchDiagnostics)
                    .tint(.green)
                    .accessibilityIdentifier("assistant.search.diagnostics")
                    .mobileSettingsRow()
            }

            Section {
                ForEach(AssistantModel.allCases.filter { $0 != .harrier }) { model in
                    modelLink(model)
                }
            } header: {
                Text("settings.assistant.models")
            } footer: {
                Text("settings.assistant.models.description")
            }

            Section {
                Button {
                    models.selectIndex(nil)
                } label: {
                    HStack {
                        Label("settings.assistant.index.jellyfin", systemImage: "film")
                        Spacer()
                        if models.selectedIndex == nil {
                            Image(systemName: "checkmark").foregroundStyle(.green).accessibilityHidden(true)
                        }
                    }
                }
                .accessibilityAddTraits(models.selectedIndex == nil ? .isSelected : [])
                .accessibilityIdentifier("assistant.index.jellyfin")
                .mobileSettingsRow()

                modelLink(.harrier)
            } header: {
                Text("settings.assistant.index.title")
            } footer: {
                Text("settings.assistant.index.description")
            }

        }
        #endif
    }

    private func modelLink(_ model: AssistantModel) -> some View {
        NavigationLink {
            AssistantModelDetail(model: model, models: models)
                .hidesShellTabBar()
                .themedNavigationDestination()
        } label: {
            #if os(tvOS)
            HStack(spacing: 24) {
                AssistantModelRow(model: model, models: models)
                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .assistantModelRow()
            #else
            AssistantModelRow(model: model, models: models)
            #endif
        }
        .assistantModelAction()
        .accessibilityIdentifier("assistant.model.\(model.rawValue)")
    }

    #if os(tvOS)
    private func choice(_ title: LocalizedStringKey, icon: String, selected: Bool, identifier: String,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Label(title, systemImage: icon)
                Spacer()
                if selected { Image(systemName: "checkmark").foregroundStyle(.green).accessibilityHidden(true) }
            }
            .assistantModelRow()
        }
        .assistantModelAction()
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }
    #endif
}

private struct AssistantModelRow: View {
    let model: AssistantModel
    let models: AssistantModelStore

    var body: some View {
        let asset = model.asset
        #if os(tvOS)
        let logoSize: CGFloat = 38
        #else
        let logoSize: CGFloat = 24
        #endif
        HStack(alignment: .top, spacing: 12) {
            logo
                .resizable()
                .scaledToFit()
                .frame(width: logoSize, height: logoSize)
                .foregroundStyle(.primary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: asset.name).font(.body.weight(.medium))
                Text("\(asset.format) · \(assistantModelSize(asset.bytes))")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                AssistantModelStatusView(model: model, models: models)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
    }

    private var logo: Image {
        switch model {
        case .qwen: Image("AssistantLogoQwen")
        case .vikhr: Image("AssistantLogoVikhr")
        case .empero: Image("AssistantLogoEmpero")
        case .bonsai: Image("AssistantLogoBonsai")
        case .gemmaLite, .gemmaGGUF, .embedding: Image("AssistantLogoGoogle")
        case .ministral: Image("AssistantLogoMinistral")
        case .harrier: Image(systemName: "square.grid.2x2.fill")
        }
    }
}

private struct AssistantModelDetail: View {
    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState
    @State private var resolvingSource = false
    let model: AssistantModel
    let models: AssistantModelStore
    @State private var confirmsRemoval = false
    @State private var removalFailed = false

    var body: some View {
        content
            .confirmationDialog("settings.assistant.delete.title", isPresented: $confirmsRemoval, titleVisibility: .visible) {
                Button("settings.assistant.delete", role: .destructive) {
                    do { try models.remove(model) } catch { removalFailed = true }
                }
            } message: {
                Text("settings.assistant.delete.description")
            }
            .alert("settings.assistant.delete.failed", isPresented: $removalFailed) {
                Button("common.ok", role: .cancel) {}
            }
    }

    @ViewBuilder private var content: some View {
        let asset = model.asset
        #if os(tvOS)
        TVSettingsPage(title: Text(verbatim: asset.name)) {
            TVSettingsGroup {
                AssistantModelRow(model: model, models: models).assistantModelRow()
                LabeledContent("settings.assistant.license", value: model == .harrier ? "MIT" : "Apache 2.0")
                    .assistantModelRow()
                LabeledContent("settings.assistant.source", value: asset.sourceURL.host() ?? "Hugging Face")
                    .assistantModelRow()
            }
            if model == .harrier || model == .embedding {
                description.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 22)
            }
            if model.hasRuntime || models.status(of: model) == .installed {
                TVSettingsGroup { actions }
            }
        }
        .tint(.primary)
        #else
        MobileSettingsForm(title: "settings.assistant.model") {
            Section {
                AssistantModelRow(model: model, models: models)
                    .mobileSettingsRow()
                Link("settings.assistant.source", destination: asset.sourceURL)
                    .mobileSettingsRow()
                LabeledContent("settings.assistant.license", value: model == .harrier ? "MIT" : "Apache 2.0")
                    .mobileSettingsRow()
            } footer: {
                description
            }
            Section { actions }
        }
        #endif
    }

    @ViewBuilder private var description: some View {
        if model == .embedding { Text("settings.assistant.embedding.description") }
        if model == .harrier { Text("settings.assistant.index.harrier.description") }
    }

    @ViewBuilder private var actions: some View {
        switch models.status(of: model) {
        case .available, .failed:
            action("settings.assistant.download", icon: "arrow.down.circle", identifier: "assistant.model.download") {
                guard !resolvingSource else { return }
                let profile = appState.profileKey
                resolvingSource = true
                Task {
                    defer { resolvingSource = false }
                    guard let user = appState.activeUser else { models.download(model); return }
                    await models.download(model, from: dependencies.jellyfinClient, viewerID: user.id,
                                          isCurrent: { appState.profileKey == profile })
                }
            }
            .disabled(resolvingSource)
        case .downloading, .verifying:
            action("common.cancel", icon: "xmark.circle", identifier: "assistant.model.cancel") { models.cancel(model) }
        case .installed:
            if model.hasRuntime && !models.isSelected(model) {
                action(model == .harrier ? "settings.assistant.index.select" : "settings.assistant.select",
                       icon: "checkmark.circle", identifier: "assistant.model.select") {
                    if model == .harrier { models.selectIndex(model) } else { models.select(model) }
                }
            }
            action("settings.assistant.delete", icon: "trash", identifier: "assistant.model.delete", role: .destructive) {
                confirmsRemoval = true
            }
        }
    }

    private func action(_ title: LocalizedStringKey, icon: String, identifier: String, role: ButtonRole? = nil,
                        perform: @escaping () -> Void) -> some View {
        Button(role: role, action: perform) {
            Label(title, systemImage: icon).assistantModelRow()
        }
        .assistantModelAction()
        .accessibilityIdentifier(identifier)
    }
}

private struct AssistantModelStatusView: View {
    let model: AssistantModel
    let models: AssistantModelStore

    var body: some View {
        Group {
            switch models.status(of: model) {
            case .available:
                #if os(tvOS)
                if !model.hasRuntime {
                    Text(model == .gemmaLite || model == .embedding
                         ? "settings.tv.assistant.liteRTUnavailable" : "settings.tv.assistant.runtimeUnavailable")
                } else if !MobileMovieRecommendations.hasMemory(for: model) {
                    Text("home.mobile.assistant.diagnostics.lowMemory")
                }
                #else
                EmptyView()
                #endif
            case .downloading(let progress):
                AssistantModelDownloadProgressView(progress: progress, expectedBytes: model.asset.bytes)
            case .verifying:
                Label("settings.assistant.verifying", systemImage: "checkmark.shield")
            case .installed:
                if models.isSelected(model) {
                    Label("settings.assistant.selected", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Label("settings.assistant.installed", systemImage: "checkmark.circle")
                }
            case .failed(let reason):
                Label(failureLabel(reason), systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("assistant.model.status")
    }

    private func failureLabel(_ reason: AssistantModelStore.Failure) -> LocalizedStringKey {
        switch reason {
        case .download, .interrupted: "settings.assistant.download.failed"
        case .insufficientStorage: "settings.assistant.storage.full"
        case .integrity: "settings.assistant.integrity.failed"
        case .storage: "settings.assistant.storage.failed"
        }
    }
}

struct AssistantModelDownloadProgressView: View {
    let progress: AssistantModelDownloadProgress
    let expectedBytes: Int64

    var body: some View {
        let fraction = min(1, Double(progress.receivedBytes) / Double(expectedBytes))
        ProgressView(value: fraction) {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                if let speed = progress.recentSpeed(at: .now) {
                    Text("settings.assistant.downloading.speed \(assistantModelSize(speed))")
                        .monospacedDigit()
                } else {
                    Text("settings.assistant.downloading")
                }
            }
        }
    }
}

private extension View {
    @ViewBuilder func assistantModelRow() -> some View {
        #if os(tvOS)
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 22)
            .padding(.vertical, 16)
            .contentShape(Rectangle())
        #else
        self
        #endif
    }

    @ViewBuilder func assistantModelAction() -> some View {
        #if os(tvOS)
        buttonStyle(SettingsTileButtonStyle())
        #else
        mobileSettingsRow()
        #endif
    }
}
#endif

