#if os(tvOS)
import MediaflowAI
import SwiftUI

/// Text-only metrics need their own focus stops so the remote can reveal
/// the last measurement even when there is no feedback-reset action.
struct TVAssistantDiagnosticRow<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @FocusState private var focused: Bool

    var body: some View {
        content()
            .font(.subheadline)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 68, alignment: .leading)
            .padding(.horizontal, 22)
            .padding(.vertical, 6)
            .tvSettingsRowFocus(.row, isFocused: focused)
            .focusableSurface()
            .focused($focused)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("home.assistant.diagnostics.row")
    }
}

struct TVHomeAssistantSection: View {
    let isShown: Bool
    let profile: ProfileKey
    let search: MobileAssistantSearch
    let loadSuggestions: MobileAssistantSearch.Loader
    let imageURL: (JellyfinItem) -> URL?
    let onSelect: (JellyfinItem) -> Void

    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focus: Control?
    @State private var isVisible = false
    @State private var panel: Panel?
    @State private var returnFocus: Control?

    private enum Control: Hashable { case mood, find, suggestion, similar, dislike, help, watchlist, close, diagnostics }
    private enum Panel: String, Identifiable {
        case mood, help, diagnostics
        var id: String { rawValue }
    }

    private let actionHeight: CGFloat = 66
    private var isCurrentProfile: Bool { search.profile == profile }
    private var isSearching: Bool { isCurrentProfile && search.searching }
    private var suggestion: JellyfinItem? { isCurrentProfile ? search.suggestion : nil }
    private var viewingRequest: AssistantViewingRequest { isCurrentProfile ? search.viewingRequest : .init() }
    private var canReset: Bool { isCurrentProfile && search.canReset && !isSearching }
    private var animatesInvitation: Bool { isShown && isVisible && !reduceMotion && scenePhase == .active }

    var body: some View {
        section
            .fullScreenCoverCompat(item: $panel, onDismiss: restoreFocus, content: presentation)
    }

    private var section: some View {
        VStack(alignment: .leading, spacing: 22) {
            MediaRowHeading(title: Text(MobileHomeSection.assistant.title), subtitle: MobileHomeSection.assistant.subtitle)
            moodButton
                .frame(maxWidth: .infinity, alignment: .leading)
                .focusSection()
            banner
            if let suggestion { actions(for: suggestion) }
            else if AssistantModelStore.shared.showsSearchDiagnostics {
                diagnosticsButton
            }
        }
        .padding(.leading, LayoutMetrics.tv.rowLeading(shellPaysLeading: shellPaysLeading))
        .padding(.trailing, LayoutMetrics.tv.rowInset)
        .tint(.primary)
        .focusSection()
        .onScrollVisibilityChange(threshold: 0.2) { isVisible = $0 }
        .onChange(of: suggestion?.originKey) { _, next in
            guard next != nil, isShown, isVisible, panel == nil, focus == .find else { return }
            focus = .suggestion
        }
    }

    @ViewBuilder private func presentation(_ destination: Panel) -> some View {
        switch destination {
        case .mood:
            TVAssistantViewingRequest(current: viewingRequest) { request in
                returnFocus = .find
                search.submit(request, for: profile, load: loadSuggestions)
            }
            .themedPresentationBackground()
        case .help:
            TVSettingsPage(title: Text("home.mobile.assistant.help.title"), onClose: { panel = nil }) {
                VStack(alignment: .leading, spacing: 22) { AssistantHelpContent() }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("home.assistant.help.details")
            .themedPresentationBackground()
            .onExitCommand { panel = nil }
        case .diagnostics:
            let reset: (() -> Void)? = canReset ? { resetFromDiagnostics() } : nil
            TVSettingsPage(title: Text("home.mobile.assistant.diagnostics.title"), onClose: { panel = nil }) {
                MobileAssistantDiagnostics(batch: isCurrentProfile ? search.result : nil, isExpanded: .constant(true),
                                           resetFeedback: reset, metrics: isCurrentProfile ? search.metrics : nil,
                                           searching: isSearching, selectedModel: AssistantModelStore.shared.effectiveModel)
            }
            .themedPresentationBackground()
            .onExitCommand { panel = nil }
        }
    }

    private var moodButton: some View {
        Button {
            present(.mood, returningTo: .mood)
        } label: {
            HStack(spacing: 12) {
                Label("home.mobile.assistant.viewing.mood", systemImage: "slider.horizontal.3")
                    .fixedSize(horizontal: true, vertical: false)
                if !viewingRequest.isEmpty {
                    let summary = viewingRequest.moods.isEmpty ? viewingRequest.text
                        : viewingRequest.moods.map(\.localizedViewingLabel).joined(separator: " · ")
                    Text(verbatim: summary).opacity(0.75).lineLimit(1)
                }
            }
            .padding(.horizontal, 24)
            .frame(minHeight: actionHeight)
            .tvIconButtonFace(isFocused: focus == .mood, response: .inline.flat)
        }
        .tvIconButtonStyle()
        .font(.subheadline)
        .focused($focus, equals: .mood)
        .onMoveCommand { direction in
            if direction == .down { focus = suggestion == nil ? .find : .suggestion }
        }
        .accessibilityIdentifier("home.assistant.viewingRequest")
    }

    private var banner: some View {
        Color.clear
            .containerRelativeFrame(.vertical) { height, _ in max(310, height * 0.34) }
            .overlay {
                if let suggestion {
                    suggestionContent(suggestion)
                } else {
                    invitation
                }
            }
            .background {
                HomeAssistantArtwork(animates: suggestion == nil && animatesInvitation)
                    .clipShape(.rect(cornerRadius: 22))
            }
            .foregroundStyle(.white)
    }

    private var invitation: some View {
        Button {
            guard !isSearching else { return }
            if isCurrentProfile, search.messageKey == "home.mobile.assistant.feedback.empty" {
                search.reset(for: profile, load: loadSuggestions)
            } else {
                search.start(for: profile, load: loadSuggestions)
            }
        } label: {
            HomeAssistantInvitation(isSearching: isSearching, animates: animatesInvitation && !search.paused, spacing: 15) {
                if !isSearching {
                    if isCurrentProfile, let message = search.invitationMessageKey {
                        Text(LocalizedStringKey(message))
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.82))
                    }
                    Text(findTitle)
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 34)
                        .frame(minHeight: actionHeight)
                        .tvIconButtonFace(color: .white, fill: .white.opacity(0.17), isFocused: focus == .find)
                }
            }
        }
        .tvIconButtonStyle()
        .focused($focus, equals: .find)
        .onMoveCommand { direction in
            if direction == .up { focus = .mood }
        }
        .accessibilityLabel(Text(isSearching ? HomeAssistantLoadingLabel.title : findTitle))
        .accessibilityIdentifier("home.assistant.find")
    }

    private var findTitle: LocalizedStringKey {
        return isCurrentProfile && search.messageKey == "home.mobile.assistant.feedback.empty"
            ? "home.mobile.assistant.feedback.reset" : "home.mobile.assistant.action"
    }

    private func suggestionContent(_ item: JellyfinItem) -> some View {
        GeometryReader { geometry in
            Button { onSelect(item) } label: {
                HomeAssistantWideSuggestion(item: item, imageURL: imageURL(item), profile: profile, size: geometry.size)
                    .clipShape(.rect(cornerRadius: 22))
            }
            .buttonStyle(GhostTileButtonStyle(cornerRadius: 22))
            .focused($focus, equals: .suggestion)
            .onMoveCommand { direction in
                if direction == .up { focus = .mood }
                if direction == .down { focus = .similar }
            }
            .accessibilityLabel(item.name)
            .accessibilityIdentifier("home.assistant.suggestion")
            .mediaContextMenu(for: item, open: onSelect)
        }
    }

    private func actions(for item: JellyfinItem) -> some View {
        HStack(spacing: 18) {
            reaction(.like, item: item, control: .similar)
            reaction(.dislike, item: item, control: .dislike)
            iconButton("info", title: "home.mobile.assistant.help.title", control: .help,
                       identifier: "home.assistant.help") { present(.help, returningTo: .help) }
            TitleWatchlistButton(item: item, profile: profile, compactIconSize: CGSize(width: 68, height: actionHeight))
                .focused($focus, equals: .watchlist)
            if AssistantModelStore.shared.showsSearchDiagnostics { diagnosticsButton }
            iconButton("xmark", title: "common.close", control: .close, identifier: "home.assistant.close") {
                focus = .find
                search.closeCard()
            }
        }
        .frame(maxWidth: .infinity)
        .foregroundStyle(.primary)
        .font(.subheadline)
        .focusSection()
        .onFocusMoveUp { focus = .suggestion }
    }

    private func reaction(_ reaction: AssistantReaction, item: JellyfinItem, control: Control) -> some View {
        Button {
            focus = .find
            search.react(reaction, to: item, for: profile, load: loadSuggestions)
        } label: {
            HomeAssistantReactionLabel(isLike: reaction == .like, height: actionHeight)
                .padding(.horizontal, 12)
                .tvIconButtonFace(isFocused: focus == control, response: .chip.flat)
        }
        .tvIconButtonStyle()
        .focused($focus, equals: control)
        .accessibilityIdentifier(reaction == .like ? "home.assistant.like" : "home.assistant.dislike")
    }

    private func iconButton(_ icon: String, title: LocalizedStringKey, control: Control, identifier: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.footnote.weight(.semibold))
                .frame(width: 68, height: actionHeight)
                .tvIconButtonFace(isFocused: focus == control)
        }
        .tvIconButtonStyle()
        .focused($focus, equals: control)
        .accessibilityLabel(Text(title))
        .accessibilityIdentifier(identifier)
    }

    private var diagnosticsButton: some View {
        Button {
            present(.diagnostics, returningTo: .diagnostics)
        } label: {
            Label("home.mobile.assistant.diagnostics.title", systemImage: "chart.bar.xaxis")
                .padding(.horizontal, 24)
                .frame(minHeight: actionHeight)
                .tvIconButtonFace(isFocused: focus == .diagnostics, response: .chip.flat)
        }
        .tvIconButtonStyle()
        .font(.subheadline)
        .focused($focus, equals: .diagnostics)
        .accessibilityIdentifier("home.assistant.diagnostics")
    }

    private func present(_ next: Panel, returningTo control: Control) {
        returnFocus = control
        panel = next
    }

    private func restoreFocus() {
        guard let target = returnFocus else { return }
        returnFocus = nil
        deferOnMain {
            guard isShown, panel == nil, returnFocus == nil else { return }
            focus = target == .find && suggestion != nil ? .suggestion : target
        }
    }

    private func resetFromDiagnostics() {
        returnFocus = .find
        panel = nil
        search.reset(for: profile, load: loadSuggestions)
    }
}

private struct TVAssistantViewingRequest: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedMood: AssistantMovieMood?
    @State private var moods: Set<AssistantMovieMood>
    @State private var details: String
    let submit: (AssistantViewingRequest) -> Void

    init(current: AssistantViewingRequest, submit: @escaping (AssistantViewingRequest) -> Void) {
        _moods = State(initialValue: Set(current.moods))
        _details = State(initialValue: current.text)
        self.submit = submit
    }

    var body: some View {
        TVSettingsPage(title: Text("home.mobile.assistant.viewing.title"), onClose: { dismiss() }) {
            Text("home.mobile.assistant.viewing.limit").foregroundStyle(.secondary)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16), count: 4), spacing: 18) {
                ForEach(AssistantMovieMood.choices, id: \.self) { mood in
                    moodButton(mood)
                }
            }
            .focusSection()

            VStack(alignment: .leading, spacing: 10) {
                Text("home.mobile.assistant.viewing.details").font(.headline)
                TextField("home.mobile.assistant.viewing.details", text: $details,
                          prompt: Text("home.mobile.assistant.viewing.example"))
                    .accessibilityIdentifier("home.assistant.viewingDetails")
                    .onChange(of: details) { _, value in
                        if value.count > AssistantViewingRequest.textLimit {
                            details = String(value.prefix(AssistantViewingRequest.textLimit))
                        }
                    }
                Text("home.mobile.assistant.viewing.serverNotice")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .focusSection()

            HStack(spacing: 24) {
                Button("common.cancel") { dismiss() }
                    .accessibilityIdentifier("home.assistant.viewingCancel")
                if !moods.isEmpty || !details.isEmpty {
                    Button("home.mobile.assistant.viewing.clear") {
                        moods.removeAll()
                        details = ""
                    }
                }
                Spacer()
                Button("home.mobile.assistant.viewing.submit") {
                    submit(AssistantViewingRequest(moods: moods, text: details))
                    dismiss()
                }
                .accessibilityIdentifier("home.assistant.viewingSubmit")
            }
            .buttonStyle(.glass)
            .focusSection()
        }
        .defaultFocus($focusedMood, .funny)
        .tint(.primary)
        .onExitCommand { dismiss() }
    }

    private func moodButton(_ mood: AssistantMovieMood) -> some View {
        let selected = moods.contains(mood)
        return Button {
            if selected {
                moods.remove(mood)
            } else if moods.count < AssistantViewingRequest.moodLimit {
                moods.insert(mood)
            }
        } label: {
            HStack(spacing: 8) {
                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
                Text(verbatim: mood.localizedViewingLabel)
            }
            .frame(maxWidth: .infinity, minHeight: 62)
        }
        .buttonStyle(.glass)
        .font(.subheadline)
        .foregroundStyle(.primary)
        .disabled(!selected && moods.count >= AssistantViewingRequest.moodLimit)
        .focused($focusedMood, equals: mood)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("home.assistant.mood.\(mood.rawValue)")
    }
}
#endif
