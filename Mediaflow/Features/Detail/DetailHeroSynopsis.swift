import SwiftUI

struct DetailHeroSynopsis: View {
    let text: String?
    var isPending = false
    var spoilerItem: JellyfinItem? = nil
    let onTap: () -> Void

    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState

    private var isSpoilerHidden: Bool {
        guard let spoilerItem else { return false }
        return SpoilerReveal.isHidden(spoilerItem, dependencies: dependencies, appState: appState)
    }

    private var previewText: String? {
        if let text, !text.isEmpty { return text }
        return isPending ? " " : nil
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            if let text = previewText {
                Text(verbatim: text)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.86))
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
                    .spoilerVeil(isHidden: isSpoilerHidden, style: .text)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button(action: onTap) {
                Text(isSpoilerHidden ? "spoiler.reveal" : "detail.title.more")
                    .font(.caption.weight(.semibold))
                    .textCase(isSpoilerHidden ? nil : .uppercase)
                    #if os(tvOS)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .glassEffect(.titleDetailDark, in: .capsule)
                    .focusResponse(.pill.flat, isFocused: isFocused)
                    #endif
            }
            #if os(tvOS)
            .buttonStyle(BareButtonStyle())
            #else
            .foregroundStyle(.white)
            .catalogArtworkGlass(size: .small)
            #endif
            .focused($isFocused)
            .accessibilityIdentifier("title-detail.more")
            .accessibilityLabel(Text(isSpoilerHidden ? "spoiler.reveal" : "detail.moreDetails"))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @FocusState private var isFocused: Bool
}
