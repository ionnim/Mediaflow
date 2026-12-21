import SwiftUI

enum HomeAssistantPalette {
    static let pink = Color(red: 0.87, green: 0.34, blue: 0.72)
    static let violet = Color(red: 0.42, green: 0.32, blue: 0.93)
    static let blue = Color(red: 0.23, green: 0.66, blue: 0.87)
}

struct HomeAssistantLoadingLabel: View {
    static let title: LocalizedStringKey = "home.mobile.assistant.loading"
    let animates: Bool

    var body: some View {
        if animates {
            TimelineView(.animation(minimumInterval: 1.0 / 24)) { context in
                searchTitle.foregroundStyle(shimmer(at: context.date))
            }
        } else {
            searchTitle.foregroundStyle(.white)
        }
    }

    private var searchTitle: some View {
        Text(Self.title)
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

/// Shared presentation only. The home screen supplies the search actions and profile state.
struct HomeAssistantInvitation<Content: View>: View {
    let isSearching: Bool
    let animates: Bool
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: spacing) {
            Image(systemName: "sparkles")
                .font(.system(size: 38, weight: .light))
                .shadow(color: .pink.opacity(0.75), radius: 17)
                .accessibilityHidden(true)
            if isSearching {
                HomeAssistantLoadingLabel(animates: animates)
            } else {
                Text("home.mobile.assistant.prompt")
                    .font(.title2.weight(.semibold))
            }
            content()
        }
        .padding(.horizontal, 20)
        .multilineTextAlignment(.center)
    }
}

#if os(iOS) || os(tvOS)
/// Wide assistant card on iPad and Apple TV. Use the same spoiler policy for
/// the rendered synopsis and VoiceOver, even when the artwork has no logo.
struct HomeAssistantWideSuggestion: View {
    let item: JellyfinItem
    let imageURL: URL?
    let profile: ProfileKey
    let size: CGSize
    @Environment(\.dependencies) private var dependencies

    var body: some View {
        let policy = dependencies.spoilerPolicy(userID: profile.userID)
        let synopsis = policy.isHidden(item, surface: .text) ? nil
            : item.overview?.trimmingCharacters(in: .whitespacesAndNewlines)
        let runtime = item.runTimeTicks.flatMap { $0 > 0 ? $0.ticksToDurationDisplay : nil }
        #if os(tvOS)
        let logoHeight = min(136, size.height * 0.39)
        #else
        let logoHeight = min(96, size.height * 0.42)
        #endif
        MediaCard(item: item, imageURL: imageURL, presentation: .imageOnly, artworkSize: size)
            .overlay(alignment: .bottomLeading) {
                HomeAssistantSuggestionDetails(synopsis: synopsis, runtime: runtime, size: size) {
                    ContentLogoTitle(itemID: item.id, logo: .from(imageTags: item.imageTags, hasFullDetail: true),
                                     maximumLogoHeight: logoHeight, alignsLeading: true) {
                        Text(verbatim: item.name)
                            .font(.title2.bold())
                            .lineLimit(2)
                    }
                    .environment(\.serverSession, dependencies.sessionRegistry.session(for: item))
                }
                .accessibilityHidden(true)
            }
            .accessibilityValue(Text(verbatim: [runtime, synopsis].compactMap { $0 }.joined(separator: "\n")))
    }
}
#endif

struct HomeAssistantSuggestionDetails<Title: View>: View {
    let synopsis: String?
    let runtime: String?
    let size: CGSize
    @ViewBuilder let title: () -> Title

    var body: some View {
        #if os(tvOS)
        let textWidth = min(850, size.width * 0.53)
        #else
        let textWidth = min(430, size.width * 0.57)
        #endif
        VStack(alignment: .leading, spacing: 8) {
            title()
            if let synopsis, !synopsis.isEmpty {
                Text(verbatim: synopsis)
                    .font(.subheadline)
                    .lineLimit(2)
            }
            if let runtime {
                Text(verbatim: runtime)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.82))
            }
        }
        .frame(width: textWidth, alignment: .leading)
        .padding(size.width < 500 ? 16 : 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .background {
            LinearGradient(stops: [
                .init(color: .black.opacity(0.84), location: 0),
                .init(color: .black.opacity(0.64), location: 0.42),
                .init(color: .clear, location: 0.86)
            ], startPoint: .leading, endPoint: .trailing)
        }
        .allowsHitTesting(false)
    }

}

struct HomeAssistantFindLabel: View {
    let title: LocalizedStringKey

    var body: some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .padding(.horizontal, 18)
            .frame(minHeight: 44)
            .background(.white.opacity(0.16), in: Capsule())
            .overlay { Capsule().strokeBorder(.white.opacity(0.32)) }
    }
}

struct HomeAssistantReactionLabel: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let isLike: Bool
    let height: CGFloat

    var body: some View {
        let title: LocalizedStringKey = isLike ? "home.mobile.assistant.similar" : "home.mobile.assistant.dislike"
        HStack(alignment: .center, spacing: 6) {
            Image(systemName: isLike ? "hand.thumbsup" : "hand.thumbsdown")
                .accessibilityHidden(true)
            Text(title)
                .multilineTextAlignment(.leading)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                .minimumScaleFactor(0.85)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: height)
    }
}
