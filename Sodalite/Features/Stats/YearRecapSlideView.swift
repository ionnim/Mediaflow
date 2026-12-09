import SwiftUI

struct YearRecapCoverageView: View {
    let report: YearRecapReport

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if report.isInProgress {
                Text("stats.recap.cutoff \(Self.date(report.untilUtcMs - 1))")
            } else {
                Text("stats.recap.calendarYear")
            }
            if let begin = report.coverage.coveredFromUtcMs, let end = report.coverage.coveredUntilUtcMs,
               !report.hasCompleteCollection {
                Text("stats.recap.coverage.window \(Self.date(begin)) \(Self.date(end - 1))")
                let roundedDown = (report.coverageFraction * 1000).rounded(.down) / 1000
                Text("stats.recap.coverage.share \(roundedDown.formatted(.percent.precision(.fractionLength(1))))")
            } else if report.coveredMs == 0 && (report.activeMs > 0 || report.tracearr != nil) {
                Text("stats.recap.coverage.noWindow")
            }
            if report.hasPlaybackGaps {
                Text("stats.recap.coverage.playbackGaps")
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private static func date(_ utcMs: Int64) -> String {
        YearRecapCalendar.date(utcMs).formatted(Date.FormatStyle(date: .abbreviated, timeZone: .gmt))
    }
}

struct YearRecapSlideView: View {
    let report: YearRecapReport
    let slide: YearRecapReport.Slide
    let isDemo: Bool
    let wide: Bool
    let requestCount: Int?
    let poster: (YearRecapReport.Title) async -> Data?
    @Environment(\.colorScheme) private var colorScheme
    @AccessibilityFocusState(for: .voiceOver) private var headingFocused: Bool

    var body: some View {
        Group {
            switch slide {
            case .cover: cover
            case .time: time
            case .genres: genres
            case .rewatch:
                if let title = report.rewatch { titleSlide(title, isMarathon: false) }
            case .rhythm:
                if let peak = report.peakMonth { rhythm(peak) }
            case .marathon:
                if let title = report.marathon { titleSlide(title, isMarathon: true) }
            case .finale: finale
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var cover: some View {
        splitLayout {
            VStack(alignment: .leading, spacing: 15) {
                HStack(spacing: 8) {
                    Image("MediaflowSymbol")
                        .renderingMode(.template)
                        .resizable().scaledToFit().frame(width: 29, height: 29)
                        .foregroundStyle(.primary)
                        .accessibilityHidden(true)
                    Text(verbatim: AppBrand.displayName).font(.headline.weight(.semibold))
                }
                headline("stats.recap.title")
                YearRecapCoverageView(report: report)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            ZStack {
                RoundedRectangle(cornerRadius: 28)
                    .fill(.linearGradient(colors: [Color(red: 0.10, green: 0.07, blue: 0.25), .black],
                                          startPoint: .topLeading, endPoint: .bottomTrailing))
                YearRecapOrbit()
                    .clipShape(RoundedRectangle(cornerRadius: 28))
                Text(verbatim: String(report.year))
                    .font(.system(size: wide ? 112 : 83, weight: .black, design: .rounded))
                    .tracking(-4)
                    .minimumScaleFactor(0.55)
                    .lineLimit(1)
                    .padding(22)
                    .foregroundStyle(.white)
            }
            .frame(maxWidth: .infinity)
            .frame(height: wide ? 310 : 214)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(String(report.year))
        }
    }

    private var time: some View {
        VStack(alignment: .leading, spacing: 20) {
            headline("stats.recap.time.title")
            Text(report.viewingMs.map(Self.duration) ?? "—")
                .font(.system(size: wide ? 90 : 64, weight: .bold, design: .rounded))
                .foregroundStyle(.primary)
                .minimumScaleFactor(0.62)
                .lineLimit(2)
                .padding(.vertical, 10)
            Capsule()
                .fill(.linearGradient(colors: [violet, .cyan, .mint], startPoint: .leading, endPoint: .trailing))
                .frame(height: 7)
                .accessibilityHidden(true)
            if let history = report.tracearr {
                Label("stats.recap.time.sessions \(report.recordedSessions)", systemImage: "play.circle")
                if history.reportedWatchMs != nil { caption("stats.recap.time.combinedNote") }
                if history.sessionsWithDuration < history.sessions { caption("stats.recap.time.missingDuration") }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 24) { titleCounts(movies: report.facts.movies, episodes: report.facts.episodes) }
                    VStack(alignment: .leading, spacing: 8) { titleCounts(movies: report.facts.movies, episodes: report.facts.episodes) }
                }
            }
            if report.facts.confirmedViews == 0, let requestCount {
                YearRecapMetricTile.requests(requestCount).frame(maxWidth: 280)
            }
        }
        .frame(maxWidth: 680, alignment: .leading)
    }

    @ViewBuilder private func titleCounts(movies: Int, episodes: Int) -> some View {
        if movies > 0 {
            Label("stats.recap.time.movies \(movies)", systemImage: "film")
        }
        if episodes > 0 {
            Label("stats.recap.time.episodes \(episodes)", systemImage: "tv")
        }
    }

    private var genres: some View {
        let maximum = report.genres.first?.titles ?? 1
        let colors = [StatisticsTint.violet, .blue, .mint].map { $0.color(in: colorScheme) }
        return VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 8) {
                headline("stats.recap.genres.title")
                caption("stats.recap.genres.caption")
            }
            ForEach(Array(report.genres.enumerated()), id: \.element.id) { index, genre in
                VStack(alignment: .leading, spacing: 9) {
                    HStack(alignment: .firstTextBaseline, spacing: 16) {
                        Text(genre.name).font(.title2.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Text(genre.titles, format: .number).font(.title3.monospacedDigit())
                    }
                    GeometryReader { proxy in
                        Capsule().fill(colors[index])
                            .frame(width: proxy.size.width * min(1, CGFloat(genre.titles) / CGFloat(maximum)))
                    }
                    .frame(height: 9)
                    .background(.primary.opacity(0.09), in: Capsule())
                    .accessibilityHidden(true)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: 700, alignment: .leading)
    }

    private func titleSlide(_ title: YearRecapReport.Title, isMarathon: Bool) -> some View {
        splitLayout {
            VStack(alignment: .leading, spacing: 14) {
                headline(isMarathon ? "stats.recap.marathon.title" : "stats.recap.rewatch.title")
                Text(title.name)
                    .font((wide ? Font.largeTitle : .title2).weight(.bold))
                    .fixedSize(horizontal: false, vertical: true)
                if isMarathon {
                    Text("stats.recap.marathon.episodes \(title.count)").font(.title3.weight(.semibold))
                    caption("stats.recap.marathon.caption")
                } else {
                    Text("stats.recap.rewatch.completions \(title.count)").font(.title3.weight(.semibold))
                    caption("stats.recap.rewatch.caption")
                }
            }
            .frame(maxWidth: 520, alignment: .leading)
            YearRecapPoster(title: title, isDemo: isDemo, isMarathon: isMarathon, load: poster)
                .id(title.itemId)
                .frame(width: wide ? 216 : 138, height: wide ? 324 : 207)
        }
        .frame(maxWidth: 850, alignment: .leading)
    }

    private func rhythm(_ peak: YearRecapReport.Month) -> some View {
        let months = report.comparableMonths
        let showLabels = wide || months.count <= 6
        return VStack(alignment: .leading, spacing: 16) {
            headline("stats.recap.rhythm.title")
            Text(verbatim: monthName(peak.month))
                .font((wide ? Font.largeTitle : .title).weight(.bold))
            Text(Self.duration(peak.activeMs)).font(.title3.monospacedDigit())
            HStack(alignment: .bottom, spacing: 8) {
                ForEach(months) { month in
                    monthColumn(month, peak: peak, showLabel: showLabels)
                }
            }
            .padding(.vertical, 8)
            .accessibilityHidden(true)
            caption("stats.recap.rhythm.caption")
        }
        .frame(maxWidth: 720, alignment: .leading)
    }

    private func monthColumn(_ month: YearRecapReport.Month, peak: YearRecapReport.Month,
                             showLabel: Bool) -> some View {
        let barHeight = max(3, 104 * CGFloat(month.activeMs) / CGFloat(peak.activeMs))
        let fill = month == peak ? violet : Color.primary.opacity(0.2)
        return VStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 4).fill(fill).frame(height: barHeight)
            if showLabel {
                Text(verbatim: monthName(month.month, abbreviated: true))
                    .font(.caption2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var finale: some View {
        VStack(alignment: .leading, spacing: 22) {
            headline("stats.recap.finale.title")
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 12) { finalNumbers }
                VStack(spacing: 10) { finalNumbers }
            }
            if !isDemo {
                caption(requestCount == nil ? "stats.recap.finale.caption" : "stats.recap.finale.withRequests")
            }
        }
        .frame(maxWidth: 800, alignment: .leading)
    }

    @ViewBuilder private var finalNumbers: some View {
        YearRecapMetricTile(label: "stats.history.viewingTime", value: report.viewingMs.map(Self.duration) ?? "—", symbol: "clock")
        YearRecapMetricTile(label: "stats.recap.finale.days", value: report.activeDays.formatted(), symbol: "calendar")
        if report.facts.completedViews > 0 {
            YearRecapMetricTile(label: "stats.recap.finale.completed", value: report.facts.completedViews.formatted(), symbol: "checkmark.seal")
        }
        if let requestCount {
            YearRecapMetricTile.requests(requestCount)
        }
    }

    private func headline(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font((wide ? Font.largeTitle : .title).weight(.bold))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($headingFocused)
            .accessibilityIdentifier("statistics.recap.slide.\(slide.rawValue)")
            .task {
                await Task.yield()
                headingFocused = true
            }
    }

    private func caption(_ message: LocalizedStringKey) -> some View {
        Text(message).font(.subheadline).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var splitLayout: AnyLayout {
        if wide { AnyLayout(HStackLayout(spacing: 42)) }
        else { AnyLayout(VStackLayout(alignment: .leading, spacing: 22)) }
    }

    private var violet: Color { StatisticsTint.violet.color(in: colorScheme) }

    private func monthName(_ month: Int, abbreviated: Bool = false) -> String {
        let date = YearRecapCalendar.date(YearRecapCalendar.ms(year: report.year, month: month))
        return date.formatted(Date.FormatStyle(timeZone: .gmt).month(abbreviated ? .abbreviated : .wide))
    }

    private static func duration(_ milliseconds: Int64) -> String {
        let duration = Duration.milliseconds(milliseconds)
        if milliseconds < 1_000 { return String(localized: "stats.recap.time.underSecond") }
        if milliseconds < 60_000 { return duration.formatted(.units(allowed: [.seconds], width: .abbreviated)) }
        return duration.formatted(.units(allowed: [.hours, .minutes], width: .abbreviated, maximumUnitCount: 2))
    }
}

struct YearRecapMetricTile: View {
    let label: LocalizedStringKey
    let value: String
    let symbol: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Image(systemName: symbol)
                .foregroundStyle(StatisticsTint.violet.color(in: colorScheme)).accessibilityHidden(true)
            Text(value).font(.title2.weight(.bold)).monospacedDigit()
            Text(label).font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.075), in: RoundedRectangle(cornerRadius: 18))
        .accessibilityElement(children: .combine)
    }

    static func requests(_ count: Int) -> some View {
        YearRecapMetricTile(label: "stats.recap.requests", value: count.formatted(), symbol: "paperplane")
            .accessibilityIdentifier("statistics.recap.seerrRequests")
    }
}

private struct YearRecapPoster: View {
    let title: YearRecapReport.Title
    let isDemo: Bool
    let isMarathon: Bool
    let load: (YearRecapReport.Title) async -> Data?
    @State private var image: PlatformImage?

    var body: some View {
        GeometryReader { proxy in
            Group {
                if let image, title.hasPoster {
                    Image(platformImage: image).resizable().scaledToFill()
                } else if isDemo {
                    YearRecapDemoPoster(isMarathon: isMarathon)
                } else {
                    ZStack {
                        Rectangle()
                            .fill(.linearGradient(colors: [.primary.opacity(0.13), .primary.opacity(0.04)],
                                                  startPoint: .topLeading, endPoint: .bottomTrailing))
                        Image(systemName: isMarathon ? "tv" : "film")
                            .font(.largeTitle.weight(.light)).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipShape(RoundedRectangle(cornerRadius: 19))
        }
        .accessibilityHidden(true)
        .task(id: title) {
            image = nil
            guard !isDemo, title.hasPoster, let data = await load(title), !Task.isCancelled else { return }
            image = PlatformImage(data: data)
        }
    }
}

private struct YearRecapOrbit: View {
    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width * 0.86, y: size.height * 0.86)
            for ring in 0..<18 {
                let radius = size.height * (0.25 + 0.09 * CGFloat(ring))
                var orbit = Path()
                orbit.addArc(center: center, radius: radius, startAngle: .degrees(189), endAngle: .degrees(339), clockwise: false)
                let color = ring.isMultiple(of: 3) ? Color.cyan : StatisticsTint.violet.color(in: .dark)
                context.stroke(orbit, with: .color(color.opacity(ring.isMultiple(of: 3) ? 0.38 : 0.25)),
                               lineWidth: ring.isMultiple(of: 3) ? 2 : 1)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct YearRecapDemoPoster: View {
    let isMarathon: Bool

    var body: some View {
        let highlight: Color = isMarathon ? .cyan : .orange
        let shadows: Color = isMarathon ? Color(red: 0.05, green: 0.22, blue: 0.25) : Color(red: 0.30, green: 0.10, blue: 0.22)
        Canvas { context, size in
            let w = size.width, h = size.height
            let sky = CGRect(origin: .zero, size: size)
            context.fill(Path(sky), with: .linearGradient(.init(colors: [.black, shadows, highlight]),
                                                           startPoint: .zero, endPoint: CGPoint(x: 0, y: h)))
            let moon = CGRect(x: w * 0.31, y: h * 0.19, width: w * 0.38, height: w * 0.38)
            context.fill(Path(ellipseIn: moon), with: .color(highlight))
            for layer in 0..<4 {
                let y = h * (0.56 + CGFloat(layer) * 0.11)
                let crest = w * (layer.isMultiple(of: 2) ? 0.27 : 0.72)
                var ridge = Path()
                ridge.move(to: CGPoint(x: 0, y: y))
                ridge.addQuadCurve(to: CGPoint(x: w, y: y + h * 0.15), control: CGPoint(x: crest, y: y - h * 0.27))
                ridge.addLine(to: CGPoint(x: w, y: h))
                ridge.addLine(to: CGPoint(x: 0, y: h))
                ridge.closeSubpath()
                context.fill(ridge, with: .color(.black.opacity(0.36 + Double(layer) * 0.17)))
            }
        }
    }
}
