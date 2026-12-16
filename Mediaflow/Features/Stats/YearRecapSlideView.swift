import SwiftUI

struct YearRecapSlideView: View {
    let story: YearRecapStory
    let slide: YearRecapReport.Slide
    let wide: Bool
    let height: CGFloat
    let poster: (YearRecapReport.Title) async -> Data?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale
    @AccessibilityFocusState(for: .voiceOver) private var headingFocused: Bool

    private var report: YearRecapReport { story.report }
    private var palette: YearRecapPalette { .init(slide, scheme: colorScheme) }
    private var alignment: HorizontalAlignment { wide ? .leading : .center }
    private var artHeight: CGFloat {
        if wide { return min(460, height * 0.80) }
        return min(380, height * (height < 550 ? 0.36 : 0.42))
    }

    var body: some View {
        Group {
            if wide {
                HStack(spacing: 42) {
                    copy.frame(maxWidth: .infinity, alignment: .leading)
                    illustration.frame(maxWidth: .infinity)
                }
            } else {
                VStack(spacing: height < 550 ? 12 : 22) {
                    illustration
                    copy
                }
            }
        }
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
        // Keep a long title or accessibility text inside the available story area.
        // Measure the natural height first, then fit the poster as a single composition.
        .visualEffect { view, geometry in
            let scale = min(1, height / max(1, geometry.size.height))
            return view.scaleEffect(scale)
        }
    }

    private var copy: some View {
        VStack(alignment: alignment, spacing: height < 500 ? 9 : (wide ? 18 : 12)) {
            if slide == .cover {
                HStack(spacing: 6) {
                    Image("MediaflowSymbol").renderingMode(.template)
                        .resizable().scaledToFit().frame(width: 24, height: 24)
                        .accessibilityHidden(true)
                    Text(verbatim: AppBrand.displayName)
                }
                .font(.headline.weight(.bold))
            }
            Text(heading)
                .font((wide ? Font.title : .title2).weight(.bold))
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($headingFocused)
                .accessibilityIdentifier("statistics.recap.slide.\(slide.rawValue)")
                .task {
                    await Task.yield()
                    if !Task.isCancelled { headingFocused = true }
                }
            details
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Image(systemName: "sparkles").accessibilityHidden(true)
                Text(story.note(for: slide)).multilineTextAlignment(.leading)
            }
            .font((wide ? Font.title3 : .body).weight(.semibold).italic())
            .foregroundStyle(.black)
            .padding(.horizontal, 16).padding(.vertical, 12)
            .background(palette.paper, in: RoundedRectangle(cornerRadius: 16))
            .rotationEffect(.degrees(-1.5))
            .padding(.top, 6)
        }
        .multilineTextAlignment(wide ? .leading : .center)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var heading: LocalizedStringKey {
        switch slide {
        case .cover: "stats.recap.title"
        case .time: story.durationMs == nil ? "stats.recap.plays" : "stats.recap.time.title"
        case .format: "stats.recap.posters.format"
        case .genres: "stats.recap.genres.title"
        case .rewatch: report.rewatch == nil ? "stats.recap.posters.feature" : "stats.recap.rewatch.title"
        case .rhythm: story.activePeak == nil && story.startPeak == nil
            ? "stats.recap.posters.weekday" : "stats.recap.rhythm.title"
        case .marathon: report.marathon == nil ? "stats.recap.posters.series" : "stats.recap.marathon.title"
        case .doubleBill: "stats.recap.posters.doubleBill"
        case .requests: "stats.recap.requests"
        case .persona: "stats.recap.posters.role"
        case .finale: "stats.recap.finale.title"
        }
    }

    private var viewingTime: String? {
        guard let ms = story.durationMs else { return nil }
        guard story.estimatedTime else { return Self.duration(ms) }
        let rounded = ms >= 36_000_000
            ? Duration.milliseconds(ms).formatted(.units(allowed: [.hours], width: .abbreviated))
            : Self.duration(ms)
        return "≈ " + rounded
    }

    @ViewBuilder private var details: some View {
        switch slide {
        case .cover:
            number(String(report.year), size: wide ? 154 : 108)
        case .time:
            if let viewingTime {
                number(viewingTime)
                if let days = story.activeDays {
                    Text("stats.recap.days \(days)").font(.headline)
                }
            } else {
                number(report.recordedSessions.formatted())
            }
        case .format:
            bigTitle(story.episodes > story.movies ? "stats.recap.posters.format.episodes" :
                        (story.movies > story.episodes ? "stats.recap.posters.format.movies" : "stats.recap.posters.format.both"))
            VStack(alignment: alignment, spacing: 6) {
                if story.movies > 0 { Text("stats.recap.time.movies \(story.movies)") }
                if story.episodes > 0 { Text("stats.recap.time.episodes \(story.episodes)") }
            }
            .font(.title2.weight(.semibold))
        case .genres:
            if let first = story.genres.first {
                bigTitle(Text(verbatim: first.name))
                Text("stats.recap.posters.titles \(first.titles)").font(.title3.bold())
            }
        case .rewatch:
            if let movie = story.movie {
                bigTitle(Text(verbatim: movie.name))
                if report.rewatch != nil {
                    Text("stats.recap.timesFinished \(movie.count)").font(.title3.bold())
                } else {
                    Text("stats.recap.posters.starts \(movie.count)").font(.title3.bold())
                }
            }
        case .rhythm:
            if let peak = story.activePeak {
                bigTitle(Text(verbatim: monthName(peak.month)))
                number(Self.duration(peak.activeMs), size: wide ? 68 : 46)
            } else if let highlights = story.highlights {
                if let peak = story.startPeak {
                    bigTitle(Text(verbatim: monthName(peak)))
                    Text("stats.recap.posters.starts \(highlights.months[peak - 1])").font(.title3.bold())
                } else if let day = highlights.peakWeekday {
                    bigTitle(Text(verbatim: weekday(day)))
                    Text("stats.recap.posters.starts \(highlights.weekdays[day])").font(.title3.bold())
                }
            }
        case .marathon:
            if let series = story.series {
                bigTitle(Text(verbatim: series.name))
                if report.marathon != nil {
                    Text("stats.recap.marathon.episodes \(series.count)").font(.title3.bold())
                } else {
                    Text("stats.recap.time.episodes \(series.count)").font(.title3.bold())
                }
            }
        case .doubleBill:
            if let day = story.highlights?.busyDay {
                bigTitle(Text(day.date, format: Date.FormatStyle(timeZone: .gmt).day().month(.wide)))
                Text("stats.recap.posters.titles \(day.titles)").font(.title3.bold())
            }
        case .requests:
            if let count = story.requestCount {
                number(count.formatted(), size: wide ? 142 : 106)
                    .accessibilityIdentifier("statistics.recap.seerrRequests")
            }
        case .persona:
            bigTitle(story.role.title)
            Text(story.role.reason).font(.headline)
        case .finale:
            number(String(report.year), size: wide ? 115 : 76)
        }
    }

    @ViewBuilder private var illustration: some View {
        switch slide {
        case .genres:
            genreChart
        case .rhythm:
            rhythmChart
        case .finale:
            credits
        default:
            YearRecapSpotlight(palette: palette) {
                switch slide {
                case .cover:
                    YearRecapProp(object: .popcorn)
                case .time:
                    YearRecapProp(object: .reel)
                case .format:
                    YearRecapProp(object: .television)
                case .rewatch, .marathon:
                    if let title = slide == .rewatch ? story.movie : story.series {
                        YearRecapPoster(title: title, isSeries: slide == .marathon, load: poster)
                            .id(title.itemId)
                    }
                case .doubleBill:
                    HStack(spacing: -18) {
                        YearRecapProp(object: .popcorn).rotationEffect(.degrees(-12))
                        YearRecapProp(object: .popcorn).rotationEffect(.degrees(18))
                    }
                case .requests:
                    if let count = story.requestCount { YearRecapTickets(count: count, year: report.year, palette: palette) }
                case .persona:
                    YearRecapProp(object: .award)
                case .genres, .rhythm, .finale: EmptyView()
                }
            }
            .frame(height: artHeight)
        }
    }

    private var genreChart: some View {
        VStack(spacing: wide ? 16 : 9) {
            ForEach(Array(story.genres.enumerated()), id: \.element.id) { index, genre in
                HStack(spacing: 14) {
                    Text(verbatim: "0\(index + 1)")
                        .font(.system(size: wide ? 58 : 36, weight: .black, design: .rounded))
                        .opacity(0.5)
                        .accessibilityHidden(true)
                    Text(verbatim: genre.name)
                        .font((wide ? Font.title2 : .headline).weight(.heavy))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Text(genre.titles.formatted()).font(.title3.monospacedDigit().bold())
                }
                .foregroundStyle(index == 0 ? .black : .white)
                .padding(.horizontal, wide ? 22 : 14)
                .padding(.vertical, wide ? 14 : 9)
                .background(index == 0 ? palette.paper : Color.indigo.opacity(index == 1 ? 1 : 0.88),
                            in: RoundedRectangle(cornerRadius: 16))
                .rotationEffect(.degrees(index == 1 ? 2 : -3))
                .accessibilityElement(children: .combine)
            }
        }
        .shadow(color: .black.opacity(0.15), radius: 12, y: 8)
        .padding(.vertical, 14)
        .frame(maxWidth: 500, minHeight: artHeight * 0.77)
    }

    private struct Bar: Identifiable {
        let id: Int
        let label: String
        let fullLabel: String
        let value: Double
        let spoken: Text
        let peak: Bool
    }

    private var bars: [Bar] {
        if let peak = story.activePeak {
            return report.comparableMonths.map { month in
                Bar(id: month.month, label: monthName(month.month, abbreviated: true), fullLabel: monthName(month.month),
                    value: Double(month.activeMs) / Double(peak.activeMs), spoken: Text(Self.duration(month.activeMs)),
                    peak: month == peak)
            }
        }
        guard let highlights = story.highlights else { return [] }
        if let peak = story.startPeak {
            return highlights.months.prefix(report.months.count).enumerated().map { index, count in
                Bar(id: index, label: monthName(index + 1, abbreviated: true), fullLabel: monthName(index + 1),
                    value: Double(count) / Double(highlights.months[peak - 1]),
                    spoken: Text("stats.recap.posters.starts \(count)"), peak: index + 1 == peak)
            }
        }
        guard let peak = highlights.peakWeekday else { return [] }
        return highlights.weekdays.enumerated().map { index, count in
            Bar(id: index, label: weekday(index, abbreviated: true), fullLabel: weekday(index),
                value: Double(count) / Double(highlights.weekdays[peak]), spoken: Text("stats.recap.posters.starts \(count)"),
                peak: index == peak)
        }
    }

    private var rhythmChart: some View {
        let values = bars
        return HStack(alignment: .bottom, spacing: wide ? 9 : 5) {
            ForEach(values) { bar in
                VStack(spacing: 8) {
                    if bar.peak { Image(systemName: "sparkle").font(.title2.bold()) }
                    Capsule()
                        .fill(bar.peak ? palette.paper : Color.primary.opacity(0.38))
                        .frame(maxWidth: 46)
                        .frame(height: max(5, artHeight * 0.69 * bar.value))
                        .shadow(color: bar.peak ? palette.paper.opacity(0.42) : .clear, radius: 12)
                    Text(verbatim: (!wide && values.count > 8) ? String(bar.label.prefix(1)) : bar.label)
                        .font(.caption.bold()).lineLimit(1).minimumScaleFactor(0.55)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: bar.fullLabel))
                .accessibilityValue(bar.spoken)
            }
        }
        .frame(maxWidth: 500)
        .padding(.vertical, 10)
    }

    private var credits: some View {
        VStack(spacing: height < 500 ? 9 : (wide ? 18 : 12)) {
            HStack {
                Image("MediaflowSymbol").renderingMode(.template).resizable().scaledToFit().frame(width: 22, height: 22)
                Text(verbatim: AppBrand.displayName).font(.headline)
                Spacer()
                Text(verbatim: "№ \(report.year)").font(.headline.monospaced())
            }
            .lineLimit(1)
            .minimumScaleFactor(0.55)
            .accessibilityHidden(true)
            Rectangle().frame(height: 1.5)
            if let viewingTime { credit("stats.history.tableDuration", viewingTime) }
            credit("stats.recap.plays", report.recordedSessions.formatted())
            if let days = story.activeDays { credit("stats.recap.finale.days", days.formatted()) }
            if story.hasTitleCounts {
                if story.movies > 0 { credit("detail.collection.filter.movies", story.movies.formatted()) }
                if story.episodes > 0 { credit("player.episodes", story.episodes.formatted()) }
            }
            if report.tracearr == nil && report.facts.completedViews > 0 {
                credit("stats.recap.finale.completed", report.facts.completedViews.formatted())
            }
            if let count = story.requestCount {
                credit("stats.recap.requests", count.formatted())
                    .accessibilityIdentifier("statistics.recap.seerrRequests")
            }
        }
        .foregroundStyle(.black)
        .padding(wide ? 30 : 20)
        .background(Color(red: 1, green: 0.964, blue: 0.84), in: RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.22), radius: 16, y: 10)
        .rotationEffect(.degrees(wide ? 3 : 1))
        .frame(maxWidth: 500)
    }

    private func credit(_ label: LocalizedStringKey, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).font(.body.weight(.medium))
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: value).font(.title3.weight(.black).monospacedDigit())
        }
        .lineLimit(1)
        .minimumScaleFactor(0.55)
        .accessibilityElement(children: .combine)
    }

    private func number(_ string: String, size: CGFloat? = nil) -> some View {
        let size = (size ?? (wide ? 94 : 70)) * (height < 420 ? 0.68 : 1)
        return Text(verbatim: string)
            .font(.system(size: size, weight: .black, design: .rounded))
            .tracking(-size * 0.045)
            .lineLimit(1)
            .minimumScaleFactor(0.33)
    }

    private func bigTitle(_ text: Text) -> some View {
        text.font(.system(size: height < 420 ? 32 : (wide ? 58 : 40), weight: .black, design: .rounded))
            .tracking(-1.1)
            .lineLimit(4)
            .minimumScaleFactor(0.52)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func bigTitle(_ key: LocalizedStringKey) -> some View { bigTitle(Text(key)) }

    private func monthName(_ month: Int, abbreviated: Bool = false) -> String {
        let date = YearRecapCalendar.date(YearRecapCalendar.ms(year: report.year, month: month))
        return date.formatted(Date.FormatStyle(locale: locale, timeZone: .gmt)
            .month(abbreviated ? .abbreviated : .wide)).capitalized(with: locale)
    }

    private func weekday(_ day: Int, abbreviated: Bool = false) -> String {
        var calendar = YearRecapCalendar.utc
        calendar.locale = locale
        let labels = abbreviated ? calendar.shortStandaloneWeekdaySymbols : calendar.standaloneWeekdaySymbols
        return labels[(day + 1) % 7].capitalized(with: locale)
    }

    private static func duration(_ milliseconds: Int64) -> String {
        if milliseconds == 0 { return Duration.zero.formatted(.units(allowed: [.minutes], width: .abbreviated)) }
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

// The same inputs always get the same line. Nothing leaves the device for copywriting.
extension YearRecapStory {
    var role: (title: LocalizedStringKey, reason: LocalizedStringKey) {
        switch persona {
        case .encore: ("stats.recap.role.encore", "stats.recap.role.encoreWhy \(report.rewatch?.count ?? 0)")
        case .serial:
            if let marathon = report.marathon {
                ("stats.recap.role.serial", "stats.recap.role.serialWhy \(marathon.count)")
            } else {
                ("stats.recap.role.serial", "stats.recap.role.episodeWhy")
            }
        case .curator: ("stats.recap.role.curator", "stats.recap.role.curatorWhy \(requestCount ?? 0)")
        case .explorer: ("stats.recap.role.explorer", "stats.recap.role.explorerWhy")
        case .cinephile: ("stats.recap.role.cinephile", "stats.recap.role.cinephileWhy")
        case .debut: ("stats.recap.role.debut", "stats.recap.role.debutWhy")
        }
    }

    func note(for slide: Slide) -> LocalizedStringKey {
        switch slide {
        case .cover:
            if report.recordedSessions >= 100 { return "stats.recap.joke.house" }
            if report.recordedSessions >= 10 { return "stats.recap.joke.seat" }
            return "stats.recap.joke.short"
        case .time:
            let time = durationMs ?? 0
            let features = Int(time / 5_400_000)
            if features > 1 { return "stats.recap.joke.screenings \(features)" }
            return time < 600_000 ? "stats.recap.joke.corn" : "stats.recap.joke.break"
        case .format:
            if movies == episodes { return "stats.recap.joke.tie" }
            return movies > episodes ? "stats.recap.joke.films" : "stats.recap.joke.next"
        case .genres:
            let genre = genres.first?.name.lowercased() ?? ""
            if ["фантаст", "sci-fi", "science fiction"].contains(where: genre.contains) { return "stats.recap.joke.space" }
            if ["ужас", "horror", "триллер", "thriller"].contains(where: genre.contains) { return "stats.recap.joke.lights" }
            if ["драм", "drama", "мелодрам", "romance"].contains(where: genre.contains) { return "stats.recap.joke.tissues" }
            if ["комед", "comedy"].contains(where: genre.contains) { return "stats.recap.joke.laugh" }
            if ["детектив", "mystery", "криминал", "crime"].contains(where: genre.contains) { return "stats.recap.joke.detective" }
            return genres.count > 1 ? "stats.recap.joke.taste" : "stats.recap.joke.oneGenre"
        case .rewatch:
            if let rewatch = report.rewatch {
                return rewatch.count > 2 ? "stats.recap.joke.dub" : "stats.recap.joke.twist"
            }
            return (movie?.count ?? 0) > 1 ? "stats.recap.joke.repeat" : "stats.recap.joke.poster"
        case .rhythm:
            if let month = activePeak?.month ?? startPeak {
                return (6...8).contains(month) ? "stats.recap.joke.summer" : "stats.recap.joke.month"
            }
            return (highlights?.peakWeekday ?? 0) >= 5 ? "stats.recap.joke.weekend" : "stats.recap.joke.weekday"
        case .marathon:
            if let marathon = report.marathon {
                return marathon.count >= 5 ? "stats.recap.joke.unit" : "stats.recap.joke.trilogy"
            }
            return (series?.count ?? 0) > 1 ? "stats.recap.joke.neighbours" : "stats.recap.joke.pilot"
        case .doubleBill:
            return (highlights?.busyDay?.titles ?? 0) > 2 ? "stats.recap.joke.festival" : "stats.recap.joke.double"
        case .requests:
            switch requestCount ?? 0 {
            case 0: return "stats.recap.joke.noRequest"
            case 1: return "stats.recap.joke.oneRequest"
            case 2...9: return "stats.recap.joke.request"
            default: return "stats.recap.joke.buyer"
            }
        case .persona:
            switch persona {
            case .encore: return "stats.recap.joke.roleEncore"
            case .serial: return "stats.recap.joke.roleSerial"
            case .curator: return "stats.recap.joke.roleCurator"
            case .explorer: return "stats.recap.joke.roleExplorer"
            case .cinephile: return "stats.recap.joke.roleFilm"
            case .debut: return "stats.recap.joke.roleDebut"
            }
        case .finale:
            if report.facts.completedViews > 10 { return "stats.recap.joke.credits" }
            return report.recordedSessions > 3 ? "stats.recap.joke.sequel" : "stats.recap.joke.teaser"
        }
    }
}
