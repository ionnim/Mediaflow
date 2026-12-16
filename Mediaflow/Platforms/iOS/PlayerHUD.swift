import SwiftUI

/// Short feedback for picture gestures and keyboard transport.
struct PlayerHUD: View {
    let kind: PlayerViewModel.PlayerHUDKind
    let level: Double

    var body: some View {
        switch kind {
        case .brightness:
            centeredHUD(icon: "sun.max.fill", showsLevel: true)
        case .skipForward(let seconds):
            centeredHUD(icon: SkipGlyph.name(seconds: seconds, direction: 1))
        case .skipBackward(let seconds):
            centeredHUD(icon: SkipGlyph.name(seconds: seconds, direction: -1))
        case .doubleTapSkip(let direction, let seconds):
            GeometryReader { geo in
                let magnitude = Measurement(value: seconds, unit: UnitDuration.seconds).formatted(
                    .measurement(width: .abbreviated, usage: .asProvided,
                                 numberFormatStyle: .number.precision(.fractionLength(0...1))))
                Text(verbatim: (direction < 0 ? "−" : "+") + magnitude)
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 14)
                    .frame(minWidth: 56, minHeight: 44)
                    .background(.black.opacity(0.68), in: Capsule())
                    .foregroundStyle(.white)
                    .position(x: geo.size.width * (direction < 0 ? 0.25 : 0.75),
                              y: geo.size.height / 2)
            }
        }
    }

    private func centeredHUD(icon: String, showsLevel: Bool = false) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 34, weight: .semibold))
                .contentTransition(.identity)
            if showsLevel {
                ProgressView(value: min(max(level, 0), 1))
                    .frame(width: 120)
                    .tint(.white)
            }
        }
        .padding(24)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
        .foregroundStyle(.white)
    }
}
