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
    let onWatch: (String) -> Void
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
    }

    #if os(iOS)
    private var preferredHeight: CGFloat {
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
            Text(hasReady ? "catalog.notify.mine.panel.inLibrary" : "catalog.notify.mine.panel.title")
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("myRequests.notice.title")
            if hasReady {
                Text("catalog.notify.mine.panel.inLibrarySubtitle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
    }

    private var doneButton: some View {
        Button(action: onDone) {
            Text("catalog.notify.mine.panel.done")
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 30)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .foregroundStyle(.primary)
        .frame(maxWidth: 360)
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
                #if os(tvOS)
                FocusableCard(action: { onWatch(itemID) }, exposesButtonSemantics: true) { isFocused in
                    card(event, opensTitle: true, isFocused: isFocused)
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

    private func card(_ event: MyRequestEvent, opensTitle: Bool, isFocused: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20)
        return HStack(spacing: 12) {
            poster(event)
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
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .frame(width: accessorySize, height: accessorySize)
                    .glassEffect(.regular, in: .circle)
                    .accessibilityHidden(true)
            }
        }
        .padding(9)
        .background(isFocused ? Color.primary.opacity(0.15) : Color.Theme.titleDetailCardFill, in: shape)
        .focusStroke(shape, isFocused: isFocused)
        .contentShape(shape)
        .accessibilityElement(children: .combine)
    }

    private func poster(_ event: MyRequestEvent) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9)
        let url = dependencies.seerrImageURLs.poster(path: event.posterPath, size: .w342)
        return Color.Theme.titleDetailCardFill
            .frame(width: posterWidth, height: posterWidth * 1.5)
            .overlay {
                AsyncCachedImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Image(systemName: event.mediaType == .tv ? "tv" : "film")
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
