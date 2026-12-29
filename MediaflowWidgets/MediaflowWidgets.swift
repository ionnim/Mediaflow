import AppIntents
import SwiftUI
import WidgetKit

@main
struct MediaflowWidgets: WidgetBundle {
    var body: some Widget {
        ResumeWidget()
        ShortcutsWidget()
        StreamsWidget()
        StorageWidget()
        LibrariesWidget()
        RequestsWidget()
        PremieresWidget()
        WatchlistWidget()
        #if os(iOS)
        MediaflowDownloadActivity()
        #endif
    }
}

struct ShelfConfiguration: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Листание"
    static let description = IntentDescription("Для независимого листания двух виджетов одного размера задайте им разные номера.")
    @Parameter(title: "Номер виджета", default: 1, inclusiveRange: (1, 8)) var copy: Int
}

struct ResumeWidget: Widget {
    var body: some WidgetConfiguration { ShelfKind.resume.paged }
}

struct PremieresWidget: Widget {
    var body: some WidgetConfiguration { ShelfKind.premieres.paged }
}

struct ShortcutsWidget: Widget {
    var body: some WidgetConfiguration { ShelfKind.shortcuts.standard }
}

struct StreamsWidget: Widget {
    var body: some WidgetConfiguration { ShelfKind.streams.standard }
}

struct StorageWidget: Widget {
    var body: some WidgetConfiguration { ShelfKind.storage.standard }
}

struct LibrariesWidget: Widget {
    var body: some WidgetConfiguration { ShelfKind.libraries.standard }
}

struct RequestsWidget: Widget {
    var body: some WidgetConfiguration { ShelfKind.requests.standard }
}

struct WatchlistWidget: Widget {
    var body: some WidgetConfiguration { ShelfKind.watchlist.standard }
}

extension ShelfKind {
    @MainActor var standard: some WidgetConfiguration {
        StaticConfiguration(kind: identifier, provider: FixedShelfProvider(kind: self)) { entry in
            ShelfView(entry: entry)
        }
        .configurationDisplayName(title)
        .description(summary)
        .supportedFamilies(families)
        .contentMarginsDisabled()
    }

    @MainActor var paged: some WidgetConfiguration {
        let kind = self
        return AppIntentConfiguration(kind: kind.identifier, intent: ShelfConfiguration.self,
                               provider: ShelfProvider(kind: kind)) { entry in
            ShelfView(entry: entry)
        }
        .configurationDisplayName(kind.title)
        .description(kind.summary)
        .supportedFamilies(kind.families)
        .contentMarginsDisabled()
    }
}

extension ShelfKind {
    var title: String {
        switch self {
        case .resume: "Продолжить просмотр"
        case .shortcuts: "Быстрый доступ"
        case .streams: "Текущие потоки"
        case .storage: "Статистика библиотеки"
        case .libraries: "Медиатеки"
        case .requests: "Запросы"
        case .premieres: "Скоро"
        case .watchlist: "Хочу посмотреть"
        }
    }

    var summary: String {
        switch self {
        case .resume: "Листайте фильмы и серии. Коснитесь обложки, чтобы продолжить с места остановки."
        case .shortcuts: "Главная, поиск, последний просмотр и каталог."
        case .streams: "Сеансы и битрейт на момент обновления. Для администраторов Jellyfin."
        case .storage: "Объём файлов и количество фильмов, сериалов и эпизодов."
        case .libraries: "Фильмы, сериалы и эпизоды на активном сервере."
        case .requests: "Последние запросы Seerr и число ожидающих одобрения."
        case .premieres: "Листайте даты выхода фильмов и новых серий из раздела «Скоро» в Поиске."
        case .watchlist: "Открывайте сохранённые фильмы и сериалы."
        }
    }

    var families: [WidgetFamily] {
        switch self {
        case .shortcuts, .storage: [.systemSmall]
        case .streams: [.systemSmall, .systemMedium]
        case .libraries: [.systemMedium]
        default: [.systemSmall, .systemMedium, .systemLarge]
        }
    }
}

struct ShelfEntry: TimelineEntry {
    let date: Date
    let kind: ShelfKind
    let family: WidgetFamily
    var snapshot: ShelfSnapshot
    var copy = 1
    var cursor = 0
    var sample = false
    var page: ShelfPage { ShelfPage(owner: snapshot.owner, kind: kind, family: family.rawValue, copy: copy) }
    var small: Bool { family == .systemSmall }
    var large: Bool { family == .systemLarge }
    var capacity: Int { small ? 1 : (large ? 6 : 3) }
    var stale: Bool { date >= snapshot.stale }
    private var queueCount: Int?
    private var releaseDays: [String]?
    var resumeCount: Int { queueCount ?? snapshot.cards.count }
    var resumeStart: Int {
        ShelfPage.page(start: cursor, delta: 0, count: resumeCount, capacity: capacity)
    }

    init(date: Date, kind: ShelfKind, family: WidgetFamily, snapshot: ShelfSnapshot,
         copy: Int = 1, cursor: Int = 0, sample: Bool = false) {
        self.date = date
        self.kind = kind
        self.family = family
        self.snapshot = snapshot
        self.copy = copy
        self.cursor = cursor
        self.sample = sample
        limitToVisibleCards()
    }

    func releases(_ days: ShelfCalendar) -> [Date] {
        let today = days.calendar.startOfDay(for: date)
        return (releaseDays ?? []).compactMap { days.date($0) }.filter { $0 >= today }
    }

    /// The timeline needs only this page, the queue length and the available
    /// release dates. An intent reads the complete snapshot for a new selection.
    private mutating func limitToVisibleCards() {
        switch kind {
        case .shortcuts:
            snapshot.resumeAvailable = snapshot.canResume
            snapshot.cards.removeAll()
        case .watchlist:
            snapshot.cards = Array(snapshot.cards.prefix(small ? 2 : large ? 8 : 4))
        case .resume:
            queueCount = snapshot.cards.count
            snapshot.cards = Array(snapshot.cards.dropFirst(resumeStart).prefix(capacity))
        case .premieres:
            let days = ShelfCalendar()
            releaseDays = Array(Set(snapshot.cards.compactMap(\.day))).sorted()
            let selected = days.selection(releases: releases(days), cursor: cursor, now: date)
            snapshot.cards = Array(snapshot.cards.lazy.filter { card in
                guard let day = card.day, let selected else { return false }
                return days.date(day) == selected.day
            }.prefix(large ? 4 : capacity))
        case .requests:
            snapshot.cards = Array(snapshot.cards.prefix(small ? 1 : large ? 7 : 3))
        case .streams:
            if small { snapshot.cards = Array(snapshot.cards.prefix(1)) }
        case .storage, .libraries: break
        }
        for index in snapshot.cards.indices {
            snapshot.cards[index].artworkKey = nil
            snapshot.cards[index].artworkDate = nil
        }
    }

    static func preview(_ kind: ShelfKind, _ family: WidgetFamily) -> Self {
        var value = ShelfSnapshot(owner: UUID(), kind: kind.source)
        let names = ["Интерстеллар", "Дикий робот", "Отель «Гранд Будапешт»", "Дюна", "Душа", "Марсианин", "Начало"]
        value.cards = names.enumerated().map { index, name in
            ShelfSnapshot.Card(id: String(index), title: name, detail: "Ещё \(27 + index * 6) мин",
                               progress: [0.68, 0.26, 0.49, 0.87, 0.32, 0.57, 0.12][index])
        }
        switch kind {
        case .streams:
            value.streams = .init(count: 4, directPlay: 3, directStream: 0, transcode: 1, mbps: 38.3, includesSource: true)
            value.cards = Array(value.cards.prefix(3))
            for i in value.cards.indices {
                value.cards[i].detail = ["Пауза · Direct Play", "Идёт · Transcode", "Идёт · Direct Play"][i]
            }
        case .libraries, .storage:
            value.library = .init(movies: 248, series: 117, episodes: 3547, bytes: 9_130_000_000_000)
        case .requests:
            value.pending = 2
            for i in value.cards.indices {
                value.cards[i].detail = ["Ожидает", "Одобрен", "Доступно", "Ожидает", "Доступно", "Загружается", "Доступно"][i]
                value.cards[i].requestedAt = .now.addingTimeInterval(-Double(i + 1) * 2400)
            }
        case .premieres:
            let days = ShelfCalendar()
            for i in value.cards.indices {
                let key = days.key(days.offset(.now, by: [0, 0, 0, 2, 5, 8, 15][i]))
                value.cards[i].day = String(format: "%04d-%02d-%02d", key / 10000, key / 100 % 100, key % 100)
                value.cards[i].detail = nil
            }
        default: break
        }
        return Self(date: .now, kind: kind, family: family, snapshot: value, sample: true)
    }
}

struct ShelfProvider: AppIntentTimelineProvider {
    let kind: ShelfKind
    func placeholder(in context: Context) -> ShelfEntry { .preview(kind, context.family) }
    func snapshot(for configuration: ShelfConfiguration, in context: Context) async -> ShelfEntry {
        if context.isPreview { return .preview(kind, context.family) }
        return makeTimeline(context.family, copy: configuration.copy).entries[0]
    }
    func timeline(for configuration: ShelfConfiguration, in context: Context) async -> Timeline<ShelfEntry> {
        makeTimeline(context.family, copy: configuration.copy)
    }

    func makeTimeline(_ family: WidgetFamily, copy: Int) -> Timeline<ShelfEntry> {
        let now = Date.now
        let store = ShelfStore.shared
        let value = store?.read(kind, at: now) ?? ShelfSnapshot(owner: UUID(), kind: kind.source, status: .signedOut)
        let page = ShelfPage(owner: value.owner, kind: kind, family: family.rawValue, copy: copy)
        let cursor = store?.cursor(page) ?? 0
        let entries = value.timelineDates(from: now).map { date in
            ShelfEntry(date: date, kind: kind, family: family, snapshot: value.valid(at: date),
                       copy: copy, cursor: cursor)
        }
        // A locked device can temporarily withhold the protected group files.
        // Retry an unreadable shelf instead of keeping a blank entry for an hour.
        let retrySoon = kind == .streams || value.status == .signedOut
        return Timeline(entries: entries, policy: .after(now.addingTimeInterval(retrySoon ? 900 : 3600)))
    }
}

struct FixedShelfProvider: TimelineProvider {
    let kind: ShelfKind
    func placeholder(in context: Context) -> ShelfEntry { .preview(kind, context.family) }
    func getSnapshot(in context: Context, completion: @escaping (ShelfEntry) -> Void) {
        if context.isPreview { completion(.preview(kind, context.family)) }
        else { completion(ShelfProvider(kind: kind).makeTimeline(context.family, copy: 1).entries[0]) }
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<ShelfEntry>) -> Void) {
        completion(ShelfProvider(kind: kind).makeTimeline(context.family, copy: 1))
    }
}
