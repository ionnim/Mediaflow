import MediaflowAI
import SwiftUI

struct AssistantModelSettingsView: View {
    @State private var models = AssistantModelStore.shared

    var body: some View {
        @Bindable var models = models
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
                    NavigationLink {
                        AssistantModelDetail(model: model, models: models)
                            .hidesShellTabBar()
                            .themedNavigationDestination()
                    } label: {
                        AssistantModelRow(model: model, models: models)
                    }
                    .accessibilityIdentifier("assistant.model.\(model.rawValue)")
                    .mobileSettingsRow()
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

                NavigationLink {
                    AssistantModelDetail(model: .harrier, models: models)
                        .hidesShellTabBar()
                        .themedNavigationDestination()
                } label: {
                    AssistantModelRow(model: .harrier, models: models)
                }
                .accessibilityIdentifier("assistant.model.harrier")
                .mobileSettingsRow()
            } header: {
                Text("settings.assistant.index.title")
            } footer: {
                Text("settings.assistant.index.description")
            }

        }
    }
}

private struct AssistantModelRow: View {
    let model: AssistantModel
    let models: AssistantModelStore

    var body: some View {
        let asset = model.asset
        HStack(alignment: .top, spacing: 12) {
            logo
                .resizable()
                .scaledToFit()
                .frame(width: 24, height: 24)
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
    let model: AssistantModel
    let models: AssistantModelStore
    @State private var confirmsRemoval = false
    @State private var removalFailed = false

    var body: some View {
        let asset = model.asset
        MobileSettingsForm(title: "settings.assistant.model") {
            Section {
                AssistantModelRow(model: model, models: models)
                    .mobileSettingsRow()
                Link("settings.assistant.source", destination: asset.sourceURL)
                    .mobileSettingsRow()
                LabeledContent("settings.assistant.license", value: model == .harrier ? "MIT" : "Apache 2.0")
                    .mobileSettingsRow()
            } footer: {
                if model == .embedding { Text("settings.assistant.embedding.description") }
                if model == .harrier { Text("settings.assistant.index.harrier.description") }
            }
            Section {
                switch models.status(of: model) {
                case .available, .failed:
                    Button("settings.assistant.download", systemImage: "arrow.down.circle") { models.download(model) }
                        .accessibilityIdentifier("assistant.model.download")
                        .mobileSettingsRow()
                case .downloading, .verifying:
                    Button("common.cancel", systemImage: "xmark.circle") { models.cancel(model) }
                        .accessibilityIdentifier("assistant.model.cancel")
                        .mobileSettingsRow()
                case .installed:
                    if !models.isSelected(model) {
                        Button(model == .harrier ? "settings.assistant.index.select" : "settings.assistant.select",
                               systemImage: "checkmark.circle") {
                            if model == .harrier { models.selectIndex(model) } else { models.select(model) }
                        }
                            .accessibilityIdentifier("assistant.model.select")
                            .mobileSettingsRow()
                    }
                    Button("settings.assistant.delete", systemImage: "trash", role: .destructive) {
                        confirmsRemoval = true
                    }
                    .accessibilityIdentifier("assistant.model.delete")
                    .mobileSettingsRow()
                }
            }
        }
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
}

private struct AssistantModelStatusView: View {
    let model: AssistantModel
    let models: AssistantModelStore

    var body: some View {
        Group {
            switch models.status(of: model) {
            case .available:
                EmptyView()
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

private func assistantModelSize(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
}
