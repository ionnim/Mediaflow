import AppIntents
import SwiftUI
import WidgetKit

struct ShelfView: View {
    let entry: ShelfEntry
    @Environment(\.colorScheme) var scheme
    @Environment(\.widgetRenderingMode) var rendering
    @Environment(\.redactionReasons) var redactions

    var value: ShelfSnapshot { entry.snapshot }
    var small: Bool { entry.small }
    var large: Bool { entry.large }

    var body: some View {
        Group {
            if redactions.contains(.privacy) {
                Image(systemName: "lock").font(.title2)
            } else if entry.kind == .shortcuts {
                shortcuts
            } else if value.status != .ready {
                message(statusText, symbol: value.status == .restricted ? "lock" : "arrow.clockwise.circle")
            } else {
                switch entry.kind {
                case .resume: resume
                case .shortcuts: shortcuts
                case .streams: streams
                case .storage: storage
                case .libraries: libraries
                case .requests: requests
                case .premieres: premieres
                case .watchlist: watchlist
                }
            }
        }
        .font(.system(.caption, design: .rounded, weight: .medium))
        .foregroundStyle(.primary)
        .dynamicTypeSize(.small ... .large)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(large ? 16 : 12)
        .privacySensitive()
        .widgetURL(destination)
        .containerBackground(for: .widget) {
            (scheme == .dark ? Color.black : Color.white)
        }
    }

    var destination: URL {
        guard value.status != .signedOut else { return ShelfLink.url(.home) }
        let action: ShelfLink.Action = switch entry.kind {
        case .resume, .shortcuts: .home
        case .streams: .streams
        case .storage: .storage
        case .libraries: .libraries
        case .requests: .requests
        case .premieres: .premieres
        case .watchlist: .watchlist
        }
        return ShelfLink.url(action, owner: value.owner)
    }

    var statusText: String {
        #if os(macOS)
        if value.status == .signedOut && ShelfStore.shared == nil {
            return "Для данных нужна сборка с App Group"
        }
        #endif
        return switch value.status {
        case .unavailable: "Сервер недоступен"
        case .emptyLibrary: "Медиатека пуста"
        case .restricted: "Нет доступа"
        case .disabled: "Подключите Seerr"
        case .expired: "Откройте Mediaflow для обновления"
        default: "Откройте Mediaflow"
        }
    }

    func message(_ text: String, symbol: String) -> some View {
        VStack(spacing: 7) {
            Image(systemName: symbol).font(.title2).widgetAccentable()
            Text(entry.kind.title).font(.subheadline.bold()).minimumScaleFactor(0.8)
            Text(text).foregroundStyle(.secondary)
            if value.status == .emptyLibrary || (entry.stale && value.status == .ready) { stamp }
        }.multilineTextAlignment(.center)
    }

    var staleIcon: some View {
        Image(systemName: "clock.badge.exclamationmark")
            .foregroundStyle(.secondary)
            .accessibilityLabel("Данные устарели")
            .accessibilityValue(Text(value.date, format: .dateTime.day().month().hour().minute()))
    }

    func heading(_ title: String, symbol: String) -> some View {
        let showAge = entry.stale && entry.kind != .streams
        return HStack(spacing: 5) {
            if small && showAge { staleIcon }
            else { Image(systemName: symbol).widgetAccentable() }
            Text(title).lineLimit(1).minimumScaleFactor(0.76)
            Spacer(minLength: 0)
            if !small && showAge {
                if entry.kind == .premieres { staleIcon }
                else { stamp }
            }
        }.font(.system(size: small ? 13 : 15, weight: .semibold, design: .rounded))
    }

    @ViewBuilder var resume: some View {
        let start = entry.resumeStart
        let cards = value.cards
        if cards.isEmpty && value.canResume {
            message("Откройте Mediaflow для обновления", symbol: "arrow.clockwise.circle")
        } else if cards.isEmpty {
            message("Нет начатых фильмов и серий", symbol: "play.rectangle")
        } else {
            VStack(spacing: large ? 10 : 6) {
                if large { heading(entry.kind.title, symbol: "play.rectangle") }
                ForEach(0..<(cards.count > 3 ? 2 : 1), id: \.self) { row in
                    HStack(spacing: 9) {
                        ForEach(cards.dropFirst(row * 3).prefix(3)) { card in
                            compact(card, action: .play)
                        }
                    }
                }
                if entry.resumeCount > entry.capacity {
                    pager(previous: ShelfPage.page(start: start, delta: -1, count: entry.resumeCount, capacity: entry.capacity),
                          next: ShelfPage.page(start: start, delta: 1, count: entry.resumeCount, capacity: entry.capacity),
                          label: "\(start / entry.capacity + 1) / \((entry.resumeCount + entry.capacity - 1) / entry.capacity)")
                } else if entry.stale && !large {
                    stamp
                }
            }
        }
    }

    func titleLine(_ title: String, size: CGFloat) -> some View {
        Text(verbatim: title).font(.system(size: size, weight: .semibold))
            .lineLimit(1).truncationMode(.tail)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).clipped()
    }

    func compact(_ card: ShelfSnapshot.Card, action: ShelfLink.Action, reserveDetail: Bool = false) -> some View {
        Link(destination: ShelfLink.url(action, owner: value.owner, reference: card.id)) {
            VStack(alignment: .leading, spacing: 4) {
                artwork(card)
                    .overlay(alignment: .bottom) {
                        if let progress = card.progress, action == .play {
                            GeometryReader { geo in
                                Capsule().fill(.white.opacity(0.42))
                                    .overlay(alignment: .leading) {
                                        Capsule().fill(.white).frame(width: geo.size.width * progress).widgetAccentable()
                                    }
                            }
                            .frame(height: 3).padding(6)
                            .background(LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .top, endPoint: .bottom))
                            .clipShape(.rect(cornerRadius: 9))
                        }
                    }
                titleLine(card.title, size: small ? 13 : 12)
                if card.detail != nil || reserveDetail {
                    Text(verbatim: card.detail ?? " ").font(.system(size: 11)).lineLimit(1).truncationMode(.tail)
                        .minimumScaleFactor(action == .play ? 0.8 : 1)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).clipped()
                        .foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    func artwork(_ card: ShelfSnapshot.Card, poster: Bool = false) -> some View {
        GeometryReader { proxy in
            ZStack {
                Color.primary.opacity(0.08)
                if let image = image(card, poster: poster) {
                    image.resizable().interpolation(.high)
                        .widgetAccentedRenderingMode(rendering == .accented ? .desaturated : .fullColor)
                        .scaledToFill()
                } else {
                    Image(systemName: "film").font(.title3).foregroundStyle(.secondary)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipShape(.rect(cornerRadius: 9, style: .continuous))
        }
        .accessibilityHidden(true)
    }

    private func image(_ card: ShelfSnapshot.Card, poster: Bool) -> Image? {
        if entry.sample, let index = Int(card.id) {
            let assets = ["Interstellar", "WildRobot", "GrandBudapest", "Dune", "Soul", "Martian", "Inception"]
            return Image("FirstRunMovie" + assets[index % assets.count] + (poster ? "Poster" : "Backdrop"))
        }
        guard let data = card.artwork else { return nil }
        #if os(iOS)
        return UIImage(data: data).map { Image(uiImage: $0) }
        #else
        return NSImage(data: data).map { Image(nsImage: $0) }
        #endif
    }

    func pager(previous: Int, next: Int, label: String) -> some View {
        HStack(spacing: 4) {
            arrow("Назад", systemImage: "chevron.left", target: previous)
            if entry.stale && !small && !large { staleIcon.font(.caption2) }
            VStack(spacing: 0) {
                if entry.stale && small { staleIcon.font(.system(size: 10)) }
                Text(label).monospacedDigit().foregroundStyle(.secondary).font(.caption2)
                    .lineLimit(1).minimumScaleFactor(0.7)
            }.frame(maxWidth: .infinity)
            arrow("Вперёд", systemImage: "chevron.right", target: next)
        }.frame(height: large ? 32 : 28)
    }

    func arrow(_ title: String, systemImage: String, target: Int) -> some View {
        Button(intent: ShelfPagingIntent(entry.page, target: max(0, target))) {
            HStack(spacing: 4) {
                if systemImage == "chevron.left" { Image(systemName: systemImage) }
                if !small { Text(title) }
                if systemImage == "chevron.right" { Image(systemName: systemImage) }
            }
            .font(.system(size: 12, weight: .semibold)).foregroundStyle(.primary)
            .frame(width: small ? 44 : 86, height: large ? 32 : 28)
            .background(.primary.opacity(0.09), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).accessibilityLabel(Text(title)).disabled(target < 0)
    }
}
