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
        case .time, .quizTime: (0.595, 0.48)
        case .format, .quizMovies: (0.96, 0.07)
        case .genres: (0.77, 0.58)
        case .rewatch: (0.028, 0.95)
        case .rhythm: (0.52, 0.365)
        case .firstMovie: (0.015, 0.105)
        case .night: (0.67, 0.76)
        case .calendar: (0.52, 0.38)
        case .streak: (0.035, 0.115)
        case .director: (0.545, 0.68)
        case .actor: (0.965, 0.04)
        case .critic: (0.104, 0.015)
        case .series: (0.8, 0.94)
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
    var tint: Color? = nil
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
                RadialGradient(colors: [(tint ?? palette.glow).opacity(0.9), palette.wash.opacity(0.5), .clear],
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

/// The live finale and exported picture have the same content. The header, progress,
/// profile controls and other screens are never part of the rendered image.
struct YearRecapFinale: View {
    let story: YearRecapStory
    let posters: [String: Data]
    var genrePosterIDs: Set<String> = []
    let wide: Bool
    let height: CGFloat
    @Environment(\.locale) private var locale
    @State private var sharing = false

    var body: some View {
        VStack(spacing: 10) {
            RecapSummaryBoard(story: story, posters: posters, genrePosterIDs: genrePosterIDs, wide: wide, titles: true, live: true)
                .frame(maxWidth: wide ? .infinity : height * 0.79)
            #if !os(tvOS)
            Button { sharing = true } label: {
                Label(locale.language.languageCode == "ru" ? "Поделиться" : "Share", systemImage: "square.and.arrow.up")
                    .font(.headline).padding(.horizontal, 12).lineLimit(1).minimumScaleFactor(0.7)
            }
            .buttonStyle(.glass)
            .foregroundStyle(.primary)
            .controlSize(.large)
            .accessibilityIdentifier("statistics.recap.share")
            .sheet(isPresented: $sharing) {
                RecapShareSheet(story: story, posters: posters, genrePosterIDs: genrePosterIDs)
            }
            #endif
        }
        .frame(height: height)
    }
}

struct RecapSummaryBoard: View {
    let story: YearRecapStory
    let posters: [String: Data]
    var genrePosterIDs: Set<String> = []
    let wide: Bool
    let titles: Bool
    @Environment(\.locale) private var locale

    var live = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var entered = false

    // Export always renders the finished layout. The live board brings the
    // main number, counters and signature into view in reading order.
    private var revealed: Bool { !live || entered || reduceMotion }

    private struct Metric {
        let label: LocalizedStringKey
        let count: Int
        let icon: String
        let hue: Double
    }

    private var metrics: [Metric] {
        var values: [Metric] = []
        if story.hasTitleCounts {
            if story.movies > 0 {
                values.append(Metric(label: "detail.collection.filter.movies", count: story.movies, icon: "film", hue: 0.49))
            }
            if story.episodes > 0 {
                values.append(Metric(label: "player.episodes", count: story.episodes, icon: "tv", hue: 0.69))
            }
        }
        if let days = story.activeDays, days > 0 {
            values.append(Metric(label: "stats.recap.finale.days", count: days, icon: "calendar", hue: 0.091))
        }
        if story.durationMs != nil {
            values.append(Metric(label: "stats.recap.plays", count: story.report.recordedSessions, icon: "play.fill", hue: 0.58))
        }
        if story.report.tracearr == nil && story.report.facts.completedViews > 0 {
            values.append(Metric(label: "stats.recap.finale.completed", count: story.report.facts.completedViews,
                                 icon: "checkmark.circle", hue: 0.37))
        }
        if let count = story.requestCount {
            values.append(Metric(label: "stats.recap.requests", count: count, icon: "paperplane.fill", hue: 0.925))
        }
        return values
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let u = max(0.01, min(size.width / (wide ? 625 : 330), size.height / (wide ? 325 : 480)))
            let values = metrics
            let gap = 9 * u
            let h = max(1, size.height - 50 * u - gap)
            VStack(spacing: gap) {
                masthead(u).frame(height: 50 * u)
                if wide {
                    HStack(spacing: gap) {
                        VStack(spacing: gap) {
                            hero(u)
                            signature(u).frame(height: h * 0.33)
                        }
                        if !values.isEmpty {
                            counters(values, u).frame(width: size.width * 0.44)
                        }
                    }
                } else {
                    hero(u)
                    if !values.isEmpty {
                        counters(values, u).frame(height: h * (values.count > 3 ? 0.41 : 0.26))
                    }
                    signature(u).frame(height: h * 0.24)
                }
            }
            .fontDesign(.rounded)
            .onAppear { if live { entered = true } }
            .frame(width: size.width, height: size.height)
        }
    }

    private func masthead(_ u: CGFloat) -> some View {
        HStack(spacing: 8 * u) {
            Image("MediaflowSymbol").renderingMode(.template).resizable().scaledToFit()
                .frame(width: 31 * u, height: 31 * u).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: AppBrand.displayName).font(.system(size: 18 * u, weight: .heavy))
                Text("stats.recap.finale.title").font(.system(size: 13 * u, weight: .medium))
            }
            Spacer(minLength: 0)
            Text(verbatim: String(story.report.year))
                .font(.system(size: 44 * u, weight: .black, design: .rounded)).tracking(-2 * u)
        }
        .lineLimit(1).minimumScaleFactor(0.6)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var watchTime: String? {
        guard let ms = story.durationMs else { return nil }
        if ms > 0 && ms < 1_000 { return String(localized: "stats.recap.time.underSecond", locale: locale) }
        let duration = Duration.milliseconds(ms)
        let value: String
        if ms < 60_000 && ms != 0 {
            value = duration.formatted(.units(allowed: [.seconds], width: .abbreviated).locale(locale))
        } else if story.estimatedTime && ms >= 36_000_000 {
            value = duration.formatted(.units(allowed: [.hours], width: .abbreviated).locale(locale))
        } else {
            value = duration.formatted(.units(allowed: [.hours, .minutes], width: .abbreviated, maximumUnitCount: 2).locale(locale))
        }
        return (story.estimatedTime ? "≈ " : "") + value
    }

    private func hero(_ u: CGFloat) -> some View {
        let time = watchTime
        let label: LocalizedStringKey = time == nil ? "stats.recap.plays" : "stats.recap.time.title"
        let featured = titles ? (story.spotlight?.firstMovie ?? story.movie ?? story.series) : nil
        return GeometryReader { proxy in
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 5 * u) {
                    Text(label)
                        .font(.system(size: 14 * u, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.7)
                    Text(verbatim: time ?? story.report.recordedSessions.formatted())
                        .font(.system(size: 50 * u, weight: .black, design: .rounded))
                        .tracking(-1.6 * u).lineLimit(1).minimumScaleFactor(0.34)
                        .foregroundStyle(.linearGradient(colors: [.white, .cyan], startPoint: .top, endPoint: .bottomTrailing))
                    if let featured {
                        Group {
                            if featured.id == story.spotlight?.firstMovie?.id {
                                Text(locale.language.languageCode == "ru" ? "Первый фильм года" : "First film of the year")
                            } else if featured.id == story.movie?.id {
                                Text("stats.recap.posters.feature")
                            } else {
                                Text("stats.recap.posters.series")
                            }
                        }
                        .font(.system(size: 12 * u, weight: .medium))
                        .foregroundStyle(.white.opacity(0.82))
                        .lineLimit(1).minimumScaleFactor(0.7)
                        .padding(.top, 4 * u)
                        Text(verbatim: featured.name)
                            .font(.system(size: 15 * u, weight: .bold)).lineLimit(2).minimumScaleFactor(0.65)
                    }
                }
                .padding(.leading, 17 * u)
                .frame(maxWidth: .infinity, alignment: .leading)
                illustrations
                    .frame(width: proxy.size.width * 0.42)
                    .accessibilityHidden(true)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .foregroundStyle(.white)
        .background {
            LinearGradient(colors: [Color(white: 0.04), Color(red: 0.085, green: 0.04, blue: 0.22), .indigo],
                           startPoint: .leading, endPoint: .trailing)
                .overlay {
                    RadialGradient(colors: [.cyan.opacity(0.82), .purple.opacity(0.3), .clear],
                                   center: UnitPoint(x: 0.88, y: 0.28), startRadius: 0, endRadius: 138 * u)
                }
        }
        .clipShape(RoundedRectangle(cornerRadius: 22 * u))
        .offset(y: revealed ? 0 : 14 * u)
        .opacity(revealed ? 1 : 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.54), value: revealed)
        .accessibilityElement(children: .combine)
    }

    private var availableIDs: [String] {
        guard titles else { return [] }
        return story.posterTitles.map(\.id).filter { posters[$0] != nil }
    }

    private func posterImage(_ id: String) -> PlatformImage? {
        guard titles, let data = posters[id] else { return nil }
        return PlatformImage(data: data)
    }

    private var illustrations: some View {
        let images = availableIDs.prefix(3).compactMap(posterImage)
        return GeometryReader { proxy in
            let size = proxy.size
            // Reserve horizontal room for the corners of both tilted back covers.
            let w = min(size.width * (images.count == 1 ? 0.64 : 0.43), size.height * 0.51)
            ZStack {
                if images.isEmpty {
                    YearRecapProp(object: .popcorn).rotationEffect(.degrees(11))
                } else {
                    ForEach(images.indices.reversed(), id: \.self) { i in
                        let position: CGFloat = i == 0 ? 0 : (i == 1 ? 1 : -1)
                        let shape = RoundedRectangle(cornerRadius: w * 0.09)
                        Image(platformImage: images[i])
                            .resizable().scaledToFill()
                            .frame(width: w, height: w * 1.5)
                            .clipShape(shape)
                            .overlay(shape.stroke(.white.opacity(0.55), lineWidth: w * 0.01))
                            .shadow(color: .black.opacity(0.55), radius: w * 0.12, y: w * 0.05)
                            .rotationEffect(.degrees(i == 0 ? -6 : Double(position) * 15))
                            .offset(x: w * position * 0.36, y: i == 0 ? 0 : -w * 0.11)
                    }
                }
            }
            .position(x: size.width * (images.isEmpty ? 0.46 : 0.51), y: size.height * 0.53)
        }
    }

    private func counters(_ values: [Metric], _ u: CGFloat) -> some View {
        let columns = wide ? 2 : 3
        let rows = (values.count + columns - 1) / columns
        let gap = 9 * u
        return VStack(spacing: gap) {
            ForEach(0..<rows, id: \.self) { row in
                HStack(spacing: gap) {
                    ForEach(row * columns..<min(values.count, (row + 1) * columns), id: \.self) { index in
                        let metric = values[index]
                        let tint = Color(hue: metric.hue, saturation: 0.48, brightness: 1)
                        VStack(spacing: 2 * u) {
                            Image(systemName: metric.icon)
                                .font(.system(size: 13 * u, weight: .bold)).foregroundStyle(tint)
                                .accessibilityHidden(true)
                            Text(verbatim: metric.count.formatted())
                                .font(.system(size: 31 * u, weight: .heavy, design: .rounded))
                                .lineLimit(1).minimumScaleFactor(0.45).foregroundStyle(tint)
                            Text(metric.label)
                                .font(.system(size: 12 * u, weight: .semibold))
                                .lineLimit(1).minimumScaleFactor(0.68).foregroundStyle(.white)
                        }
                        .padding(.horizontal, 6 * u)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background {
                            LinearGradient(colors: [tint.opacity(0.26), tint.opacity(0.035), .clear],
                                           startPoint: .topTrailing, endPoint: .bottom)
                                .background(Color(white: 0.055))
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 17 * u))
                        .scaleEffect(revealed ? 1 : 0.93)
                        .opacity(revealed ? 1 : 0)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.48).delay(0.13 + Double(index) * 0.065), value: revealed)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }

    private func signature(_ u: CGFloat) -> some View {
        // Prefer different covers below the hero. An unrelated film never
        // illustrates a genre just because it happened to have a poster.
        let ids = availableIDs
        let below = Array(ids.dropFirst(3)) + Array(ids.prefix(3))
        let genreIDs = Array(below.filter { genrePosterIDs.contains($0) }.prefix(2))
        let roleIDs = below.filter { !genreIDs.contains($0) }.prefix(2)
        let ru = locale.language.languageCode == "ru"
        return HStack(spacing: 9 * u) {
            stamp(Text(ru ? "Ваша роль" : "Your role"), Text(story.role.title), u,
                  images: roleIDs.compactMap(posterImage), role: true)
            if let genre = story.genres.first {
                stamp(Text(ru ? "Жанр года" : "Genre of the year"), Text(verbatim: genre.name), u,
                      images: genreIDs.compactMap(posterImage), role: false)
            }
        }
        .foregroundStyle(.black)
        .offset(y: revealed ? 0 : 12 * u)
        .opacity(revealed ? 1 : 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.55).delay(0.42), value: revealed)
    }

    private func stamp(_ label: Text, _ value: Text, _ u: CGFloat, images: [PlatformImage], role: Bool) -> some View {
        let paper = role ? Color(red: 1, green: 0.86, blue: 0.43) : Color(red: 0.74, green: 0.71, blue: 1)
        return GeometryReader { proxy in
            let size = proxy.size
            let stacked = size.height > size.width * 0.64
            let art = min(size.width * (stacked ? 0.63 : 0.36), size.height * (stacked ? 0.44 : 0.84))
            ZStack(alignment: .topLeading) {
                LinearGradient(colors: [.white.opacity(0.42), .clear, .black.opacity(0.08)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                stampArt(images, role: role, side: art)
                    .position(x: size.width - art * (stacked ? 0.89 : 0.52),
                              y: size.height * (stacked ? 0.765 : 0.52))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2 * u) {
                    label.font(.system(size: 12 * u, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.7)
                    value.font(.system(size: 18 * u, weight: .heavy, design: .rounded))
                        .lineLimit(2).minimumScaleFactor(0.51)
                }
                .padding(.horizontal, 10 * u)
                .padding(.top, stacked ? 8 * u : 0)
                .frame(width: stacked ? size.width : size.width - art * 1.05,
                       height: size.height * (stacked ? 0.55 : 1), alignment: stacked ? .topLeading : .leading)
            }
        }
        .background(paper)
        .clipShape(RoundedRectangle(cornerRadius: 17 * u))
        .accessibilityElement(children: .combine)
    }

    private func stampArt(_ images: [PlatformImage], role: Bool, side: CGFloat) -> some View {
        ZStack {
            ForEach(images.indices.reversed(), id: \.self) { i in
                let shape = RoundedRectangle(cornerRadius: side * 0.069)
                Image(platformImage: images[i])
                    .resizable().scaledToFill()
                    .frame(width: side * 0.66, height: side)
                    .clipShape(shape)
                    .overlay(shape.stroke(.white.opacity(0.84), lineWidth: side * 0.02))
                    .rotationEffect(.degrees(i == 0 ? 11 : -14))
                    .offset(x: side * (i == 0 ? 0.19 : -0.16), y: i == 0 ? 0 : side * 0.07)
            }
            if role || images.isEmpty {
                YearRecapProp(object: role ? .award : .reel)
                    .frame(width: side, height: side)
                    .rotationEffect(.degrees(role ? -12 : 14))
                    .offset(x: images.isEmpty ? 0 : -side * 0.20, y: side * 0.025)
            }
            Image(systemName: "sparkle")
                .font(.system(size: side * 0.21, weight: .bold)).foregroundStyle(.white)
                .offset(x: -side * 0.44, y: -side * 0.32)
        }
        .frame(width: side, height: side)
        .shadow(color: .black.opacity(0.24), radius: side * 0.05, y: side * 0.06)
    }
}

#if !os(tvOS)
import UniformTypeIdentifiers
import ImageIO

/// Only rasterized pixels go to the share sheet. No media URLs, EXIF metadata,
/// profile identifiers or persistent export files are needed.
nonisolated struct RecapPNG: Transferable {
    let data: Data
    let year: Int

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { $0.data }
            .suggestedFileName { "Mediaflow-\($0.year).png" }
    }
}

struct RecapShareOptions: View {
    let hasTitles: Bool
    let hasRequests: Bool
    @Binding var includeTitles: Bool
    @Binding var includeRequests: Bool
    @Environment(\.locale) private var locale

    var body: some View {
        let ru = locale.language.languageCode == "ru"
        if hasTitles || hasRequests {
            VStack(spacing: 0) {
                if hasTitles {
                    Toggle(isOn: $includeTitles) {
                        Label(ru ? "Названия и постеры" : "Titles and posters", systemImage: "photo.on.rectangle.angled")
                    }
                    .accessibilityIdentifier("statistics.recap.share.titles")
                }
                if hasTitles && hasRequests { Divider().padding(.leading, 32) }
                if hasRequests {
                    Toggle(isOn: $includeRequests) {
                        Label(ru ? "Число заявок в Seerr" : "Seerr request count", systemImage: "paperplane")
                    }
                    .accessibilityIdentifier("statistics.recap.share.requests")
                }
            }
            .labelStyle(OptionLabelStyle())
            .toggleStyle(.switch)
            .tint(.green)
            .font(.body.weight(.medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .background(.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 18))
        }
    }

    private struct OptionLabelStyle: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 9) {
                configuration.icon.frame(width: 23).foregroundStyle(.secondary)
                configuration.title.lineLimit(2).minimumScaleFactor(0.78)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
    }
}

struct RecapShareSheet: View {
    let story: YearRecapStory
    let posters: [String: Data]
    var genrePosterIDs: Set<String> = []
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var includeTitles = false
    @State private var includeRequests = false
    @State private var file: RecapPNG?

    private var russian: Bool { locale.language.languageCode == "ru" }
    private var title: String { russian ? "Поделиться" : "Share" }
    private var error: String { russian ? "Не удалось создать афишу" : "Couldn’t create the poster" }

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let landscape = proxy.size.width > proxy.size.height
                let layout = landscape ? AnyLayout(HStackLayout(spacing: 20)) : AnyLayout(VStackLayout(spacing: 12))
                layout {
                    if let file, let image = PlatformImage(data: file.data) {
                        Image(platformImage: image).resizable().scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                            .accessibilityLabel("stats.recap.finale.title")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    VStack(spacing: 12) {
                        RecapShareOptions(hasTitles: !story.posterTitles.isEmpty, hasRequests: story.requestCount != nil,
                                          includeTitles: $includeTitles, includeRequests: $includeRequests)
                        if let file {
                            actions(file)
                        } else {
                            Text(verbatim: error)
                            Button("common.retry", action: render)
                        }
                    }
                    .frame(maxWidth: landscape ? min(360, proxy.size.width * 0.60) : 440)
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
            .padding()
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.close", systemImage: "xmark") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(width: 615, height: 515)
        #endif
        .onAppear(perform: render)
        .onChange(of: includeTitles) { render() }
        .onChange(of: includeRequests) { render() }
        .onChange(of: posters.keys.sorted()) { if includeTitles { render() } }
        .onChange(of: genrePosterIDs) { if includeTitles { render() } }
        .onChange(of: story.requestCount) { render() }
        .onDisappear { file = nil }
    }

    @ViewBuilder private func actions(_ file: RecapPNG) -> some View {
        #if os(iOS)
        Text(russian ? "Чтобы сохранить в «Фото», выберите «Сохранить изображение» в меню отправки."
                     : "Choose Save Image in the share menu to save to Photos.")
            .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        #endif
        ShareLink(item: file, preview: SharePreview("Mediaflow \(String(file.year))")) {
            Label(title, systemImage: "square.and.arrow.up")
        }
        .accessibilityIdentifier("statistics.recap.share.send")
        .buttonStyle(.glass)
        .foregroundStyle(.primary)
        .controlSize(.large)
    }

    private func render() {
        file = nil
        let image = Self.poster(story: story, posters: posters, genrePosterIDs: genrePosterIDs,
                                titles: includeTitles, requests: includeRequests, locale: locale)
        if let image { file = RecapPNG(data: image, year: story.report.year) }
    }

    static func poster(story: YearRecapStory, posters: [String: Data], genrePosterIDs: Set<String> = [],
                       titles: Bool, requests: Bool, locale: Locale) -> Data? {
        // A nomination may itself depend on the request count. Recompute it when redacting.
        let publicStory = requests ? story : YearRecapStory(story.report, highlights: story.highlights)
        let board = RecapSummaryBoard(story: publicStory, posters: titles ? posters : [:],
                                      genrePosterIDs: titles ? genrePosterIDs : [], wide: false, titles: titles)
            .padding(.horizontal, 16).padding(.vertical, 30)
            .frame(width: 360, height: 640)
            .background {
                LinearGradient(colors: [Color(red: 0.13, green: 0.09, blue: 0.29), .black, Color(red: 0.03, green: 0.10, blue: 0.18)],
                               startPoint: .topTrailing, endPoint: .bottomLeading)
            }
            .environment(\.locale, locale)
            .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: board)
        renderer.scale = 3
        renderer.isOpaque = true
        guard let raster = renderer.cgImage else { return nil }
        let data = NSMutableData()
        guard let encoder = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(encoder, raster, nil)
        guard CGImageDestinationFinalize(encoder) else { return nil }
        return data as Data
    }
}
#endif
