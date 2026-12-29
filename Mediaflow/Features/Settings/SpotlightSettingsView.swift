#if !os(tvOS)
import SwiftUI

struct SpotlightSettingsView: View {
    @Environment(\.dependencies) private var dependencies

    private var library: SpotlightLibrary { dependencies.spotlight }

    private var enabled: Bool {
        guard let profile = dependencies.spotlightProfile else { return false }
        return library.grants[profile.id] != nil
    }

    var body: some View {
        #if os(iOS)
        MobileSettingsForm(title: "settings.spotlight.title") { sections }
        #else
        Form { sections }
            .formStyle(.grouped)
            .navigationTitle("settings.spotlight.title")
        #endif
    }

    @ViewBuilder private var sections: some View {
        Section {
            Toggle("settings.spotlight.toggle", isOn: Binding(
                get: { enabled }, set: { dependencies.setSpotlightEnabled($0) }
            ))
            #if os(iOS)
            .mobileSettingsSwitch()
            #else
            .toggleStyle(.switch).tint(.green)
            #endif
            .disabled(!enabled && !dependencies.canEnableSpotlight)
            if enabled, library.indexSources.count == 1, let source = library.indexSources.first {
                LabeledContent("settings.spotlight.source", value: providerName(source.provider))
            }
            if enabled {
                SpotlightUpdateRow(library: library)
                    .id(library.refreshID)
                if let checked = library.lastChecked {
                    LabeledContent("settings.spotlight.lastCheck") {
                        Text(checked, format: .dateTime.day().month().hour().minute())
                    }
                }
                if let pause = library.pause, library.status != .waiting {
                    Text(pauseText(pause)).foregroundStyle(.secondary)
                }
                if let retry = library.nextRetry {
                    LabeledContent("settings.spotlight.nextRetry") {
                        Text(retry, format: .dateTime.hour().minute().second())
                    }
                }
            }
        } footer: {
            if dependencies.canEnableSpotlight {
                Text("settings.spotlight.privacy")
            } else {
                Text("settings.spotlight.restricted")
            }
        }

        if enabled, library.indexSources.count > 1 {
            Section("settings.spotlight.source") {
                ForEach(Array(library.indexSources.enumerated()), id: \.element.id) { index, source in
                    LabeledContent {
                        Text(verbatim: providerName(source.provider))
                    } label: {
                        if let name = source.serverName, !name.isEmpty {
                            Text(verbatim: name)
                        } else {
                            Text("settings.spotlight.server \(index + 1)")
                        }
                    }
                }
            }
        }

        if enabled, let counts = library.statistics {
            Section {
                LabeledContent("search.mobile.movies", value: counts.movies.formatted())
                LabeledContent("search.mobile.shows", value: counts.series.formatted())
                LabeledContent("home.collections", value: (counts.collections ?? 0).formatted())
                LabeledContent("settings.spotlight.actors", value: counts.actors.formatted())
                LabeledContent("settings.spotlight.directors", value: (counts.directors ?? 0).formatted())
                LabeledContent("settings.spotlight.total", value: counts.count.formatted())
            } header: {
                Text("settings.spotlight.count")
            } footer: {
                if (counts.dualRoles ?? 0) > 0 { Text("settings.spotlight.rolesHint") }
            }
            .monospacedDigit()

            Section("settings.spotlight.images") {
                LabeledContent("settings.spotlight.posters",
                               value: progress(counts.posters, counts.availablePosters))
                LabeledContent("settings.spotlight.photos",
                               value: progress(counts.photos, counts.availablePhotos))
                if library.remainingImages > 0 {
                    LabeledContent("settings.spotlight.remaining", value: library.remainingImages.formatted())
                }
                if library.loadingArtwork || library.remainingImages > 0 {
                    let total = counts.availablePhotos + counts.availablePosters
                    if total > 0 {
                        let fraction = Double(counts.photos + counts.posters) / Double(total)
                        HStack {
                            ProgressView(value: fraction)
                                .accessibilityLabel(Text("settings.spotlight.images"))
                            Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
            .monospacedDigit()

            Section {
                LabeledContent("settings.spotlight.mergedActors", value: counts.mergedActors.formatted())
                LabeledContent("settings.spotlight.avoidedDownloads", value: counts.avoidedDownloads.formatted())
            } header: {
                Text("settings.spotlight.savings")
            } footer: {
                Text("settings.spotlight.savingsHint")
            }
            .monospacedDigit()

            Section {
                LabeledContent("settings.spotlight.text", value: size(counts.textBytes))
                LabeledContent("settings.spotlight.posters", value: size(counts.posterBytes, missing: counts.unmeasuredPosters))
                LabeledContent("settings.spotlight.photos", value: size(counts.photoBytes, missing: counts.unmeasuredPhotos))
                LabeledContent("settings.spotlight.total", value: size(counts.totalBytes,
                    missing: counts.unmeasuredPhotos + counts.unmeasuredPosters))
            } header: {
                Text("settings.spotlight.size")
            } footer: {
                Text("settings.spotlight.sizeHint")
                if counts.unmeasuredPhotos + counts.unmeasuredPosters > 0 {
                    Text("settings.spotlight.legacy")
                }
            }
            .monospacedDigit()
        }

        if library.status == .cleanupFailed || (!enabled && library.status == .updating)
            || (enabled && library.status != .updating && library.status != .waiting) {
            Section {
                switch library.status {
                case .updating:
                    HStack {
                        Text("settings.spotlight.removing")
                        Spacer()
                        ProgressView().controlSize(.small)
                    }
                case .ready, .waiting:
                    EmptyView()
                case .failed, .off:
                    if library.pause != .index {
                        Text("settings.spotlight.failed").foregroundStyle(.secondary)
                    }
                case .cleanupFailed:
                    Text("settings.spotlight.cleanupFailed").foregroundStyle(.secondary)
                }
                if library.status != .updating {
                    Button(LocalizedStringKey(enabled ? "settings.spotlight.refresh" : "settings.spotlight.retry")) {
                        dependencies.refreshSpotlight(.manual, userInitiated: true)
                    }
                }
            } footer: {
                if enabled { Text("settings.spotlight.schedule") }
            }
        }
    }

    private func pauseText(_ pause: SpotlightLibrary.Pause) -> LocalizedStringKey {
        switch pause {
        case .busy: "settings.spotlight.waiting"
        case .server: "settings.spotlight.serverPause"
        case .retry: "settings.spotlight.networkPause"
        case .unavailable: "settings.spotlight.missing"
        case .index: "settings.spotlight.indexPause"
        case .stopped: "settings.spotlight.stopped"
        }
    }

    private func providerName(_ provider: SpotlightLibrary.IndexSource.Provider) -> String {
        switch provider {
        case .checking: return String(localized: "settings.spotlight.checking")
        case .jellyfin: return String(localized: "settings.spotlight.jellyfin")
        case .plugin(let version):
            let label = String(localized: "settings.spotlight.plugin")
            return version.map { "\(label) \($0)" } ?? label
        }
    }

    private func progress(_ completed: Int, _ total: Int) -> String {
        "\(completed.formatted()) / \(total.formatted())"
    }

    private func size(_ bytes: Int, missing: Int = 0) -> String {
        if missing > 0 && bytes == 0 { return "—" }
        let value = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        return missing > 0 ? "≥ \(value)" : value
    }
}

// Keep interpolation local to the visible row. No timer runs during a
// background sync, and writing the real index never waits for the UI.
nonisolated enum SpotlightProgress {
    static func step(_ shown: Double, completed: Int, estimateLimit: Int) -> Double {
        let target = Double(completed)
        if shown < target {
            return min(target, shown + min(2, max(0.6, (target - shown) * 0.15)))
        }
        // While waiting for the first page, approach the end of preparation
        // gradually. No estimate can finish a phase or regress on fallback.
        let remaining = Double(min(99, estimateLimit)) - shown
        return remaining > 0.1 ? shown + remaining * 0.006 : shown
    }
}

private struct SpotlightUpdateRow: View {
    let library: SpotlightLibrary
    @State private var displayed: Double?

    var body: some View {
        Group {
            if library.status == .waiting {
                Text("settings.spotlight.waiting").foregroundStyle(.secondary)
            } else if library.status == .updating || displayed != nil {
                let percent = displayed ?? Double(library.progress)
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("settings.spotlight.updating",
                                   value: (percent / 100).formatted(.percent.precision(.fractionLength(0))))
                        .monospacedDigit()
                    ProgressView(value: percent, total: 100).accessibilityHidden(true)
                }
            }
        }
        .task(id: library.status) {
            switch library.status {
            case .updating:
                if displayed == nil { displayed = Double(library.progress) }
            case .ready:
                guard displayed != nil else { return }
            case .waiting: return
            default: displayed = nil; return
            }
            while !Task.isCancelled, let current = displayed {
                if current >= 100 {
                    try? await Task.sleep(for: .milliseconds(250))
                    if !Task.isCancelled { displayed = nil }
                    return
                }
                let next = SpotlightProgress.step(current, completed: library.progress, estimateLimit: library.progressLimit)
                if next != current { displayed = next }
                try? await Task.sleep(for: .milliseconds(next == current ? 150 : 33))
            }
        }
    }
}
#endif
