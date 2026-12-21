import SwiftUI

enum QueueText {
    nonisolated static func text(_ key: String) -> String { NSLocalizedString("queue." + key, comment: "") }
    nonisolated static func reason(_ reason: String) -> String {
        switch reason {
        case "quota": text("automatic")
        case "settings", "rejected": text("options")
        case "identity", "permission", "blocked", "whole", "tooLarge", "requested", "closed", "available",
             "release", "options", "uncertain", "partial", "offline", "changed": text(reason)
        default: text("invalid")
        }
    }

    static func quota(_ snapshot: SeerrQueueSnapshot, kind: SeerrMediaType) -> String {
        guard let value = snapshot.limit(kind) else { return text("unknown") }
        guard value.limit != 0 else { return text("unlimited") }
        guard let left = value.remaining else { return text("unknown") }
        guard let days = value.days, days > 0 else { return String(format: text("limit"), left, value.limit) }
        return String(format: text(kind == .tv ? "limitTV" : "limitMovie"), left, value.limit, days)
    }

    static func numbers(_ seasons: [Int]) -> String {
        var ranges: [ClosedRange<Int>] = []
        for n in seasons {
            if let last = ranges.last, n == last.upperBound + 1 {
                ranges[ranges.count - 1] = last.lowerBound...n
            } else { ranges.append(n...n) }
        }
        return ranges.map { $0.lowerBound == $0.upperBound ? String($0.lowerBound) : "\($0.lowerBound)–\($0.upperBound)" }
            .joined(separator: ", ")
    }

    static func forecast(_ snapshot: SeerrQueueSnapshot, kind: SeerrMediaType, count: Int,
                         seasons: [Int]? = nil, groups: [Int] = []) -> String {
        guard count > 0 else { return "" }
        if kind == .tv, !snapshot.partialRequestsEnabled, let limit = snapshot.limit(.tv)?.limit, limit > 0,
           (groups.max() ?? count) > limit {
            return text("tooLarge")
        }
        guard let n = snapshot.immediate(kind, count: count, groups: groups) else { return text("unknown") }
        if n == 0 { return text("automatic") }
        if n == count { return text("now") }
        let now = seasons.map { numbers(Array($0.prefix(n))) } ?? String(n)
        let later = seasons.map { numbers(Array($0.dropFirst(n))) } ?? String(count - n)
        return "\(text("now")) · \(now)\n\(text("later")) · \(later)"
    }

    static func state(_ entry: SeerrQueueSnapshot.Entry) -> String {
        switch entry.state {
        case "checking": text("check")
        case "sending": text("sending")
        case "attention": text("attention")
        default: text("title")
        }
    }

    static func result(_ snapshot: SeerrQueueSnapshot, command: UUID) -> String {
        var lines = snapshot.events.reversed().filter { $0.commandId == command }.map { event in
            let status: String
            switch event.status {
            case 1: status = text("pending")
            case 2: status = text("approved")
            case 5: status = text("available")
            default: status = reason(event.reason)
            }
            return event.name + (event.seasons.map { " · " + numbers($0) } ?? "") + " — " + status
        }
        lines += snapshot.entries.filter { $0.commandId == command }.map { entry in
            let title = entry.title.name + (entry.seasons.map { " · " + numbers($0) } ?? "")
            return title + " — " + state(entry) + (entry.attention ? " · " + reason(entry.reason ?? "") : " · \(snapshot.position(entry))")
        }
        return lines.isEmpty ? text("duplicate") : lines.joined(separator: "\n")
    }
}

private struct QueueObservation: ViewModifier {
    @Environment(\.dependencies) var dependencies
    @Environment(\.scenePhase) var phase

    func body(content: Content) -> some View {
        let queue = dependencies.seerrQueue
        content.task(id: queue.scope) {
            await queue.refresh()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                if phase == .active { await queue.refresh() }
            }
        }
        .onChange(of: phase) { _, value in
            if value == .active { Task { await queue.refresh() } }
        }
    }
}

extension View {
    func observingSeerrQueue() -> some View { modifier(QueueObservation()) }
}

struct QueueFeedback: View {
    let queue: SeerrRequestQueue
    var body: some View {
        if let message = queue.error {
            HStack {
                Text(verbatim: message).font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button(queue.canRetry ? "queue.retry" : "queue.refresh") { Task { await queue.retry() } }
                    .disabled(queue.isWriting)
            }
        }
    }
}

struct QueueForecast: View {
    let queue: SeerrRequestQueue
    let type: SeerrMediaType
    let count: Int
    var seasons: [Int]? = nil

    var body: some View {
        if let data = queue.snapshot {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: QueueText.quota(data, kind: type)).font(.callout.weight(.medium))
                let groups = queue.picks.filter { $0.body.mediaType == type }.map { $0.body.seasons?.count ?? 1 } + [count]
                let total = groups.reduce(0, +)
                if total > 0 {
                    Text(verbatim: QueueText.forecast(data, kind: type, count: total,
                                                      seasons: total == count ? seasons : nil, groups: groups))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                let other: SeerrMediaType = type == .tv ? .movie : .tv
                QueueSelectionForecast(queue: queue, snapshot: data, kind: other)
                if !data.partialRequestsEnabled && type == .tv {
                    Text("queue.whole").font(.footnote).foregroundStyle(.secondary)
                }
                QueueSelectionList(queue: queue)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        QueueFeedback(queue: queue)
    }
}

private struct QueueSelectionForecast: View {
    let queue: SeerrRequestQueue
    let snapshot: SeerrQueueSnapshot
    let kind: SeerrMediaType

    var body: some View {
        let groups = queue.picks.filter { $0.body.mediaType == kind }.map { $0.body.seasons?.count ?? 1 }
        if !groups.isEmpty {
            let category = QueueText.text(kind == .tv ? "shows" : "movies")
            let estimate = QueueText.forecast(snapshot, kind: kind, count: groups.reduce(0, +), groups: groups)
            Text(verbatim: category + " · " + QueueText.quota(snapshot, kind: kind) + "\n" + estimate)
                .font(.callout)
        }
    }
}

private struct QueueSelectionList: View {
    let queue: SeerrRequestQueue
    var body: some View {
        if !queue.picks.isEmpty {
            Text("queue.picked").font(.headline)
            ForEach(queue.picks) { pick in
                HStack {
                    Text(verbatim: pick.title + (pick.body.seasons.map { " · " + QueueText.numbers($0) } ?? ""))
                    Spacer()
                    Button("queue.clear", systemImage: "xmark.circle") { queue.unstage(pick.id) }
                        .labelStyle(.iconOnly)
                        .disabled(queue.isWriting)
                }.font(.callout)
            }
        }
    }
}

struct SeerrQueueBlock: View {
    @Environment(\.dependencies) private var dependencies
    @State private var selected = SeerrMediaType.tv
    @State private var showAll = false
    @State private var moving: UUID?
    @State private var proposed = 1
    @FocusState private var focused: UUID?
    private var queue: SeerrRequestQueue { dependencies.seerrQueue }
    var showsTitle = true

    var body: some View {
        if queue.hasContent {
            VStack(alignment: .leading, spacing: 14) {
                if showsTitle {
                    Text("queue.title").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                }
                QueueFeedback(queue: queue)
                if let summary = queue.selectionSummary {
                    HStack(alignment: .top) {
                        Text(verbatim: summary).font(.callout).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("queue.accept", systemImage: "xmark.circle") { queue.dismissSummary() }
                            .labelStyle(.iconOnly)
                    }
                } else if let event = queue.notice {
                    HStack {
                        Text(verbatim: event.name + " — " + QueueText.reason(event.reason))
                        Spacer()
                        Button("queue.accept", systemImage: "xmark.circle") { queue.dismissNotice() }
                            .labelStyle(.iconOnly)
                    }.font(.subheadline)
                }
                if let data = queue.snapshot {
                    selection(data)
                    if !data.entries.isEmpty { list(data) }
                }
            }
            .padding(16)
            .background(Color.primary.opacity(0.055), in: .rect(cornerRadius: 20))
            .tint(.primary)
        }
    }

    @ViewBuilder private func selection(_ data: SeerrQueueSnapshot) -> some View {
        if !queue.picks.isEmpty {
            QueueSelectionList(queue: queue)
            ForEach([SeerrMediaType.tv, .movie], id: \.self) { kind in
                QueueSelectionForecast(queue: queue, snapshot: data, kind: kind)
            }
            Button("queue.confirm") {
                Task { await queue.confirmSelection() }
            }
            .disabled(!queue.ready)
        }
    }

    @ViewBuilder private func list(_ data: SeerrQueueSnapshot) -> some View {
        let shows = data.rows(.tv), movies = data.rows(.movie)
        let kind: SeerrMediaType = shows.isEmpty ? .movie : movies.isEmpty ? .tv : selected
        let rows = kind == .tv ? shows : movies
        let active = rows.filter { !$0.attention }
        if !shows.isEmpty && !movies.isEmpty {
            Picker("queue.title", selection: $selected) {
                Text(verbatim: String(format: QueueText.text("tvCount"), shows.count)).tag(SeerrMediaType.tv)
                Text(verbatim: String(format: QueueText.text("movieCount"), movies.count)).tag(SeerrMediaType.movie)
            }
            .pickerStyle(.segmented)
            .onChange(of: selected) { _, _ in showAll = false; moving = nil }
        }
        Text(verbatim: QueueText.quota(data, kind: kind)).font(.subheadline).foregroundStyle(.secondary)
        if moving != nil { Text("queue.moveHint").font(.caption) }
        let displayed = reordered(rows)
        VStack(spacing: 0) {
            ForEach(Array(displayed.prefix(showAll ? rows.count : 4).enumerated()), id: \.element.id) { index, row in
                if index > 0 { Divider() }
                item(row, position: index + 1, active: active)
            }
        }
        .onChange(of: data.version) { _, _ in moving = nil }
        if rows.count > 4 {
            Button(showAll ? "queue.collapse" : "queue.showAll") { showAll.toggle() }
                .font(.subheadline.weight(.semibold))
        }
    }

    private func reordered(_ items: [SeerrQueueSnapshot.Entry]) -> [SeerrQueueSnapshot.Entry] {
        var rows = items
        if let i = rows.firstIndex(where: { $0.id == moving }) {
            let item = rows.remove(at: i)
            rows.insert(item, at: min(rows.count, max(0, proposed - 1)))
        }
        return rows
    }

    private func item(_ row: SeerrQueueSnapshot.Entry, position: Int, active: [SeerrQueueSnapshot.Entry]) -> some View {
        let poster = dependencies.seerrImageURLs.poster(path: row.title.posterPath, size: .covering(ImageWidth.card))
        let editable = !row.locked && queue.ready
        let movable = editable && !row.attention
        let secondary = row.seasons.map { QueueText.text($0.count > 1 ? "seasons" : "season") + " " + QueueText.numbers($0) } ?? row.title.year ?? ""
        return HStack(spacing: 12) {
            Text(row.attention ? "!" : "\(position)").font(.headline.monospacedDigit()).foregroundStyle(.secondary)
            Color.Theme.titleDetailCardFill
                .frame(width: 48, height: 72)
                .overlay {
                    AsyncCachedImage(url: poster) { image in image.resizable().scaledToFill() }
                        placeholder: { Image(systemName: row.mediaType == .tv ? "tv" : "film").foregroundStyle(.secondary) }
                }
                .clipShape(.rect(cornerRadius: 9))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: row.title.name).font(.headline).lineLimit(2)
                if !secondary.isEmpty { Text(verbatim: secondary).font(.subheadline).foregroundStyle(.secondary) }
                if row.attention || row.locked {
                    Text(verbatim: QueueText.state(row)).font(.caption.bold())
                } else if position == 1 { Text("queue.next").font(.caption.bold()) }
                if let reason = row.reason { Text(verbatim: QueueText.reason(reason)).font(.caption).foregroundStyle(.secondary) }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            if movable {
                handle(row, position: position, total: active.count)
            }
            #if !os(tvOS)
            Menu {
                QueueActions(row: row, queue: queue)
            } label: { Image(systemName: "ellipsis.circle").frame(minWidth: 34, minHeight: 44) }
            .accessibilityLabel(Text(verbatim: row.title.name))
            .disabled(!editable)
            #else
            Button("queue.remove", systemImage: "trash", role: .destructive) {
                Task { await queue.edit(row, position: nil) }
            }
            .labelStyle(.iconOnly)
            .disabled(!editable || moving != nil)
            #endif
        }
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .contextMenu { QueueActions(row: row, queue: queue) }
        #if !os(tvOS)
        .dropDestination(for: String.self) { ids, _ in
            guard movable, let id = ids.first, let source = active.first(where: { $0.id.uuidString == id }),
                  !source.locked, source.id != row.id else { return false }
            Task { await queue.edit(source, position: position) }
            return true
        }
        #endif
    }

    @ViewBuilder private func handle(_ row: SeerrQueueSnapshot.Entry, position: Int, total: Int) -> some View {
        #if os(tvOS)
        Button {
            if moving == row.id {
                let target = proposed
                moving = nil
                Task { await queue.edit(row, position: target); focused = row.id }
            } else {
                proposed = position
                showAll = true
                moving = row.id
            }
        } label: { Image(systemName: moving == row.id ? "checkmark" : "arrow.up.arrow.down") }
        .focused($focused, equals: row.id)
        .accessibilityLabel("queue.edit")
        .onMoveCommand(perform: moving == row.id ? { direction in
            if direction == .up { proposed = max(1, proposed - 1) }
            if direction == .down { proposed = min(total, proposed + 1) }
            focused = row.id
        } : nil)
        .onExitCommand(perform: moving == row.id ? { moving = nil; focused = row.id } : nil)
        #else
        Image(systemName: "line.3.horizontal")
            .font(.title3).foregroundStyle(.secondary)
            .frame(width: 36, height: 44)
            .contentShape(Rectangle())
            .draggable(row.id.uuidString) { Text(verbatim: row.title.name).padding() }
            .accessibilityLabel("queue.reorder")
            .accessibilityAction(named: Text("queue.top")) { Task { await queue.edit(row, position: 1) } }
            .accessibilityAction(named: Text("queue.higher")) { Task { await queue.edit(row, position: max(1, position - 1)) } }
            .accessibilityAction(named: Text("queue.lower")) { Task { await queue.edit(row, position: min(total, position + 1)) } }
            .accessibilityAction(named: Text("queue.remove")) { Task { await queue.edit(row, position: nil) } }
            #if os(macOS)
            .focusable()
            .onKeyPress(.upArrow) { Task { await queue.edit(row, position: max(1, position - 1)) }; return .handled }
            .onKeyPress(.downArrow) { Task { await queue.edit(row, position: min(total, position + 1)) }; return .handled }
            #endif
        #endif
    }
}

struct QueueActions: View {
    let row: SeerrQueueSnapshot.Entry
    let queue: SeerrRequestQueue
    var body: some View {
        if !row.locked && queue.ready, let data = queue.snapshot {
            let position = data.position(row)
            if !row.attention {
                if position > 1 {
                    Button("queue.top", systemImage: "arrow.up.to.line") { Task { await queue.edit(row, position: 1) } }
                    Button("queue.higher", systemImage: "arrow.up") { Task { await queue.edit(row, position: position - 1) } }
                }
                if position < data.rows(row.mediaType).filter({ !$0.attention }).count {
                    Button("queue.lower", systemImage: "arrow.down") { Task { await queue.edit(row, position: position + 1) } }
                }
            }
            Button("queue.remove", systemImage: "trash", role: .destructive) { Task { await queue.edit(row, position: nil) } }
        }
    }
}

struct QueueShelf: View {
    let viewModel: CatalogViewModel
    let open: () -> Void
    let select: (SeerrMedia) -> Void
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    @State private var expanded = false
    private var queue: SeerrRequestQueue { dependencies.seerrQueue }
    private var metrics: LayoutMetrics { LayoutMetrics.current(sizeClass) }
    private var leading: CGFloat { metrics.rowLeading(shellPaysLeading: shellPaysLeading) }

    var body: some View {
        let count = queue.snapshot?.entries.count ?? 0
        let previews = expanded ? [] : queue.snapshot?.previews ?? []
        let recent = viewModel.myRequests.lazy.filter { $0.media?.tmdbId != nil }
            .prefix(MobileBrowse.posterPreviewLimit - previews.count)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                MediaRowHeading(title: Text("catalog.mobile.requests"), subtitle: "catalog.mobile.requests.subtitle", action: open)
                    .accessibilityIdentifier("catalog.mobile.requests")
                if count > 0 {
                    Button {
                        withAnimation(.snappy) { expanded.toggle() }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: expanded ? "chevron.up" : "list.number")
                            Text(verbatim: String(format: QueueText.text("queuedNumber"), count))
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .fixedSize()
                    .accessibilityIdentifier("catalog.queue.toggle")
                }
            }
            .padding(.leading, leading)
            .padding(.trailing, metrics.rowInset)
            if !expanded && count > 0 && queue.error != nil {
                QueueFeedback(queue: queue)
                    .padding(.leading, leading)
                    .padding(.trailing, metrics.rowInset)
            }
            if expanded || count == 0 {
                SeerrQueueBlock(showsTitle: false)
                    .padding(.leading, leading)
                    .padding(.trailing, metrics.rowInset)
            }
            if !recent.isEmpty || !previews.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: metrics.itemSpacing) {
                        ForEach(previews) { entry in
                            let number = queue.snapshot?.position(entry) ?? 1
                            let label = QueueText.state(entry) + (entry.attention ? "" : " · \(number)")
                            let title = entry.title.name + (entry.seasons.map { " · " + QueueText.numbers($0) } ?? "")
                            card(.stub(tmdbID: entry.mediaId, mediaType: entry.mediaType, title: title),
                                 poster: dependencies.seerrImageURLs.poster(path: entry.title.posterPath, size: .covering(ImageWidth.card)))
                                .overlay(alignment: .bottomLeading) {
                                    Text(verbatim: label).font(.caption.bold()).foregroundStyle(.white)
                                        .padding(7).background(.black.opacity(0.78), in: Capsule())
                                        .padding(7).allowsHitTesting(false)
                                }
                                .accessibilityValue(Text(verbatim: label))
                                .contextMenu { QueueActions(row: entry, queue: queue) }
                        }
                        ForEach(Array(recent)) { request in
                            if let id = request.media?.tmdbId {
                                card(.stub(tmdbID: id, mediaType: request.type, title: viewModel.title(for: request)),
                                     poster: viewModel.posterURL(for: request, using: dependencies.seerrImageURLs))
                            }
                        }
                    }
                    .padding(.leading, leading)
                    .padding(.trailing, metrics.rowInset)
                    .padding(.vertical, metrics.rowVerticalPadding)
                }
                .scrollIndicators(.hidden)
                .focusSectionCompat()
            }
        }
    }

    @ViewBuilder private func card(_ media: SeerrMedia, poster: URL?) -> some View {
        #if os(macOS)
        Button { select(media) } label: {
            SeerrMediaCard(media: media, posterURL: poster, presentation: .artworkOnly, artworkWidth: metrics.posterSize.width)
        }.buttonStyle(.plain)
        #else
        MobileCatalogPoster(media: media, width: metrics.posterSize.width, poster: poster, onSelect: select)
        #endif
    }
}
