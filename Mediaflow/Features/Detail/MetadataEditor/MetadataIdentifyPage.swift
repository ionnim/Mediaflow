import SwiftUI

/// Identify: search the providers for the right title and apply one. The server then rewrites the
/// item from that match, so the editor closes and the page reloads.
struct MetadataIdentifyPage: View {
    @Bindable var model: MetadataEditorModel
    @State private var pendingMatch: MetadataMatch?
    let finish: (MetadataEditOutcome) -> Void

    @Environment(\.horizontalSizeClass) private var hSizeClass
    private var isCompact: Bool { hSizeClass == .compact }

    private enum Field { case name, year }
    @FocusState private var typing: Field?

    var body: some View {
        VStack(alignment: .leading, spacing: isCompact ? 14 : 22) {
            ScrollView {
                VStack(alignment: .leading, spacing: isCompact ? 14 : 22) {
                    Text("metadata.identify.hint")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    searchBar
                    Toggle(isOn: $model.replacesImages) {
                        Text("metadata.identify.replaceImages")
                        Text("metadata.identify.replaceImages.detail")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .disabled(model.isBusy)
                    if let error = model.identifyError {
                        Text(error)
                            .font(.callout)
                            .foregroundStyle(Color.Theme.destructive)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    results
                }
                .padding(.vertical, isCompact ? 4 : 16)
                .padding(.horizontal, isCompact ? 0 : 24)
            }
            #if os(iOS)
            .scrollDismissesKeyboard(.immediately)
            #endif
            Button("common.back", systemImage: "chevron.backward") { model.page = .fields }
                .buttonStyle(.glass)
                .tint(.primary)
                .disabled(model.isBusy)
        }
        .alert("metadata.identify.confirm", isPresented: Binding(
            get: { pendingMatch != nil },
            set: { if !$0 { pendingMatch = nil } }
        ), presenting: pendingMatch) { match in
            Button("metadata.identify.apply") {
                Task {
                    if let itemID = await model.apply(match) { finish(.matched(itemID: itemID)) }
                }
            }
            Button("common.cancel", role: .cancel) {}
        } message: { match in
            Text(verbatim: match.name)
        }
    }

    private var searchBar: some View {
        let layout = isCompact
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 20))
        return layout {
            TextField("metadata.identify.name", text: $model.searchName)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit(runSearch)
                .focused($typing, equals: .name)
                .metadataFieldSurface(isCompact: isCompact)
            TextField("metadata.field.year", text: $model.searchYear)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
                .focused($typing, equals: .year)
                .metadataFieldSurface(isCompact: isCompact)
                .frame(maxWidth: isCompact ? .infinity : 220)
            GlassActionButton(
                title: "metadata.identify.search",
                systemImage: "magnifyingglass",
                isProminent: true,
                isLoading: model.isSearching,
                action: runSearch
            )
            .disabled(model.isBusy || model.searchName.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    /// On a phone the keyboard covers most of the results, and the year's number pad has no key to
    /// close it, so a search puts it away.
    private func runSearch() {
        #if os(iOS)
        typing = nil
        #endif
        Task { await model.search() }
    }

    @ViewBuilder
    private var results: some View {
        if let matches = model.matches {
            if matches.isEmpty {
                Text("metadata.identify.noResults")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                LazyVStack(alignment: .leading, spacing: isCompact ? 10 : 16) {
                    ForEach(matches) { match in
                        MetadataMatchRow(match: match, isApplying: model.applyingMatchID == match.id) {
                            pendingMatch = match
                        }
                        .disabled(model.isBusy)
                    }
                }
            }
        }
    }
}

/// One provider result: its picture, name, year, source and a few lines of its synopsis.
private struct MetadataMatchRow: View {
    let match: MetadataMatch
    let isApplying: Bool
    let action: () -> Void

    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.horizontalSizeClass) private var hSizeClass
    private var posterWidth: CGFloat { hSizeClass == .compact ? 54 : 92 }

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            AsyncImage(url: match.imageURL) { image in
                image.resizable().aspectRatio(contentMode: .fill)
            } placeholder: {
                Rectangle().fill(Color.Theme.restFillFaint)
                    .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
            }
            .frame(width: posterWidth, height: posterWidth * 1.5)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.Theme.hairline, lineWidth: 1))

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(match.name)
                        .font(.callout)
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    if let year = match.year {
                        Text(verbatim: String(year))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                if let source = match.source {
                    Text(verbatim: source)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let overview = match.overview {
                    Text(verbatim: overview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            if isApplying {
                ProgressView()
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.primary.opacity(focused ? 0.18 : 0.06))
        )
        .contentShape(RoundedRectangle(cornerRadius: 16))
        .focusStroke(cornerRadius: 16, isFocused: focused)
        .focusableSurface(isEnabled)
        .focused($focused)
        .opacity(isEnabled || isApplying ? 1 : 0.5)
        .stableTap(isFocused: focused) {
            if isEnabled { action() }
        }
        .accessibilityAddTraits(.isButton)
    }
}

extension View {
    /// The field's own box on iOS and macOS. tvOS draws its text field as a capsule of its own, and
    /// a second box around it read as a frame inside a frame.
    func metadataFieldSurface(isCompact: Bool) -> some View {
        #if os(tvOS)
        self
        #else
        padding(isCompact ? 12 : 16)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.06)))
        #endif
    }
}
