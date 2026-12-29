#if os(iOS) || os(tvOS)
import MediaflowAI
import SwiftUI

struct AssistantModelSettingsView: View {
    @State private var models = AssistantModelStore.shared

    private var appleStatus: LocalizedStringKey {
        switch MobileMovieRecommendations.AppleReadiness.current {
        case .ready: "settings.assistant.apple.ready"
        case .disabled: "settings.assistant.apple.disabled"
        case .preparing: "settings.assistant.apple.preparing"
        case .unsupportedDevice: "settings.assistant.apple.unsupported"
        case .unsupportedLanguage: "settings.assistant.apple.language"
        case .unavailable: "settings.assistant.apple.unavailable"
        }
    }

    private var activeModel: some View {
        LabeledContent("settings.assistant.current") {
            if let model = models.effectiveModel {
                VStack(alignment: .trailing, spacing: 3) {
                    Text(verbatim: model.asset.name)
                    Text(verbatim: model.asset.format).font(.footnote)
                }
                .foregroundStyle(.secondary)
            } else {
                Text(verbatim: MobileMovieRecommendations.AppleReadiness.current.fallbackProvider.name)
            }
        }
        .multilineTextAlignment(.trailing)
        .accessibilityIdentifier("assistant.models.active")
    }

    var body: some View {
        @Bindable var models = models
        #if os(tvOS)
        TVSettingsPage(title: Text("settings.assistant.title")) {
            TVSettingsGroup("settings.tv.assistant.selection") {
                activeModel.assistantModelRow()
                choice("settings.assistant.automatic", icon: "film",
                       selected: models.isAutomatic,
                       identifier: "assistant.models.automatic") { models.select(nil) }
                Toggle("home.mobile.assistant.diagnostics.title", isOn: $models.showsSearchDiagnostics)
                    .toggleStyle(TVSettingsSwitchStyle())
                    .accessibilityIdentifier("assistant.search.diagnostics")
            }
            Text("settings.tv.assistant.automatic.description")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 22)
            TVSettingsGroup("settings.assistant.models") {
                ForEach(AssistantModel.recommendationModels) { modelLink($0) }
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
                activeModel.mobileSettingsRow()
                Button {
                    models.select(nil)
                } label: {
                    HStack {
                        Label("settings.assistant.automatic", systemImage: "sparkles")
                        Spacer()
                        if models.isAutomatic {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.green)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .accessibilityAddTraits(models.isAutomatic ? .isSelected : [])
                .accessibilityIdentifier("assistant.models.automatic")
                .mobileSettingsRow()
                LabeledContent {
                    Text(appleStatus)
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(.secondary)
                } label: {
                    Text(verbatim: "Apple Intelligence")
                }
                .accessibilityIdentifier("assistant.apple.readiness")
                .mobileSettingsRow()
            } footer: {
                Text("settings.assistant.automatic.description")
            }

            Section {
                Toggle("home.mobile.assistant.diagnostics.title", isOn: $models.showsSearchDiagnostics)
                    .tint(.green)
                    .accessibilityIdentifier("assistant.search.diagnostics")
                    .mobileSettingsRow()
            } footer: {
                Text("settings.assistant.diagnostics.description")
            }

            Section {
                ForEach(AssistantModel.recommendationModels) { model in
                    modelLink(model)
                }
            } header: {
                Text("settings.assistant.models")
            } footer: {
                Text("settings.assistant.models.description")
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
        case .gemmaLite, .gemmaLiteLegacy, .gemmaGGUF, .embedding: Image("AssistantLogoGoogle")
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
    var body: some View {
        content.modifier(AssistantRemoval(model: model, models: models, confirmsRemoval: $confirmsRemoval))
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
            if model == .embedding {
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
                action("settings.assistant.select",
                       icon: "checkmark.circle", identifier: "assistant.model.select") {
                    models.select(model)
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

private struct AssistantRemoval: ViewModifier {
    let model: AssistantModel
    let models: AssistantModelStore
    @Binding var confirmsRemoval: Bool
    @State private var removalFailed = false

    func body(content: Content) -> some View {
        content
            .confirmationDialog("settings.assistant.delete.title", isPresented: $confirmsRemoval, titleVisibility: .visible) {
                Button("settings.assistant.delete", role: .destructive) {
                    do { try models.remove(model) } catch { removalFailed = true }
                }
            } message: {
                Text(verbatim: model.asset.name + " · " + model.asset.format)
                Text(AssistantModel.recommendationModels.contains(model)
                     ? "settings.assistant.delete.description" : "settings.assistant.retired.delete")
            }
            .alert("settings.assistant.delete.failed", isPresented: $removalFailed) {
                Button("common.ok", role: .cancel) {}
            }
    }
}

struct InstalledAssistantModelRows: View {
    var models = AssistantModelStore.shared

    var body: some View {
        let installed = models.installedModels
        if installed.isEmpty {
            Text("settings.assistant.storage.empty")
                .foregroundStyle(.secondary)
                .assistantModelRow()
                .assistantModelAction()
        } else {
            LabeledContent("settings.assistant.storage.total", value: assistantModelSize(models.installedBytes))
                .assistantModelRow()
                .assistantModelAction()
            ForEach(installed) { model in
                RemovalRow(model: model, models: models)
            }
        }
    }

    private struct RemovalRow: View {
        let model: AssistantModel
        let models: AssistantModelStore
        @State private var confirmsRemoval = false

        var body: some View {
            Button {
                confirmsRemoval = true
            } label: {
                HStack(spacing: 12) {
                    AssistantModelRow(model: model, models: models)
                    Image(systemName: "trash")
                        .accessibilityLabel("settings.assistant.delete")
                }
                .assistantModelRow()
            }
            .assistantModelAction()
            .accessibilityIdentifier("assistant.storage.delete.\(model.rawValue)")
            .modifier(AssistantRemoval(model: model, models: models, confirmsRemoval: $confirmsRemoval))
        }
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
                if !AssistantModel.recommendationModels.contains(model) {
                    Text("settings.assistant.retired")
                } else if models.effectiveModel == model {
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

