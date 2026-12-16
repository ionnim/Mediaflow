import SwiftUI
import AetherEngine

// MARK: - Pill label

extension TrackPickSelection {
    /// What the Audio & Subtitles pill says: the picked audio, the picked subtitle, or "Automatic"
    /// when the player will decide. It never names a track the viewer did not pick, because the page
    /// cannot know what the player's automatic choice will be without the engine's own track list.
    func pillSubtitle(for item: JellyfinItem, source: MediaSource?) -> String {
        guard let pick = resolved(for: item, source: source) else {
            return String(localized: "detail.tracks.automatic")
        }
        let streams = source?.mediaStreams ?? []
        var parts: [String] = []
        if let audio = pick.audio, let stream = streams.first(where: { $0.index == audio.streamIndex }) {
            parts.append(TrackDisplayFormatter.shortName(for: TrackSelectionMatcher.audioTrackInfo(stream, in: streams)))
        }
        switch pick.subtitle {
        case .off:
            parts.append(String(localized: "detail.tracks.subtitlesOff"))
        case .track(let index, _):
            if let stream = streams.first(where: { $0.index == index }) {
                let name = TrackDisplayFormatter.subtitleShortName(for: stream)
                parts.append(String(localized: "detail.tracks.subtitleSummary \(name)"))
            }
        case nil:
            break
        }
        return parts.isEmpty ? String(localized: "detail.tracks.automatic") : parts.joined(separator: " · ")
    }
}

// MARK: - Presentation payload

/// Drives the panel via `.menuPresentation(item:)`, for the same reason as `VersionPickerChoice`:
/// the item, the version and the pick travel in the presented value instead of being read from
/// state the content closure may have captured stale.
struct TrackPickerChoice: Identifiable {
    let id = UUID()
    let item: JellyfinItem
    let source: MediaSource
    let selection: TrackPickSelection
}

// MARK: - Panel

/// Both selections apply immediately to the file that the detail page's Play button will use.
struct TrackPickerSheet: View {
    let choice: TrackPickerChoice
    let onChange: (TrackPickSelection) -> Void

    @State private var selection: TrackPickSelection
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    #if os(tvOS)
    @FocusState private var focusedID: String?
    #endif

    init(choice: TrackPickerChoice, onChange: @escaping (TrackPickSelection) -> Void) {
        self.choice = choice
        self.onChange = onChange
        _selection = State(initialValue: choice.selection)
    }

    private struct Row: Identifiable {
        let id: String
        let title: String
        var detail: String = ""
        let isSelected: Bool
        let apply: (inout TrackPickSelection) -> Void
    }

    private var pick: LaunchTrackPick? { selection.resolved(for: choice.item, source: choice.source) }

    private var audioRows: [Row] {
        let item = choice.item, source = choice.source
        let picked = pick?.audio?.streamIndex
        return [Row(id: "a|auto", title: String(localized: "detail.tracks.automatic"), isSelected: picked == nil) {
            $0.chooseAudio(nil, item: item, source: source)
        }] + TrackPickSelection.audioStreams(in: source).map { stream in
            let label = TrackDisplayFormatter.pickerLabel(for: stream)
            return Row(id: "a|\(stream.index)", title: label.title, detail: label.detail,
                       isSelected: picked == stream.index) {
                $0.chooseAudio(stream, item: item, source: source)
            }
        }
    }

    private var subtitleRows: [Row] {
        let item = choice.item, source = choice.source
        let picked = pick?.subtitle
        var pickedIndex: Int?
        if case .track(let index, _) = picked { pickedIndex = index }
        return [
            Row(id: "s|auto", title: String(localized: "detail.tracks.automatic"), isSelected: picked == nil) {
                $0.chooseSubtitle(.automatic, item: item, source: source)
            },
            Row(id: "s|off", title: String(localized: "player.subtitles.off"), isSelected: picked == .off) {
                $0.chooseSubtitle(.off, item: item, source: source)
            },
        ] + TrackPickSelection.subtitleStreams(in: source).map { stream in
            let label = TrackDisplayFormatter.pickerLabel(for: stream)
            return Row(id: "s|\(stream.index)", title: label.title, detail: label.detail,
                       isSelected: pickedIndex == stream.index) {
                $0.chooseSubtitle(.stream(stream), item: item, source: source)
            }
        }
    }

    var body: some View {
        let audio = audioRows
        let subtitles = subtitleRows
        VStack(spacing: 0) {
            #if os(tvOS)
            Text("detail.tracks.button").font(.title2.weight(.semibold))
                .padding(.top, 40)
            #else
            DetailSheetHeader(title: "detail.tracks.button", onClose: { dismiss() })
            #endif
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if audio.count > 1 {
                        section("player.audio", symbol: "waveform", rows: audio)
                    }
                    if subtitles.count > 2 {
                        section("player.subtitles", symbol: "captions.bubble", rows: subtitles)
                    }
                }
                .padding(.horizontal, LayoutMetrics.current(sizeClass).rowInset)
                .padding(.top, 16)
                .padding(.bottom, 28)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .tint(.primary)
        #if os(tvOS)
        .frame(maxWidth: 1060, maxHeight: .infinity)
        .onAppear {
            let first = audio.count > 1 ? audio : subtitles
            focusedID = first.first(where: \.isSelected)?.id ?? first.first?.id
        }
        #else
        .presentationBackground(Material.detailSheet)
        #if os(macOS)
        .frame(width: 620, height: 640)
        #else
        .presentationDragIndicator(.visible)
        .presentationDetents([.fraction(0.72), .large])
        #endif
        #endif
    }

    private func section(_ title: LocalizedStringKey, symbol: String, rows: [Row]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(rows) { option in
                    if option.id != rows.first?.id { Divider().padding(.leading, 16) }
                    row(option)
                }
            }
            .background(.primary.opacity(0.06), in: .rect(cornerRadius: 18))
        }
    }

    private func row(_ option: Row) -> some View {
        Button {
            option.apply(&selection)
            onChange(selection)
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: option.title).font(.body.weight(.medium))
                    if !option.detail.isEmpty {
                        Text(verbatim: option.detail).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(systemName: "checkmark")
                    .font(.subheadline.weight(.semibold))
                    .opacity(option.isSelected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, minHeight: 48)
            .contentShape(Rectangle())
        }
        #if os(tvOS)
        .buttonStyle(.card)
        .focused($focusedID, equals: option.id)
        #else
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        #endif
        .accessibilityAddTraits(option.isSelected ? [.isSelected] : [])
        .accessibilityIdentifier("detail.track.\(option.id)")
    }
}
