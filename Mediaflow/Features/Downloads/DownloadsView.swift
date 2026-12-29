#if !os(tvOS)
import SwiftUI

/// The Downloads tab (upstream #81). Reads only the store, so it works with no server at all.
/// Not on tvOS, which downloads nothing.
struct DownloadsView: View {
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// Set when opened as a sheet.
    var onClose: (() -> Void)? = nil
    #if os(iOS)
    var librarySelector: LibraryGridSelector? = nil
    #endif
    @State private var pendingDeletion: ProfileKey?
    /// Measured off the render path: a directory walk per body pass would run on every progress tick.
    @State private var usage: (profile: ProfileKey, text: String)?

    private var usageText: String {
        guard let usage, usage.profile == store.activeProfile else { return "" }
        return usage.text
    }

    private var store: DownloadStore { dependencies.downloadStore }
    private var inset: CGFloat { LayoutMetrics.current(sizeClass).rowInset }

    var body: some View {
        #if os(iOS)
        if librarySelector != nil {
            downloadsPage
        } else {
            standalone
        }
        #else
        standalone
        #endif
    }

    private var standalone: some View {
        ThemeNavigationStack {
            downloadsPage
                .inlineNavigationTitle()
                .toolbar {
                    if let onClose {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(role: .close, action: onClose)
                        }
                    }
                }
        }
    }

    private var downloadsPage: some View {
        let groups = DownloadsGrouping.group(Array(store.items.values))
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                pageHeading
                if store.items.isEmpty {
                    Label("downloads.empty", systemImage: "arrow.down.circle")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 140)
                }

                if !groups.active.isEmpty {
                    DownloadShelf(title: Text("downloads.section.active")) {
                        ForEach(groups.active) { item in
                            DownloadRow(item: item, showsControls: true)
                                .modifier(DownloadShelfTile())
                        }
                    }
                }

                if !groups.movies.isEmpty {
                    DownloadShelf(title: Text("downloads.section.movies")) {
                        ForEach(groups.movies) { DownloadedTitleLink(item: $0) }
                    }
                }

                if !groups.series.isEmpty {
                    DownloadShelf(title: Text("downloads.section.series")) {
                        ForEach(groups.series) { series in
                            DownloadShelfLink(ids: series.seasons.flatMap(\.episodes).map(\.id)) {
                                DownloadedSeriesView(seriesID: series.id)
                            } label: {
                                SeriesRow(series: series)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, inset)
            .padding(.vertical, 16)
        }
        .themedRootBackground()
        .drivesShellBar()
        // The list (including its valid empty state) is built synchronously above. Disk usage is a footer.
        .onAppear {
            #if os(iOS)
            InterfaceDiagnostics.shared.mark(.downloads)
            #endif
            PerformanceIntervals.shared.finish(.downloads, .success)
        }
        .task(id: UsageKey(profile: store.activeProfile, states: store.items.mapValues { $0.manifest.state })) {
            await measureUsage()
        }
        .onChange(of: store.activeProfile) { pendingDeletion = nil }
        .alert("downloads.deleteAll.confirm.title", isPresented: Binding(
            get: { pendingDeletion != nil && pendingDeletion == store.activeProfile },
            set: { if !$0 { pendingDeletion = nil } }
        ), presenting: pendingDeletion) { profile in
            Button("downloads.deleteAll", role: .destructive) { Task { await deleteAll(profile) } }
            Button("common.cancel", role: .cancel) {}
        } message: { _ in
            Text("downloads.deleteAll.confirm.body \(store.items.count) \(usageText)")
        }
    }

    private var pageHeading: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                #if os(iOS)
                if let librarySelector {
                    librarySelector.titleMenu(String(localized: "library.mobile.downloads"))
                } else {
                    Text("tab.downloads").font(.largeTitle.bold())
                }
                #else
                Text("tab.downloads").font(.largeTitle.bold())
                #endif

                if !store.items.isEmpty, !usageText.isEmpty {
                    Text("downloads.footer.usage \(usageText)")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 0)
            if !store.items.isEmpty {
                Menu {
                    Button("downloads.deleteAll", role: .destructive) { pendingDeletion = store.activeProfile }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .menuIndicator(.hidden)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel(Text("player.moreOptions"))
            }
        }
    }

    /// Changes when an item arrives, leaves or finishes, not on progress.
    private struct UsageKey: Equatable {
        let profile: ProfileKey?
        let states: [String: DownloadState]
    }

    private func measureUsage() async {
        guard let profile = store.activeProfile, !store.items.isEmpty else { usage = nil; return }
        // Coalesce a burst of queue changes when a season is added or removed.
        try? await Task.sleep(for: .milliseconds(100))
        guard !Task.isCancelled, store.activeProfile == profile,
              let result = await store.profileUsage(serverID: profile.serverID, userID: profile.userID),
              !Task.isCancelled, store.activeProfile == profile else { return }
        usage = (profile, result.bytes.formatted(.byteCount(style: .file)))
    }

    private func deleteAll(_ profile: ProfileKey) async {
        await DownloadCleanup.perform(.profile(serverID: profile.serverID, userID: profile.userID),
                                      store: store, manager: dependencies.downloadManager)
    }
}

struct DownloadShelf<Content: View>: View {
    let title: Text
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MediaRowHeading(title: title)
            LazyVStack(spacing: 8, content: content)
        }
    }
}

struct DownloadShelfTile: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.Theme.restFillFaint, in: .rect(cornerRadius: 16))
    }
}

struct DownloadedTitleLink: View {
    let item: DownloadedItem

    var body: some View {
        DownloadShelfLink(ids: [item.id]) {
            OfflineDetailView(item: item)
        } label: {
            DownloadRow(item: item)
        }
    }
}

private struct DownloadShelfLink<Destination: View, Label: View>: View {
    let ids: [String]
    @ViewBuilder let destination: () -> Destination
    @ViewBuilder let label: () -> Label

    var body: some View {
        DownloadShelfRow(ids: ids) {
            NavigationLink {
                destination().themedNavigationDestination().detailCoverPush(hidesTabBar: false)
            } label: {
                label().frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}

struct DownloadShelfRow<Content: View>: View {
    let ids: [String]
    @ViewBuilder let content: () -> Content
    @Environment(\.dependencies) private var dependencies

    var body: some View {
        HStack(spacing: 8) {
            content()

            Menu {
                Button("downloads.action.remove", systemImage: "trash", role: .destructive) {
                    dependencies.downloadManager?.request(.cancel, itemIDs: ids)
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 36, height: 36)
            }
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .foregroundStyle(.secondary)
            .accessibilityLabel(Text("player.moreOptions"))
        }
        .modifier(DownloadShelfTile())
    }
}

/// One download: artwork, title, rung, size and state. With `showsControls` (a download in
/// progress) it carries pause, resume or retry and cancel as buttons, and a tap on the row does the
/// first of them, so nothing hides behind the long-press (upstream #202).
struct DownloadRow: View {
    let item: DownloadedItem
    var showsControls = false
    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        let state = DownloadButtonState.from(item, liveProgress: dependencies.downloadManager?.liveProgress[item.id])
        if showsControls, let manager = dependencies.downloadManager {
            let primary = DownloadPrimaryAction(itemID: item.id, state: state, manager: manager, dependencies: dependencies)
            HStack(spacing: 8) {
                if let primary {
                    Button(action: primary.perform) { content(state: state) }
                        .buttonStyle(.plain)
                } else {
                    content(state: state)
                }
                controls(primary: primary, manager: manager)
            }
            .contextMenu { DownloadMenuActions(itemID: item.id, state: state, manager: manager) }
        } else {
            content(state: state)
        }
    }

    private func content(state: DownloadButtonState) -> some View {
        let width: CGFloat = sizeClass == .compact ? 92 : 128
        return HStack(spacing: 12) {
            LocalArtwork(url: item.artworkURL(.thumb) ?? item.artworkURL(.backdrop) ?? item.artworkURL(.poster))
                .frame(width: width, height: width * 9 / 16)
                .clipShape(RoundedRectangle(cornerRadius: ArtworkCorner.radius))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).lineLimit(2)
                Text(caption(state: state)).font(.caption).foregroundStyle(.secondary)
                if case .downloading(let fraction) = state {
                    ProgressView(value: fraction ?? 0)
                }
                if item.manifest.state == .missingOnServer {
                    Text("downloads.missingOnServer").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if item.manifest.progress.played {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
            }
        }
        .contentShape(Rectangle())
    }

    private func controls(primary: DownloadPrimaryAction?, manager: DownloadManager) -> some View {
        HStack(spacing: 4) {
            if let primary {
                Button(action: primary.perform) {
                    Image(systemName: primary.systemImage).font(.title2).frame(width: 44, height: 44)
                }
                .accessibilityLabel(Text(primary.titleKey))
            }
            // A menu, not a bare button: cancelling deletes what has arrived so far.
            Menu {
                Button("downloads.action.cancel", role: .destructive) {
                    manager.request(.cancel, itemIDs: [item.id])
                }
            } label: {
                Image(systemName: "xmark.circle").font(.title2).frame(width: 44, height: 44)
            }
            .accessibilityLabel(Text("downloads.action.cancel"))
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .tint(.primary)
    }

    private var title: String {
        let snapshot = item.snapshot.item
        let policy = dependencies.spoilerPolicy(userID: appState.activeUser?.id)
        guard let name = policy.visibleTitle(of: snapshot) else { return policy.displayName(of: snapshot) }
        guard snapshot.seriesId != nil, let index = snapshot.indexNumber else { return name }
        return "\(index). \(name)"
    }

    private func caption(state: DownloadButtonState) -> String {
        let quality = item.manifest.quality.shortLabel
        switch state {
        case .downloaded:
            return "\(quality) · \(item.manifest.receivedBytes.formatted(.byteCount(style: .file)))"
        case .failed:
            return item.manifest.failure?.message ?? String(localized: String.LocalizationValue(state.titleKey))
        default:
            return "\(quality) · \(String(localized: String.LocalizationValue(state.titleKey)))"
        }
    }
}

private struct SeriesRow: View {
    let series: DownloadsGrouping.Series

    var body: some View {
        let episodes = series.seasons.flatMap(\.episodes)
        HStack(spacing: 12) {
            LocalArtwork(url: episodes.first?.artworkURL(.seriesPoster) ?? episodes.first?.artworkURL(.poster))
                .frame(width: 54, height: 80)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 4) {
                Text(series.name).font(.headline)
                Text(episodes.map(\.manifest.receivedBytes).reduce(0, +).formatted(.byteCount(style: .file)))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// A downloaded image, read off the disk once and kept: rows re-render on every progress tick.
struct LocalArtwork: View {
    let url: URL?

    private static let cache = NSCache<NSURL, PlatformImage>()

    private static func image(at url: URL) -> PlatformImage? {
        if let cached = cache.object(forKey: url as NSURL) { return cached }
        guard let image = PlatformImage(contentsOfFile: url.path) else { return nil }
        cache.setObject(image, forKey: url as NSURL)
        return image
    }

    var body: some View {
        if let url, let image = Self.image(at: url) {
            Image(platformImage: image).resizable().aspectRatio(contentMode: .fill)
        } else {
            Rectangle().fill(Color.Theme.restFill)
        }
    }
}
#endif
