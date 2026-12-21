import SwiftUI

/// What changed on the user's own requests since they last looked.
struct MyRequestsHintView: View {
    @Environment(\.dependencies) private var dependencies
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif

    let events: [MyRequestEvent]
    #if os(iOS) || os(tvOS)
    let premieres: [SeasonPremiere]
    @State private var failedSaves: Set<Int> = []
    @State private var selectedDetail: NoticeDetail?
    @State private var openingItemID: String?
    @State private var libraryUnavailable = false
    private enum NoticeDetail: Identifiable {
        case premiere(SeasonPremiere)
        case library(JellyfinItem)

        var id: String {
            switch self {
            case .premiere(let premiere): "premiere-\(premiere.id)"
            case .library(let item): "library-\(item.originKey)"
            }
        }
    }
    #if os(tvOS)
    @FocusState private var focusedCard: String?
    #endif
    #else
    let onWatch: (String) -> Void
    #endif
    let onDone: () -> Void

    #if os(tvOS)
    private let panelWidth: CGFloat = 790
    private let edgeInset: CGFloat = 40
    private let panelSpacing: CGFloat = 28
    private let posterWidth: CGFloat = 76
    private let accessorySize: CGFloat = 58
    #else
    private let panelWidth: CGFloat = 520
    private let edgeInset: CGFloat = 20
    private let panelSpacing: CGFloat = 20
    private let posterWidth: CGFloat = 56
    private let accessorySize: CGFloat = 44
    #endif

    private var ready: [MyRequestEvent] { events.filter { $0.kind == .available } }
    private var updates: [MyRequestEvent] { events.filter { $0.kind != .available } }
    private var availabilityColor: Color {
        colorScheme == .dark ? .green : Color(red: 0.1, green: 0.46, blue: 0.28)
    }

    var body: some View {
        VStack(spacing: panelSpacing) {
            ViewThatFits(in: .vertical) {
                contents.fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    contents
                }
            }
            doneButton
        }
        .padding(.horizontal, edgeInset)
        .padding(.vertical, panelSpacing)
        .frame(maxWidth: panelWidth)
        #if os(tvOS)
        .frame(maxHeight: 780)
        #elseif os(iOS)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .presentationDetents(verticalSizeClass == .compact || dynamicTypeSize.isAccessibilitySize
            ? [.large] : [.height(preferredHeight), .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(.regularMaterial)
        #else
        .frame(idealWidth: 480, maxHeight: 650)
        #endif
        #if os(iOS) || os(tvOS)
        .task(id: openingItemID) {
            guard let id = openingItemID, let profile = dependencies.activeProfileKey else { return }
            let item = try? await dependencies.jellyfinItemService.getItemDetail(userID: profile.userID, itemID: id)
            guard !Task.isCancelled, openingItemID == id, profile == dependencies.activeProfileKey else { return }
            openingItemID = nil
            guard let item, item.id == id, !item.isVirtual else { libraryUnavailable = true; return }
            selectedDetail = .library(item)
        }
        .alert("watchlist.libraryUnavailable", isPresented: $libraryUnavailable) {
            Button("common.ok", role: .cancel) {}
        }
        // A visit to either detail keeps the panel, its scroll position and unread state.
        .detailCoverModal(item: $selectedDetail) { detail in
            Group {
                switch detail {
                case .premiere(let premiere):
                    let account = dependencies.watchlistRequestAccount
                    CatalogDetailView(media: premiere.media, onSeerrWatchlistChange: { saved in
                        dependencies.myRequestsWatcher.premieres.updateSeerrSave(saved, for: premiere, owner: account)
                    })
                case .library(let item):
                    DetailRouterView(item: item)
                }
            }
            #if os(iOS)
            .dismissesCoverFromLeadingEdge { selectedDetail = nil }
            #endif
        }
        #endif
    }

    #if os(iOS)
    private var preferredHeight: CGFloat {
        if !premieres.isEmpty {
            return min(678, 298 + CGFloat(premieres.count) * 186 + CGFloat(events.count) * 109)
        }
        let rows = CGFloat(min(events.count, 3))
        let hasTwoSections = !ready.isEmpty && !updates.isEmpty
        return min(654, 286 + 109 * rows + (hasTwoSections ? 34 : 0))
    }
    #endif

    private var contents: some View {
        VStack(spacing: panelSpacing) {
            heading
            if !ready.isEmpty { eventList(ready) }
            if !updates.isEmpty {
                VStack(alignment: .leading, spacing: 9) {
                    if !ready.isEmpty {
                        Text("catalog.notify.mine.panel.otherUpdates")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader)
                    }
                    eventList(updates)
                }
            }
            #if os(iOS) || os(tvOS)
            if !premieres.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    if !events.isEmpty {
                        Text(premiereHeading)
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                    }
                    ForEach(premieres) { premiere in premiereRow(premiere) }
                }
            }
            #endif
        }
    }

    private var heading: some View {
        let hasReady = !ready.isEmpty
        return VStack(spacing: 8) {
            Image(systemName: hasReady ? "checkmark" : "bell")
                .font(.title2.weight(.semibold))
                .frame(width: accessorySize + 10, height: accessorySize + 10)
                .foregroundStyle(hasReady ? availabilityColor : .secondary)
                .background((hasReady ? availabilityColor : Color.primary).opacity(0.12), in: .circle)
                .accessibilityHidden(true)
            Text(headingTitle)
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("myRequests.notice.title")
            if hasReady {
                Text("catalog.notify.mine.panel.inLibrarySubtitle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            #if os(iOS) || os(tvOS)
            if events.isEmpty && !premieres.isEmpty {
                Text("catalog.premiere.subtitle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            #endif
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
    }

    private var headingTitle: LocalizedStringKey {
        #if os(iOS) || os(tvOS)
        if events.isEmpty && !premieres.isEmpty { return premiereHeading }
        #endif
        return ready.isEmpty ? "catalog.notify.mine.panel.title" : "catalog.notify.mine.panel.inLibrary"
    }

    #if os(iOS) || os(tvOS)
    private var premiereHeading: LocalizedStringKey {
        premieres.count == 1 ? "catalog.premiere.title" : "catalog.premiere.plural"
    }

    private func premiereRow(_ premiere: SeasonPremiere) -> some View {
        let inbox = dependencies.myRequestsWatcher.premieres
        let account = dependencies.watchlistRequestAccount
        let saving = inbox.saving.contains(premiere.tmdbID)
        let saved = account.flatMap { try? dependencies.watchlistStore.state(for: $0.profile) }
            .map { inbox.isSaved(premiere, in: $0) } == true
        return VStack(spacing: 10) {
            noticeButton(id: premiere.id, action: {
                openingItemID = nil
                selectedDetail = .premiere(premiere)
            }) { focused in
                premiereTitle(premiere)
                    #if os(tvOS)
                    .padding(6)
                    .focusStroke(cornerRadius: 16, isFocused: focused)
                    #endif
            }
            .accessibilityIdentifier("seasonPremiere.detail.\(premiere.id)")
            HStack(spacing: 12) {
                Button {
                    guard let account, !inbox.saving.contains(premiere.tmdbID) else { return }
                    failedSaves.remove(premiere.tmdbID)
                    Task {
                        do {
                            try await dependencies.setSeasonPremiereSaved(!saved, notice: premiere, for: account)
                        } catch {
                            if dependencies.watchlistRequestAccount == account { failedSaves.insert(premiere.tmdbID) }
                        }
                    }
                } label: {
                    Label(saved ? "catalog.premiere.remove" : "watchlist.title",
                          systemImage: saved ? "bookmark.fill" : "bookmark")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 30)
                        .opacity(saving ? 0 : 1)
                        .overlay { if saving { ProgressView() } }
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
                .foregroundStyle(.primary)
                .accessibilityLabel(Text(saved ? "watchlist.remove" : "watchlist.add"))
                .accessibilityValue(saved ? Text("catalog.premiere.saved") : Text(""))
                .accessibilityHint(saved ? Text("") : Text("catalog.premiere.subtitle"))
                .accessibilityIdentifier(saved ? "seasonPremiere.remove.\(premiere.id)" : "seasonPremiere.save.\(premiere.id)")
                #if os(tvOS)
                TVTitleLinkButton(catalogLink: premiere.calendarEvent.titleLink, showsCalendar: true)
                #else
                ReleaseCalendarButton(release: premiere.calendarEvent, title: premiere.title)
                    .accessibilityIdentifier("seasonPremiere.calendar.\(premiere.id)")
                #endif
            }
            if failedSaves.contains(premiere.tmdbID) {
                Text("watchlist.saveError")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(Color.Theme.titleDetailCardFill, in: .rect(cornerRadius: 20))
    }

    private func premiereTitle(_ premiere: SeasonPremiere) -> some View {
        HStack(spacing: 12) {
            poster(path: premiere.posterPath, isSeries: true)
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: premiere.title)
                    .font(.headline)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                Text(String(format: String(localized: "catalog.premiere.seasonDate"),
                            premiere.season, premiere.day.formatted))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            detailAccessory
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
    #endif

    private var doneButton: some View {
        Button(action: onDone) {
            Text("catalog.notify.mine.panel.done")
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 30)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .foregroundStyle(.primary)
        #if os(tvOS)
        // Keep Done directly below the calendar for the remote's Down press.
        .frame(maxWidth: premieres.isEmpty ? 360 : .infinity)
        #else
        .frame(maxWidth: 360)
        #endif
        .accessibilityIdentifier("myRequests.notice.done")
    }

    private func eventList(_ events: [MyRequestEvent]) -> some View {
        LazyVStack(spacing: 10) {
            ForEach(events) { event in
                row(event)
            }
        }
    }

    private func row(_ event: MyRequestEvent) -> some View {
        Group {
            if event.kind == .available, let itemID = event.jellyfinItemID {
                #if os(iOS) || os(tvOS)
                noticeButton(id: event.id, action: { openingItemID = itemID }) { focused in
                    card(event, opensTitle: true, isFocused: focused)
                }
                #else
                Button { onWatch(itemID) } label: {
                    card(event, opensTitle: true)
                }
                .buttonStyle(.plain)
                #endif
            } else {
                card(event, opensTitle: false)
            }
        }
        .accessibilityIdentifier("myRequests.notice.event.\(event.id)")
    }

    #if os(iOS) || os(tvOS)
    private func noticeButton<Content: View>(id: String, action: @escaping () -> Void,
                                             @ViewBuilder label: (Bool) -> Content) -> some View {
        #if os(tvOS)
        Button(action: action) { label(focusedCard == id) }
            .buttonStyle(GridCardButtonStyle())
            .focused($focusedCard, equals: id)
        #else
        Button(action: action) { label(false) }.buttonStyle(.plain)
        #endif
    }
    #endif

    private var detailAccessory: some View {
        Image(systemName: "chevron.forward")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.primary)
            .frame(width: accessorySize, height: accessorySize)
            .glassEffect(.regular, in: .circle)
            .accessibilityHidden(true)
    }

    private func card(_ event: MyRequestEvent, opensTitle: Bool, isFocused: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20)
        return HStack(spacing: 12) {
            poster(path: event.posterPath, isSeries: event.mediaType == .tv)
            VStack(alignment: .leading, spacing: 5) {
                if let title = event.title, !title.isEmpty {
                    Text(verbatim: title)
                        .font(.headline)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                } else {
                    Text(event.mediaType == .tv ? "catalog.request.tv" : "catalog.request.movie")
                        .font(.headline)
                }
                Text(metadata(event))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if opensTitle {
                #if os(iOS) || os(tvOS)
                if openingItemID == event.jellyfinItemID {
                    ProgressView().frame(width: accessorySize, height: accessorySize)
                } else {
                    detailAccessory
                }
                #else
                detailAccessory
                #endif
            }
        }
        .padding(9)
        .background(isFocused ? Color.primary.opacity(0.15) : Color.Theme.titleDetailCardFill, in: shape)
        .focusStroke(shape, isFocused: isFocused)
        .contentShape(shape)
        .accessibilityElement(children: .combine)
    }

    private func poster(path: String?, isSeries: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9)
        let url = dependencies.seerrImageURLs.poster(path: path, size: .w342)
        return Color.Theme.titleDetailCardFill
            .frame(width: posterWidth, height: posterWidth * 1.5)
            .overlay {
                AsyncCachedImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Image(systemName: isSeries ? "tv" : "film")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(.primary.opacity(0.08)))
            .accessibilityHidden(true)
    }

    private func metadata(_ event: MyRequestEvent) -> String {
        guard event.kind == .available else { return event.statusText }
        let type = event.mediaType == .tv ? String(localized: "catalog.request.tv") : String(localized: "catalog.request.movie")
        if event.title == nil || event.title == "" {
            return event.seasonText ?? event.statusText
        }
        return [type, event.seasonText].compactMap { $0 }.joined(separator: " · ")
    }
}
