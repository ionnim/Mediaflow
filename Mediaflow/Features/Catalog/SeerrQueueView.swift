import SwiftUI

enum QueueText {
    nonisolated static func text(_ key: String) -> String { NSLocalizedString("queue." + key, comment: "") }
    nonisolated static func reason(_ reason: String, kind: SeerrMediaType? = nil) -> String {
        switch reason {
        case "quota": text("automatic")
        case "settings", "rejected": text("options")
        case "release": text(kind == .movie ? "release.movie" : kind == .tv ? "release.tv" : "release")
        case "identity", "permission", "blocked", "whole", "tooLarge", "requested", "closed", "available",
             "options", "uncertain", "partial", "offline", "changed": text(reason)
        default: text("invalid")
        }
    }

    static func mediaLabel(_ kind: SeerrMediaType) -> String {
        kind == .tv ? String(localized: "catalog.request.tv") : String(localized: "catalog.request.movie")
    }

    static func name(_ raw: String?, kind: SeerrMediaType, id: Int, titles: [SeerrMedia: String] = [:]) -> String {
        // Old plugins return "#<tmdb id>" for failures in a batch. A real title such
        // as "#Alive" must survive, and movie and series identifiers can coincide.
        let label = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !label.isEmpty && label != "#\(id)" { return label }
        let local = titles[.stub(tmdbID: id, mediaType: kind)]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return local.isEmpty || local == "#\(id)" ? mediaLabel(kind) : local
    }

    static func seasonLabel(_ seasons: [Int]?) -> String? {
        guard let seasons, !seasons.isEmpty else { return nil }
        let values = Set(seasons).sorted()
        return text(values.count > 1 ? "seasons" : "season") + " " + numbers(values)
    }

    static func metadata(_ kind: SeerrMediaType, year: String?, seasons: [Int]?) -> String {
        [seasonLabel(seasons) ?? mediaLabel(kind), year].compactMap { $0 }.joined(separator: " · ")
    }

    static func delivery(_ estimate: SeerrDelivery) -> String {
        switch estimate {
        case .download(let date, let episode):
            let time = date.formatted(date: .abbreviated, time: .shortened)
            if let episode { return String(format: text("episodeDownload"), episode, time) }
            return String(format: text("movieDownload"), time)
        case .movieRelease(let date):
            var format = Date.FormatStyle(date: .abbreviated, time: .omitted)
            format.timeZone = .gmt
            return String(format: text("movieRelease"), date.formatted(format))
        case .episodeRelease(let date, let episode):
            return String(format: text("episodeRelease"), episode, date.formatted(date: .abbreviated, time: .omitted))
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

    static func eventStatus(_ event: SeerrQueueSnapshot.Event) -> String {
        switch event.status {
        case 1: text("pending")
        case 2: text("approved")
        case 5: text("available")
        default: reason(event.reason, kind: event.mediaType)
        }
    }

    static func eventText(_ event: SeerrQueueSnapshot.Event, titles: [SeerrMedia: String]) -> String {
        let title = name(event.name, kind: event.mediaType, id: event.mediaId, titles: titles)
        let label = [title, seasonLabel(event.seasons)].compactMap { $0 }.joined(separator: " · ")
        return label + " — " + eventStatus(event)
    }

    static func result(_ snapshot: SeerrQueueSnapshot, command: UUID, titles: [SeerrMedia: String] = [:]) -> String? {
        // Only silence approvals in the submission response. Pending requests,
        // queue positions and failures in the same batch still need feedback.
        let events = snapshot.events.reversed().filter { $0.commandId == command }
        var lines = events.compactMap { event -> String? in
            if event.reason == "sent", event.status == SeerrRequestStatus.approved.rawValue { return nil }
            return eventText(event, titles: titles)
        }
        lines += snapshot.entries.filter { $0.commandId == command }.map { entry in
            let name = Self.name(entry.title.name, kind: entry.mediaType, id: entry.mediaId, titles: titles)
            let title = [name, seasonLabel(entry.seasons)].compactMap { $0 }.joined(separator: " · ")
            return title + " — " + state(entry) + (entry.attention
                ? " · " + reason(entry.reason ?? "", kind: entry.mediaType) : " · \(snapshot.position(entry))")
        }
        if lines.isEmpty { return events.isEmpty ? text("duplicate") : nil }
        return lines.joined(separator: "\n")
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
    @Environment(\.dependencies) private var dependencies

    var body: some View {
        if !queue.picks.isEmpty {
            Text("queue.picked").font(.headline)
            ForEach(queue.picks) { pick in
                let poster = dependencies.seerrImageURLs.poster(path: pick.posterPath, size: .w342)
                HStack(spacing: 12) {
                    SeerrRequestArtwork(url: poster, type: pick.body.mediaType, width: 44)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: pick.title).font(.callout.weight(.semibold))
                        Text(verbatim: QueueText.metadata(pick.body.mediaType, year: pick.year, seasons: pick.body.seasons))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    Spacer(minLength: 0)
                    Button("queue.clear", systemImage: "xmark.circle") { queue.unstage(pick.id) }
                        .labelStyle(.iconOnly)
                        .accessibilityValue(Text(verbatim: pick.title))
                        .frame(minWidth: 44, minHeight: 44)
                        .disabled(queue.isWriting)
                }.padding(.vertical, 4)
            }
        }
    }
}

private struct QueueNoticeRow: View {
    @Environment(\.dependencies) private var dependencies
    let event: SeerrQueueSnapshot.Event
    @State private var details: SeerrQueueSnapshot.Entry.Title?

    var body: some View {
        let queue = dependencies.seerrQueue
        let title = QueueText.name(details?.name ?? event.name, kind: event.mediaType, id: event.mediaId, titles: queue.titles)
        let poster = dependencies.seerrImageURLs.poster(path: details?.posterPath, size: .w342)
        HStack(spacing: 12) {
            if poster != nil {
                SeerrRequestArtwork(url: poster, type: event.mediaType, width: 52)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: title).font(.headline)
                if let seasons = QueueText.seasonLabel(event.seasons) {
                    Text(verbatim: seasons).font(.caption).foregroundStyle(.secondary)
                }
                Text(verbatim: QueueText.eventStatus(event)).font(.subheadline).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            Button("queue.accept", systemImage: "xmark.circle") { queue.dismissNotice() }
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
        }
        .task {
            // After a restart a rejected batch from an older plugin can have only a TMDB ID.
            guard event.reason == "release", details == nil, queue.sessionIsCurrent() else { return }
            let service = dependencies.seerrMediaService
            let item: SeerrQueueSnapshot.Entry.Title
            switch event.mediaType {
            case .movie:
                guard let movie = try? await service.movieDetail(tmdbID: event.mediaId) else { return }
                item = .init(name: movie.title, year: movie.displayYear, posterPath: movie.posterPath)
            case .tv:
                guard let series = try? await service.tvDetail(tmdbID: event.mediaId) else { return }
                item = .init(name: series.name, year: series.displayYear, posterPath: series.posterPath)
            default: return
            }
            guard !Task.isCancelled, queue.notice?.id == event.id, queue.sessionIsCurrent() else { return }
            details = item
        }
    }
}

struct SeerrQueueBlock: View {
    let viewModel: CatalogViewModel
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
                if showsTitle, queue.snapshot?.entries.isEmpty == false {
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
                    QueueNoticeRow(event: event).id(event.id)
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
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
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
        let displayed = Array(reordered(rows).prefix(showAll ? rows.count : 4))
        let dates = data.submissionDates(kind, requests: viewModel.myRequests)
        #if os(tvOS)
        if moving != nil { Text("queue.moveHint").font(.caption) }
        #endif
        VStack(spacing: 0) {
            #if os(tvOS)
            ForEach(displayed) { row in
                item(row, position: position(of: row, in: displayed), active: active, submission: dates[row.id])
            }
            #else
            let visible = displayed.filter { !$0.attention }
            // SwiftUI still owns the lifted row until the drop animation finishes.
            // Keep the drag source mounted while the server acknowledges the move.
            let reorderEnabled = visible.count > 1 && (moving != nil || queue.ready)
            if #available(iOS 27, macOS 27, *), !visible.contains(where: \.locked) {
                VStack(spacing: 0) {
                    ForEach(visible) { row in
                        item(row, position: position(of: row, in: visible), active: active, submission: dates[row.id])
                    }
                    .reorderable()
                }
                .reorderContainer(for: SeerrQueueSnapshot.Entry.self, isEnabled: reorderEnabled) { change in
                    guard change.sources.count == 1, let id = change.sources.first else { return }
                    switch change.destination.position {
                    case .before(let target): move(id, before: target, in: visible)
                    case .end: move(id, before: nil, in: visible)
                    }
                }
            } else {
                ForEach(visible) { row in
                    let index = position(of: row, in: visible)
                    let content = item(row, position: index, active: active, submission: dates[row.id])
                    if !row.locked && reorderEnabled {
                        content
                            .draggable(row.id.uuidString)
                            .dropDestination(for: String.self) { ids, _ in
                                guard let raw = ids.first, let id = UUID(uuidString: raw),
                                      let from = visible.firstIndex(where: { $0.id == id }),
                                      id != row.id else { return false }
                                let next = from < index - 1 ? index : index - 1
                                return move(id, before: next < visible.count ? visible[next].id : nil, in: visible)
                            }
                    } else { content }
                }
            }
            ForEach(displayed.filter(\.attention)) { row in
                item(row, position: position(of: row, in: displayed), active: active, submission: nil)
            }
            #endif
        }
        .task(id: Set(displayed.map(\.id))) {
            guard queue.sessionIsCurrent() else { return }
            await viewModel.loadQueueDetails(displayed)
        }
        .onChange(of: data.version) { _, _ in moving = nil }
        if rows.count > 4 {
            Button(showAll ? "queue.collapse" : "queue.showAll") { showAll.toggle() }
                .font(.subheadline.weight(.semibold))
        }
    }

    private func position(of row: SeerrQueueSnapshot.Entry, in rows: [SeerrQueueSnapshot.Entry]) -> Int {
        (rows.firstIndex { $0.id == row.id } ?? 0) + 1
    }

    @discardableResult
    private func move(_ id: UUID, before destination: UUID?, in rows: [SeerrQueueSnapshot.Entry]) -> Bool {
        guard moving == nil, queue.ready, let source = rows.first(where: { $0.id == id }),
              let target = SeerrQueueSnapshot.movePosition(in: rows, source: id, before: destination) else { return false }
        proposed = target
        moving = id
        Task {
            await queue.edit(source, position: target)
            if moving == id { moving = nil }
        }
        return true
    }

    private func reordered(_ items: [SeerrQueueSnapshot.Entry]) -> [SeerrQueueSnapshot.Entry] {
        var rows = items
        if let i = rows.firstIndex(where: { $0.id == moving }) {
            let item = rows.remove(at: i)
            rows.insert(item, at: min(rows.count, max(0, proposed - 1)))
        }
        return rows
    }

    private func item(_ row: SeerrQueueSnapshot.Entry, position: Int, active: [SeerrQueueSnapshot.Entry], submission: Date?) -> some View {
        let poster = dependencies.seerrImageURLs.poster(path: row.title.posterPath, size: .covering(ImageWidth.card))
        let editable = !row.locked && queue.ready
        let movable = !row.locked && !row.attention
        let secondary = QueueText.metadata(row.mediaType, year: row.title.year, seasons: row.seasons)
        let title = queue.name(for: row)
        let estimate = viewModel.delivery(for: row)
        return HStack(spacing: 12) {
            Text(row.attention ? "!" : "\(position)").font(.headline.monospacedDigit()).foregroundStyle(.secondary)
            SeerrRequestArtwork(url: poster, type: row.mediaType, width: 50)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title).font(.headline).lineLimit(2)
                if !secondary.isEmpty { Text(verbatim: secondary).font(.subheadline).foregroundStyle(.secondary) }
                if let estimate {
                    Text(verbatim: QueueText.delivery(estimate)).font(.caption.weight(.medium))
                }
                if case .download = estimate {
                    // A running transfer already has a more useful estimate.
                } else if let submission {
                    Text(verbatim: String(format: QueueText.text("submission"), submission.formatted(date: .abbreviated, time: .shortened)))
                        .font(.caption).foregroundStyle(.secondary)
                } else if estimate == nil && !row.attention && !row.locked {
                    Text("queue.downloadUnknown").font(.caption).foregroundStyle(.secondary)
                }
                if row.attention || row.locked {
                    Text(verbatim: QueueText.state(row)).font(.caption.bold())
                } else if position == 1 { Text("queue.next").font(.caption.bold()) }
                if let reason = row.reason { Text(verbatim: QueueText.reason(reason, kind: row.mediaType)).font(.caption).foregroundStyle(.secondary) }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            if movable {
                handle(row, position: position, total: active.count)
                    .disabled(!editable)
            }
            #if !os(tvOS)
            Menu {
                QueueActions(row: row, queue: queue)
            } label: { Image(systemName: "ellipsis.circle").frame(minWidth: 34, minHeight: 44) }
            .accessibilityLabel(Text(verbatim: title))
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
        .overlay(alignment: .top) { if position > 1 { Divider() } }
        #if os(tvOS)
        .contextMenu { QueueActions(row: row, queue: queue) }
        #else
        .contentShape(.dragPreview, .rect(cornerRadius: 14))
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
        let recent = viewModel.myRequests.lazy.filter { $0.catalogMedia != nil }
            .prefix(MobileBrowse.posterPreviewLimit - previews.count)
        VStack(alignment: .leading, spacing: 12) {
            // Feedback can outlive the last card. Keep it actionable without an empty shelf title.
            if count > 0 || !recent.isEmpty || !queue.picks.isEmpty {
                HStack(alignment: .top, spacing: 8) {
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
            }
            if !expanded && count > 0 && queue.error != nil {
                QueueFeedback(queue: queue)
                    .padding(.leading, leading)
                    .padding(.trailing, metrics.rowInset)
            }
            if expanded || count == 0 {
                SeerrQueueBlock(viewModel: viewModel, showsTitle: false)
                    .padding(.leading, leading)
                    .padding(.trailing, metrics.rowInset)
            }
            if !recent.isEmpty || !previews.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: metrics.itemSpacing) {
                        ForEach(previews) { entry in
                            let number = queue.snapshot?.position(entry) ?? 1
                            let label = QueueText.state(entry) + (entry.attention ? "" : " · \(number)")
                            let title = queue.name(for: entry)
                            let poster = dependencies.seerrImageURLs.poster(path: entry.title.posterPath, size: .covering(ImageWidth.card))
                            card(.stub(tmdbID: entry.mediaId, mediaType: entry.mediaType, title: title),
                                 poster: poster, year: entry.title.year, seasons: entry.seasons, queued: true) {
                                if let estimate = viewModel.delivery(for: entry) {
                                    Text(verbatim: QueueText.delivery(estimate)).foregroundStyle(.secondary)
                                }
                                Label {
                                    Text(verbatim: label)
                                } icon: {
                                    Image(systemName: entry.attention ? "exclamationmark.circle" : "clock")
                                }
                                .foregroundStyle(entry.attention ? Color.orange : Color.secondary)
                            }
                            .contextMenu { QueueActions(row: entry, queue: queue) }
                        }
                        ForEach(Array(recent)) { request in
                            if let id = request.media?.tmdbId, let media = request.media {
                                let name = QueueText.name(viewModel.title(for: request), kind: request.type, id: id)
                                let stub = SeerrMedia.stub(tmdbID: id, mediaType: request.type, title: name,
                                                           mediaInfo: SeerrMediaInfo(requestMedia: media))
                                card(stub, poster: viewModel.posterURL(for: request, using: dependencies.seerrImageURLs),
                                     year: viewModel.year(for: request), seasons: request.seasons?.map(\.seasonNumber)) {
                                    if let estimate = viewModel.delivery(for: request) {
                                        switch estimate {
                                        case .episodeRelease where media.status == .partiallyAvailable:
                                            EmptyView()
                                        default:
                                            Text(verbatim: QueueText.delivery(estimate)).foregroundStyle(.secondary)
                                        }
                                    }
                                    SeerrEffectiveRequestBadge(request: request, usesSubtleStyle: true, isCaption: true)
                                }
                            }
                        }
                    }
                    .padding(.leading, leading)
                    .padding(.trailing, metrics.rowInset)
                    .padding(.vertical, metrics.rowVerticalPadding)
                }
                .scrollIndicators(.hidden)
                .focusSectionCompat()
                .task(id: Set(previews.map(\.id))) {
                    guard queue.sessionIsCurrent() else { return }
                    await viewModel.loadQueueDetails(previews)
                }
            }
        }
    }

    private func card<Status: View>(_ media: SeerrMedia, poster: URL?, year: String?, seasons: [Int]?,
                                    queued: Bool = false, @ViewBuilder status: () -> Status) -> some View {
        let width = metrics.posterSize.width
        let caption = status()
        return FocusableCard(opensMenuOnHold: queued, action: { select(media) }, exposesButtonSemantics: true) { focused in
            VStack(alignment: .leading, spacing: 5) {
                SeerrMediaCard(media: media, isFocused: focused, posterURL: poster,
                               presentation: .artworkOnly, artworkWidth: width)
                    .accessibilityHidden(true)
                    .padding(.bottom, 3)
                Text(verbatim: media.displayTitle)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(verbatim: QueueText.metadata(media.mediaType, year: year, seasons: seasons))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                caption
                    .font(.caption.weight(.medium))
                    .lineLimit(2)
                    .minimumScaleFactor(0.86)
            }
            .frame(width: width, alignment: .leading)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
        }
    }
}
