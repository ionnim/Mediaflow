import SwiftUI
#if os(iOS)
import UIKit
#endif

/// The whole request, in one panel: which seasons it covers, which Radarr/Sonarr options it carries,
/// and the single action that posts it.
///
/// It replaces a flow that was spread over two surfaces (upstream #132): the season selection sat
/// mid-page behind an "Add to request" chip, the confirmation sat in the page header, and one button
/// had to mean "take me to the seasons" on the first press and "submit" on the second. Selection and
/// confirmation are one screen now, and the page's season section went back to being a place to
/// browse episodes.
///
struct SeerrRequestSheet: View {
    let draft: SeerrRequestDraft
    let title: String
    let subtitle: String?
    /// Resolved by the page, which owns the Jellyfin ground-truth reconcile that turns a stale
    /// Seerr "available" into `.deleted`.
    let status: (Int) -> SeerrMediaStatus?
    let onSubmitted: (SeerrRequestDraft.Confirmation) -> Void
    let onCancel: () -> Void

    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState
    @FocusState private var submitIsFocused: Bool
    @State private var releaseMessage: String?

    private var queue: SeerrRequestQueue { dependencies.seerrQueue }
    private var count: Int { draft.mediaType == .tv ? draft.selectedSeasons.count : 1 }
    private var queued: [SeerrQueueSnapshot.Entry] { queue.queued(draft.mediaType, draft.tmdbID) }
    private var excluded: Set<Int> {
        Set(queued.flatMap { $0.seasons ?? [] } + queue.picks.filter {
            $0.body.mediaId == draft.tmdbID && $0.body.mediaType == .tv
        }.flatMap { $0.body.seasons ?? [] })
    }
    private var duplicate: Bool {
        draft.mediaType == .movie && (!queued.isEmpty || queue.picks.contains {
            $0.body.mediaType == .movie && $0.body.mediaId == draft.tmdbID
        })
    }
    private var incomplete: Bool {
        guard draft.mediaType == .tv, queue.snapshot?.partialRequestsEnabled == false else { return false }
        let missing = Set(draft.seasons.map(\.seasonNumber).filter { SeerrRequestDraft.isWorthRequesting(status($0)) })
        return draft.selectedSeasons != missing
    }
    private var canConfirm: Bool {
        queue.ready && !draft.isSubmitting && draft.canSubmit && !duplicate && !incomplete
    }

    var body: some View {
        SeerrRequestPanel(
            title: Text(verbatim: title),
            subtitle: subtitle.map { Text(verbatim: $0) },
            error: draft.error,
            prefersLargeSheet: draft.mediaType == .tv,
            isSubmitting: draft.isSubmitting,
            onCancel: onCancel
        ) {
            if duplicate { Text("queue.duplicate").font(.callout) }
            seasonSection
            QueueForecast(queue: queue, type: draft.mediaType, count: duplicate ? 0 : count, seasons: draft.seasonsPayload)
            SeerrRequestOptionsForm(options: draft.options)
            if queue.snapshot != nil {
                Button("queue.stage", systemImage: "plus.circle") {
                    guard canConfirm else { return }
                    queue.stage(draft.selection, title: title)
                    onCancel()
                }
                .tint(.primary)
                .disabled(!canConfirm)
            }
        } confirm: {
            SeerrRequestConfirmButton(
                title: submitTitle,
                systemImage: "tray.and.arrow.down",
                isLoading: draft.isSubmitting,
                action: submit
            )
            .focused($submitIsFocused)
            .disabled(!canConfirm)
        }
        .observingSeerrQueue()
        .onChange(of: excluded, initial: true) { _, value in draft.updateQueuedSeasons(value) }
        .onAppear {
            deferOnMain(by: 0.1) { submitIsFocused = true }
        }
        .onChange(of: appState.activeSeerrUser) { _, requester in
            draft.options.setRequester(requester)
        }
        .task {
            await draft.options.load(service: dependencies.seerrServiceConfigService, mediaType: draft.mediaType)
        }
        .task {
            await draft.checkSeasonReleases(service: dependencies.seerrMediaService, status: status)
            if !Task.isCancelled, let number = draft.preferredSeason {
                releaseMessage = draft.seasonReleases[number]?.requestBlock.map { ErrorText.user(for: $0) }
            }
        }
        .alert("catalog.request.release.title", isPresented: Binding(
            get: { releaseMessage != nil },
            set: { if !$0 { releaseMessage = nil } }
        )) {
            Button("common.ok", role: .cancel) {}
        } message: {
            if let releaseMessage { Text(verbatim: releaseMessage) }
        }
    }

    @ViewBuilder
    private var seasonSection: some View {
        if draft.mediaType == .tv, !draft.seasons.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                SettingsSectionHeader("catalog.seasons.title", topPadding: 0)

                if draft.isCheckingSeasonReleases {
                    ProgressView("catalog.request.seasonRelease.checking")
                        .padding(.vertical, 8)
                } else {
                    if draft.hasRequestableSeasons {
                        SeerrSeasonRow(
                            title: allSeasonsTitle,
                            status: nil,
                            isOn: draft.allSeasonsSelected,
                            toggle: {
                                if draft.allSeasonsSelected {
                                    draft.clearSelection()
                                } else {
                                    draft.selectAll()
                                }
                            }
                        )
                    }

                    ForEach(draft.seasons) { season in
                        let number = season.seasonNumber
                        let release = draft.seasonReleases[number] ?? .unconfirmed
                        let block = release.requestBlock
                        SeerrSeasonRow(
                            title: SeerrSeasonRow.seasonTitle(number),
                            status: status(number),
                            isOn: draft.isSelected(number),
                            isLocked: block != nil || excluded.contains(number),
                            note: excluded.contains(number) ? QueueText.text(queued.contains { $0.seasons?.contains(number) == true } ? "title" : "picked") : seasonNote(release),
                            toggle: {
                                guard !excluded.contains(number) else { return }
                                if let block {
                                    releaseMessage = ErrorText.user(for: block)
                                } else {
                                    draft.toggle(number)
                                }
                            }
                        )
                    }
                }
            }
        }
    }

    private func seasonNote(_ release: SeerrSeasonRelease) -> String? {
        switch release {
        case .airing(let finale?):
            return String(localized: "catalog.request.seasonRelease.airing \(finale.formatted(date: .long, time: .omitted))")
        case .airing(nil):
            return String(localized: "catalog.request.seasonRelease.airingUnknownFinale")
        default:
            return release.requestBlock.map { ErrorText.user(for: $0) }
        }
    }

    private var allSeasonsTitle: String {
        draft.allSeasonsSelected
            ? String(localized: "catalog.seasons.deselectAll", defaultValue: "Deselect all")
            : String(localized: "catalog.seasons.selectAll", defaultValue: "Select all")
    }

    /// Names the count, which is the feedback the old flow never gave, and the reason preselecting the
    /// missing seasons is safe: a wide selection cannot be submitted without being spelled out.
    private var submitTitle: LocalizedStringKey {
        if !queue.picks.isEmpty { return "queue.confirm" }
        if count > 0, queue.snapshot?.immediate(draft.mediaType, count: count) == 0 { return "queue.add" }
        guard draft.mediaType == .tv else { return "catalog.button.request" }
        switch draft.selectedSeasons.count {
        case 0: return "catalog.button.requestSeasons"
        case 1: return "catalog.request.submit.oneSeason"
        case let count: return "catalog.request.submit.seasons \(count)"
        }
    }

    private func submit() {
        Task {
            draft.options.setRequester(appState.activeSeerrUser)
            guard canConfirm else { return }
            if let result = await draft.confirm(queue: queue, service: dependencies.seerrRequestService) {
                onSubmitted(result)
            }
        }
    }
}

/// Keeps the confirmation reachable while the seasons and routing options scroll.
struct SeerrRequestPanel<Content: View, Confirm: View>: View {
    let title: Text
    var subtitle: Text? = nil
    var error: String? = nil
    var prefersLargeSheet = false
    let isSubmitting: Bool
    let onCancel: () -> Void
    @ViewBuilder let content: () -> Content
    @ViewBuilder let confirm: () -> Confirm

    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var vSizeClass
    @Environment(\.appState) private var appState
    @ScaledMetric(relativeTo: .body) private var adminPhoneHeight: CGFloat = 520
    #endif
    @State private var hasWideFooter = false

    // Inset the scroll content so the focus lift on Apple TV stays within the viewport.
    private var gutter: CGFloat { hSizeClass == .compact ? 20 : 36 }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                title
                    .font(hSizeClass == .compact ? .title2.bold() : .largeTitle.bold())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle {
                    subtitle
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, gutter)

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    content()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, gutter)
                .padding(.vertical, 6)
            }
            .scrollBounceBehavior(.basedOnSize)
            .focusSectionCompat()

            if let error {
                Text(verbatim: error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, gutter)
            }

            Divider().padding(.horizontal, gutter)
            footer
                .onGeometryChange(for: Bool.self) { $0.size.width >= 440 } action: { hasWideFooter = $0 }
                .padding(.horizontal, gutter)
        }
        .padding(.vertical, gutter)
        .frame(maxWidth: 800)
        #if os(tvOS)
        .background(Color.Theme.surfaceElevated, in: .rect(cornerRadius: 28))
        .overlay {
            RoundedRectangle(cornerRadius: 28).strokeBorder(Color.Theme.panelEdge)
                .allowsHitTesting(false)
        }
        .environment(\.colorScheme, .dark)
        .padding(.vertical, 60)
        .onExitCommand { if !isSubmitting { onCancel() } }
        #else
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .presentationBackground(Material.detailSheet)
        #if os(iOS)
        .presentationDetents(requestDetents)
        #else
        .presentationDetents([.large])
        #endif
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(isSubmitting)
        #endif
    }

    #if os(iOS)
    private var requestDetents: Set<PresentationDetent> {
        if prefersLargeSheet || dynamicTypeSize.isAccessibilitySize { return [.large] }
        if UIDevice.current.userInterfaceIdiom == .phone, appState.activeSeerrUser?.isAdmin == true {
            // Leave room for the folder row and the stacked actions on iPhone.
            return vSizeClass == .compact ? [.large] : [.height(adminPhoneHeight), .large]
        }
        return [.height(400), .large]
    }
    #endif

    private var footer: some View {
        let stacked = !hasWideFooter || dynamicTypeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 20))
        return layout {
            if !stacked { cancel }
            confirm()
            if stacked { cancel }
        }
        .frame(maxWidth: .infinity, alignment: stacked ? .center : .trailing)
    }

    private var cancel: some View {
        Button(action: onCancel) {
            Label("common.cancel", systemImage: "xmark")
                .foregroundStyle(.primary)
        }
        .buttonStyle(.glass)
        .tint(.primary)
        .disabled(isSubmitting)
    }
}

struct SeerrRequestConfirmButton: View {
    let title: LocalizedStringKey
    let systemImage: String
    var isLoading = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if isLoading {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                } else {
                    Image(systemName: systemImage)
                }
                Text(title)
            }
            .font(.body.weight(.semibold))
            .foregroundStyle(.primary)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .tint(.primary)
        .disabled(isLoading)
        .accessibilityLabel(Text(title))
    }
}
