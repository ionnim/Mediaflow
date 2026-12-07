import SwiftUI
import Charts

enum StatisticsTint {
    case violet, blue, mint, amber, pink, neutral

    func color(in scheme: ColorScheme) -> Color {
        let hex: UInt32
        switch self {
        case .violet: hex = scheme == .dark ? 0xBCA8FF : 0x6544BD
        case .blue: hex = scheme == .dark ? 0x6AC9F7 : 0x006D9A
        case .mint: hex = scheme == .dark ? 0x61E0B8 : 0x087A62
        case .amber: hex = scheme == .dark ? 0xFFC36E : 0xA45300
        case .pink: hex = scheme == .dark ? 0xF5A0C6 : 0xA53268
        case .neutral: return .secondary
        }
        return Color(red: Double(hex >> 16) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255)
    }
}

extension StatisticsPlaybackMethod {
    var tint: StatisticsTint {
        switch self {
        case .directPlay: .mint
        case .directStream: .blue
        case .transcode: .amber
        case .unknown: .neutral
        }
    }

    var symbol: String {
        switch self {
        case .directPlay: "play.fill"
        case .directStream: "arrow.left.arrow.right"
        case .transcode: "arrow.triangle.2.circlepath"
        case .unknown: "questionmark"
        }
    }
}

struct StatisticsMethodBadge: View {
    let method: StatisticsPlaybackMethod
    var showsIcon = true
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let color = method.tint.color(in: colorScheme)
        HStack(spacing: 5) {
            if showsIcon { Image(systemName: method.symbol).accessibilityHidden(true) }
            Text(method.title).lineLimit(1).minimumScaleFactor(0.85)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(color.opacity(0.13), in: .rect(cornerRadius: 8))
    }
}

struct StatisticsPoster: View {
    let url: URL?
    let width: CGFloat

    var body: some View {
        AsyncCachedImage(url: url) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            ZStack {
                Rectangle().fill(.primary.opacity(0.08))
                Image(systemName: "film")
                    .font(.system(size: width * 0.32))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: width, height: width * 1.5)
        .clipShape(.rect(cornerRadius: min(12, width * 0.14)))
        .overlay {
            RoundedRectangle(cornerRadius: min(12, width * 0.14))
                .strokeBorder(.primary.opacity(0.10), lineWidth: 0.5)
        }
        .accessibilityHidden(true)
    }
}

struct StatisticsSessionPosters<Content: View>: View {
    let model: StatisticsViewModel
    let itemIDs: [String]
    @ViewBuilder let content: ([String: URL]) -> Content
    @State private var resolved = Set<String>()
    @State private var posters: [String: URL] = [:]

    var body: some View {
        let ids = Set(itemIDs.compactMap(JellyfinStatisticsService.posterItemKey))
        content(posters)
            .task(id: ids) {
                resolved.formIntersection(ids)
                posters = posters.filter { ids.contains($0.key) }
                let pending = ids.subtracting(resolved)
                guard !pending.isEmpty,
                      let loaded = try? await model.sessionPosters(itemIDs: pending.sorted()),
                      !Task.isCancelled else { return }
                posters.merge(loaded) { _, latest in latest }
                resolved.formUnion(pending)
            }
    }
}

struct StatisticsPanel<Content: View>: View {
    let title: String
    var symbol: String = "chart.bar.xaxis"
    var note: String? = nil
    var tint: StatisticsTint = .violet
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                StatisticsAccentIcon(symbol: symbol, tint: tint)
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            }
            if let note { Text(note).font(.footnote).foregroundStyle(.secondary) }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22)
        .background(Color.primary.opacity(0.055), in: .rect(cornerRadius: 22))
        .overlay { RoundedRectangle(cornerRadius: 22).strokeBorder(.primary.opacity(0.08), lineWidth: 0.5) }
    }
}

struct StatisticsMetric: Identifiable {
    let title: String
    let value: String
    let symbol: String
    var tint: StatisticsTint = .violet
    var id: String { title }
}

struct StatisticsAccentIcon: View {
    let symbol: String
    let tint: StatisticsTint
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let color = tint.color(in: colorScheme)
        Image(systemName: symbol)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(color)
            .padding(8)
            .background(color.opacity(0.14), in: .rect(cornerRadius: 9))
            .accessibilityHidden(true)
    }
}

struct StatisticsMetricGrid: View {
    let metrics: [StatisticsMetric]
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
            ForEach(metrics) { metric in
                VStack(alignment: .leading, spacing: 12) {
                    StatisticsAccentIcon(symbol: metric.symbol, tint: metric.tint)
                    Text(metric.value).font(.system(.title2, design: .rounded, weight: .bold)).monospacedDigit()
                    Text(metric.title).font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, minHeight: 100, alignment: .topLeading)
                .padding(20)
                .background(Color.primary.opacity(0.055), in: .rect(cornerRadius: 22))
                .overlay { RoundedRectangle(cornerRadius: 22).strokeBorder(.primary.opacity(0.08), lineWidth: 0.5) }
                .accessibilityElement(children: .combine)
            }
        }
    }
    private var columns: [GridItem] {
        let limit = typeSize.isAccessibilitySize ? 1 : sizeClass == .compact ? 2 : 4
        let count = max(1, min(metrics.count, limit))
        return Array(repeating: GridItem(.flexible(), spacing: 14, alignment: .top), count: count)
    }
}

struct StatisticsNotice: View {
    let text: String
    var symbol = "info.circle"
    var body: some View {
        Label { Text(text).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: symbol) }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct StatisticsUnavailable: View {
    let title: String
    let message: String
    var symbol = "chart.bar.xaxis"
    var body: some View {
        ContentUnavailableView { Label(title, systemImage: symbol) } description: { Text(message) }
            .frame(maxWidth: .infinity, minHeight: 180)
    }
}

struct StatisticsDistribution: View {
    let values: [GenreCount]
    var denominator: Int? = nil
    var limit = 12
    var tint: StatisticsTint = .violet
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let maximum = max(1, denominator ?? (values.map(\.count).max() ?? 0))
        VStack(spacing: 14) {
            ForEach(Array(values.prefix(limit))) { value in
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text(value.name).lineLimit(2)
                        Spacer()
                        Text(value.count, format: .number).monospacedDigit()
                        if let denominator, denominator > 0 {
                            Text(StatisticsFormatting.percent(Double(value.count) / Double(denominator)))
                                .foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                    StatisticsMeter(fraction: Double(value.count) / Double(maximum), color: tint.color(in: colorScheme))
                }
                .font(.subheadline)
                .accessibilityElement(children: .combine)
            }
        }
    }
}

struct StatisticsMeter: View {
    let fraction: Double
    let color: Color

    var body: some View {
        GeometryReader { geometry in
            Capsule().fill(color.opacity(0.14))
                .overlay(alignment: .leading) {
                    Capsule().fill(color.gradient)
                        .frame(width: geometry.size.width * min(1, max(0, fraction)))
                }
        }
        .frame(height: 7)
        .accessibilityHidden(true)
    }
}

struct StatisticsRatioChart: View {
    struct Slice: Identifiable {
        let name: String
        let count: Int
        let tint: StatisticsTint
        var id: String { name }
    }

    let slices: [Slice]
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let total = slices.reduce(0) { $0 + $1.count }
        if total > 0 {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) {
                    ring
                    legend(total: total).frame(minWidth: 150)
                }
                VStack(spacing: 18) {
                    ring
                    legend(total: total)
                }
            }
        } else {
            legend(total: total)
        }
    }

    private var ring: some View {
        Chart(slices.filter { $0.count > 0 }) { slice in
            SectorMark(angle: .value(String(localized: "stats.chart.count", defaultValue: "Count"), slice.count),
                       innerRadius: .ratio(0.66), angularInset: 1.5)
                .cornerRadius(3)
                .foregroundStyle(slice.tint.color(in: colorScheme))
        }
        .frame(width: 128, height: 128)
        .accessibilityHidden(true)
    }

    private func legend(total: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(slices) { slice in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Circle()
                        .fill(slice.tint.color(in: colorScheme))
                        .frame(width: 8, height: 8)
                        .accessibilityHidden(true)
                    Text(slice.name).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Text(slice.count, format: .number).monospacedDigit()
                    if total > 0 {
                        Text(StatisticsFormatting.percent(Double(slice.count) / Double(total)))
                            .foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .font(.subheadline)
    }
}

enum StatisticsChartDates: Equatable {
    case day, month

    var unit: Calendar.Component { self == .month ? .month : .day }

    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    func parse(_ key: String?) -> Date? {
        guard let key else { return nil }
        return ISODateParser.parse(key + (self == .month ? "-01T00:00:00Z" : "T00:00:00Z"))
    }

    func label(_ date: Date) -> String {
        var style = Date.FormatStyle().month(.abbreviated)
        style.timeZone = calendar.timeZone
        return date.formatted(self == .month ? style.year(.twoDigits) : style.day())
    }
}

extension View {
    func statisticsChartXAxis(dates: StatisticsChartDates?, categories: [String]) -> some View {
        chartXAxis {
            if let dates {
                let timestamps = categories.compactMap(dates.parse)
                let span = timestamps.min().flatMap { earliest in
                    timestamps.max().flatMap { latest in
                        dates.calendar.dateComponents([dates.unit], from: earliest, to: latest).value(for: dates.unit)
                    }
                } ?? 0
                AxisMarks(values: .stride(by: dates.unit, count: max(1, (span + 4) / 5), calendar: dates.calendar)) { value in
                    AxisTick()
                    AxisValueLabel {
                        if let date = value.as(Date.self) { Text(dates.label(date)) }
                    }
                }
            } else {
                let step = max(1, (categories.count + 5) / 6)
                AxisMarks(values: stride(from: 0, to: categories.count, by: step).map { categories[$0] }) {
                    AxisTick()
                    AxisValueLabel()
                }
            }
        }
    }

    func statisticsCountYAxis() -> some View {
        chartYAxis {
            AxisMarks(position: .leading, values: .automatic(minimumStride: 1.0, desiredCount: 4)) {
                AxisGridLine().foregroundStyle(.primary.opacity(0.12))
                AxisValueLabel()
            }
        }
    }
}

struct StatisticsCountChart: View {
    let values: [GenreCount]
    var tint: StatisticsTint = .violet
    var dates: StatisticsChartDates? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Chart(values) { point in
            let period = String(localized: "stats.chart.period", defaultValue: "Period")
            if let dates {
                if let date = dates.parse(point.name) {
                    bar(x: .value(period, date, unit: dates.unit, calendar: dates.calendar), point: point)
                }
            } else {
                bar(x: .value(period, point.name), point: point)
            }
        }
        .statisticsChartXAxis(dates: dates, categories: values.map(\.name))
        .statisticsCountYAxis()
        .frame(height: 220)
    }

    private func bar<X: Plottable>(x: PlottableValue<X>, point: GenreCount) -> some ChartContent {
        BarMark(x: x, y: .value(String(localized: "stats.chart.count", defaultValue: "Count"), point.count))
            .foregroundStyle(tint.color(in: colorScheme).gradient)
            .accessibilityLabel(point.name)
            .accessibilityValue(point.count.formatted())
    }
}

struct StatisticsDashboardSessionMetrics: View {
    let totals: StatisticsDashboardSessionTotals

    var body: some View {
        StatisticsMetricGrid(metrics: [
            .init(title: String(localized: "stats.observed.sessionCount", defaultValue: "Sessions recorded by the plugin"),
                  value: totals.observedSessions.formatted(), symbol: "play.rectangle"),
            .init(title: String(localized: "stats.dashboard.importedSessions", defaultValue: "Imported sessions"),
                  value: totals.importedSessions.formatted(), symbol: "clock.arrow.circlepath", tint: .blue),
            .init(title: String(localized: "stats.dashboard.importedDuration", defaultValue: "Reported time from imports"),
                  value: StatisticsFormatting.duration(totals.importedDurationMs.map { $0 / 1000 }), symbol: "clock", tint: .amber)
        ])
    }
}

struct StatisticsDashboardCountChart: View {
    let values: [StatisticsDashboardActivity.Count]
    var dates: StatisticsChartDates? = nil
    private let observed = String(localized: "stats.observed.source", defaultValue: "Mediaflow Statistics")
    private let imported = String(localized: "stats.dashboard.importedSessions", defaultValue: "Imported sessions")
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let categories = values.map { $0.key ?? "—" }
        Chart {
            ForEach(values) { point in
                let period = String(localized: "stats.chart.period", defaultValue: "Period")
                if let dates {
                    if let date = dates.parse(point.key) {
                        bars(x: .value(period, date, unit: dates.unit, calendar: dates.calendar), point: point)
                    }
                } else {
                    bars(x: .value(period, point.key ?? "—"), point: point)
                }
            }
        }
        .chartForegroundStyleScale(domain: [observed, imported],
                                   range: [StatisticsTint.violet.color(in: colorScheme), StatisticsTint.blue.color(in: colorScheme)])
        .chartLegend(position: .bottom, alignment: .leading, spacing: 10)
        .statisticsChartXAxis(dates: dates, categories: categories)
        .statisticsCountYAxis()
        .frame(height: 220)
    }

    @ChartContentBuilder
    private func bars<X: Plottable>(x: PlottableValue<X>, point: StatisticsDashboardActivity.Count) -> some ChartContent {
        // A zero-height mark keeps empty weekday/hour categories in their correct positions.
        if point.observed > 0 || dates == nil { bar(x: x, count: point.observed, source: observed) }
        if point.imported > 0 { bar(x: x, count: point.imported, source: imported) }
    }

    private func bar<X: Plottable>(x: PlottableValue<X>, count: Int, source: String) -> some ChartContent {
        BarMark(x: x, y: .value(String(localized: "stats.chart.count", defaultValue: "Count"), count))
            .foregroundStyle(by: .value(String(localized: "stats.observed.sourcePicker", defaultValue: "Source"), source))
    }
}
