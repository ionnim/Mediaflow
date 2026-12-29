import AppIntents
import SwiftUI
import WidgetKit

extension ShelfView {
    var shortcuts: some View {
        let playable = value.canResume
        let caption = switch value.status {
        case .ready: playable ? "Смотреть" : "Нет видео"
        case .unavailable: "Нет связи"
        case .restricted: "Закрыто"
        default: "Нет данных"
        }
        return VStack(spacing: 7) {
            HStack(spacing: 7) {
                shortcut(.home, "Главная", nil)
                shortcut(.search, "Поиск", "magnifyingglass")
            }
            HStack(spacing: 7) {
                shortcut(.latest, caption, playable ? "play.fill" : "play.slash", enabled: playable)
                shortcut(.catalog, "Каталог", "film.stack")
            }
        }
    }

    private func shortcut(_ action: ShelfLink.Action, _ title: String, _ symbol: String?, enabled: Bool = true) -> some View {
        Link(destination: ShelfLink.url(action, owner: value.owner)) {
            VStack(spacing: 4) {
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 21, weight: .medium)).frame(height: 24)
                } else {
                    Image("MediaflowSymbol").renderingMode(.template).resizable().scaledToFit()
                        .frame(width: 34, height: 24).widgetAccentable()
                }
                Text(title).font(.system(size: 10, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.75)
            }
            .foregroundStyle(enabled ? Color.primary : Color.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.primary.opacity(action == .home ? 0.13 : 0.065), in: .rect(cornerRadius: 19))
            .overlay(alignment: .topTrailing) {
                if action == .latest, value.status == .ready, entry.stale {
                    staleIcon.font(.system(size: 10)).padding(6)
                }
            }
            .contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(!enabled)
    }

    @ViewBuilder var watchlist: some View {
        if value.cards.isEmpty { message("Список пуст", symbol: "bookmark") }
        else {
            let columns = small ? 2 : 4
            let rows = large && value.cards.count > columns ? 2 : 1
            VStack(alignment: .leading, spacing: 8) {
                heading(entry.kind.title, symbol: "bookmark")
                GeometryReader { proxy in
                    let grid = ShelfPosterGrid(width: proxy.size.width, height: proxy.size.height,
                                               columns: columns, rows: rows)
                    ForEach(Array(value.cards.prefix(rows * columns).enumerated()), id: \.element.id) { index, card in
                        let cell = grid.frame(at: index)
                        // WidgetKit records the bounds of the Link. Keep even a wide, cropped
                        // image entirely outside hit testing and give each title a fixed cell.
                        Link(destination: ShelfLink.url(.saved, owner: value.owner, reference: card.id)) {
                            Rectangle().fill(.clear)
                                .frame(width: cell.width, height: cell.height)
                                .overlay {
                                    VStack(alignment: .leading, spacing: 3) {
                                        artwork(card, poster: true)
                                        titleLine(card.title, size: 10)
                                    }.allowsHitTesting(false)
                                }
                                .clipped().contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .frame(width: cell.width, height: cell.height)
                        .contentShape(Rectangle())
                        .accessibilityLabel(Text(verbatim: card.title))
                        .position(x: cell.midX, y: cell.midY)
                    }
                }
            }
        }
    }

    @ViewBuilder var requests: some View {
        let pending = value.pending?.formatted() ?? "—"
        VStack(alignment: .leading, spacing: small ? 3 : 6) {
            HStack {
                heading(entry.kind.title, symbol: "tray")
                if !small {
                    Text("Ожидают \(pending)").font(.caption.weight(.semibold))
                        .fixedSize().widgetAccentable()
                }
            }
            if small {
                number(pending, size: 33)
                Text("Ждут одобрения").foregroundStyle(.secondary).font(.caption2)
                Spacer(minLength: 0)
            }
            if value.cards.isEmpty {
                Text("Пока нет запросов").foregroundStyle(.secondary).frame(maxHeight: .infinity)
            } else {
                ForEach(value.cards.prefix(small ? 1 : (large ? 7 : 3))) { card in
                    Link(destination: ShelfLink.url(.request, owner: value.owner, reference: card.id)) {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                titleLine(card.title, size: large ? 14 : 12)
                                HStack(spacing: 4) {
                                    Text(verbatim: card.detail ?? "—").lineLimit(1).truncationMode(.tail)
                                        .minimumScaleFactor(0.78).widgetAccentable()
                                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).clipped()
                                    if small { requestTime(card.requestedAt) }
                                }
                            }
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).clipped()
                            if !small { requestTime(card.requestedAt) }
                        }
                        .font(.system(size: large ? 12 : 10))
                        .frame(maxWidth: .infinity, maxHeight: small ? 39 : .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private func requestTime(_ date: Date?) -> some View {
        Group {
            if let date { Text(date, format: .dateTime.day().month(.twoDigits).hour().minute()) }
            else { Text("—") }
        }
        .monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
        .minimumScaleFactor(0.8).layoutPriority(1)
    }

    @ViewBuilder var premieres: some View {
        let days = ShelfCalendar()
        let upcoming = entry.releases(days)
        if let selection = days.selection(releases: upcoming, cursor: entry.cursor, now: entry.date) {
            let choices = value.cards.filter { $0.day.flatMap { days.date($0) } == selection.day }
            VStack(spacing: large ? 8 : 6) {
                if large {
                    releaseWeek(selection, days: days, dates: Set(upcoming.map(days.key)))
                    releaseRows(choices)
                } else {
                    let visible = choices.prefix(entry.capacity)
                    let hasEpisodes = visible.contains { $0.detail != nil }
                    HStack(spacing: 8) {
                        ForEach(visible) { card in
                            compact(card, action: .release, reserveDetail: hasEpisodes)
                        }
                    }
                }
                pager(previous: selection.previous ?? -1, next: selection.next ?? -1,
                      label: selection.day.formatted(.dateTime.day().month(.abbreviated)))
            }
        } else {
            message("Анонсов пока нет", symbol: "calendar")
        }
    }

    private func weekArrow(_ title: String, icon: String, target: Int?) -> some View {
        Button(intent: ShelfPagingIntent(entry.page, target: target ?? -1)) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 36, height: 30)
                .background(.primary.opacity(0.09), in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(target == nil).accessibilityLabel(Text(title))
    }

    @ViewBuilder private func releaseWeek(_ selection: ShelfCalendar.Selection, days: ShelfCalendar, dates: Set<Int>) -> some View {
        let week = days.week(of: selection.day)
        HStack(spacing: 5) {
            heading(entry.kind.title, symbol: "calendar")
            weekArrow("Предыдущая неделя с релизами", icon: "chevron.left", target: selection.previousWeek)
            // Date.IntervalFormatStyle adds both years across New Year, crowding out the heading.
            let oneMonth = days.calendar.isDate(week[0], equalTo: week[6], toGranularity: .month)
            let left = week[0].formatted(oneMonth ? .dateTime.day() : .dateTime.day().month(.abbreviated))
            let right = week[6].formatted(.dateTime.day().month(.abbreviated))
            Text(verbatim: left + "–" + right)
                .font(.system(size: 12, weight: .medium)).monospacedDigit().lineLimit(1)
                .minimumScaleFactor(0.75)
            weekArrow("Следующая неделя с релизами", icon: "chevron.right", target: selection.nextWeek)
        }
        HStack(spacing: 3) {
            ForEach(week, id: \.self) { day in
                let key = days.key(day)
                let enabled = dates.contains(key)
                let selected = day == selection.day
                Button(intent: ShelfPagingIntent(entry.page, target: key)) {
                    VStack(spacing: 3) {
                        Text(day, format: .dateTime.weekday(.short)).font(.caption2)
                        Text(day, format: .dateTime.day()).font(.system(size: 16, weight: .semibold))
                        Circle().frame(width: 4, height: 4).opacity(enabled ? 1 : 0)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 4)
                    .background(.primary.opacity(selected ? 0.16 : 0), in: .rect(cornerRadius: 11))
                    .overlay {
                        if selected { RoundedRectangle(cornerRadius: 11).stroke(.primary, lineWidth: 1.4) }
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(!enabled)
                .accessibilityLabel(Text(day, format: .dateTime.weekday(.wide).day().month(.wide)))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func releaseRows(_ choices: [ShelfSnapshot.Card]) -> some View {
        GeometryReader { proxy in
            let count = min(choices.count, proxy.size.height < 156 ? 3 : 4)
            let height = min(47, max(0, (proxy.size.height + 5) / CGFloat(max(1, count)) - 5))
            VStack(spacing: 5) {
                ForEach(choices.prefix(count)) { card in
                    Link(destination: ShelfLink.url(.release, owner: value.owner, reference: card.id)) {
                        HStack(spacing: 10) {
                            artwork(card).frame(width: height * 16 / 9, height: height)
                            if let detail = card.detail {
                                VStack(alignment: .leading, spacing: 2) {
                                    titleLine(card.title, size: 14)
                                    titleLine(detail, size: 11).foregroundStyle(.secondary)
                                }
                            } else {
                                Text(verbatim: card.title).font(.subheadline.weight(.semibold))
                                    .lineLimit(2).truncationMode(.tail)
                                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).clipped()
                            }
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        }
                        .frame(height: height).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }
    }
}
