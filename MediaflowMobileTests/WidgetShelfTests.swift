import Foundation
import Testing
import UIKit
@testable import Mediaflow

@MainActor
struct WidgetShelfTests {
    @Test func resumePosterKeepsItsTargetWhileQuickAccessFollowsTheQueue() throws {
        let owner = UUID()
        let movie = try JSONDecoder().decode(JellyfinItem.self, from: Data(
            #"{"Id":"movie","Type":"Movie","Name":"Title"}"#.utf8))
        let episode = try JSONDecoder().decode(JellyfinItem.self, from: Data(
            #"{"Id":"episode","Type":"Episode","Name":"Part 2","SeriesId":"series"}"#.utf8))
        func key(_ item: JellyfinItem) -> String { ShelfSnapshot.reference(item.originKey, owner: owner) }
        let poster = try #require(ShelfLink(ShelfLink.url(.play, owner: owner, reference: key(episode))))
        let quick = try #require(ShelfLink(ShelfLink.url(.latest, owner: owner)))
        let saved = try #require(ShelfLink(ShelfLink.url(.saved, owner: owner, reference: key(episode))))
        #expect(poster.playbackTarget(referenceFor: key)?.select(in: [movie, episode])?.id == episode.id)
        #expect(poster.playbackTarget(referenceFor: key)?.select(in: [movie]) == nil)
        #expect(quick.playbackTarget(referenceFor: key)?.select(in: [movie, episode])?.id == movie.id)
        #expect(quick.playbackTarget(referenceFor: key)?.select(in: [episode, movie])?.id == episode.id)
        #expect(quick.playbackTarget(referenceFor: key)?.select(in: []) == nil)
        #expect(saved.playbackTarget(referenceFor: key)?.select(in: [episode]) == nil)

        // A cold launch receives the URL before the session is restored.
        let app = AppState()
        #expect(app.openDeepLink(.widget(poster)))
        #expect(app.pendingSharedTitle?.profile == nil)
        let server = JellyfinServer(id: "source", name: "Test", url: try #require(URL(string: "https://example.invalid")), version: "12")
        app.setAuthenticated(server: server, user: JellyfinUser(id: "one", name: "One", serverID: server.id,
                                                               hasPassword: false, primaryImageTag: nil, policy: nil))
        let request = try #require(app.pendingSharedTitle)
        #expect(request.profile == ProfileRef(serverID: server.id, userID: "one"))
        #expect(!app.openDeepLink(.widget(poster)))
        #expect(app.openDeepLink(.widget(quick)))
        app.completeDeepLink(request.id)
        #expect(app.pendingSharedTitle?.destination == .widget(quick))
        app.setAuthenticated(server: server, user: JellyfinUser(id: "two", name: "Two", serverID: server.id,
                                                               hasPassword: false, primaryImageTag: nil, policy: nil))
        #expect(app.pendingSharedTitle == nil)
    }

    @Test func refreshTargetsOnlyChangedSourcesAndRetainsPendingChanges() {
        let all = Set(ShelfKind.allCases)
        let original = WidgetChanges()
        #expect(original.affected(since: nil, installed: all) == all)
        #expect(original.affected(since: original, installed: all).isEmpty)
        var pending = WidgetChanges(playback: 1)
        #expect(pending.affected(since: original, installed: all) == [.resume, .shortcuts, .streams])
        #expect(pending.affected(since: original, installed: [.shortcuts]) == [.shortcuts])
        #expect(pending.affected(since: original, installed: [.requests, .libraries]).isEmpty)
        // The progress refresh was interrupted by a watchlist edit.
        pending.watchlist += 1
        #expect(pending.affected(since: original, installed: all) == [.resume, .shortcuts, .streams, .watchlist])
        let completed = pending
        pending.requests += 1
        #expect(pending.affected(since: completed, installed: all) == [.requests])
        pending.watchlist += 1
        #expect(pending.affected(since: completed, installed: [.watchlist]) == [.watchlist])
    }

    @Test func matchingArtworkSurvivesReorderingAndTokenChangesWithoutPersistingURLs() throws {
        let owner = UUID()
        let oldURL = try #require(URL(string: "https://example.invalid/Images/Primary?tag=v1&maxWidth=384&ApiKey=old-secret"))
        let newURL = try #require(URL(string: "https://example.invalid/Images/Primary?tag=v1&maxWidth=384&api_key=new-secret"))
        var prior = WidgetContent(value: .init(owner: owner, kind: .premieres))
        prior.append(.init(id: "first", title: "Сериал"), image: oldURL)
        let bytes = Data([1, 2, 3])
        prior.value.cards[0].artwork = bytes
        prior.value.cards[0].artworkDate = prior.value.date
        var next = WidgetContent(value: .init(owner: owner, kind: .premieres))
        next.append(.init(id: "no-image", title: "Без постера"), image: nil)
        next.append(.init(id: "second", title: "Вторая серия"), image: newURL)
        next.append(.init(id: "first", title: "Первая серия"), image: newURL)
        #expect(next.images.count == 1)
        #expect(next.images[newURL] == [1, 2])
        next.reuseArtwork(from: prior.value)
        #expect(next.images.isEmpty)
        #expect(next.value.cards.map(\.artwork) == [nil, bytes, bytes])
        #expect(next.value.cards[1].artworkDate == prior.value.date)
        let encoded = String(decoding: try JSONEncoder().encode(next.value), as: UTF8.self)
        #expect(!encoded.contains("secret") && !encoded.contains("example.invalid") && !encoded.contains("Images/Primary"))
    }

    @Test func artworkIsRejectedAfterReplacementExpiryOrAccessChange() throws {
        let owner = UUID()
        let oldURL = try #require(URL(string: "https://example.invalid/img?tag=1"))
        let replacement = try #require(URL(string: "https://example.invalid/img?tag=2"))
        let now = Date.now
        var prior = WidgetContent(value: .init(owner: owner, kind: .watchlist, date: now))
        prior.append(.init(id: "saved", title: "Фильм"), image: oldURL)
        prior.value.cards[0].artwork = Data([1, 2])
        prior.value.cards[0].artworkDate = now

        func rejected(_ source: ShelfSnapshot, _ url: URL, otherOwner: UUID? = nil, kind: ShelfKind = .watchlist) -> Bool {
            var next = WidgetContent(value: .init(owner: otherOwner ?? owner, kind: kind, date: now))
            next.append(.init(id: "saved", title: "Фильм"), image: url)
            next.reuseArtwork(from: source)
            return next.images.count == 1 && next.value.cards.first?.artwork == nil
        }
        #expect(rejected(prior.value, replacement))
        #expect(rejected(prior.value, oldURL, otherOwner: UUID()))
        #expect(rejected(prior.value, oldURL, kind: .resume))
        prior.value.status = .restricted
        #expect(rejected(prior.value, oldURL))
        prior.value.status = .ready
        prior.value.cards[0].artworkDate = now.addingTimeInterval(-86_401)
        #expect(rejected(prior.value, oldURL))
        prior.value.cards[0].artworkDate = nil
        prior.value.cards[0].artworkKey = nil
        let legacy = try JSONDecoder().decode(ShelfSnapshot.self, from: JSONEncoder().encode(prior.value))
        #expect(rejected(legacy, oldURL))
    }

    @Test func widgetArtworkHasItsOwnPixelAndByteBudget() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let rect = CGRect(x: 0, y: 0, width: 640, height: 960)
        let data = UIGraphicsImageRenderer(size: rect.size, format: format).pngData { context in
            UIColor.systemBlue.setFill()
            context.fill(rect)
        }
        let encoded = await ArtworkThumbnail.widget(data, poster: true)
        let poster = try #require(encoded)
        let image = try #require(UIImage(data: poster))
        #expect(image.size == CGSize(width: 360, height: 540))
        #expect(poster.count <= ArtworkThumbnail.widgetByteLimit)
        let spotlight = await SpotlightPoster.thumbnail(data)
        #expect(spotlight.flatMap { UIImage(data: $0) }?.size.height == 192)
        let truncated = await ArtworkThumbnail.widget(Data(data.dropLast(15)), poster: true)
        #expect(truncated == nil)
    }

    @Test func eachPosterHasItsOwnFrameAndSavedTitleLink() throws {
        let owner = UUID()
        for (width, height, columns, rows) in [(134.0, 98.0, 2, 1), (320, 108, 4, 1), (320, 288, 4, 2)] {
            let grid = ShelfPosterGrid(width: width, height: height, columns: columns, rows: rows)
            let frames = (0..<(columns * rows)).map(grid.frame(at:))
            let links = frames.indices.map { index in
                ShelfLink.url(.saved, owner: owner, reference: ShelfSnapshot.reference("change-\(index)", owner: owner))
            }
            #expect(Set(links).count == frames.count)
            for (index, frame) in frames.enumerated() {
                let point = CGPoint(x: frame.midX, y: frame.midY)
                let hits = frames.indices.filter { frames[$0].contains(point) }
                #expect(hits == [index])
                #expect(ShelfLink(links[index])?.reference == ShelfSnapshot.reference("change-\(index)", owner: owner))
                #expect(frames.indices.allSatisfy { $0 == index || !frames[$0].intersects(frame) })
            }
        }
    }

    @Test func premieresSkipEmptyDatesAndRecoverFromStaleSelections() throws {
        let days = ShelfCalendar()
        let today = try #require(days.date(20261230))
        let releases = [20270104, 20261228, 20261231, 20270104, 20270112].compactMap { days.date($0) }
        let first = try #require(days.selection(releases: releases, cursor: 0, now: today))
        #expect(days.key(first.day) == 20261231 && first.previous == nil && first.next == 20270104)
        let middle = try #require(days.selection(releases: releases, cursor: 20270101, now: today))
        #expect(days.key(middle.day) == 20270104 && middle.previous == 20261231 && middle.next == 20270112)
        let last = try #require(days.selection(releases: releases, cursor: 20270112, now: today))
        #expect(last.previous == 20270104 && last.next == nil)
        #expect(days.selection(releases: [], cursor: 0, now: today) == nil)
    }

    @Test func weekButtonsSkipBlankWeeksWhileDayButtonsVisitEachRelease() throws {
        for zone in ["America/New_York", "Pacific/Kiritimati", "Europe/Moscow"] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try #require(TimeZone(identifier: zone))
            calendar.firstWeekday = 2
            let days = ShelfCalendar(calendar: calendar)
            let today = try #require(days.date(20261230))
            let releases = [20270124, 20261230, 20270101, 20270101, 20270103, 20270119, 20270202]
                .compactMap { days.date($0) }
            let start = try #require(days.selection(releases: releases, cursor: 20270101, now: today))
            #expect(start.previous == 20261230 && start.next == 20270103)
            #expect(start.previousWeek == nil && start.nextWeek == 20270119)
            let second = try #require(days.selection(releases: releases, cursor: 20270119, now: today))
            #expect(second.previousWeek == 20270103 && second.nextWeek == 20270202)
            #expect(second.previous == 20270103 && second.next == 20270124)
            let last = try #require(days.selection(releases: releases, cursor: 20270202, now: today))
            #expect(last.previousWeek == 20270124 && last.nextWeek == nil && last.next == nil)
            calendar.firstWeekday = 1
            let sunday = try #require(ShelfCalendar(calendar: calendar).selection(releases: releases, cursor: 20270101, now: today))
            #expect(sunday.nextWeek == 20270103)
        }
    }

    @Test func weekSwitchesCrossDaylightSavingTimeAndIgnorePastDates() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        calendar.firstWeekday = 2
        let days = ShelfCalendar(calendar: calendar)
        let dates = [20260301, 20260307, 20260308, 20260310].compactMap { days.date($0) }
        let current = try #require(days.selection(releases: dates, cursor: 20260307, now: dates[1]))
        #expect(current.previousWeek == nil && current.nextWeek == 20260310)
        #expect(current.previous == nil && current.next == 20260308)
        let advanced = try #require(days.selection(releases: dates, cursor: 20260307, now: dates[2]))
        #expect(days.key(advanced.day) == 20260308 && advanced.previous == nil)
        #expect(days.selection(releases: dates, cursor: 0, now: days.offset(dates[3], by: 1)) == nil)
    }

    @Test func streamRateDistinguishesPartialCoverageFromIdleAndUnknown() {
        let partial = ShelfSnapshot.Streams(directPlay: 2, directStream: 0, transcode: 1,
                                            rates: [(9_000_000, true), (nil, true), (3_000_000, false)])
        #expect(partial.mbps == 12 && partial.reportedCount == 2 && partial.includesSource)
        #expect(partial.bitrateLabel.contains("2/3"))
        let unknown = ShelfSnapshot.Streams(directPlay: 1, directStream: 0, transcode: 0, rates: [(nil, true)])
        let idle = ShelfSnapshot.Streams(directPlay: 0, directStream: 0, transcode: 0, rates: [])
        #expect(unknown.mbps == nil && unknown.bitrateLabel != idle.bitrateLabel)
        #expect(idle.bitrateLabel == "0 Мбит/с")
    }

    @Test func linksOnlyCarryOpaqueReferences() throws {
        let owner = UUID()
        let id = ShelfSnapshot.reference("private", owner: owner)
        let url = ShelfLink.url(.play, owner: owner, reference: id)
        #expect(!url.absoluteString.contains("private"))
        #expect(ShelfLink(url)?.reference == id)
        #expect(ShelfLink(url)?.owner == owner)
        #expect(ShelfLink(url.appending(path: "extra")) == nil)
        #expect(ShelfLink(url.appending(queryItems: [.init(name: "server", value: "bad")])) == nil)
        #expect(ShelfLink(ShelfLink.url(.play, owner: owner, reference: "../")) == nil)
        #expect(ShelfLink(ShelfLink.url(.latest)) == nil)
        #expect(ShelfLink(ShelfLink.url(.play, owner: owner)) == nil)
        let routes = [ShelfLink.Action.home, .search, .latest, .catalog].map { ShelfLink.url($0, owner: owner) }
        #expect(Set(routes).count == 4)
        #expect(routes.allSatisfy { DeepLinkRequest.Destination.parse($0)?.isProfileBoundTitle == true })
    }

    @Test func savedShelvesSurviveAcrossDaysWithoutRenewingTheirAge() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let store = ShelfStore(directory: directory)
        defer { store.revoke() }
        let owner = UUID()
        try store.activate(owner)
        let date = Date(timeIntervalSinceReferenceDate: 750_000_000)
        let hour: TimeInterval = 3600
        let card = ShelfSnapshot.Card(id: "test", title: "Тест", artwork: Data([1, 2]))
        for kind in [ShelfKind.resume, .watchlist, .premieres, .requests, .libraries, .storage] {
            let snapshot = ShelfSnapshot(owner: owner, kind: kind, date: date, cards: [card])
            try store.write(snapshot)
            let reader = ShelfStore(directory: directory)
            let end = date.addingTimeInterval((kind == .requests ? 48 : 168) * hour)
            let dayLater = date.addingTimeInterval(25 * hour)
            let saved = try #require(reader.read(kind, at: dayLater))
            #expect(saved.cards == [card] && saved.date == date && saved.stale < dayLater)
            #expect(saved.timelineDates(from: dayLater) == [dayLater, end])
            #expect(reader.read(kind, at: end.addingTimeInterval(-1))?.cards == [card])
            #expect(reader.read(kind, at: end)?.status == .expired)
            #expect(reader.read(kind, at: end)?.cards.isEmpty == true)
            if kind == .resume {
                #expect(reader.read(.shortcuts, at: dayLater)?.canResume == true)
                #expect(reader.read(.shortcuts, at: end)?.canResume == false)
            }
        }
    }

    @Test func temporaryFailuresKeepOriginalDeadlineAndRespectAccess() throws {
        let store = ShelfStore(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        defer { store.revoke() }
        let owner = UUID()
        try store.activate(owner)
        let source = ShelfSnapshot(owner: owner, kind: .resume,
                                   cards: [.init(id: "one", title: "Тест", progress: 0.4, artwork: Data([5]))])
        let now = source.date.addingTimeInterval(3)
        let offline = WidgetRefreshFailure(APIError.serverUnreachable)
        #expect(offline.snapshot(for: .resume, owner: owner, store: store, at: now).status == .unavailable)
        try store.write(source)
        for error in [APIError.timeout, .networkError(URLError(.networkConnectionLost)), .httpError(statusCode: 503, data: nil)] {
            let kept = WidgetRefreshFailure(error).snapshot(for: .shortcuts, owner: owner, store: store, at: now)
            #expect(kept.kind == .resume && kept.canResume && kept.cards == source.cards)
            #expect(kept.stale <= now && kept.expires == source.expires && kept.date == source.date)
            try store.write(kept)
        }
        #expect(!offline.snapshot(for: .resume, owner: owner, store: store, at: source.expires).canResume)
        #expect(!offline.snapshot(for: .resume, owner: UUID(), store: store, at: now).canResume)
        #expect(!offline.snapshot(for: .resume, owner: owner, store: nil, at: now).canResume)
        let denied: [Error] = [APIError.unauthorized(message: nil), APIError.httpError(statusCode: 403, data: nil),
                               StatisticsServiceError.accessDenied, StatisticsServiceError.libraryAccessDenied]
        for error in denied {
            let rejected = WidgetRefreshFailure(error).snapshot(for: .resume, owner: owner, store: store, at: now)
            #expect(rejected.status == .restricted && rejected.cards.isEmpty)
        }
        for status in [ShelfSnapshot.Status.restricted, .disabled, .signedOut, .expired, .unavailable] {
            try store.write(.init(owner: owner, kind: .resume, status: status))
            #expect(!offline.snapshot(for: .resume, owner: owner, store: store, at: now).hasSnapshot)
        }
        try store.write(source)
        try store.write(.init(owner: owner, kind: .resume, date: now))
        #expect(!offline.snapshot(for: .resume, owner: owner, store: store, at: now).canResume)
        try store.write(source)
        store.revoke()
        #expect(!offline.snapshot(for: .resume, owner: owner, store: store, at: now).hasSnapshot)
    }

    @Test func premiereTimelineCoversEachReleaseBoundaryWithoutOpeningTheApp() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        let days = ShelfCalendar(calendar: calendar)
        for start in ["2026-03-07", "2026-10-31", "2026-12-30"] {
            let now = try #require(days.date(start))
            var value = ShelfSnapshot(owner: UUID(), kind: .premieres, date: now)
            var expected: Set<Date> = [now, value.stale, value.expires]
            for delta in [-1, 0, 1, 1, 3, 5, 6, 8] {
                let day = days.offset(now, by: delta)
                let key = days.key(day)
                let iso = String(format: "%04d-%02d-%02d", key / 10000, key / 100 % 100, key % 100)
                value.cards.append(.init(id: UUID().uuidString, title: "Серия", day: iso))
                if (0...6).contains(delta) { expected.insert(calendar.startOfDay(for: days.offset(day, by: 1))) }
            }
            #expect(value.timelineDates(from: now, calendar: calendar) == expected.sorted())
            let later = days.offset(now, by: 3)
            #expect(value.timelineDates(from: later, calendar: calendar) == [later] + expected.filter { $0 > later }.sorted())
        }
    }

    @Test func pagingAndRevocation() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let store = ShelfStore(directory: dir)
        defer { store.revoke() }
        let owner = UUID()
        try store.activate(owner)
        let value = ShelfSnapshot(owner: owner, kind: .resume,
                                  cards: [.init(id: "a", title: "Тест", progress: 0.6, artwork: Data([1]))])
        try store.write(value)
        #expect(store.read(.shortcuts) == value)
        #expect(store.read(.resume, at: value.expires)?.cards.isEmpty == true)
        let page = ShelfPage(owner: owner, kind: .resume, family: 1, copy: 1)
        try store.move(page, to: 3)
        #expect(store.cursor(page) == 3)
        #expect(store.cursor(.init(owner: owner, kind: .resume, family: 1, copy: 2)) == 0)
        #expect(store.cursor(.init(owner: owner, kind: .resume, family: 2, copy: 1)) == 0)
        #expect(store.cursor(.init(owner: owner, kind: .premieres, family: 1, copy: 1)) == 0)
        #expect(ShelfPage.page(start: 0, delta: -1, count: 8, capacity: 3) == 6)
        #expect(ShelfPage.page(start: 6, delta: 1, count: 8, capacity: 3) == 0)
        #expect(ShelfPage.page(start: 6, delta: 1, count: 0, capacity: 3) == 0)
        try store.activate(UUID())
        #expect(store.read(.resume) == nil)
        #expect(throws: CancellationError.self) { try store.write(value) }
        try store.move(page, to: 6)
        #expect(store.cursor(page) == 0)
    }

    @Test func shortcutsNeedNoCardAndUninstalledShelvesAreDiscarded() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let store = ShelfStore(directory: dir)
        defer { store.revoke() }
        let owner = UUID()
        try store.activate(owner)
        let quick = ShelfSnapshot(owner: owner, kind: .resume, resumeAvailable: true)
        try store.write(quick)
        try store.write(.init(owner: owner, kind: .requests, pending: 5))
        store.keepOnly([.shortcuts], for: owner)
        #expect(store.read(.requests) == nil)
        #expect(store.read(.shortcuts)?.cards.isEmpty == true)
        #expect(store.read(.shortcuts)?.canResume == true)
        #expect(store.read(.shortcuts, at: quick.expires)?.canResume == false)
        store.keepOnly([], for: UUID())
        #expect(store.read(.shortcuts) != nil)
        let posters = ShelfSnapshot(owner: owner, kind: .resume,
                                    cards: [.init(id: "one", title: "Тест", artwork: Data([2]))])
        try store.write(posters)
        store.keepOnly([.shortcuts], for: owner)
        let remaining = try #require(store.read(.shortcuts))
        #expect(remaining.canResume && remaining.cards.isEmpty && remaining.expires == posters.expires)
    }

    @Test func calendarUsesCivilDaysOverDSTAndYearBoundaries() throws {
        for zone in ["America/New_York", "Pacific/Kiritimati", "Europe/Moscow"] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try #require(TimeZone(identifier: zone))
            calendar.firstWeekday = 2
            let days = ShelfCalendar(calendar: calendar)
            let spring = try #require(days.date("2026-03-08"))
            #expect(days.key(days.offset(spring, by: -1)) == 20260307)
            #expect(days.key(days.offset(spring, by: 1)) == 20260309)
            #expect(days.week(of: spring).map(days.key) == Array(20260302...20260308))
            let winter = try #require(days.date("2026-12-31"))
            #expect(days.key(days.offset(winter, by: 1)) == 20270101)
            #expect(days.date("2026-02-29") == nil)
        }
    }

    @Test func countsDoNotInferMissingValuesAndStreamsExpire() {
        var numbers = ShelfSnapshot.Library(movies: 0, episodes: 12)
        #expect(numbers.titles == nil)
        #expect(numbers.hasCounts && !ShelfSnapshot.Library().hasCounts)
        numbers.series = 2
        #expect(numbers.titles == 2)
        let live = ShelfSnapshot(owner: UUID(), kind: .streams,
                                 cards: [.init(id: "0", title: "Тест")],
                                 streams: .init(count: 2, directPlay: 1, directStream: 0, transcode: 1,
                                                mbps: nil, includesSource: false))
        #expect(live.valid(at: live.stale).streams?.count == 2)
        let titlesEnd = live.date.addingTimeInterval(900)
        #expect(live.expires == live.date.addingTimeInterval(24 * 3600))
        #expect(live.timelineDates(from: live.date) == [live.date, live.stale, titlesEnd, live.expires])
        #expect(live.valid(at: titlesEnd.addingTimeInterval(-1)).cards.count == 1)
        let aggregate = live.valid(at: titlesEnd)
        #expect(aggregate.cards.isEmpty && aggregate.streams == live.streams && aggregate.date == live.date)
        #expect(aggregate.timelineDates(from: titlesEnd) == [titlesEnd, live.expires])
        let empty = ShelfSnapshot(owner: live.owner, kind: .streams, date: live.date, status: .emptyLibrary)
        #expect(empty.timelineDates(from: live.date) == [live.date, live.stale, live.expires])
        #expect(live.valid(at: live.expires).streams == nil)
        #expect(live.valid(at: live.expires).cards.isEmpty)
    }

    @Test func allActionsRoundTripAndCannotChangeProfiles() throws {
        let a = UUID(), b = UUID()
        let key = ShelfSnapshot.reference("session|movie", owner: a)
        #expect(ShelfSnapshot.reference("session|movie", owner: b) != key)
        let actions: [ShelfLink.Action] = [.home, .catalog, .search, .latest, .play, .saved, .release, .request,
                                          .watchlist, .premieres, .requests, .streams, .storage, .libraries]
        for action in actions {
            let url = ShelfLink.url(action, owner: a, reference: action.requiresCard ? key : nil)
            let link = try #require(ShelfLink(url))
            #expect(link.action == action)
            #expect(link.startsPlayback == (action == .play || action == .latest))
            #expect(link.owner == (action.isShortcut ? nil : a))
            #expect(DeepLinkRequest.Destination.parse(url) == .widget(link))
            #expect(ShelfLink(url.appending(path: "..")) == nil)
        }
    }

    @Test func installedGroupAndExtension() throws {
        let plugin = try #require(Bundle.main.builtInPlugInsURL).appending(path: "MediaflowDownloadActivity.appex")
        let bundle = try #require(Bundle(url: plugin))
        #expect(bundle.bundleIdentifier == Bundle.main.bundleIdentifier.map { $0 + ".DownloadActivity" })
        #expect(FileManager.default.fileExists(atPath: plugin.appending(path: "Assets.car").path))
        #expect(ShelfStore.shared != nil)
    }
}

extension WidgetShelfTests {
    @Test func commandAndQuickAccessLaunchTheSameFreshItemWithoutADetailPage() async throws {
        let fixture = try WidgetRefreshFixture()
        defer { fixture.clean() }
        let app = fixture.app, dependencies = fixture.dependencies
        fixture.access.clear()
        #expect(app.openDeepLink(.continueWatching))
        try fixture.signIn()
        let request = try #require(app.pendingSharedTitle)
        let revision = dependencies.sessionRegistry.participantsRevision
        let launch = try await request.resumePlayback(app: app, dependencies: dependencies, revision: revision)
        let command = try #require(launch)
        app.completeDeepLink(request.id)
        #expect(app.pendingDeepLink == nil && !fixture.access.hasBinding)
        #expect(command.item.id == "movie" && command.source == fixture.profile)
        #expect(command.item.userData?.playbackPositionTicks == 765_000_000)
        #expect(!command.fromBeginning && command.confirm())

        let owner = try #require(fixture.access.activate(fixture.profile))
        let identity = try #require(StatisticsIdentity(appState: app, dependencies: dependencies))
        let session = WidgetSession(identity: identity, dependencies: dependencies, app: app,
                                    owner: owner, revision: revision, widgetAccess: fixture.access)
        let link = try #require(ShelfLink(ShelfLink.url(.latest, owner: owner)))
        let target = try #require(link.playbackTarget(referenceFor: session.reference(for:)))
        let quick = try await session.resumeSource.launch(target: target)
        let widget = try #require(quick)
        #expect(widget.item.originKey == command.item.originKey && widget.source == command.source)
        #expect(widget.item.userData?.playbackPositionTicks == command.item.userData?.playbackPositionTicks)
        #expect(!widget.fromBeginning && widget.confirm())
        fixture.access.clear()
        #expect(!widget.confirm() && command.confirm())
        app.logout()
        #expect(!command.confirm())
    }

    @Test func commandUsesTheOriginatingServerAndRechecksItBeforePresentation() async throws {
        let fixture = try WidgetRefreshFixture()
        defer { fixture.clean() }
        try fixture.signIn()
        let app = fixture.app, dependencies = fixture.dependencies
        let registry = dependencies.sessionRegistry
        let active = try #require(app.activeServer)
        let secondary = JellyfinServer(id: "other", name: "Other",
                                       url: try #require(URL(string: "https://secondary.example.invalid")), version: "12")
        let candidate = ParticipantCandidate(server: secondary, credential: .init(userID: "second", token: "fixture"))
        registry.apply(active: (active, fixture.profile.userID), secondaries: [candidate], baseURL: { $0.url })
        #expect(app.openDeepLink(.continueWatching))
        let request = try #require(app.pendingSharedTitle)
        let result = try await request.resumePlayback(app: app, dependencies: dependencies,
                                                     revision: registry.participantsRevision)
        let launch = try #require(result)
        #expect(launch.profile == fixture.profile)
        #expect(launch.source == ProfileKey(serverID: secondary.id, userID: "second"))
        #expect(launch.item.type == .episode && launch.item.id == "newest")
        #expect(launch.item.userData?.playbackPositionTicks == 324_000_000)
        #expect(launch.confirm())
        registry.apply(active: (active, fixture.profile.userID), secondaries: [], baseURL: { $0.url })
        #expect(!launch.confirm())
    }

    @Test(arguments: ["empty", "no-playback", "mismatch", "locked"])
    func commandRejectsUnavailableOrUnauthorizedPlayback(mode: String) async throws {
        let fixture = try WidgetRefreshFixture(mode: mode)
        defer { fixture.clean() }
        try fixture.signIn()
        if mode == "locked" {
            fixture.dependencies.parentalControlsPreferences.entryLockedProfileIDs = ["fixture:viewer"]
        }
        #expect(fixture.app.openDeepLink(.continueWatching))
        let request = try #require(fixture.app.pendingSharedTitle)
        do {
            let result = try await request.resumePlayback(app: fixture.app, dependencies: fixture.dependencies,
                                                         revision: fixture.dependencies.sessionRegistry.participantsRevision)
            #expect(mode != "empty" && result == nil)
        } catch ResumeSource.Failure.empty {
            #expect(mode == "empty")
        }
    }

    @Test func replacedCommandAndStaleWidgetCannotLaunch() async throws {
        let fixture = try WidgetRefreshFixture()
        defer { fixture.clean() }
        try fixture.signIn()
        let app = fixture.app, dependencies = fixture.dependencies
        let revision = dependencies.sessionRegistry.participantsRevision
        #expect(app.openDeepLink(.continueWatching))
        let old = try #require(app.pendingSharedTitle)
        let link = try #require(ShelfLink(ShelfLink.url(.latest, owner: UUID())))
        #expect(app.openDeepLink(.widget(link)))
        let replacement = try #require(app.pendingSharedTitle)
        let command = try await old.resumePlayback(app: app, dependencies: dependencies, revision: revision)
        let widget = try await replacement.resumePlayback(app: app, dependencies: dependencies, revision: revision)
        #expect(command == nil && widget == nil)
    }

    @Test func applicationDeclaresBothRefreshLaunchIdentifiers() throws {
        let modes = try #require(Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])
        let permitted = try #require(Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String])
        #expect(modes.contains("fetch"))
        #expect(permitted.contains(MyRequestsBackgroundRefresh.identifier))
        #expect(permitted.contains(AppBrand.bundleIdentifier + ".pendingRequestsRefresh"))
    }

    @Test func refreshScheduleIsIndependentOfSeerrAlerts() {
        for personal in [false, true] {
            for pending in [false, true] {
                #expect(MediaflowBackgroundRefresh.interval(widgets: 900, personal: personal, pending: pending) == 900)
                #expect(MediaflowBackgroundRefresh.interval(widgets: nil, personal: personal, pending: pending)
                        == (personal || pending ? 1800 : nil))
            }
        }
    }

    @Test func backgroundRefreshHonorsInstalledKindsAndProfileSettings() async throws {
        let fixture = try WidgetRefreshFixture()
        defer { fixture.clean() }
        var state = WatchlistState()
        let title = try #require(WatchlistTitle(item: .init(id: "movie", name: "Мой фильм", type: .movie),
                                                profile: fixture.profile, tmdbID: 34))
        state.setSaved(true, title: title, at: .now)
        _ = try fixture.dependencies.watchlistStore.replace(state, for: fixture.profile)
        let appearance = fixture.dependencies.profileSettings.settings(for: fixture.profile).appearance
        appearance.spoilerHideEpisodes = true
        appearance.spoilerHideEpisodeTitles = true
        try fixture.seed(.libraries, at: .now)
        await fixture.run([.premieres, .watchlist, .libraries])
        #expect(fixture.access.refreshInterval == 3600)
        #expect(fixture.store.read(.streams) == nil)
        #expect(fixture.store.read(.requests) == nil)
        #expect(fixture.store.read(.libraries)?.cards.first?.title == "Сохранённый")
        #expect(fixture.store.read(.watchlist)?.cards.first?.title == "Мой фильм")
        let upcoming = try #require(fixture.store.read(.premieres)?.cards.first)
        #expect(upcoming.title == "Сериал")
        #expect(upcoming.detail?.contains("Спойлер") == false)
        #expect(fixture.app.profileKey == nil)
        await fixture.run([.requests])
        #expect(fixture.access.refreshInterval == 900)
        #expect(fixture.store.read(.premieres) == nil && fixture.store.read(.watchlist) == nil)
        await fixture.run([.streams, .requests])
        #expect(fixture.access.refreshInterval == 300)
    }

    @Test func changedPolicyPurgesOldSnapshotsBeforeAnOfflineRetry() throws {
        let fixture = try WidgetRefreshFixture()
        defer { fixture.clean() }
        let owner = try #require(fixture.store.owner)
        let policy = try JSONDecoder().decode(JellyfinUser.Policy.self, from: Data(#"{"IsAdministrator":true}"#.utf8))
        let limited = try JSONDecoder().decode(JellyfinUser.Policy.self, from: Data(#"{"IsAdministrator":false}"#.utf8))
        #expect(fixture.access.checkPolicy(policy, owner: owner))
        try fixture.seed(.streams, at: .now)
        #expect(fixture.access.checkPolicy(policy, owner: owner))
        #expect(fixture.store.read(.streams)?.hasSnapshot == true)
        #expect(!fixture.access.checkPolicy(limited, owner: owner))
        #expect(fixture.store.read(.streams) == nil)
    }

    @Test func backgroundRefreshRestoresBothServersWithoutOpeningAScene() async throws {
        let fixture = try WidgetRefreshFixture()
        defer { fixture.clean() }
        let old = Date.now.addingTimeInterval(-3600)
        try fixture.seed(.streams, at: old)
        try fixture.seed(.requests, at: old)
        await fixture.run([.streams, .requests])
        let streams = try #require(fixture.store.read(.streams))
        #expect(streams.date > old)
        #expect(streams.streams?.count == 1)
        #expect(streams.streams?.mbps == 4.5)
        #expect(streams.cards.first?.title == "Фильм")
        let requests = try #require(fixture.store.read(.requests))
        #expect(requests.pending == 1)
        #expect(requests.cards.map(\.title) == ["Мой сериал"])
        #expect(requests.date > old)
        #expect(fixture.app.isLoading && !fixture.app.isAuthenticated && fixture.app.profileKey == nil)
        #expect(fixture.dependencies.myRequestsWatcher.isEnabled == false)
        #expect(fixture.dependencies.seerrNotificationPreferences.notifyPendingRequests == false)
        #expect(fixture.reloads.compactMap { $0 }.contains(.streams))
        #expect(fixture.reloads.compactMap { $0 }.contains(.requests))
        #expect(fixture.store.read(.resume) == nil)
    }

    @Test func backgroundRefreshUsesSeparateServicePermissions() async throws {
        let fixture = try WidgetRefreshFixture(mode: "admin")
        defer { fixture.clean() }
        await fixture.run([.requests, .streams])
        #expect(fixture.store.read(.streams)?.status == .restricted)
        let requests = try #require(fixture.store.read(.requests))
        #expect(requests.pending == 8)
        #expect(requests.cards.map(\.title) == ["Мой сериал", "Другой запрос"])
    }

    @Test func warmBackgroundRefreshReplacesAnOldStreamAndRequestWithVerifiedEmptyResults() async throws {
        let fixture = try WidgetRefreshFixture(mode: "empty")
        defer { fixture.clean() }
        let dependencies = fixture.dependencies
        try #require(dependencies.restoreSession())
        let server = try #require(dependencies.activeServer)
        let policy = try JSONDecoder().decode(JellyfinUser.Policy.self, from: Data(#"{"IsAdministrator":true}"#.utf8))
        let user = JellyfinUser(id: fixture.profile.userID, name: "Viewer", serverID: server.id,
                                hasPassword: nil, primaryImageTag: nil, policy: policy)
        fixture.app.setAuthenticated(server: server, user: user)
        fixture.app.isLoading = false
        try fixture.seed(.requests, at: .now)
        try fixture.seed(.streams, at: .now)
        await fixture.run([.requests, .streams])
        let streams = try #require(fixture.store.read(.streams))
        #expect(streams.status == .ready && streams.cards.isEmpty)
        #expect(streams.streams?.count == 0)
        let requests = try #require(fixture.store.read(.requests))
        #expect(requests.status == .ready && requests.cards.isEmpty)
        #expect(requests.pending == 0)
        #expect(fixture.app.isAuthenticated && fixture.app.profileKey == fixture.profile)
    }

    @Test func unavailableSeerrKeepsOriginalDateWhileStreamsUpdate() async throws {
        let fixture = try WidgetRefreshFixture(mode: "offline")
        defer { fixture.clean() }
        let old = Date.now.addingTimeInterval(-120)
        try fixture.seed(.requests, at: old)
        await fixture.run([.requests, .streams])
        let requests = try #require(fixture.store.read(.requests))
        #expect(requests.date == old && requests.refreshFailed == true)
        #expect(requests.cards.first?.title == "Сохранённый")
        #expect(fixture.store.read(.streams)?.streams?.count == 1)
    }

    @Test func revokedProfileAndRemovedWidgetsCannotRefresh() async throws {
        let fixture = try WidgetRefreshFixture(mode: "revoked")
        defer { fixture.clean() }
        try fixture.seed(.streams, at: .now)
        await fixture.run([.streams])
        #expect(!fixture.access.hasBinding && fixture.store.owner == nil)
        #expect(fixture.store.read(.streams) == nil)
        await fixture.run([.streams])
        #expect(fixture.store.owner == nil)
        _ = try #require(fixture.access.activate(fixture.profile))
        await fixture.run([])
        #expect(!fixture.access.hasBinding)
    }

    @Test func refreshRequiresAnUnlockedActiveGrantAndStopsAfterASwitch() async throws {
        let fixture = try WidgetRefreshFixture()
        defer { fixture.clean() }
        fixture.background = false
        await fixture.run([.streams])
        #expect(fixture.access.hasBinding && fixture.dependencies.jellyfinClient.accessToken == nil)
        fixture.background = true
        let plan = await BackgroundWidgets.prepare(fixture.dependencies, access: fixture.access,
                                                   configurations: { [.streams] }, whileBackground: { fixture.background })
        let scheduled = try #require(plan)
        fixture.background = false
        #expect(!scheduled.session.isCurrent)
        fixture.background = true
        let next = ProfileKey(serverID: "fixture", userID: "next")
        let newOwner = try #require(fixture.access.activate(next))
        await scheduled.refresh()
        #expect(fixture.store.owner == newOwner && fixture.store.read(.streams) == nil)
        _ = try #require(fixture.access.activate(fixture.profile))
        fixture.dependencies.parentalControlsPreferences.entryLockedProfileIDs = ["fixture:viewer"]
        await fixture.run([.streams])
        #expect(fixture.store.owner == nil)
    }
}

@MainActor
final class WidgetRefreshFixture {
    let suite = "WidgetRefresh-" + UUID().uuidString
    let defaults: UserDefaults
    let store = ShelfStore(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
    let profile = ProfileKey(serverID: "fixture", userID: "viewer")
    let app = AppState()
    let dependencies: DependencyContainer
    var reloads: [ShelfKind?] = []
    var background = true

    var access: WidgetAccess {
        WidgetAccess(defaults: defaults, storage: { [store] in store }, reload: { [weak self] in self?.reloads.append($0) })
    }

    init(mode: String = "personal") throws {
        let url = try #require(URL(string: "https://\(mode).example.invalid"))
        let server = JellyfinServer(id: profile.serverID, name: "Test", url: url, version: "10.10")
        let seerr = RememberedSeerrSession(jellyfinUserID: profile.userID, jellyfinServerID: server.id,
                                           seerrServer: .init(id: "catalog", url: url), cookie: "fixture")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WidgetRefreshProtocol.self]
        let client = HTTPClient(session: URLSession(configuration: configuration), recordsDiagnostics: false)
        let keys = WidgetRefreshKeychain(servers: try JSONEncoder().encode([server]),
                                         seerr: try JSONEncoder().encode(seerr))
        defaults = try #require(UserDefaults(suiteName: suite))
        dependencies = DependencyContainer(keychainService: keys, httpClient: client, seerrHTTPClient: client,
                                           defaults: defaults)
        dependencies.appState = app
        dependencies.jellyfinProbe = { _, id in id == "fixture" }
        dependencies.wireMyRequestsWatcher()
        dependencies.wirePendingRequestsMonitor()
        dependencies.seerrNotificationPreferences.setNotifyMyRequests(false, scope: "fixture_viewer")
        _ = try #require(access.activate(profile))
    }

    func signIn() throws {
        try #require(dependencies.restoreSession())
        let server = try #require(dependencies.activeServer)
        let user = JellyfinUser(id: profile.userID, name: "Viewer", serverID: server.id,
                                hasPassword: nil, primaryImageTag: nil, policy: nil)
        app.setAuthenticated(server: server, user: user)
        app.isLoading = false
    }

    func seed(_ kind: ShelfKind, at date: Date) throws {
        let owner = try #require(store.owner)
        try store.write(.init(owner: owner, kind: kind, date: date, cards: [.init(id: "old", title: "Сохранённый")]))
    }

    func run(_ kinds: Set<ShelfKind>) async {
        await MediaflowBackgroundRefresh.refresh(dependencies, access: access, configurations: { kinds },
                                                whileBackground: { self.background })
    }

    func clean() {
        dependencies.routeResolveTask?.cancel()
        store.revoke()
        defaults.removePersistentDomain(forName: suite)
    }
}

private nonisolated struct WidgetRefreshKeychain: KeychainServiceProtocol {
    let servers: Data
    let seerr: Data
    func save(_ data: Data, for key: String) throws {}
    func save(_ string: String, for key: String) throws {}
    func loadData(for key: String) throws -> Data? {
        if key == KeychainKeys.knownServers { return servers }
        if key == KeychainKeys.rememberedSeerr(jellyfinServerID: "fixture", jellyfinUserID: "viewer") { return seerr }
        return nil
    }
    func loadString(for key: String) throws -> String? {
        if key == KeychainKeys.activeServerID { return "fixture" }
        if key == KeychainKeys.userID(serverID: "fixture") { return "viewer" }
        if key == KeychainKeys.accessToken(serverID: "fixture") { return "fixture" }
        return nil
    }
    func delete(for key: String) throws {}
    func deleteAll() throws {}
}

private nonisolated final class WidgetRefreshProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        let admin = url.host == "admin.example.invalid"
        let body: String
        switch url.path {
        case "/Users/Me" where url.host == "secondary.example.invalid":
            body = #"{"Id":"second","ServerId":"other","Name":"Viewer","Policy":{"EnableMediaPlayback":true}}"#
        case "/Users/second/Items/Resume":
            body = """
            {"Items":[{"Id":"newest","Type":"Episode","Name":"Next","SeriesId":"series",
             "UserData":{"PlaybackPositionTicks":300000000,"LastPlayedDate":"2026-12-26T14:00:00Z"}}],"TotalRecordCount":1}
            """
        case "/Users/second/Items/newest":
            body = #"{"Id":"newest","ServerId":"other","Type":"Episode","Name":"Next","SeriesId":"series","UserData":{"PlaybackPositionTicks":324000000}}"#
        case "/Users/Me" where url.host == "no-playback.example.invalid":
            body = #"{"Id":"viewer","ServerId":"fixture","Name":"Viewer","Policy":{"EnableMediaPlayback":false}}"#
        case "/Users/Me":
            let disabled = url.host == "revoked.example.invalid"
            body = """
            {"Id":"viewer","ServerId":"fixture","Name":"Viewer","Policy":{"IsAdministrator":\(!admin),"IsDisabled":\(disabled)}}
            """
        case "/Users/viewer/Items/Resume" where url.host == "empty.example.invalid", "/Shows/NextUp":
            body = #"{"Items":[],"TotalRecordCount":0}"#
        case "/Users/viewer/Items/Resume":
            body = """
            {"Items":[{"Id":"missing","Type":"Episode","Name":"Missing","LocationType":"Virtual"},
              {"Id":"movie","Type":"Movie","Name":"Movie","UserData":{"PlaybackPositionTicks":100000000}}],
              "TotalRecordCount":2}
            """
        case "/Users/viewer/Items/movie" where url.host == "local-resume.example.invalid":
            body = #"{"Id":"movie","Type":"Movie","Name":"Movie","RunTimeTicks":80000000,"UserData":{"PlaybackPositionTicks":20000000}}"#
        case "/Users/viewer/Items/movie":
            let id = url.host == "mismatch.example.invalid" ? "other" : "movie"
            body = """
            {"Id":"\(id)","Type":"Movie","Name":"Movie","RunTimeTicks":10000000000,
             "UserData":{"PlaybackPositionTicks":765000000}}
            """
        case "/Sessions" where url.host == "empty.example.invalid":
            body = "[]"
        case "/Sessions":
            body = """
            [{"Id":"playing","NowPlayingItem":{"Id":"movie","Name":"Фильм","MediaSources":[{"Id":"v","Bitrate":4500000}]},
              "PlayState":{"PlayMethod":"DirectPlay","MediaSourceId":"v"}}]
            """
        case "/Users/viewer/Items", "/Items":
            body = #"{"Items":[{"Id":"movie","Type":"Movie","Name":"Мой фильм","ProviderIds":{"Tmdb":"34"}}],"TotalRecordCount":1}"#
        case "/Shows/Upcoming":
            body = """
            {"Items":[{"Id":"next","Type":"Episode","Name":"Спойлер","SeriesId":"series","SeriesName":"Сериал",
             "IndexNumber":3,"ParentIndexNumber":1,"PremiereDate":"2099-01-03T00:00:00Z"}],"TotalRecordCount":1}
            """
        case "/api/v1/discover/movies/upcoming":
            body = #"{"page":1,"totalPages":1,"totalResults":0,"results":[]}"#
        case "/api/v1/auth/me":
            if url.host == "offline.example.invalid" {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            body = "{\"id\":7,\"permissions\":\(admin ? 2 : 32)}"
        case "/api/v1/settings/public":
            body = "{}"
        case "/api/v1/request" where url.host == "empty.example.invalid":
            body = #"{"pageInfo":{"pages":1,"pageSize":0,"results":0,"page":1},"results":[]}"#
        case "/api/v1/request":
            if url.query?.contains("filter=pending") == true {
                body = #"{"pageInfo":{"pages":1,"pageSize":0,"results":8,"page":1},"results":[]}"#
            } else {
                body = """
                {"pageInfo":{"pages":1,"pageSize":2,"results":2,"page":1},
                "results":[{"id":11,"type":"tv","status":1,"requestedBy":{"id":7},"media":{"tmdbId":42,"mediaType":"tv"}},
                {"id":22,"type":"tv","status":1,"requestedBy":{"id":8},"media":{"tmdbId":43,"mediaType":"tv"}}]}
                """
            }
        case "/api/v1/tv/42": body = #"{"id":42,"name":"Мой сериал"}"#
        case "/api/v1/tv/43": body = #"{"id":43,"name":"Другой запрос"}"#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
