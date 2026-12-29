import SwiftUI

/// What Mediaflow keeps on this device, and a way to drop it (upstream #117, DrHurt).
///
/// The point of the screen is not the numbers, it is the button. A cache that can only be cleared
/// by a factory reset is a cache you have to give up your servers and your settings to get rid of,
/// which is why the one suspicion nobody could act on was "maybe something cached is wrong". The
/// figures are here so the button is not a leap of faith: you can see there was something, and see
/// that it went.
///
/// Rows follow the Settings conventions (SettingsTileButtonStyle for the action, .alert to confirm).
/// The sizes are read off the main actor because the entry cache is counted by walking its files.
struct CachedDataView: View {
    @Environment(\.dependencies) private var dependencies

    private enum ClearScope {
        case all, assistant

        var title: LocalizedStringKey {
            self == .all ? "settings.cachedData.clear.confirm.title" : "settings.cachedData.assistant.clear.confirm.title"
        }

        var message: LocalizedStringKey {
            self == .all ? "settings.cachedData.clear.confirm.message" : "settings.cachedData.assistant.clear.confirm.message"
        }
    }

    @State private var footprint: CacheFootprint?
    @State private var confirmClear = false
    @State private var clearScope: ClearScope = .all
    @State private var isClearing = false
    @State private var showClearError = false

    var body: some View {
        content
        .hidesNavigationBarChrome()
        .task { await refresh() }
        .alert(
            Text(clearScope.title, bundle: .main),
            isPresented: $confirmClear
        ) {
            Button("settings.cachedData.clear.confirm.action", role: .destructive) {
                let scope = clearScope
                Task { await clear(scope) }
            }
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text(clearScope.message, bundle: .main)
        }
        .alert("settings.cachedData.assistant.clear.error", isPresented: $showClearError) {
            Button("common.ok", role: .cancel) {}
        }
    }

    @ViewBuilder
    private var content: some View {
        #if os(iOS)
        MobileSettingsForm(title: "settings.mobile.storage") {
            Section {
                sizeRows
            } footer: {
                Text("settings.cachedData.footnote")
            }
            Section("settings.assistant.storage.title") {
                InstalledAssistantModelRows()
            }
            Section("home.mobile.assistant") {
                assistantSizeRows
                MobileSettingsAction(icon: "trash", title: "settings.cachedData.assistant.clear.title",
                                     subtitle: "settings.cachedData.assistant.clear.subtitle", role: .destructive) {
                    clearScope = .assistant
                    confirmClear = true
                }
                .accessibilityIdentifier("assistant.storage.clear")
                .disabled(isClearing || footprint.map { $0.assistantIndex + $0.assistantCaches == 0 } == true)
            }
            Section {
                MobileSettingsAction(icon: "trash", title: "settings.cachedData.clear.title",
                                     subtitle: "settings.cachedData.clear.subtitle", role: .destructive) {
                    clearScope = .all
                    confirmClear = true
                }
                .disabled(isClearing || footprint?.isEmpty == true)
            }
        }
        #elseif os(tvOS)
        TVSettingsPage(title: Text("settings.mobile.storage")) {
            TVSettingsGroup(separatorLeading: 104) { sizeRows }
            Text("settings.cachedData.footnote")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 22)
            TVSettingsGroup("settings.assistant.storage.title") {
                InstalledAssistantModelRows()
            }
            TVSettingsGroup("home.mobile.assistant", separatorLeading: 104) {
                assistantSizeRows
                clearRow(scope: .assistant)
                    .accessibilityIdentifier("assistant.storage.clear")
            }
            TVSettingsGroup { clearRow() }
        }
        #else
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                header

                sizeRows

                clearRow()

                Text("settings.cachedData.footnote", bundle: .main)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
            }
            .screenContentInset()
        }
        #endif
    }

    @ViewBuilder private var assistantSizeRows: some View {
        sizeRow(icon: "square.stack.3d.up", title: "settings.cachedData.assistant.index.title",
                subtitle: "settings.cachedData.assistant.index.subtitle", bytes: footprint?.assistantIndex)
            .accessibilityIdentifier("assistant.storage.index")
        sizeRow(icon: "internaldrive", title: "settings.cachedData.assistant.other.title",
                subtitle: "settings.cachedData.assistant.other.subtitle", bytes: footprint?.assistantCaches)
            .accessibilityIdentifier("assistant.storage.caches")
    }

    @ViewBuilder
    private var sizeRows: some View {
        sizeRow(
            icon: "square.grid.2x2",
            title: "settings.cachedData.rows.title",
            subtitle: "settings.cachedData.rows.subtitle",
            bytes: footprint?.feedAndLists
        )

        sizeRow(
            icon: "arrow.down.circle",
            title: "settings.cachedData.responses.title",
            subtitle: "settings.cachedData.responses.subtitle",
            bytes: footprint?.serverResponses
        )

        sizeRow(
            icon: "photo",
            title: "settings.cachedData.artwork.title",
            subtitle: "settings.cachedData.artwork.subtitle",
            bytes: footprint?.artwork
        )
    }

    private var header: some View {
        Text("settings.cachedData.title", bundle: .main)
            .font(.largeTitle)
            .fontWeight(.bold)
            .frame(maxWidth: .infinity)
            .padding(.bottom, 8)
    }

    /// Off the main actor: counting the entry cache means asking the filesystem for the size of
    /// every file in it, and this screen is opened while the rest of the app is still live.
    private func refresh() async {
        let dependencies = dependencies
        footprint = await Task.detached(priority: .userInitiated) {
            dependencies.cacheFootprint()
        }.value
    }

    private func clear(_ scope: ClearScope) async {
        guard !isClearing else { return }
        isClearing = true
        defer { isClearing = false }
        #if os(iOS) || os(tvOS)
        do { try await dependencies.clearAssistantCachedData() }
        catch { showClearError = true }
        #endif
        if scope == .all { dependencies.clearCachedData() }
        await refresh()
    }

    private func sizeRow(
        icon: String,
        title: LocalizedStringKey,
        subtitle: LocalizedStringKey,
        bytes: Int?
    ) -> some View {
        #if os(iOS)
        MobileSettingsControl(subtitle: subtitle) {
            LabeledContent {
                Text(Self.size(bytes)).monospacedDigit()
            } label: {
                Label(title, systemImage: icon)
            }
        }
        #else
        HStack(spacing: 28) {
            Image(systemName: icon)
                .font(.title2)
                .frame(width: 56, alignment: .center)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .fontWeight(.medium)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(Self.size(bytes))
                .font(.body)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(20)
        .accessibilityElement(children: .combine)
        #endif
    }

    private func clearRow(scope: ClearScope = .all) -> some View {
        let isEmpty = footprint.map { scope == .all ? $0.isEmpty : $0.assistantIndex + $0.assistantCaches == 0 } == true
        return Button {
            clearScope = scope
            confirmClear = true
        } label: {
            HStack(spacing: 28) {
                Image(systemName: "trash")
                    .font(.title2)
                    .frame(width: 56, alignment: .center)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(scope == .all ? "settings.cachedData.clear.title" : "settings.cachedData.assistant.clear.title")
                        .font(.body)
                        .fontWeight(.medium)
                    Text(scope == .all ? "settings.cachedData.clear.subtitle" : "settings.cachedData.assistant.clear.subtitle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(20)
        }
        .buttonStyle(SettingsTileButtonStyle())
        // Only once the walk has answered and answered zero. While it is still counting the button
        // stays live, because on tvOS a screen that arrives with nothing focusable has nowhere to
        // put focus, and clearing a cache that is already empty costs nothing anyway.
        .disabled(isClearing || isEmpty)
        .opacity(isEmpty ? 0.4 : 1)
    }

    /// A dash until the walk has answered, so an empty cache and an unread one do not both read as
    /// "0 bytes" while the screen is still counting.
    private static func size(_ bytes: Int?) -> String {
        guard let bytes else { return "–" }
        return formatter.string(fromByteCount: Int64(bytes))
    }

    /// `allowsNonnumericFormatting` off, because the default renders zero as "Zero KB", and the one
    /// moment every figure on this screen is zero is the moment just after the button was pressed,
    /// which is when it has to read like an answer.
    private static let formatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter
    }()
}
