import SwiftUI
import Charts

struct StatisticsPanel<Content: View>: View {
    let title: String
    var symbol: String = "chart.bar.xaxis"
    var note: String? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label(title, systemImage: symbol).font(.headline)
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
    var id: String { title }
}

struct StatisticsMetricGrid: View {
    let metrics: [StatisticsMetric]
    var body: some View {
        LazyVGrid(columns: [.init(.adaptive(minimum: minimum), alignment: .leading)], spacing: 14) {
            ForEach(metrics) { metric in
                VStack(alignment: .leading, spacing: 12) {
                    Image(systemName: metric.symbol).foregroundStyle(.secondary)
                    Text(metric.value).font(.title2.bold()).monospacedDigit()
                    Text(metric.title).font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .background(Color.primary.opacity(0.055), in: .rect(cornerRadius: 22))
                .accessibilityElement(children: .combine)
            }
        }
    }
    private var minimum: CGFloat {
        #if os(tvOS)
        240
        #else
        155
        #endif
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
    var body: some View {
        let maximum = max(1, values.map(\.count).max() ?? 1)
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
                    ProgressView(value: Double(value.count), total: Double(maximum)).tint(.accentColor)
                }
                .font(.subheadline)
                .accessibilityElement(children: .combine)
            }
        }
    }
}

struct StatisticsCountChart: View {
    let values: [GenreCount]
    var body: some View {
        Chart(values) { point in
            BarMark(x: .value(String(localized: "stats.chart.period", defaultValue: "Period"), point.name),
                    y: .value(String(localized: "stats.chart.count", defaultValue: "Count"), point.count))
                .foregroundStyle(Color.accentColor.gradient)
                .accessibilityLabel(point.name)
                .accessibilityValue(String(point.count))
        }
        .chartXAxis { AxisMarks(values: .automatic(desiredCount: max(1, min(7, values.count)))) }
        .frame(height: 220)
    }
}
