import SwiftUI

@MainActor @Observable
final class MobilePlayerChrome {
    var isMini = false
    // The player window owns the cutout and home indicator. AVKit's hidden controls
    // can otherwise change the hosting view's safe area during playback and rotation.
    var windowInsets = UIEdgeInsets.zero
}

struct MobileMiniPlayerControls: View {
    let viewModel: PlayerViewModel
    let onExpand: () -> Void
    let onClose: () -> Void

    /// Shared with the UIKit gesture delegate, which leaves these two hit regions to the buttons.
    static let buttonSize: CGFloat = 44
    static let edgeInset: CGFloat = 6

    var body: some View {
        GlassEffectContainer(spacing: 6) {
            HStack {
                Button(action: viewModel.togglePlayPause) {
                    icon(viewModel.isPlaying ? "pause.fill" : "play.fill")
                }
                .accessibilityLabel(Text(viewModel.isPlaying ? "player.mini.pause" : "player.mini.play"))
                Spacer()
                Button(action: onClose) { icon("xmark") }
                    .accessibilityLabel(Text("player.mini.close"))
            }
        }
        .font(.body.weight(.semibold))
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .environment(\.colorScheme, .dark)
        .padding(Self.edgeInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .overlay {
            if viewModel.isLoading, viewModel.loadingBackdrop == .buffering {
                PlayerLoadingSpinner()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: Text("player.mini.expand")) { onExpand() }
    }

    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .frame(width: Self.buttonSize, height: Self.buttonSize)
            .contentShape(Rectangle())
            .glassEffect(.regular.interactive(), in: .circle)
    }
}
