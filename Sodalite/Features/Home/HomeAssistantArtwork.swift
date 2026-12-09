#if os(iOS) || os(tvOS)
import SwiftUI

enum HomeAssistantPalette {
    static let pink = Color(red: 0.87, green: 0.34, blue: 0.72)
    static let violet = Color(red: 0.42, green: 0.32, blue: 0.93)
    static let blue = Color(red: 0.23, green: 0.66, blue: 0.87)
}

struct HomeAssistantLoadingLabel: View {
    let paused: Bool
    let buildingIndex: Bool
    let animates: Bool

    var body: some View {
        if paused {
            Text("home.mobile.assistant.background.waiting")
        } else if buildingIndex {
            Text("home.mobile.assistant.index.loading")
        } else if animates {
            TimelineView(.animation(minimumInterval: 1.0 / 24)) { context in
                searchTitle.foregroundStyle(shimmer(at: context.date))
            }
        } else {
            searchTitle.foregroundStyle(.white)
        }
    }

    private var searchTitle: some View {
        Text("home.mobile.assistant.loading")
            .font(.title3.weight(.semibold))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func shimmer(at date: Date) -> LinearGradient {
        let period = 3.2
        let time = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period)
        let center = 0.5 - 0.72 * cos(2 * .pi * time / period)
        let base = Color.white.opacity(0.78)
        return LinearGradient(colors: [base, .white, base],
                              startPoint: UnitPoint(x: center - 0.20, y: 0.5),
                              endPoint: UnitPoint(x: center + 0.20, y: 0.5))
    }
}

struct HomeAssistantArtwork: View {
    var animates: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !animates)) { context in
            artwork(time: animates ? context.date.timeIntervalSinceReferenceDate : 0)
        }
        .accessibilityHidden(true)
    }

    private func artwork(time: TimeInterval) -> some View {
        let pink = HomeAssistantPalette.pink
        let violet = HomeAssistantPalette.violet
        let blue = HomeAssistantPalette.blue
        let phase = time * 0.47
        return ZStack {
            Color(red: 0.20, green: 0.12, blue: 0.35)
            RadialGradient(colors: [pink.opacity(0.88), .clear],
                           center: UnitPoint(x: 0.17 + 0.14 * sin(phase), y: 0.26 + 0.10 * cos(phase)),
                           startRadius: 10, endRadius: 235)
            RadialGradient(colors: [violet.opacity(0.85), .clear],
                           center: UnitPoint(x: 0.91 + 0.12 * cos(phase), y: 0.31 + 0.14 * sin(phase)),
                           startRadius: 20, endRadius: 245)
            RadialGradient(colors: [blue.opacity(0.66), .clear],
                           center: UnitPoint(x: 0.35 + 0.22 * sin(phase), y: 0.95),
                           startRadius: 0, endRadius: 200)
            Color.black.opacity(0.20)
            Canvas { context, size in
                for index in 0..<28 {
                    let wave = phase + Double(index) * 1.61
                    let unitX = Double((index * 37 + 13) % 97) / 97
                    let unitY = Double((index * 53 + 9) % 101) / 101
                    let x = size.width * unitX + 8 * sin(wave)
                    let y = size.height * unitY + 7 * cos(wave)
                    let radius = 0.8 + Double(index % 5) * 0.39
                    let opacity = 0.13 + 0.50 * (0.5 + 0.5 * sin(wave * 2))

                    if index.isMultiple(of: 5) {
                        let star = Path { path in
                            path.move(to: CGPoint(x: x, y: y - radius * 2))
                            path.addQuadCurve(to: CGPoint(x: x + radius * 1.6, y: y), control: CGPoint(x: x + radius * 0.24, y: y - radius * 0.22))
                            path.addQuadCurve(to: CGPoint(x: x, y: y + radius * 2), control: CGPoint(x: x + radius * 0.24, y: y + radius * 0.22))
                            path.addQuadCurve(to: CGPoint(x: x - radius * 1.6, y: y), control: CGPoint(x: x - radius * 0.24, y: y + radius * 0.22))
                            path.addQuadCurve(to: CGPoint(x: x, y: y - radius * 2), control: CGPoint(x: x - radius * 0.24, y: y - radius * 0.22))
                        }
                        context.fill(star, with: .color(.white.opacity(opacity)))
                    } else {
                        let dot = Path(ellipseIn: CGRect(x: x, y: y, width: radius, height: radius))
                        context.fill(dot, with: .color(.white.opacity(opacity)))
                    }
                }
            }
        }
    }
}
#endif
