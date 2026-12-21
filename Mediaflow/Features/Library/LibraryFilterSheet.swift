import SwiftUI

/// The library grid's filter menu (upstream #252): the groups, and one group's checklist. Edits the
/// grid's draft; the grid applies it when the panel closes. Menu on tvOS (and the back button
/// elsewhere) leaves a checklist for the groups, and the groups for the grid.
struct LibraryFilterSheet: View {
    @Binding var selection: LibraryFilterSelection
    let groups: [LibraryFilterGroup]
    let facets: LibraryFacets?
    let isLoadingFacets: Bool
    let tintColor: Color
    var fixedHeight = false

    @State private var openGroup: LibraryFilterGroup?
    #if os(tvOS)
    // Keep the option closures stable while focus moves. Selection is read by each visible row.
    @State private var groupOptions: [Option] = []
    #endif
    @FocusState private var focusedRow: String?
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.dismiss) private var dismiss
    private var isCompact: Bool { hSizeClass == .compact }

    var body: some View {
        VStack(spacing: isCompact ? 20 : 36) {
            header
            if let openGroup {
                checklist(for: openGroup)
                    .id(openGroup)
            } else {
                scrollPage {
                    if !selection.isEmpty {
                        actionRow(id: "clear-all", title: String(localized: "library.filter.clearAll")) {
                            selection = LibraryFilterSelection()
                        }
                    }
                    ForEach(groups) { group in
                        groupRow(group)
                    }
                    if isLoadingFacets {
                        #if os(iOS)
                        MobileLoadingArtwork()
                            .frame(width: 94, height: 7)
                            .clipShape(Capsule())
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(Text("catalog.request.loadingTitle"))
                            .padding(.top, 8)
                        #else
                        ProgressView()
                            .padding(.top, 8)
                        #endif
                    }
                }
            }
        }
        .padding(isCompact ? 24 : 80)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // tvOS gets its card from the menu cover; a second material here would stack two.
        #if os(iOS)
        .background(.thinMaterial)
        #endif
        .onAppear { focusedRow = groups.first.map(groupRowID) }
        // Deeper than the cover's own Menu handler, so it wins while a checklist is open. Only
        // then: installed on the groups page too, it swallowed the press that closes the panel.
        .onExitCommandIfEnabled(openGroup != nil) {
            if let group = openGroup { close(group) }
        }
        #if os(iOS)
        .presentationDetents(fixedHeight ? [.large] : [.medium, .large])
        .presentationContentInteraction(fixedHeight ? .scrolls : .automatic)
        #endif
    }

    private func scrollPage<Rows: View>(@ViewBuilder rows: () -> Rows) -> some View {
        ScrollView {
            LazyVStack(spacing: isCompact ? 12 : 16, content: rows)
                .frame(maxWidth: 760)
                .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private func checklist(for group: LibraryFilterGroup) -> some View {
        #if os(tvOS)
        // Upstream #252. A lazy stack makes downward focus search visit thousands of offscreen rows.
        // List limits that search to visible cells. The panel still draws its own focus and selection.
        let list = List {
            ForEach(groupOptions) { option in
                optionRow(option)
                    .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
        .scrollEdgeEffectHidden()
        .frame(maxWidth: 760)
        .onChange(of: facets) { _, _ in groupOptions = options(for: group) }
        if #available(tvOS 27, *) {
            list.listRowSpacing(0)
        } else {
            list
        }
        #else
        scrollPage {
            ForEach(options(for: group)) { option in
                optionRow(option)
            }
        }
        #endif
    }

    @ViewBuilder
    private var header: some View {
        HStack(spacing: 16) {
            #if !os(tvOS)
            if let group = openGroup {
                Button { close(group) } label: {
                    Image(systemName: "chevron.backward")
                        .font(.title3.weight(.semibold))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("common.back"))
            }
            #endif
            Group {
                if let openGroup {
                    Text(openGroup.localizedTitle)
                } else {
                    Text("library.filter.title")
                }
            }
            .font(isCompact ? .title3 : .title2)
            .fontWeight(.semibold)
            #if os(iOS)
            if fixedHeight {
                Spacer(minLength: 8)
                Button("common.done") { dismiss() }
                    .font(.body.weight(.semibold))
            }
            #endif
        }
    }

    private func open(_ group: LibraryFilterGroup) {
        let rows = options(for: group)
        #if os(tvOS)
        groupOptions = rows
        #endif
        openGroup = group
        focus(rows.first?.id)
    }

    /// Back to the groups, with focus on the group just left.
    private func close(_ group: LibraryFilterGroup) {
        openGroup = nil
        #if os(tvOS)
        groupOptions = []
        #endif
        focus(groupRowID(group))
    }

    /// The page swap rebuilds the rows, and an assignment made in the same turn is dropped: focus
    /// fell to the first row, which on the way back is Clear All. One turn later it sticks.
    private func focus(_ id: String?) {
        Task { focusedRow = id }
    }

    private func groupRowID(_ group: LibraryFilterGroup) -> String { "group-\(group.rawValue)" }

    // MARK: - Rows

    private func groupRow(_ group: LibraryFilterGroup) -> some View {
        let id = groupRowID(group)
        let isFocused = focusedRow == id
        return HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(group.localizedTitle)
                    .font(.body)
                    .fontWeight(.medium)
                Text(summary(for: group))
                    .font(.caption)
                    .lineLimit(1)
                    .opacity(0.75)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.forward")
                .font(.body)
                .opacity(0.6)
        }
        .libraryPanelRow(isFocused: isFocused, tint: tintColor, compact: isCompact)
        .focused($focusedRow, equals: id)
        .stableTap(isFocused: isFocused) { open(group) }
    }

    private func optionRow(_ option: Option) -> some View {
        let isFocused = focusedRow == option.id
        let isOn = option.isOn(selection)
        return HStack(spacing: 16) {
            Text(option.title)
                .font(.body)
                .fontWeight(.medium)
                .lineLimit(1)
            Spacer(minLength: 0)
            if isOn {
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
            }
        }
        .libraryPanelRow(isFocused: isFocused, tint: tintColor, compact: isCompact)
        .focused($focusedRow, equals: option.id)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .stableTap(isFocused: isFocused) { option.toggle(&selection) }
    }

    private func actionRow(id: String, title: String, action: @escaping () -> Void) -> some View {
        let isFocused = focusedRow == id
        return HStack {
            Text(title)
                .font(.body)
                .fontWeight(.medium)
            Spacer(minLength: 0)
            Image(systemName: "xmark")
                .font(.body)
        }
        .libraryPanelRow(isFocused: isFocused, tint: tintColor, compact: isCompact)
        .focused($focusedRow, equals: id)
        .stableTap(isFocused: isFocused) {
            action()
            focus(groups.first.map(groupRowID))
        }
    }

    // MARK: - Content

    /// What is picked in a group, in list order, or "Any". The facet groups read the lists
    /// directly: a library can carry thousands of studios, and this runs per row per redraw.
    private func summary(for group: LibraryFilterGroup) -> String {
        let picked: [String]
        switch group {
        case .genres: picked = (facets?.genres ?? []).filter(selection.genres.contains)
        case .parentalRatings: picked = (facets?.officialRatings ?? []).filter(selection.officialRatings.contains)
        case .studios: picked = (facets?.studios ?? []).filter(selection.studios.contains)
        case .years: picked = (facets?.years ?? []).filter(selection.years.contains).map(String.init)
        case .audioLanguages:
            picked = (facets?.audioLanguages ?? []).filter { selection.audioLanguages.contains($0.value) }.map(\.name)
        case .subtitleLanguages:
            picked = (facets?.subtitleLanguages ?? []).filter { selection.subtitleLanguages.contains($0.value) }.map(\.name)
        case .filters, .features, .videoType, .seriesStatus:
            picked = options(for: group).filter { $0.isOn(selection) }.map(\.title)
        }
        guard !picked.isEmpty else { return String(localized: "library.filter.any") }
        return picked.joined(separator: ", ")
    }

    struct Option: Identifiable {
        let id: String
        let title: String
        let isOn: (LibraryFilterSelection) -> Bool
        let toggle: (inout LibraryFilterSelection) -> Void
    }

    private func options(for group: LibraryFilterGroup) -> [Option] {
        switch group {
        case .filters:
            return LibraryStateFilter.allCases.map { value in
                Option(id: "state-\(value.rawValue)", title: Self.localized(value.titleKey),
                       isOn: { $0.states.contains(value) }, toggle: { $0.states.formSymmetricDifference([value]) })
            }
        case .features:
            return LibraryFeatureFilter.allCases.map { value in
                Option(id: "feature-\(value.rawValue)", title: Self.localized(value.titleKey),
                       isOn: { $0.features.contains(value) }, toggle: { $0.features.formSymmetricDifference([value]) })
            }
        case .videoType:
            return LibraryVideoTypeFilter.allCases.map { value in
                Option(id: "video-\(value.rawValue)", title: value.label,
                       isOn: { $0.videoTypes.contains(value) }, toggle: { $0.toggle(value) })
            }
        case .seriesStatus:
            return LibrarySeriesStatusFilter.allCases.map { value in
                Option(id: "status-\(value.rawValue)", title: Self.localized(value.titleKey),
                       isOn: { $0.seriesStatus.contains(value) }, toggle: { $0.seriesStatus.formSymmetricDifference([value]) })
            }
        case .genres:
            return names(facets?.genres, prefix: "genre", keyPath: \.genres)
        case .parentalRatings:
            return names(facets?.officialRatings, prefix: "rating", keyPath: \.officialRatings)
        case .studios:
            return names(facets?.studios, prefix: "studio", keyPath: \.studios)
        case .years:
            return (facets?.years ?? []).map { year in
                Option(id: "year-\(year)", title: String(year),
                       isOn: { $0.years.contains(year) }, toggle: { $0.years.formSymmetricDifference([year]) })
            }
        case .audioLanguages:
            return languages(facets?.audioLanguages, prefix: "audio", keyPath: \.audioLanguages)
        case .subtitleLanguages:
            return languages(facets?.subtitleLanguages, prefix: "subtitle", keyPath: \.subtitleLanguages)
        }
    }

    private func names(
        _ values: [String]?, prefix: String, keyPath: WritableKeyPath<LibraryFilterSelection, Set<String>>
    ) -> [Option] {
        (values ?? []).map { name in
            Option(id: "\(prefix)-\(name)", title: name,
                   isOn: { $0[keyPath: keyPath].contains(name) },
                   toggle: { $0[keyPath: keyPath].formSymmetricDifference([name]) })
        }
    }

    private func languages(
        _ values: [LanguageFacet]?, prefix: String, keyPath: WritableKeyPath<LibraryFilterSelection, Set<String>>
    ) -> [Option] {
        (values ?? []).map { language in
            Option(id: "\(prefix)-\(language.value)", title: language.name,
                   isOn: { $0[keyPath: keyPath].contains(language.value) },
                   toggle: { $0[keyPath: keyPath].formSymmetricDifference([language.value]) })
        }
    }

    private static func localized(_ key: String) -> String {
        String(localized: String.LocalizationValue(key))
    }
}
