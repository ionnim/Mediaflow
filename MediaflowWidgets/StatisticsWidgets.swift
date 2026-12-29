import SwiftUI
import WidgetKit

extension ShelfView {
    func number(_ string: String, size: CGFloat = 40) -> some View {
        Text(string).font(.system(size: size, weight: .semibold, design: .rounded))
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.55).widgetAccentable()
    }

    var stamp: some View {
        HStack(spacing: 4) {
            if entry.stale {
                staleIcon
                if entry.kind == .streams { Text("Снимок") }
                Text(value.date, format: .dateTime.day(.twoDigits).month(.twoDigits).hour().minute())
            } else {
                Image(systemName: "clock")
                Text(value.date, style: .time)
            }
        }.font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.75)
    }

    @ViewBuilder var streams: some View {
        if let counts = value.streams {
            let showBreakdown = !small && counts.count > 0 && value.cards.isEmpty
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    heading("Потоки", symbol: "play.tv")
                    number(counts.count.formatted(), size: small ? 34 : 40)
                    if !showBreakdown {
                        HStack(spacing: 9) {
                            method("play.rectangle", "Direct Play", counts.directPlay)
                            if counts.directStream > 0 { method("arrow.right.arrow.left", "Direct Stream", counts.directStream) }
                            method("bolt", "Транскодирование", counts.transcode)
                        }.font(.system(size: 12, weight: .semibold, design: .rounded))
                    }
                    Text(verbatim: counts.bitrateLabel)
                        .font(.system(size: 12, weight: .semibold, design: .rounded)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.72).layoutPriority(1)
                    Spacer(minLength: 0)
                    if small, let card = value.cards.first {
                        HStack(spacing: 3) {
                            titleLine(card.title, size: 12)
                            if counts.count > 1 { Text("+\(counts.count - 1)").foregroundStyle(.secondary).fixedSize() }
                        }
                    } else if counts.count == 0 {
                        Text(entry.stale ? "Сеансов не было" : "Нет сеансов").foregroundStyle(.secondary)
                    }
                    stamp
                }
                .frame(maxWidth: small ? .infinity : 119, alignment: .leading)
                if !small {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        if counts.count == 0 {
                            Label(entry.stale ? "На момент снимка сеансов не было" : "Сейчас никто не смотрит",
                                  systemImage: "moon").foregroundStyle(.secondary)
                        } else if showBreakdown {
                            method("play.rectangle", "Direct Play", counts.directPlay, expanded: true)
                            method("arrow.right.arrow.left", "Direct Stream", counts.directStream, expanded: true)
                            method("bolt", "Транскодирование", counts.transcode, expanded: true)
                        }
                        ForEach(value.cards) { card in
                            VStack(alignment: .leading, spacing: 1) {
                                titleLine(card.title, size: 12)
                                Text(card.detail ?? "—").font(.caption2).foregroundStyle(.secondary)
                                    .lineLimit(1).minimumScaleFactor(0.8)
                            }
                        }
                        if !value.cards.isEmpty, counts.count > value.cards.count {
                            Text("Ещё \(counts.count - value.cards.count)").font(.caption2).foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    func method(_ icon: String, _ label: String, _ count: Int, expanded: Bool = false) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: expanded ? 18 : nil)
            if expanded {
                Text(label).lineLimit(1).minimumScaleFactor(0.75)
                Spacer(minLength: 4)
            }
            Text(count.formatted()).monospacedDigit()
        }.accessibilityElement(children: .ignore).accessibilityLabel(label).accessibilityValue(count.formatted())
    }

    @ViewBuilder var storage: some View {
        if let library = value.library {
            VStack(alignment: .leading, spacing: 3) {
                heading("Библиотека", symbol: "externaldrive")
                Spacer(minLength: 0)
                if let volume = library.volume {
                    number(volume, size: 33)
                    Text(library.partial ? "Известный объём" : "Объём файлов").foregroundStyle(.secondary)
                    Spacer(minLength: 1)
                    Text("Фильмы и сериалы  \(library.titles?.formatted() ?? "—")")
                        .lineLimit(1).minimumScaleFactor(0.72).fontWeight(.semibold)
                } else {
                    number(library.titles?.formatted() ?? "—")
                    Text("Фильмы и сериалы").foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.72)
                    Spacer(minLength: 1)
                    Text("Объём недоступен").font(.caption2)
                }
                Text("Эпизоды  \(library.episodes?.formatted() ?? "—")").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder var libraries: some View {
        if let library = value.library {
            VStack(spacing: 7) {
                heading(entry.kind.title, symbol: "rectangle.stack")
                Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 8) {
                    GridRow {
                        metric("Фильмы", "film", library.movies)
                        metric("Сериалы", "tv", library.series)
                    }
                    Divider().gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        metric("Эпизоды", "play.rectangle.on.rectangle", library.episodes)
                        metric("Фильмы + сериалы", "square.stack", library.titles)
                    }
                }
            }
        }
    }

    func metric(_ name: String, _ icon: String, _ value: Int?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 17)).frame(width: 23)
            VStack(alignment: .leading, spacing: 0) {
                number(value?.formatted() ?? "—", size: 22)
                Text(name).foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}
