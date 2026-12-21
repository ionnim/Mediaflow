import SwiftUI

/// A new guide window invalidates the available names, even while the menu
/// remains open. Use the same refresh policy for iPad and the remote picker.
private struct GuideGenreOptions<Content: View>: View {
    let genres: GuideGenreController
    let isActive: Bool
    @ViewBuilder let content: () -> Content

    private struct NamesRequest: Equatable {
        let controller: ObjectIdentifier
        let scope: GuideGenreFilter.Scope
        let revision: Int
        let isActive: Bool
    }

    var body: some View {
        let scope = genres.filter.scope
        Group {
            if isActive, scope == .now, !genres.hasExternalChannels {
                TimelineView(.everyMinute) { _ in content() }
            } else {
                content()
            }
        }
        .task(id: NamesRequest(controller: ObjectIdentifier(genres), scope: scope,
                               revision: genres.namesRevision, isActive: isActive)) {
            guard isActive, genres.hasExternalChannels else { return }
            await genres.loadNames(for: scope)
            guard scope == .now else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) }
                catch { return }
                await genres.loadNames(for: scope)
            }
        }
    }
}

#if os(iOS)
struct MobileGuideGenreMenu: View {
    let genres: GuideGenreController
    let channelIDs: Set<String>
    let isActive: Bool

    private var scope: GuideGenreFilter.Scope { genres.filter.scope }

    var body: some View {
        GuideGenreOptions(genres: genres, isActive: isActive) { menu }
    }

    private var menu: some View {
        let choices = genres.availableGenres(for: scope, channelIDs: channelIDs)
        return Menu {
            Picker("livetv.guide.genre.title", selection: Binding(
                get: { scope }, set: { newScope in apply { $0.scope = newScope } }
            )) {
                ForEach(GuideGenreFilter.Scope.allCases) { option in
                    Text(option.titleKey).tag(option)
                }
            }
            .pickerStyle(.inline)
            if genres.filter.isActive || choices?.isEmpty == false {
                Button("livetv.guide.genre.all") { apply { $0.genres = [] } }
                    .disabled(!genres.filter.isActive)
            }
            if let choices, !choices.isEmpty {
                ForEach(choices) { genre in
                    Button {
                        apply { $0.toggle(genre) }
                    } label: {
                        if genres.filter.isSelected(genre) {
                            Label { Text(verbatim: genre.name) } icon: { Image(systemName: "checkmark") }
                        } else {
                            Text(verbatim: genre.name)
                        }
                    }
                }
            } else if choices?.isEmpty == true {
                Text("livetv.guide.genre.empty")
            }
            if genres.error != nil {
                Button("home.retry") { Task { await genres.loadNames(for: scope) } }
            }
        } label: {
            HStack(spacing: 5) {
                Text("livetv.guide.genre.title").lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .modifier(LibraryGlassPill(isSelected: genres.filter.isActive))
        }
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        .accessibilityIdentifier("liveTV.guide.genres")
        .accessibilityValue(Text(verbatim: genres.filter.chipLabel ?? ""))
    }

    private func apply(_ update: (inout GuideGenreFilter) -> Void) {
        var filter = genres.filter
        update(&filter)
        Task { await genres.apply(filter) }
    }
}
#endif

/// Genre selection for the guide and the iPhone channel list (#182). Toggling a genre applies at
/// once, so the list behind the panel is already narrowed when it closes; several genres combine as
/// OR.
struct GuideGenrePicker: View {
    let genres: GuideGenreController
    let tint: Color
    var channelIDs: Set<String>? = nil

    @FocusState private var focusedRow: String?
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.scenePhase) private var scenePhase
    private var isCompact: Bool { hSizeClass == .compact }

    /// The row id for "All genres", which no EPG genre can collide with: names never start with a
    /// control character.
    private static let allRowID = "\u{1}all"

    private var scope: GuideGenreFilter.Scope { genres.filter.scope }

    var body: some View {
        VStack(spacing: isCompact ? 20 : 32) {
            Text("livetv.guide.genre.title")
                .font(isCompact ? .title3 : .title2)
                .fontWeight(.semibold)

            HStack(spacing: 16) {
                ForEach(GuideGenreFilter.Scope.allCases) { option in
                    scopeButton(option)
                }
            }

            GuideGenreOptions(genres: genres, isActive: scenePhase == .active) { content }
                .frame(maxWidth: 760, maxHeight: .infinity)
        }
        .padding(isCompact ? 24 : 80)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // tvOS gets its card from the menu cover; a second material here would stack two.
        #if os(iOS)
        .background(.thinMaterial)
        .presentationDetents([.medium, .large])
        #endif
    }

    @ViewBuilder
    private var content: some View {
        if let choices = genres.availableGenres(for: scope, channelIDs: channelIDs) {
            // A search or a favorites filter can hide every selected genre.
            // Keep "All genres" reachable in that state so the viewer can reset.
            if choices.isEmpty && !genres.filter.isActive && genres.error == nil {
                ContentUnavailableView("livetv.guide.genre.empty", systemImage: "tag.slash")
            } else {
                VStack(spacing: 16) {
                    // A failed match drops the selection; this says why the grid did not narrow.
                    if let error = genres.error {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Button("home.retry") { Task { await genres.loadNames(for: scope) } }
                    }
                    list(choices)
                }
            }
        } else if let error = genres.error, genres.loadingScope == nil {
            ContentUnavailableView {
                Label("livetv.loadFailed.title", systemImage: "tv.slash")
            } description: {
                Text(error)
            } actions: {
                Button("home.retry") { Task { await genres.loadNames(for: scope) } }
                if genres.filter.isActive {
                    Button("livetv.guide.genre.all") { apply { $0.genres = [] } }
                }
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func list(_ choices: [JellyfinGenre]) -> some View {
        ScrollView {
            LazyVStack(spacing: isCompact ? 12 : 16) {
                row(id: Self.allRowID, title: Text("livetv.guide.genre.all"),
                    isSelected: !genres.filter.isActive) {
                    apply { $0.genres = [] }
                }
                ForEach(choices) { genre in
                    row(id: genre.id, title: Text(verbatim: genre.name),
                        isSelected: genres.filter.isSelected(genre)) {
                        apply { $0.toggle(genre) }
                    }
                }
            }
            .padding(.vertical, 8)
        }
        .onAppear {
            focusedRow = choices.first(where: genres.filter.isSelected)?.id ?? Self.allRowID
        }
    }

    private func apply(_ update: (inout GuideGenreFilter) -> Void) {
        var next = genres.filter
        update(&next)
        Task { await genres.apply(next) }
    }

    private func row(id: String, title: Text, isSelected: Bool,
                     action: @escaping () -> Void) -> some View {
        let isFocused = focusedRow == id
        return HStack(spacing: 16) {
            title
                .font(.body)
                .fontWeight(.medium)
                .lineLimit(1)
            Spacer(minLength: 0)
            if isSelected {
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
            }
        }
        .padding(.horizontal, isCompact ? 18 : 32)
        .padding(.vertical, isCompact ? 14 : 22)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(isFocused ? focusFill : Color.primary.opacity(0.08))
        )
        .foregroundStyle(isFocused ? Color.black : Color.primary)
        .focusable(true)
        #if os(tvOS)
        .focusEffectDisabled()
        #endif
        .focused($focusedRow, equals: id)
        .stableTap(isFocused: isFocused, perform: action)
    }

    private var focusFill: Color {
        #if os(tvOS)
        .white
        #else
        tint
        #endif
    }

    private func scopeButton(_ option: GuideGenreFilter.Scope) -> some View {
        let id = "\u{1}scope.\(option.rawValue)"
        let isFocused = focusedRow == id
        let isOn = scope == option
        return Text(option.titleKey)
            .font(.callout)
            .fontWeight(.semibold)
            .lineLimit(1)
            #if os(tvOS)
            .modifier(LibraryGlassPill(isSelected: isOn))
            .focusResponse(.pill.flat, isFocused: isFocused)
            #else
            .foregroundStyle(isFocused ? Color.black : Color.primary)
            .padding(.horizontal, 24)
            .padding(.vertical, 10)
            .background(
                Capsule().fill(isFocused
                    ? AnyShapeStyle(tint)
                    : AnyShapeStyle(isOn ? tint.opacity(0.24) : Color.primary.opacity(0.08)))
            )
            .overlay(Capsule().strokeBorder(isOn ? tint : Color.clear, lineWidth: isFocused ? 0 : 2))
            #endif
            .focusable(true)
            #if os(tvOS)
            .focusEffectDisabled()
            #endif
            .focused($focusedRow, equals: id)
            .stableTap(isFocused: isFocused) {
                guard !isOn else { return }
                var next = genres.filter
                next.scope = option
                Task { await genres.apply(next) }
            }
    }
}

extension GuideGenreFilter.Scope {
    var titleKey: LocalizedStringKey {
        switch self {
        case .now: "livetv.guide.genre.scope.now"
        case .guide: "livetv.guide.genre.scope.guide"
        }
    }
}

extension GuideGenreFilter {
    /// The chip's label: the genre itself, or the first one and how many more.
    var chipLabel: String? {
        let sorted = Self.choices(from: genres.sorted()).map(\.name)
        guard let first = sorted.first else { return nil }
        let head = first.count > 18 ? String(first.prefix(17)) + "\u{2026}" : first
        return sorted.count == 1 ? head : "\(head) +\(sorted.count - 1)"
    }
}
