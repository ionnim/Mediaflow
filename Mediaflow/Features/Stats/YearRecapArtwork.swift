import SwiftUI

/// The contrast of text and glass follows the system appearance. The saturated
/// part of the light sits behind the illustration, away from the copy.
struct YearRecapPalette {
    let hue: Double
    let secondaryHue: Double
    let dark: Bool

    init(_ slide: YearRecapReport.Slide, scheme: ColorScheme) {
        dark = scheme == .dark
        (hue, secondaryHue) = switch slide {
        case .cover: (0.715, 0.905)
        case .time: (0.595, 0.48)
        case .format: (0.96, 0.07)
        case .genres: (0.77, 0.58)
        case .rewatch: (0.028, 0.95)
        case .rhythm: (0.52, 0.365)
        case .marathon: (0.63, 0.77)
        case .doubleBill: (0.34, 0.50)
        case .requests: (0.955, 0.78)
        case .persona: (0.07, 0.97)
        case .finale: (0.68, 0.56)
        }
    }

    var base: Color { Color(hue: hue, saturation: dark ? 0.79 : 0.12, brightness: dark ? 0.22 : 1) }
    var wash: Color { Color(hue: hue, saturation: dark ? 0.85 : 0.34, brightness: dark ? 0.63 : 1) }
    var glow: Color { Color(hue: secondaryHue, saturation: dark ? 0.9 : 0.67, brightness: 1) }
    var accent: Color { Color(hue: secondaryHue, saturation: 0.92, brightness: dark ? 0.96 : 0.78) }
    var paper: Color { Color(red: 1, green: 0.91, blue: 0.42) }
}

struct YearRecapBackdrop: View {
    let slide: YearRecapReport.Slide
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = YearRecapPalette(slide, scheme: scheme)
        GeometryReader { proxy in
            let wide = proxy.size.width >= 720
            let focus = UnitPoint(x: wide ? 0.8 : 0.58, y: wide ? 0.47 : 0.25)
            let radius = max(proxy.size.width, proxy.size.height) * 0.68
            ZStack {
                LinearGradient(colors: [palette.wash, palette.base, palette.wash.opacity(0.65)],
                               startPoint: .topTrailing, endPoint: .bottomLeading)
                    .background(palette.base)
                RadialGradient(colors: [palette.glow.opacity(0.9), palette.wash.opacity(0.5), .clear],
                               center: focus, startRadius: 0, endRadius: radius)
                Canvas { context, size in
                    let w = size.width, h = size.height
                    let center = CGPoint(x: w * focus.x, y: h * focus.y)
                    for index in 0..<12 {
                        let amount = CGFloat(index) / 12
                        let r = radius * (0.44 + amount * 0.52)
                        var arc = Path()
                        arc.addEllipse(in: CGRect(x: -r, y: -r * 0.54, width: 2 * r, height: 1.08 * r))
                        let transform = CGAffineTransform(translationX: center.x, y: center.y)
                            .rotated(by: -.pi * (0.10 + amount * 0.2))
                        let color = index == 5 ? palette.glow : Color.white
                        context.stroke(arc.applying(transform), with: .color(color.opacity(index == 5 ? 0.21 : 0.12)),
                                       lineWidth: index == 5 ? radius * 0.045 : 1.2)
                    }
                }
                LinearGradient(colors: [.clear, palette.base.opacity(0.60), palette.base.opacity(0.13)],
                               startPoint: wide ? .trailing : .top, endPoint: wide ? .leading : .bottom)
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

struct YearRecapProp: View {
    enum Object { case popcorn, reel, television, award }
    let object: Object

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            let right = object == .reel || object == .award
            let bottom = object == .television || object == .award
            Image("YearRecapCinema")
                .resizable()
                .frame(width: side * 2, height: side * 2)
                .offset(x: right ? -side : 0, y: bottom ? -side : 0)
                .frame(width: side, height: side, alignment: .topLeading)
                .clipped()
                .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

/// One slow floating motion. Keep the numbers, captions and controls stationary.
struct YearRecapSpotlight<Content: View>: View {
    let palette: YearRecapPalette
    @ViewBuilder let content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            ZStack {
                Circle()
                    .fill(.linearGradient(colors: [palette.paper, palette.glow, palette.accent],
                                          startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: side * 0.91)
                Circle()
                    .stroke(.white.opacity(0.65), lineWidth: 1.5)
                    .frame(width: side * 1.03)
                    .offset(x: 0.06 * side, y: -0.02 * side)
                let art = content()
                    .frame(width: side * 0.94, height: side * 0.94)
                    .shadow(color: .black.opacity(0.23), radius: side * 0.05, y: side * 0.07)
                if reduceMotion {
                    art
                } else {
                    art.phaseAnimator([false, true]) { view, up in
                        view.rotationEffect(.degrees(up ? 3 : -2))
                            .offset(y: side * (up ? -0.035 : 0.015))
                    } animation: { _ in .easeInOut(duration: 6.5) }
                }
                ForEach(0..<4, id: \.self) { i in
                    let x = [-0.50, 0.46, 0.56, -0.57][i]
                    let y = [0.26, -0.34, 0.12, -0.15][i]
                    Image(systemName: "sparkle")
                        .resizable().scaledToFit()
                        .foregroundStyle(i.isMultiple(of: 2) ? palette.paper : Color.white)
                        .frame(width: side * (i < 2 ? 0.145 : 0.074))
                        .offset(x: side * x, y: side * y)
                }
            }
            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .accessibilityHidden(true)
    }
}

struct YearRecapPoster: View {
    let title: YearRecapReport.Title
    let isSeries: Bool
    let load: (YearRecapReport.Title) async -> Data?
    @State private var image: PlatformImage?

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            ZStack {
                RoundedRectangle(cornerRadius: side * 0.04)
                    .fill(.white.opacity(0.52))
                    .rotationEffect(.degrees(11))
                RoundedRectangle(cornerRadius: side * 0.04)
                    .fill(.black.opacity(0.72))
                    .rotationEffect(.degrees(-11))
                Group {
                    if let image, title.hasPoster {
                        Image(platformImage: image).resizable().scaledToFill()
                    } else {
                        ZStack {
                            LinearGradient(colors: [.indigo, .purple, .black], startPoint: .top, endPoint: .bottom)
                            Image(systemName: isSeries ? "tv" : "film")
                                .font(.system(size: side * 0.27, weight: .ultraLight))
                                .foregroundStyle(.white.opacity(0.62)).offset(y: -side * 0.1)
                            LinearGradient(colors: [.clear, .black.opacity(0.85)], startPoint: .center, endPoint: .bottom)
                        }
                        .frame(width: side * 0.63, height: side * 0.945)
                        .overlay(alignment: .bottom) {
                            Text(verbatim: title.name.uppercased())
                                .font(.system(size: side * 0.083, weight: .black))
                                .fontWidth(.condensed)
                                .foregroundStyle(.white)
                                .multilineTextAlignment(.center)
                                .lineLimit(4)
                                .minimumScaleFactor(0.6)
                                .padding(side * 0.05)
                        }
                    }
                }
                .frame(width: side * 0.63, height: side * 0.945)
                .clipShape(RoundedRectangle(cornerRadius: side * 0.04))
                .overlay { RoundedRectangle(cornerRadius: side * 0.04).stroke(.white.opacity(0.65), lineWidth: 2) }
                .rotationEffect(.degrees(-3))
            }
            .frame(width: side * 0.63, height: side * 0.945)
            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .accessibilityHidden(true)
        .task(id: title) {
            image = nil
            guard title.hasPoster, let data = await load(title), !Task.isCancelled else { return }
            image = PlatformImage(data: data)
        }
    }
}

struct YearRecapTickets: View {
    let count: Int
    let year: Int
    let palette: YearRecapPalette

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            ZStack {
                ticket(side, color: .indigo).rotationEffect(.degrees(19)).offset(y: -side * 0.09)
                ticket(side, color: palette.paper).rotationEffect(.degrees(-13)).offset(y: side * 0.04)
            }
            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
    }

    private func ticket(_ side: CGFloat, color: Color) -> some View {
        HStack(spacing: side * 0.05) {
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: "\(AppBrand.displayName.uppercased())  /  \(year)")
                    .font(.system(size: side * 0.063, weight: .heavy, design: .monospaced))
                    .lineLimit(1).minimumScaleFactor(0.55)
                Text(verbatim: String(count))
                    .font(.system(size: side * 0.25, weight: .black, design: .rounded))
                    .lineLimit(1).minimumScaleFactor(0.4)
            }
            Spacer(minLength: 0)
            Canvas { context, size in
                for n in 0..<20 {
                    let rect = CGRect(x: 0, y: CGFloat(n) * size.height / 20,
                                      width: size.width, height: size.height / (n.isMultiple(of: 3) ? 27 : 57))
                    context.fill(Path(rect), with: .color(.black))
                }
            }
            .frame(width: side * 0.14)
        }
        .padding(side * 0.07)
        .frame(width: side, height: side * 0.54)
        .foregroundStyle(.black)
        .background(color, in: RoundedRectangle(cornerRadius: side * 0.05))
        .overlay {
            RoundedRectangle(cornerRadius: side * 0.03)
                .stroke(.black.opacity(0.7), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                .padding(side * 0.026)
        }
    }
}
