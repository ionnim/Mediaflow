import SwiftUI

/// Admin-queue row: vs `SeerrRequestRow` it adds the requester name + action buttons and the row itself isn't a tap target (focus lands on individual action buttons).
struct SeerrRequestAdminRow: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    #if os(iOS)
    @Environment(\.usesMobileSettingsAppearance) private var usesMobileSettingsAppearance
    #endif

    let request: SeerrRequest
    let title: String?
    let year: String?
    let posterURL: URL?
    let onApprove: () -> Void
    let onEdit: () -> Void
    let onDecline: () -> Void
    let onDelete: () -> Void

    private var metrics: LayoutMetrics { LayoutMetrics.current(sizeClass) }
    private var isCompact: Bool { sizeClass == .compact }

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.rowVerticalPadding) {
            HStack(alignment: .center, spacing: metrics.itemSpacing) {
                poster
                requestDetails
            }
            actionRow
        }
        .padding(metrics.rowVerticalPadding)
        .background(cardFill, in: .rect(cornerRadius: 20))
    }

    private var requestDetails: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: resolvedTitle)
                    .font(metrics.listTitleFont.weight(.semibold))
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !dynamicTypeSize.isAccessibilitySize {
                    Text(verbatim: "#\(request.id)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            }
            if !metadata.isEmpty {
                Text(verbatim: metadata)
                    .font(metrics.listOverviewFont)
                    .foregroundStyle(.secondary)
            }
            if let requester = request.requestedBy {
                Text(String(
                    format: String(localized: "catalog.allRequests.requestedBy", defaultValue: "Requested by %@"),
                    requester.resolvedDisplayName
                ))
                .font(metrics.listOverviewFont)
                .foregroundStyle(.secondary)
            }
            SeerrEffectiveRequestBadge(request: request, usesSubtleStyle: true)
                .padding(.top, 2)
        }
        .accessibilityElement(children: .combine)
    }

    private var actionRow: some View {
        FlowLayout(spacing: 8) {
            if request.status == .pendingApproval {
                actionButton(
                    "catalog.allRequests.action.approve",
                    systemImage: "checkmark.circle.fill",
                    isProminent: true,
                    action: onApprove
                )
            }
            if request.status == .pendingApproval || request.status == .approved {
                actionButton(
                    "catalog.allRequests.action.edit",
                    systemImage: "slider.horizontal.3",
                    action: onEdit
                )
            }
            if request.status == .pendingApproval {
                actionButton(
                    "catalog.allRequests.action.decline",
                    systemImage: "xmark.circle",
                    action: onDecline
                )
            }
            actionButton(
                "catalog.allRequests.action.delete",
                systemImage: "trash",
                role: .destructive,
                action: onDelete
            )
        }
        #if os(tvOS)
        .focusSection()
        #endif
    }

    @ViewBuilder
    private func actionButton(
        _ title: LocalizedStringKey,
        systemImage: String,
        isProminent: Bool = false,
        role: ButtonRole? = nil,
        action: @escaping () -> Void
    ) -> some View {
        let showsLabel = !isCompact || isProminent || request.status != .pendingApproval
        let neutralFill: Color = colorScheme == .dark ? .white : .black
        let labelColor: Color = isProminent ? (colorScheme == .dark ? .black : .white)
            : (role == .destructive ? .red : .primary)
        let button = Button(role: role, action: action) {
            Group {
                if showsLabel {
                    Label(title, systemImage: systemImage)
                } else {
                    Image(systemName: systemImage)
                        .frame(minWidth: 24)
                }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(labelColor)
            .frame(minHeight: 32)
        }
        .buttonBorderShape(.capsule)
        .accessibilityLabel(Text(title))

        if isProminent {
            button.buttonStyle(.glassProminent).tint(neutralFill)
        } else {
            button.buttonStyle(.glass).tint(.primary)
        }
    }

    private var poster: some View {
        let shape = RoundedRectangle(cornerRadius: 10)
        return Color.Theme.titleDetailCardFill
            .frame(width: metrics.listPosterSize.width, height: metrics.listPosterSize.height)
            .overlay {
                AsyncCachedImage(url: posterURL) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Image(systemName: typeIcon).font(.title3).foregroundStyle(.secondary)
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(.primary.opacity(0.08)))
            .accessibilityHidden(true)
    }

    private var cardFill: Color {
        #if os(iOS)
        if usesMobileSettingsAppearance { return .clear }
        #endif
        return Color.Theme.titleDetailCardFill
    }

    private var metadata: String {
        [typeLabel, year, seasonsLabel].compactMap { $0 }.joined(separator: " · ")
    }

    private var seasonsLabel: String? {
        guard request.type == .tv, let seasons = request.seasons, !seasons.isEmpty else { return nil }
        let numbers = seasons.map(\.seasonNumber).sorted()
        if numbers.count == 1, let number = numbers.first {
            return String(format: String(localized: "catalog.allRequests.edit.season.format"), number)
        }
        let label = String(localized: "catalog.allRequests.seasonsLabel", defaultValue: "Seasons")
        return "\(label) \(numbers.map(String.init).joined(separator: ", "))"
    }

    private var typeIcon: String {
        switch request.type {
        case .movie: "film"
        case .tv: "tv"
        case .person, .unknown: "person"
        }
    }

    private var typeLabel: String? {
        switch request.type {
        case .movie: String(localized: "catalog.request.movie", defaultValue: "Movie")
        case .tv:    String(localized: "catalog.request.tv", defaultValue: "Series")
        case .person, .unknown: nil
        }
    }

    private var resolvedTitle: String {
        if let title, !title.isEmpty { return title }
        switch request.type {
        case .movie: return String(localized: "catalog.request.placeholder.movie", defaultValue: "Movie")
        case .tv:    return String(localized: "catalog.request.placeholder.tv", defaultValue: "Series")
        case .person, .unknown: return "#\(request.id)"
        }
    }
}
