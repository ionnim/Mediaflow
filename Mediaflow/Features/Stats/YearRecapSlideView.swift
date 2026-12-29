import SwiftUI

struct YearRecapSlideView: View {
    let story: YearRecapStory
    let slide: YearRecapReport.Slide
    let wide: Bool
    let height: CGFloat
    let poster: (YearRecapReport.Title) async -> Data?
    var posters: [String: Data] = [:]
    var actorPortrait: Data? = nil
    var animateOnAppear = true
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var entered = false
    @AccessibilityFocusState(for: .voiceOver) private var headingFocused: Bool

    private var report: YearRecapReport { story.report }
    private var reportZone: TimeZone { report.calendar.timeZone }
    private var english: Bool { locale.language.languageCode?.identifier == "en" }
    private var revealed: Bool { !animateOnAppear || reduceMotion || entered }
    private var nightShare: Double {
        guard let data = story.spotlight, data.totalStarts > 0 else { return 0 }
        return Double(data.nightStarts) / Double(data.totalStarts)
    }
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
        .onAppear { entered = true }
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
                Text(story.note(for: slide, locale: locale)).multilineTextAlignment(.leading)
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
        case .firstMovie: english ? "First film of the year" : "Первый фильм года"
        case .night: english ? "After dark" : "Ночные сеансы"
        case .streak: english ? "Movie streak" : "Кино без перерыва"
        case .calendar: english ? "Your movie calendar" : "Ваш кинокалендарь"
        case .director: english ? "In the director’s chair" : "В режиссёрском кресле"
        case .actor: english ? "A familiar face" : "Знакомое лицо"
        case .critic: english ? "Your verdict" : "Ваш вердикт"
        case .series: english ? "Series of the year" : "Сериал года"
        case .quizTime, .quizMovies: ""
        case .time: story.durationMs == nil ? "stats.recap.plays" : "stats.recap.time.title"
        case .format: "stats.recap.posters.format"
        case .genres: "stats.recap.genres.title"
        case .rewatch: report.rewatch == nil ? "stats.recap.posters.feature" : "stats.recap.rewatch.title"
        case .rhythm: story.activePeak == nil && story.startPeak == nil
            ? "stats.recap.posters.weekday" : "stats.recap.rhythm.title"
        case .marathon: report.marathon == nil ? "stats.recap.posters.series" : "stats.recap.marathon.title"
        case .doubleBill: "stats.recap.posters.doubleBill"
        case .requests: story.requestCount == nil ? (english ? "Your ticket stubs" : "Билеты года") : "stats.recap.requests"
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
        case .firstMovie, .night, .streak, .calendar, .director, .actor, .critic, .series:
            spotlightDetails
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
                bigTitle(Text(day.date, format: Date.FormatStyle(locale: locale, timeZone: reportZone).day().month(.wide)))
                Text("stats.recap.posters.titles \(day.titles)").font(.title3.bold())
            }
        case .requests:
            if let count = story.requestCount {
                number(count.formatted(), size: wide ? 116 : 88)
                    .accessibilityIdentifier("statistics.recap.seerrRequests")
                if let available = story.availableCount {
                    labeledCount(english ? "Available" : "Доступно", count: available, icon: "checkmark.circle.fill")
                }
                if let watched = story.watchedCount {
                    labeledCount(english ? "Watched" : "Посмотрели", count: watched, icon: "play.circle.fill")
                }
            } else {
                number(report.recordedSessions.formatted(), size: wide ? 116 : 88)
                Text(verbatim: english ? "Playback starts" : "Столько раз вы нажимали «Смотреть»")
                    .font(.title3.bold())
            }
        case .persona:
            bigTitle(story.role.title)
            Text(story.role.reason).font(.headline)
        case .quizTime, .quizMovies, .finale:
            EmptyView()
        }
    }

    @ViewBuilder private var spotlightDetails: some View {
        if slide == .series, let show = story.highlights?.series {
            bigTitle(Text(verbatim: show.name))
            Text("stats.recap.time.episodes \(show.count)").font(.title3.bold())
        } else if let data = story.spotlight {
            switch slide {
            case .firstMovie:
                if let title = data.firstMovie {
                    bigTitle(Text(verbatim: title.name))
                }
                if let stamp = data.firstMovieUtcMs {
                    Text(YearRecapCalendar.date(stamp),
                         format: Date.FormatStyle(locale: locale, timeZone: reportZone).day().month(.wide))
                        .font(.title2.bold())
                }
            case .night:
                number(nightShare.formatted(.percent.precision(.fractionLength(0...1)).locale(locale)))
                Text(verbatim: english ? "of starts between 10 pm and 6 am" : "запусков с 22:00 до 06:00")
                    .font(.title3.bold())
            case .streak:
                number(data.streak.formatted())
                Text(verbatim: english ? "days in a row" : "\(dayUnit(data.streak)) подряд").font(.title2.bold())
            case .calendar:
                let count = data.days.filter { $0 != 0 }.count
                number(count.formatted())
                Text(verbatim: english ? (count == 1 ? "day with movies or shows" : "days with movies or shows") :
                     "\(dayUnit(count)) с кино и сериалами").font(.title3.bold())
            case .director, .actor:
                if let person = slide == .actor ? data.actor : data.director {
                    bigTitle(Text(verbatim: person.name))
                    Text("stats.recap.posters.titles \(person.titles)").font(.title3.bold())
                }
            case .critic:
                if let average = data.averageRating, data.ratings > 0 {
                    let value = (average * 2).formatted(.number.precision(.fractionLength(1)).locale(locale))
                    number(value + " / 10")
                    labeledCount(english ? "Ratings" : "Оценок", count: data.ratings, icon: "star.fill")
                    if data.reviews > 0 {
                        labeledCount(english ? "Reviews" : "Отзывов", count: data.reviews, icon: "quote.bubble.fill")
                    }
                } else {
                    number(data.reviews.formatted())
                    Text(verbatim: english ? "Reviews written" : "Ваши отзывы").font(.title3.bold())
                }
            default:
                EmptyView()
            }
        }
    }

    private func dayUnit(_ count: Int) -> String {
        if (11...14).contains(count % 100) { return "дней" }
        return switch count % 10 { case 1: "день"; case 2...4: "дня"; default: "дней" }
    }

    private func labeledCount(_ label: String, count: Int, icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).accessibilityHidden(true)
            Text(verbatim: label)
            Text(count, format: .number).fontWeight(.black).monospacedDigit()
        }
        .font(.title3.weight(.semibold))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var illustration: some View {
        switch slide {
        case .genres:
            genreChart
        case .rhythm:
            rhythmChart
        case .calendar:
            dayChart
        case .quizTime, .quizMovies, .finale:
            EmptyView()
        default:
            YearRecapSpotlight(palette: palette) {
                switch slide {
                case .cover:
                    RecapCollage(titles: story.posterTitles, posters: posters)
                case .time:
                    YearRecapProp(object: .reel)
                case .format:
                    YearRecapProp(object: .television)
                case .firstMovie, .rewatch, .marathon, .series:
                    if let title = featuredTitle {
                        YearRecapPoster(title: title, isSeries: slide == .marathon || slide == .series, load: poster)
                            .id(title.itemId)
                            .overlay { posterBadge }
                    }
                case .night:
                    nightDial
                case .streak:
                    calendarPage
                case .actor, .director:
                    personCredit
                case .critic:
                    pressPass
                case .doubleBill:
                    HStack(spacing: -18) {
                        YearRecapProp(object: .popcorn).rotationEffect(.degrees(-12))
                        YearRecapProp(object: .popcorn).rotationEffect(.degrees(18))
                    }
                case .requests:
                    YearRecapTickets(count: story.requestCount ?? report.recordedSessions, year: report.year, palette: palette)
                case .persona:
                    YearRecapProp(object: .award)
                case .genres, .rhythm, .calendar, .quizTime, .quizMovies, .finale: EmptyView()
                }
            }
            .frame(height: artHeight)
        }
    }

    private var featuredTitle: YearRecapReport.Title? {
        switch slide {
        case .firstMovie: story.spotlight?.firstMovie
        case .rewatch: story.movie
        case .marathon: story.series
        case .series: story.highlights?.series
        default: nil
        }
    }

    @ViewBuilder private var posterBadge: some View {
        if slide == .firstMovie || slide == .marathon {
            GeometryReader { proxy in
                let side = min(proxy.size.width, proxy.size.height)
                ZStack {
                    Image(systemName: "seal.fill")
                        .resizable().scaledToFit().foregroundStyle(palette.paper)
                    if slide == .firstMovie {
                        Text(verbatim: "01")
                            .font(.system(size: side * 0.102, weight: .black, design: .rounded))
                    } else {
                        Image(systemName: "forward.fill")
                            .font(.system(size: side * 0.077, weight: .black))
                    }
                }
                .foregroundStyle(.black)
                .frame(width: side * 0.27, height: side * 0.27)
                .shadow(color: .black.opacity(0.23), radius: 5, y: 3)
                .rotationEffect(.degrees(-11))
                .position(x: proxy.size.width * 0.5 - side * 0.30, y: side * 0.23)
            }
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
                        .scaleEffect(x: 1, y: revealed ? 1 : 0.04, anchor: .bottom)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.6).delay(0.028 * Double(bar.id)), value: revealed)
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

    // Keep months aligned by day of month. Future dates and nonexistent days are blank.
    private struct DayRow: Identifiable {
        let id: Int
        let name: String
        let values: [Int]
        var count: Int { values.filter { $0 != 0 }.count }
    }

    private var dayRows: [DayRow] {
        guard let days = story.spotlight?.days else { return [] }
        let through = report.localDays(from: report.fromUtcMs, until: report.untilUtcMs)
        let calendarDays = days.prefix(through)
        var start = 0
        return (1...12).map { month in
            let date = YearRecapCalendar.date(YearRecapCalendar.ms(year: report.year, month: month))
            let length = YearRecapCalendar.utc.range(of: .day, in: .month, for: date)?.count ?? 0
            let values = Array(calendarDays.dropFirst(start).prefix(length))
            start += length
            return DayRow(id: month, name: monthName(month), values: values)
        }
    }

    private var dayChart: some View {
        let h = min(artHeight, wide ? 370 : 278)
        return VStack(spacing: 0) {
            ForEach(dayRows) { row in
                HStack(spacing: 9) {
                    Text(verbatim: String(row.name.prefix(3)).uppercased())
                        .font(.system(size: min(15, h * 0.051), weight: .bold, design: .monospaced))
                        .foregroundStyle(row.count == 0 ? .white.opacity(0.65) : .white)
                        .frame(width: h * 0.116, alignment: .leading)
                    Canvas { context, size in
                        let pitch = size.width / 31
                        let side = min(pitch * 0.73, size.height * 0.76)
                        for (index, value) in row.values.enumerated() {
                            let rect = CGRect(x: pitch * (CGFloat(index) + 0.5) - side / 2,
                                              y: (size.height - side) / 2, width: side, height: side)
                            let tile = Path(roundedRect: rect, cornerRadius: value == 0 ? side / 2 : side / 4)
                            let fill = Color(hue: 0.47 - Double(row.id) * 0.031, saturation: 0.62, brightness: 1)
                            context.fill(tile, with: .color(value == 0 ? .white.opacity(0.17) : fill))
                        }
                    }
                    .opacity(revealed ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.42).delay(Double(row.id) * 0.055), value: revealed)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: row.name))
                .accessibilityValue(Text("stats.recap.days \(row.count)"))
                .accessibilityHidden(row.values.isEmpty)
            }
        }
        .frame(height: h)
        .padding(wide ? 22 : 14)
        .background(.linearGradient(colors: [Color(red: 0.12, green: 0.1, blue: 0.29), .black],
                                    startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 24))
        .overlay { RoundedRectangle(cornerRadius: 24).stroke(.white.opacity(0.26)) }
        .shadow(color: .black.opacity(0.23), radius: 18, y: 12)
        .frame(maxWidth: 535)
    }

    private var nightDial: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            ZStack {
                Circle().fill(.radialGradient(colors: [.indigo, Color(red: 0.05, green: 0.02, blue: 0.22)],
                                               center: .topLeading, startRadius: 0, endRadius: side * 0.82))
                ForEach(0..<24, id: \.self) { hour in
                    Capsule().fill(.white.opacity(hour.isMultiple(of: 3) ? 0.95 : 0.48))
                        .frame(width: side * 0.009, height: side * (hour.isMultiple(of: 3) ? 0.072 : 0.035))
                        .offset(y: -side * 0.365)
                        .rotationEffect(.degrees(Double(hour) * 15))
                }
                Circle()
                    .trim(from: 0, to: revealed ? nightShare : 0)
                    .stroke(palette.paper, style: StrokeStyle(lineWidth: side * 0.055, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(side * 0.045)
                    .shadow(color: palette.paper.opacity(0.65), radius: side * 0.045)
                    .animation(reduceMotion ? nil : .easeOut(duration: 1.15), value: revealed)
                Image(systemName: "moon.stars.fill")
                    .resizable().scaledToFit().symbolRenderingMode(.palette)
                    .foregroundStyle(palette.paper, .white)
                    .frame(width: side * 0.42)
                    .shadow(color: palette.paper.opacity(0.52), radius: side * 0.06)
            }
        }
    }

    private var calendarPage: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            let page = RoundedRectangle(cornerRadius: side * 0.078)
            ZStack {
                page.fill(.indigo).rotationEffect(.degrees(-13))
                page.fill(.white.opacity(0.8)).rotationEffect(.degrees(9))
                VStack(spacing: 0) {
                    Color.red.frame(height: side * 0.17)
                    Image(systemName: "flame.fill")
                        .resizable().scaledToFit()
                        .foregroundStyle(.linearGradient(colors: [.yellow, .orange, .red, .pink],
                                                         startPoint: .bottom, endPoint: .topTrailing))
                        .padding(side * 0.06)
                        .shadow(color: .red.opacity(0.28), radius: side * 0.035, y: 4)
                }
                .frame(maxWidth: .infinity)
                .background(Color(red: 1, green: 0.97, blue: 0.87))
                .clipShape(page)
                .overlay(alignment: .top) {
                    HStack(spacing: side * 0.34) {
                        ForEach(0..<2, id: \.self) { _ in
                            Capsule().fill(.linearGradient(colors: [.black, .white, .gray, .black],
                                                          startPoint: .leading, endPoint: .trailing))
                                .frame(width: side * 0.065, height: side * 0.16)
                        }
                    }
                    .offset(y: -side * 0.065)
                }
            }
            .frame(width: side * 0.77, height: side * 0.75)
            .rotationEffect(.degrees(-6))
            .position(x: proxy.size.width / 2, y: proxy.size.height * 0.53)
        }
    }

    private var personCredit: some View {
        let name = (slide == .actor ? story.spotlight?.actor : story.spotlight?.director)?.name ?? ""
        let parts = name.split(whereSeparator: \.isWhitespace)
        let initials = [parts.first?.first, parts.count > 1 ? parts.last?.first : nil].compactMap { $0 }
        return GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            let monogram = Text(verbatim: String(initials).uppercased())
                .font(.system(size: side * 0.21, weight: .black, design: .rounded))
                .lineLimit(1).minimumScaleFactor(0.45).frame(width: side * 0.42)
            if slide == .actor, let actorPortrait, let portrait = PlatformImage(data: actorPortrait) {
                let cut = RoundedRectangle(cornerRadius: side * 0.065)
                Image(platformImage: portrait)
                    .resizable().scaledToFill()
                    .frame(width: side * 0.69, height: side * 0.90)
                    .clipShape(cut)
                    .overlay(cut.strokeBorder(.white.opacity(0.94), lineWidth: side * 0.019))
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "star.fill")
                            .font(.system(size: side * 0.22, weight: .black))
                            .foregroundStyle(.linearGradient(colors: [.white, palette.paper, .orange],
                                                             startPoint: .top, endPoint: .bottom))
                            .shadow(color: .black.opacity(0.3), radius: side * 0.02, y: side * 0.015)
                            .rotationEffect(.degrees(14))
                            .offset(x: side * 0.08, y: side * 0.04)
                    }
                    .rotationEffect(.degrees(-6))
                    .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
            } else if slide == .actor {
                ZStack {
                    Image(systemName: "star.fill").resizable().scaledToFit()
                        .foregroundStyle(.linearGradient(colors: [.white, palette.paper, .orange],
                                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    Image(systemName: "star").resizable().scaledToFit().padding(side * 0.052)
                        .foregroundStyle(.brown.opacity(0.34))
                    monogram.foregroundStyle(Color(red: 0.29, green: 0.09, blue: 0.13)).offset(y: side * 0.036)
                }
                .rotationEffect(.degrees(-8))
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    clapperStripe(side).rotationEffect(.degrees(revealed ? -12 : -24), anchor: .bottomLeading)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.84), value: revealed)
                    clapperStripe(side).scaleEffect(x: -1, y: 1)
                    VStack(spacing: side * 0.012) {
                        monogram
                        Divider().overlay(.white)
                        Text(verbatim: "\(AppBrand.displayName.uppercased())  /  \(report.year)")
                            .font(.system(size: side * 0.055, weight: .bold, design: .monospaced))
                            .lineLimit(1).minimumScaleFactor(0.5)
                    }
                    .padding(side * 0.04)
                    .foregroundStyle(.white)
                    .background(Color(red: 0.09, green: 0.09, blue: 0.16), in: RoundedRectangle(cornerRadius: side * 0.032))
                }
                .frame(width: side * 0.8)
                .rotationEffect(.degrees(-6))
                .position(x: side * 0.5, y: side * 0.56)
            }
        }
    }

    private func clapperStripe(_ side: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(0..<6, id: \.self) { _ in
                Color.white.frame(width: side / 15).rotationEffect(.degrees(30)).scaleEffect(y: 1.6)
                Color.clear
            }
        }
        .frame(height: side * 0.1)
        .background(.black)
        .clipShape(RoundedRectangle(cornerRadius: side * 0.018))
    }

    private var pressPass: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            VStack(spacing: side * 0.052) {
                Capsule().fill(.black).frame(width: side * 0.2, height: side * 0.034)
                Image(systemName: "quote.opening").font(.system(size: side * 0.215, weight: .black))
                Text(verbatim: english ? "PRESS" : "ПРЕССА")
                    .font(.system(size: side * 0.104, weight: .black, design: .rounded))
                    .fontWidth(.condensed).lineLimit(1).minimumScaleFactor(0.65)
                HStack(spacing: side * 0.017) {
                    if let average = story.spotlight?.averageRating {
                        ForEach(0..<5, id: \.self) { index in
                            let fill = min(1, max(0, average - Double(index)))
                            Image(systemName: "star")
                                .overlay(alignment: .leading) {
                                    Image(systemName: "star.fill")
                                        .mask(alignment: .leading) {
                                            Rectangle().scaleEffect(x: fill, y: 1, anchor: .leading)
                                        }
                                }
                        }
                    } else {
                        Text(verbatim: AppBrand.displayName.uppercased())
                    }
                }
                .font(.system(size: side * 0.074, weight: .black, design: .rounded))
                .foregroundStyle(palette.paper)
                .padding(side * 0.045)
                .background(.black, in: Capsule())
            }
            .foregroundStyle(.black)
            .frame(width: side * 0.67, height: side * 0.87)
            .background(.linearGradient(colors: [.white, palette.paper], startPoint: .top, endPoint: .bottom),
                        in: RoundedRectangle(cornerRadius: side * 0.052))
            .rotationEffect(.degrees(10))
            .position(x: side * 0.5, y: side * 0.5)
        }
    }

    private func number(_ string: String, size: CGFloat? = nil) -> some View {
        let size = (size ?? (wide ? 94 : 70)) * (height < 420 ? 0.68 : 1)
        // Keep units, separators and widths stable while the digits roll into place.
        let display = revealed || slide == .cover ? string : String(string.map { $0.isNumber ? "0" : $0 })
        return Text(verbatim: display)
            .font(.system(size: size, weight: .black, design: .rounded))
            .tracking(-size * 0.045)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.33)
            .contentTransition(.numericText())
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.78), value: revealed)
            .accessibilityLabel(Text(verbatim: string))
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

    func note(for slide: Slide, locale: Locale = .current) -> LocalizedStringKey {
        func line(_ russian: LocalizedStringKey, _ english: LocalizedStringKey) -> LocalizedStringKey {
            locale.language.languageCode?.identifier == "en" ? english : russian
        }
        // Stable across launches, devices and locale changes. No account identifiers enter the seed.
        let seed = slide.rawValue.utf8.reduce(UInt(report.year) &* 31 &+ UInt(report.recordedSessions)) {
            $0 &* 31 &+ UInt($1)
        }
        func pick(_ metric: Int, _ options: LocalizedStringKey...) -> LocalizedStringKey {
            let value = seed &+ UInt(truncatingIfNeeded: metric) &* 17
            let slot = (value ^ (value >> 7) ^ (value >> 15)) % UInt(options.count)
            return options[Int(slot)]
        }
        switch slide {
        case .firstMovie:
            let date = spotlight?.firstMovieUtcMs.map(YearRecapCalendar.date)
            if let date, report.calendar.isDate(date, inSameDayAs: YearRecapCalendar.date(report.fromUtcMs)) {
                return pick(0,
                    line("Ёлку ещё не разобрали, а премьера уже состоялась.", "Still decked out for the holidays, already at the movies."),
                    line("И сразу с первого января в первый ряд.", "January first, front row."),
                    line("Календарь только открыли, а билет уже в кармане.", "New calendar, ticket already in hand."))
            }
            return pick(date.map { report.calendar.component(.day, from: $0) } ?? 0,
                line("Этому фильму досталось право открыть ваш фестиваль.", "This one opened your very own film festival."),
                line("Кнопка «Смотреть» помнит ваше первое свидание.", "The play button remembers your first date."),
                line("Вот чей постер вешаем у входа.", "This poster gets the spot by the door."),
                line("Занавес пошёл вверх именно здесь.", "This is where the curtain went up."),
                line("Первый билет года. Оставим на память?", "First ticket of the year. Keep it as a souvenir?"),
                line("У этой картины билет с номером 001.", "This film got ticket number 001."),
                line("С этого кадра начинается ваш трейлер.", "Your trailer starts with this shot."))
        case .night:
            let nights = spotlight?.nightStarts ?? 0
            if nights > (spotlight?.totalStarts ?? 0) / 2 {
                return pick(nights,
                    line("Для вас «спокойной ночи» звучит как «начинаем сеанс».", "For you, “good night” means “roll the film”."),
                    line("Ваш часовой пояс — вечерний сеанс.", "Your time zone is the late show."),
                    line("Похоже, у луны появился постоянный зритель.", "The moon has a regular guest."),
                    line("Кто рано встаёт, тот пропускает самое интересное.", "Early birds miss the best part."),
                    line("Звёзды вышли. Можно начинать.", "The stars are out. Showtime."))
            }
            return pick(nights,
                line("Луна уже спрашивает, что смотрим сегодня.", "The moon wants to know what’s on tonight."),
                line("Холодильник всё это время работал ночным буфетом.", "Your fridge took the night shift at the snack bar."),
                line("Иногда за шторы отвечает сама природа.", "Sometimes nature draws the curtains."),
                line("Ночной сеанс. Попкорном хрустим шёпотом.", "Late show. Please crunch quietly."),
                line("В темноте особенно удобно искать пульт.", "Finding the remote in the dark is half the fun."))
        case .streak:
            let days = spotlight?.streak ?? 0
            if days >= 14 {
                return pick(days,
                    line("Пульт просит оформить трудовые отношения.", "Your remote would like a full-time contract."),
                    line("Ваш кинозал перешёл на ежедневный график.", "Your cinema went daily."),
                    line("Диван уже узнаёт вас по шагам.", "Your sofa recognises your footsteps."),
                    line("За такую посещаемость пора выдавать абонемент.", "That attendance deserves a season pass."))
            }
            return pick(days,
                line("Вот что значит придерживаться расписания.", "Now that’s how you stick to a schedule."),
                line("Диван забронировал вас на несколько вечеров вперёд.", "The sofa booked you several evenings in advance."),
                line("Дни менялись. Место в первом ряду оставалось за вами.", "Different days, same front-row seat."),
                line("Кино постучало. Вы открыли.", "Cinema knocked. You answered."),
                line("Календарь освоил автопродление.", "Your calendar found auto-renew."),
                line("Сеанс закончился. Завтра в том же зале?", "Show’s over. Same place tomorrow?"))
        case .calendar:
            let count = activeDays ?? 0
            if count >= 180 {
                return pick(count,
                    line("Встретиться с вами проще всего в кинозале.", "The best place to catch you is at the movies."),
                    line("Сколько огней! Можно посадить самолёт.", "Enough lights to land a plane."),
                    line("Ещё немного, и календарь заменит ночник.", "Almost bright enough for a night-light."))
            }
            return pick(count,
                line("Каждая яркая точка — свидание с экраном.", "Every bright dot is a date with the screen."),
                line("Соедините точки. Получится киноплёнка?", "Join the dots. A reel of film?"),
                line("Похоже на созвездие Большого Экрана.", "Behold the Big Screen constellation."),
                line("Мозаика года, собранная по сеансам.", "A mosaic made of movie dates."),
                line("Так выглядит ваш год из космоса.", "Your year as seen from space."),
                line("Вместо дел на день — маленькие премьеры.", "A calendar of tiny premieres."),
                line("Светлячки тоже любят хорошее кино.", "Even fireflies love the movies."))
        case .director:
            return pick(spotlight?.director?.titles ?? 0,
                line("Вы и без титров узнаете, кто за камерой.", "You could pick out that style before the credits roll."),
                line("Есть режиссёры, ради которых вы не читаете описание.", "Some directors have you at the opening credit."),
                line("В графе «режиссёр» для вас спрятан знак качества.", "The director credit doubles as a seal of approval."),
                line("Один почерк, столько разных историй.", "One signature, so many stories."),
                line("Кому-то пора снимать специально для вас.", "Someone should start shooting just for you."),
                line("Вы явно на одной режиссёрской волне.", "You’re on the same creative wavelength."),
                line("Кто тут заказывал авторскую программу?", "Who ordered a director’s showcase?"),
                line("Этот стул на площадке уже занят.", "That director’s chair is taken."),
                line("Режиссёрская версия вашего года.", "The director’s cut of your year."),
                line("Кажется, пора устроить ретроспективу.", "Time for a retrospective?"))
        case .actor:
            return pick(spotlight?.actor?.titles ?? 0,
                line("Снова вы? А я вас в прошлом фильме видел!", "You again? I just saw you in the last film!"),
                line("Похоже, у вас с этим лицом подписан контракт на год.", "You must have signed this face for the whole year."),
                line("Узнаёте даже в гриме?", "Would you recognise them in full makeup?"),
                line("Кастинг на роль знакомого лица закрыт.", "Casting for a familiar face is closed."),
                line("Новые декорации, старые знакомые.", "New scenery, familiar company."),
                line("Кто-то явно знает короткую дорогу на ваш экран.", "Someone knows a shortcut to your screen."),
                line("На следующей встрече уже можно здороваться.", "Next time, feel free to say hello."),
                line("Объявляем почётного гостя вашей гостиной.", "Meet your living room’s guest of honour."),
                line("Вот кому нужен пропуск за кулисы вашего года.", "This face deserves a backstage pass to your year."),
                line("Ваша личная звезда в титрах.", "Your very own star in the credits."))
        case .critic:
            let reviews = spotlight?.reviews ?? 0
            if reviews > 2 {
                return pick(reviews,
                    line("Когда заканчиваются титры, начинается ваша колонка.", "When the credits end, your column begins."),
                    line("Редакция ждёт следующую рецензию.", "The editor is waiting for your next review."),
                    line("Попкорн в одной руке, перо в другой.", "Popcorn in one hand, pen in the other."),
                    line("У вашего кинозала появилась своя газета.", "Your cinema has its own newspaper."))
            }
            if let grade = spotlight?.averageRating, grade < 3 {
                return pick(spotlight?.ratings ?? 0,
                    line("В этом зале звёзды надо заслужить.", "Stars have to be earned in this theater."),
                    line("Гран-при просто так не достанется.", "No easy grand prizes around here."),
                    line("Высота планки впечатляет.", "That’s one high bar."))
            }
            return pick(spotlight?.ratings ?? 0,
                line("В жюри один человек. Решение единогласное.", "A jury of one. A unanimous decision."),
                line("Последнее слово в этом зале за вами.", "You get the last word in this cinema."),
                line("Пресс-показ можно считать открытым.", "The press screening is open."))
        case .series:
            let episodes = highlights?.series?.count ?? 0
            if episodes >= 50 {
                return pick(episodes,
                    line("С такими темпами вас скоро впишут в сценарий.", "At this rate they’ll write you into the show."),
                    line("Осталось получить ключи от декораций.", "All you need now is a key to the set."),
                    line("Уже можно проводить экскурсии по сюжету.", "You could give guided tours of the plot."),
                    "stats.recap.joke.neighbours")
            }
            return pick(episodes,
                line("Заставку уже можно напеть по памяти.", "You could hum the opening theme in your sleep."),
                line("Здесь умеют ставить многоточия.", "This show knows how to leave you hanging."),
                line("Для этой истории одного билета мало.", "One ticket wasn’t enough for this story."),
                line("Кто-то очень удачно придумал кнопку «Далее».", "Good thing someone invented the Next button."),
                line("Хорошая компания. И встреча за встречей.", "Good company, episode after episode."),
                line("У этой истории есть ваш обратный адрес.", "This story has your return address."))
        case .quizTime, .quizMovies:
            return ""
        case .cover:
            let starts = report.recordedSessions
            if starts >= 100 {
                return pick(starts,
                    "stats.recap.joke.house",
                    line("Премьеры, повторы и вы в главной роли.", "Premieres, encores and you in the lead role."),
                    line("Широкий прокат в пределах одной гостиной.", "A wide release in one living room."),
                    line("Похоже, у нас тут целая киноэпопея.", "Looks like we have an epic on our hands."))
            }
            if starts >= 10 {
                return pick(starts,
                    "stats.recap.joke.seat",
                    line("Свет гаснет. Сейчас покажем, как это было.", "Lights down. Let’s see how it went."),
                    line("Ваш год смонтирован и готов к показу.", "Your year is edited and ready to screen."))
            }
            return pick(starts,
                "stats.recap.joke.short",
                line("Короткий метр тоже собирает овации.", "Short films get standing ovations too."),
                line("У каждой саги есть первая сцена.", "Every saga has an opening scene."))
        case .time:
            let time = durationMs ?? 0
            let features = Int(time / 5_400_000)
            if time == 0 { return line("Столько раз вы давали истории шанс.", "That many chances for a story to begin.") }
            if time >= 86_400_000 {
                return pick(features,
                    line("Если убрать антракты, сеанс перейдёт на завтра.", "Skip the breaks and this screening still runs into tomorrow."),
                    line("Даже у часов случилось продолжение.", "Even the clock got a sequel."),
                    line("Ваша режиссёрская версия суток.", "Your director’s cut of a day."),
                    "stats.recap.joke.screenings \(features)")
            }
            if features > 1 {
                return pick(features,
                    "stats.recap.joke.screenings \(features)",
                    line("Часы шли, а сюжет бежал.", "Time walked. The plot ran."),
                    line("В кинозале свои часовые пояса.", "Every cinema has its own time zone."),
                    line("А по ощущениям прошла пара минут?", "Felt like a couple of minutes?"))
            }
            return time < 600_000 ? "stats.recap.joke.corn" : "stats.recap.joke.break"
        case .format:
            if movies == episodes {
                return pick(movies,
                    "stats.recap.joke.tie",
                    line("Монетку подбрасывать не пришлось.", "No coin toss necessary."))
            }
            if movies > episodes {
                return pick(movies,
                    "stats.recap.joke.films",
                    line("Завязка, кульминация и домой до полуночи.", "A beginning, a middle and home by midnight."),
                    line("Вы любите, когда развязка входит в билет.", "You like the ending included in the ticket."),
                    line("Для счастья хватает одного полного метра.", "A feature film is all it takes."))
            }
            return pick(episodes,
                "stats.recap.joke.next",
                line("Ваши два любимых слова — «ранее в…»", "Your two favorite words are “previously on…”"),
                line("Счастье измеряется в сезонах.", "Happiness comes in seasons."),
                line("«Продолжение следует» звучит как приглашение.", "“To be continued” sounds like an invitation."))
        case .genres:
            let genre = genres.first?.name.lowercased() ?? ""
            if ["документ", "documentary"].contains(where: genre.contains) {
                return line("Теперь вы опасный соперник на любой викторине.", "You’re now a force to be reckoned with on trivia night.")
            }
            if ["мульт", "анимац", "animation"].contains(where: genre.contains) {
                return line("У вас в кадре даже чайник может заговорить.", "Even the teapot gets a speaking part.")
            }
            if ["фантаст", "sci-fi", "science fiction"].contains(where: genre.contains) { return "stats.recap.joke.space" }
            if ["ужас", "horror", "триллер", "thriller"].contains(where: genre.contains) { return "stats.recap.joke.lights" }
            if ["драм", "drama", "мелодрам", "romance"].contains(where: genre.contains) { return "stats.recap.joke.tissues" }
            if ["комед", "comedy"].contains(where: genre.contains) { return "stats.recap.joke.laugh" }
            if ["детектив", "mystery", "криминал", "crime"].contains(where: genre.contains) { return "stats.recap.joke.detective" }
            if ["приключ", "adventure"].contains(where: genre.contains) {
                return line("Рюкзак собран. Куда отправимся с дивана?", "Bag packed. Where’s the sofa taking us?")
            }
            if ["боевик", "action"].contains(where: genre.contains) {
                return line("Пристегнитесь. Даже если вы в кресле.", "Buckle up. Even in an armchair.")
            }
            return genres.count > 1 ? "stats.recap.joke.taste" : "stats.recap.joke.oneGenre"
        case .rewatch:
            if let rewatch = report.rewatch {
                if rewatch.count > 2 {
                    return pick(rewatch.count,
                        "stats.recap.joke.dub",
                        line("А вдруг на этот раз концовка изменится?", "What if the ending changes this time?"),
                        line("Здесь уже можно подсказывать реплики.", "You can prompt the actors by now."),
                        line("Дежавю по собственному желанию.", "Déjà vu by popular demand."))
                }
                return pick(rewatch.count,
                    "stats.recap.joke.twist",
                    line("Второй раз — специально ради деталей.", "A second look for all the little details."),
                    line("Повторный показ по просьбе зрителя.", "An encore by audience request."))
            }
            if let count = movie?.count, count > 1 {
                return pick(count,
                    "stats.recap.joke.repeat",
                    line("Кнопка «Смотреть» уже выучила дорогу.", "The play button knows the way."),
                    line("Похоже, этот фильм знает, как вас вернуть.", "This film knows how to bring you back."))
            }
            return "stats.recap.joke.poster"
        case .rhythm:
            if let month = activePeak?.month ?? startPeak {
                switch month {
                case 1, 2, 12:
                    return pick(month,
                        line("Плед снова в главной роли.", "Your blanket got the starring role again."),
                        line("Снег за окном опционален. Кино обязательно.", "Snow optional. Movies essential."))
                case 6...8:
                    return pick(month,
                        "stats.recap.joke.summer",
                        line("Солнечные очки на нос, субтитры покрупнее.", "Sunglasses on, subtitles turned up."))
                case 9...11:
                    return pick(month,
                        line("Сезон листопада и кинопоказов.", "Falling leaves and movie nights."),
                        line("Идеальный прогноз для домашнего кинозала.", "Perfect home cinema weather."))
                default:
                    return pick(month,
                        "stats.recap.joke.month",
                        line("Весной распускаются и ваши планы на кино.", "Even your film plans bloom in spring."))
                }
            }
            return (highlights?.peakWeekday ?? 0) >= 5 ? "stats.recap.joke.weekend" : "stats.recap.joke.weekday"
        case .marathon:
            if let marathon = report.marathon {
                if marathon.count >= 5 {
                    return pick(marathon.count,
                        "stats.recap.joke.unit",
                        line("«Ещё одну» — и так до самых титров.", "“Just one more” took you all the way to the credits."),
                        line("Дистанция серьёзная. Бежал только сюжет.", "Quite a distance. Only the plot had to run."),
                        line("Пульт готов дать показания.", "The remote is ready to testify."))
                }
                return pick(marathon.count,
                    "stats.recap.joke.trilogy",
                    line("Автовоспроизведение нашло родственную душу.", "Autoplay found its soulmate."),
                    line("У серий получилась отличная эстафета.", "A perfectly timed episode relay."))
            }
            if let count = series?.count, count > 1 {
                return pick(count,
                    "stats.recap.joke.neighbours",
                    line("Каждая серия оставляла дверь приоткрытой.", "Every episode left the door ajar."))
            }
            return "stats.recap.joke.pilot"
        case .doubleBill:
            let count = highlights?.busyDay?.titles ?? 0
            if count > 2 {
                return pick(count,
                    "stats.recap.joke.festival",
                    line("Фестиваль на один день. Где получить бейдж?", "A one-day festival. Where do we get a pass?"),
                    line("Кажется, весь прокат заехал к вам в гости.", "The whole box office came over."),
                    line("У кассира сегодня аншлаг.", "Quite a day at the box office."),
                    line("Между сеансами успели за попкорном?", "Time for a popcorn run between shows?"))
            }
            return pick(count,
                "stats.recap.joke.double",
                line("Два билета в одни руки, пожалуйста.", "Two tickets for one, please."),
                line("Один день, две вселенные.", "One day, two universes."),
                line("Отличный повод взять попкорн побольше.", "A great excuse for a larger popcorn."),
                line("Кто сказал, что нужно выбирать?", "Who says you have to choose?"))
        case .requests:
            guard let requestCount else {
                return report.recordedSessions > 100
                    ? line("Пора переходить на годовой абонемент.", "It’s time for a season pass.")
                    : line("Ни одной очереди за билетами. Вот это сервис!", "Not a single line at the box office. Nice!")
            }
            if let watchedCount, watchedCount > 0, watchedCount == requestCount {
                return pick(watchedCount,
                    line("У списка «Посмотрю потом» закончились оправдания.", "Your watchlist ran out of excuses."),
                    line("Заказ выполнен. Зритель тоже справился.", "Order complete. Viewer delivered too."))
            }
            if let watchedCount, watchedCount > 1 {
                return pick(watchedCount,
                    line("Сами составили программу, сами заняли первый ряд.", "You picked the program and took the front row."),
                    line("Вы знаете путь от «Хочу» до «Смотрю».", "You know the way from wishlist to play."))
            }
            switch requestCount {
            case 0: return "stats.recap.joke.noRequest"
            case 1: return "stats.recap.joke.oneRequest"
            case 2...9:
                return pick(requestCount, "stats.recap.joke.request",
                    line("Ваше меню на вечер уже у шефа.", "The chef has your order for tonight."))
            default:
                return pick(requestCount, "stats.recap.joke.buyer",
                    line("Отдел закупок просит ваш автограф.", "The buying team wants your autograph."))
            }
        case .persona:
            switch persona {
            case .encore:
                return pick(report.rewatch?.count ?? 0, "stats.recap.joke.roleEncore",
                    line("Когда вы кричите «Бис!», фильм начинается сначала.", "Your encore starts at frame one."))
            case .serial:
                return pick(episodes, "stats.recap.joke.roleSerial",
                    line("В вашем контракте есть пункт о продолжении.", "Your contract includes a sequel clause."))
            case .curator:
                return pick(requestCount ?? 0, "stats.recap.joke.roleCurator",
                    line("У руля репертуара сегодня вы.", "You’re in charge of the programme."))
            case .explorer:
                return pick(genres.count, "stats.recap.joke.roleExplorer",
                    line("Для вас жанры — это карта путешествий.", "Genres are your travel map."))
            case .cinephile:
                return pick(movies, "stats.recap.joke.roleFilm",
                    line("В титрах вас укажут как ценителя.", "You’ll be credited as a connoisseur."))
            case .debut:
                return pick(report.recordedSessions, "stats.recap.joke.roleDebut",
                    line("Хлопушка готова. Первый дубль!", "Clapperboard ready. Take one!"))
            }
        case .finale:
            if report.facts.completedViews > 10 { return "stats.recap.joke.credits" }
            return report.recordedSessions > 3 ? "stats.recap.joke.sequel" : "stats.recap.joke.teaser"
        }
    }
}

private struct RecapCollage: View {
    let titles: [YearRecapReport.Title]
    let posters: [String: Data]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var floating = false

    var body: some View {
        let covers = titles.compactMap { title in posters[title.id].flatMap { PlatformImage(data: $0) } }.prefix(3)
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            ZStack {
                if covers.isEmpty {
                    YearRecapProp(object: .popcorn)
                } else {
                    ForEach(Array(covers.indices.reversed()), id: \.self) { i in
                        let position: CGFloat = i == 0 ? 0 : (i == 1 ? -1 : 1)
                        let lift: CGFloat = !reduceMotion && floating ? 1 : -1
                        Image(platformImage: covers[i]).resizable().scaledToFill()
                            .frame(width: side * 0.53, height: side * 0.795)
                            .clipShape(RoundedRectangle(cornerRadius: side * 0.04))
                            .overlay { RoundedRectangle(cornerRadius: side * 0.04).stroke(.white.opacity(0.52), lineWidth: 1.5) }
                            .shadow(color: .black.opacity(0.35), radius: side * 0.044, y: side * 0.035)
                            .rotationEffect(.degrees(Double(position * (15 + 1.7 * lift) - 3)))
                            .offset(x: side * 0.245 * position, y: side * (0.055 * abs(position) + lift * (i == 0 ? 0.022 : -0.02)))
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.5), value: covers.count)
        }
        .onAppear {
            if !reduceMotion { withAnimation(.easeInOut(duration: 4.5).repeatForever(autoreverses: true)) { floating = true } }
        }
        .accessibilityHidden(true)
    }
}
